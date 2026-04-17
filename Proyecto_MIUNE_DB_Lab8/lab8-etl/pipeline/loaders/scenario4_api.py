"""
pipeline/loaders/scenario4_api.py
Escenario 4 — Tiempo Real: Tipos de Cambio desde API REST
Implementa:
  · Consumo diario de Open Exchange Rates API (gratuita)
  · Lógica de reintento con backoff exponencial (tenacity)
  · Fallback a datos simulados si no hay API key configurada
  · Transformación y carga a public.tipos_cambio
  · Deduplicación por (fecha, base_currency, target_currency)
  · Logging de latencia y rate limits
"""
from __future__ import annotations

import json
import time
import random
from datetime import date, datetime, timedelta
from typing import Any

import psycopg2
import psycopg2.extras
import requests
from tenacity import (
    retry,
    stop_after_attempt,
    wait_exponential,
    retry_if_exception_type,
    before_sleep_log,
)
import logging

from pipeline.utils.config import Config
from pipeline.utils.db import begin_step, end_step, log_rejected, get_raw_conn
from pipeline.utils.logger import get_logger

log = get_logger("etl.api", Config.LOG_DIR, Config.LOG_LEVEL)

# Monedas de interés para el negocio
TARGET_CURRENCIES = [
    "MXN","USD","EUR","GBP","JPY","CAD","CHF","CNY",
    "BRL","ARS","COP","CLP","PEN","AUD","HKD",
]

# ─────────────────────────────────────────────────────────────
# CLIENTE HTTP CON RETRY EXPONENCIAL
# ─────────────────────────────────────────────────────────────
@retry(
    stop=stop_after_attempt(Config.API_MAX_RETRIES),
    wait=wait_exponential(multiplier=1, min=2, max=30),
    retry=retry_if_exception_type((requests.Timeout, requests.ConnectionError)),
    before_sleep=before_sleep_log(log, logging.WARNING),
)
def _fetch_with_retry(url: str, params: dict) -> dict:
    """HTTP GET con reintento exponencial para errores de red."""
    t0 = time.monotonic()
    resp = requests.get(url, params=params, timeout=Config.API_TIMEOUT)
    latency_ms = round((time.monotonic() - t0) * 1000, 1)

    log.debug("  API [%s] %s — latencia: %d ms", resp.status_code, url, latency_ms)

    resp.raise_for_status()
    return {**resp.json(), "_latency_ms": latency_ms}


# ─────────────────────────────────────────────────────────────
# DATOS SIMULADOS (fallback cuando no hay API key)
# ─────────────────────────────────────────────────────────────
# Tasas aproximadas reales USD→XXX
_BASE_RATES_FROM_USD = {
    "MXN": 17.25, "EUR": 0.93, "GBP": 0.79, "JPY": 149.50,
    "CAD": 1.37, "CHF": 0.89, "CNY": 7.24, "BRL": 4.98,
    "ARS": 875.0, "COP": 3920.0, "CLP": 944.0, "PEN": 3.71,
    "AUD": 1.53, "HKD": 7.82, "USD": 1.0,
}


def _simulate_api_response(target_date: date) -> dict:
    """
    Simula la respuesta de la API de tipos de cambio con variación diaria.
    Se usa cuando API_KEY no está configurada o la API no está disponible.
    """
    log.info("  ↩ Modo SIMULADO (sin API key o API no disponible)")

    # Añadir variación diaria determinista (semilla = fecha)
    seed = int(target_date.strftime("%Y%m%d"))
    rng  = random.Random(seed)

    rates = {
        cur: round(base * rng.uniform(0.98, 1.02), 6)
        for cur, base in _BASE_RATES_FROM_USD.items()
    }

    return {
        "timestamp": int(datetime.combine(target_date, datetime.min.time()).timestamp()),
        "base":      "USD",
        "rates":     rates,
        "_simulated": True,
        "_latency_ms": 0,
    }


# ─────────────────────────────────────────────────────────────
# EXTRACCIÓN DE LA API
# ─────────────────────────────────────────────────────────────
def fetch_exchange_rates(target_date: date | None = None) -> dict[str, Any]:
    """
    Obtiene tipos de cambio de Open Exchange Rates para una fecha.
    Si no hay API key o la petición falla, usa datos simulados.
    """
    target_date = target_date or date.today()

    # Sin API key → fallback inmediato
    if not Config.API_KEY or Config.API_KEY == "YOUR_APP_ID_HERE":
        return _simulate_api_response(target_date)

    # Para fecha de hoy → endpoint latest (más rápido)
    if target_date == date.today():
        url = f"{Config.API_BASE_URL}/latest.json"
    else:
        url = f"{Config.API_BASE_URL}/historical/{target_date.isoformat()}.json"

    params = {
        "app_id":  Config.API_KEY,
        "symbols": ",".join(TARGET_CURRENCIES),
        "base":    "USD",
    }

    try:
        data = _fetch_with_retry(url, params)
        log.info("  ✓ API OK — %d monedas, latencia: %d ms",
                 len(data.get("rates", {})), data.get("_latency_ms", 0))
        return data

    except requests.HTTPError as exc:
        if exc.response.status_code == 401:
            log.warning("  API key inválida (401). Usando datos simulados.")
        elif exc.response.status_code == 429:
            log.warning("  Rate limit alcanzado (429). Usando datos simulados.")
        else:
            log.warning("  Error HTTP %s. Usando datos simulados.", exc.response.status_code)
        return _simulate_api_response(target_date)

    except Exception as exc:
        log.warning("  Error de conexión: %s. Usando datos simulados.", exc)
        return _simulate_api_response(target_date)


# ─────────────────────────────────────────────────────────────
# TRANSFORMACIÓN
# ─────────────────────────────────────────────────────────────
def transform_rates(api_response: dict, target_date: date) -> list[dict]:
    """Convierte la respuesta de la API en lista de registros normalizados."""
    rates     = api_response.get("rates", {})
    base      = api_response.get("base", "USD")
    api_ts    = api_response.get("timestamp")
    simulated = api_response.get("_simulated", False)
    fuente    = "openexchangerates.org" + (" [simulado]" if simulated else "")

    records = []
    for currency, rate in rates.items():
        try:
            rate_f = float(rate)
        except (TypeError, ValueError):
            log.warning("  Tasa inválida para %s: %s", currency, rate)
            continue

        if rate_f <= 0:
            log.warning("  Tasa no positiva para %s: %s — descartada", currency, rate_f)
            continue

        records.append({
            "fecha":           target_date.isoformat(),
            "base_currency":   base,
            "target_currency": currency,
            "tasa":            rate_f,
            "fuente_api":      fuente,
        })

    log.info("  → %d tasas transformadas (base=%s, fecha=%s)", len(records), base, target_date)
    return records


# ─────────────────────────────────────────────────────────────
# CARGA A public.tipos_cambio
# ─────────────────────────────────────────────────────────────
def load_exchange_rates(
    run_id: str,
    conn: psycopg2.extensions.connection,
    days_history: int = 7,
) -> dict:
    """
    Carga tipos de cambio para los últimos `days_history` días.
    Usa UPSERT para no duplicar (fecha, base, target).
    """
    step_id = begin_step(run_id, "api", "load_exchange_rates_upsert", conn)
    all_records: list[dict] = []
    rejected:    list[dict] = []

    try:
        # Cargar los últimos N días (útil para backfill)
        dates_to_fetch = [date.today() - timedelta(days=d) for d in range(days_history)]

        for fetch_date in dates_to_fetch:
            log.info("  Fetching tipos de cambio para %s ...", fetch_date)
            api_data = fetch_exchange_rates(fetch_date)
            records  = transform_rates(api_data, fetch_date)
            all_records.extend(records)
            # Respetar rate limits
            time.sleep(0.3)

        rows_extracted  = len(all_records)
        rows_transformed = rows_extracted   # Sin transformación adicional

        # ── UPSERT masivo ─────────────────────────────────────
        if all_records:
            batch = [
                (r["fecha"], r["base_currency"], r["target_currency"],
                 r["tasa"], r["fuente_api"], run_id)
                for r in all_records
            ]

            with conn.cursor() as cur:
                psycopg2.extras.execute_values(
                    cur,
                    """
                    INSERT INTO public.tipos_cambio
                        (fecha, base_currency, target_currency, tasa, fuente_api, etl_run_id)
                    VALUES %s
                    ON CONFLICT (fecha, base_currency, target_currency) DO UPDATE SET
                        tasa       = EXCLUDED.tasa,
                        fuente_api = EXCLUDED.fuente_api,
                        etl_run_id = EXCLUDED.etl_run_id,
                        etl_loaded_at = NOW()
                    WHERE tipos_cambio.tasa IS DISTINCT FROM EXCLUDED.tasa
                    """,
                    batch,
                    template="(%s::date, %s, %s, %s::numeric, %s, %s::uuid)",
                    page_size=500,
                )
                rows_loaded = cur.rowcount

            conn.commit()
            log.info("  → UPSERT: %d tasas cargadas de %d procesadas",
                     rows_loaded, rows_extracted)
        else:
            rows_loaded = 0

        # ── Verificación post-carga ───────────────────────────
        with conn.cursor() as cur:
            cur.execute("""
                SELECT
                    COUNT(DISTINCT fecha)          AS dias_cargados,
                    COUNT(DISTINCT target_currency) AS monedas,
                    MIN(fecha)                      AS fecha_min,
                    MAX(fecha)                      AS fecha_max,
                    ROUND(AVG(CASE WHEN target_currency='MXN' THEN tasa END), 4) AS avg_mxn
                FROM public.tipos_cambio
                WHERE etl_run_id = %s
            """, (run_id,))
            stats = cur.fetchone()
            log.info("  Resumen cargado: %d días, %d monedas, %s a %s, avg MXN/USD=%.4f",
                     stats[0] or 0, stats[1] or 0,
                     stats[2] or "-", stats[3] or "-", stats[4] or 0)

        simulated_count = sum(1 for r in all_records if "[simulado]" in r.get("fuente_api",""))

        end_step(
            step_id, conn, "success",
            rows_extracted=rows_extracted,
            rows_transformed=rows_transformed,
            rows_loaded=rows_loaded,
            rows_rejected=len(rejected),
            extra={
                "days_fetched":     days_history,
                "currencies":       len(TARGET_CURRENCIES),
                "simulated_days":   simulated_count // len(TARGET_CURRENCIES),
                "has_real_api_key": bool(Config.API_KEY and Config.API_KEY != "YOUR_APP_ID_HERE"),
            },
        )

        return {
            "extracted":   rows_extracted,
            "loaded":      rows_loaded,
            "days":        days_history,
            "currencies":  len(set(r["target_currency"] for r in all_records)),
            "simulated":   simulated_count > 0,
        }

    except Exception as exc:
        conn.rollback()
        import traceback as tb
        end_step(step_id, conn, "error", error_message=str(exc),
                 error_traceback=tb.format_exc())
        raise


# ─────────────────────────────────────────────────────────────
# PUNTO DE ENTRADA
# ─────────────────────────────────────────────────────────────
def run(run_id: str, days_history: int = 7) -> dict:
    log.info("═" * 55)
    log.info("ESCENARIO 4 — API REST: Tipos de Cambio Diarios")
    log.info("═" * 55)

    with get_raw_conn() as conn:
        metrics = load_exchange_rates(run_id, conn, days_history=days_history)

    log.info("Métricas API: %s", metrics)
    return {"scenario": "api", **metrics}
