"""
pipeline/loaders/scenario2_json.py
Escenario 2 — Datos Transaccionales JSON → Staging JSONB
Implementa:
  · Generación de JSON de transacciones de prueba
  · Carga masiva a staging.transacciones_raw como JSONB
  · Validación de schema JSON (campos requeridos y tipos)
  · Manejo de JSON malformado con captura por fila
  · Indexación GIN para búsquedas eficientes en JSONB
"""
from __future__ import annotations

import json
import random
import uuid
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any

import psycopg2
import psycopg2.extras

from pipeline.utils.config import Config
from pipeline.utils.db import begin_step, end_step, log_rejected, get_raw_conn
from pipeline.utils.logger import get_logger

log = get_logger("etl.json", Config.LOG_DIR, Config.LOG_LEVEL)

# ─────────────────────────────────────────────────────────────
# GENERACIÓN DE DATOS DE PRUEBA
# ─────────────────────────────────────────────────────────────
ESTADOS    = ["nuevo_leon","jalisco","cdmx","puebla","yucatan","queretaro"]
CANALES    = ["web","app","telefono","sucursal","marketplace"]
METODOS_PAGO = ["tarjeta_credito","tarjeta_debito","transferencia","efectivo","oxxo"]
MONEDAS    = ["MXN","MXN","MXN","USD","EUR"]  # MXN predomina

def generate_transaction(i: int) -> dict[str, Any]:
    """Genera una transacción realista con estructura anidada."""
    ts = datetime.now() - timedelta(hours=random.randint(0, 720))
    monto = round(random.uniform(50, 15000), 2)
    descuento = round(monto * random.uniform(0, 0.3), 2) if random.random() > 0.6 else 0

    items = [
        {
            "sku":       f"SKU-{random.randint(1, 500):05d}",
            "cantidad":  random.randint(1, 5),
            "precio":    round(random.uniform(50, 3000), 2),
            "descuento": round(random.uniform(0, 20), 2),
        }
        for _ in range(random.randint(1, 6))
    ]

    return {
        "transaction_id":   f"TXN-{i:07d}-{uuid.uuid4().hex[:6].upper()}",
        "timestamp":        ts.isoformat(),
        "customer_id":      random.randint(1, 1000),
        "channel":          random.choice(CANALES),
        "status":           random.choice(["completed","completed","completed","pending","cancelled"]),
        "amount":           monto,
        "discount":         descuento,
        "net_amount":       round(monto - descuento, 2),
        "currency":         random.choice(MONEDAS),
        "payment_method":   random.choice(METODOS_PAGO),
        "shipping_state":   random.choice(ESTADOS),
        "items":            items,
        "metadata": {
            "ip_address":   f"192.168.{random.randint(0,255)}.{random.randint(1,254)}",
            "user_agent":   random.choice(["Mozilla/5.0","Python-requests","Shopify-SDK"]),
            "session_id":   uuid.uuid4().hex,
        },
    }


def generate_json_file(n: int = 2000) -> None:
    """Genera el archivo JSON con n transacciones (incluye casos de error intencionados)."""
    Config.ensure_dirs()
    out_path = Config.JSON_TX_FILE
    if out_path.exists():
        log.info("Archivo JSON ya existe: %s", out_path)
        return

    log.info("Generando %d transacciones en %s", n, out_path)
    transactions = []

    for i in range(1, n + 1):
        # Inyectar ~3% de registros con errores deliberados para probar el manejo
        r = random.random()
        if r < 0.01:
            # JSON sin transaction_id
            t = generate_transaction(i)
            del t["transaction_id"]
        elif r < 0.02:
            # amount negativo
            t = generate_transaction(i)
            t["amount"] = -abs(t["amount"])
        elif r < 0.03:
            # customer_id inválido
            t = generate_transaction(i)
            t["customer_id"] = "INVALID"
        else:
            t = generate_transaction(i)
        transactions.append(t)

    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(transactions, f, ensure_ascii=False, indent=None)

    log.info("  → Archivo JSON creado: %s (%.1f KB)", out_path,
             out_path.stat().st_size / 1024)


# ─────────────────────────────────────────────────────────────
# VALIDACIÓN DE SCHEMA JSON
# ─────────────────────────────────────────────────────────────
REQUIRED_FIELDS = {"transaction_id", "customer_id", "amount", "timestamp", "status"}


def validate_transaction(record: dict, index: int) -> tuple[bool, str]:
    """
    Valida un registro de transacción.
    Returns: (is_valid, reason_if_invalid)
    """
    # Campos requeridos
    missing = REQUIRED_FIELDS - set(record.keys())
    if missing:
        return False, f"Campos faltantes: {missing}"

    # Tipos y rangos
    try:
        amount = float(record["amount"])
    except (TypeError, ValueError):
        return False, f"amount no es numérico: {record.get('amount')}"

    if amount <= 0:
        return False, f"amount debe ser > 0: {amount}"

    try:
        cid = int(record["customer_id"])
        if cid <= 0:
            return False, f"customer_id inválido: {cid}"
    except (TypeError, ValueError):
        return False, f"customer_id no es entero: {record.get('customer_id')}"

    # Timestamp parseable
    try:
        datetime.fromisoformat(record["timestamp"])
    except (TypeError, ValueError):
        return False, f"timestamp inválido: {record.get('timestamp')}"

    return True, ""


# ─────────────────────────────────────────────────────────────
# CARGA A STAGING JSONB
# ─────────────────────────────────────────────────────────────
def load_to_staging(run_id: str, conn: psycopg2.extensions.connection) -> dict:
    """
    Carga el JSON a staging.transacciones_raw como JSONB.
    Usa execute_values para inserción masiva eficiente.
    """
    step_id = begin_step(run_id, "json", "load_json_to_staging_jsonb", conn)
    rejected = []

    try:
        log.info("── Leyendo JSON desde %s", Config.JSON_TX_FILE)

        with open(Config.JSON_TX_FILE, encoding="utf-8") as f:
            raw = json.load(f)

        # Normalizar: puede ser lista o dict con key 'data'
        if isinstance(raw, dict):
            raw = raw.get("data", raw.get("transactions", [raw]))
        elif not isinstance(raw, list):
            raise ValueError("Formato JSON inesperado: debe ser lista o dict con 'data'")

        rows_extracted = len(raw)
        log.info("  → %d registros leídos del JSON", rows_extracted)

        # ── Validar y clasificar ──────────────────────────────
        valid_records   = []
        rejected_records = []

        for idx, record in enumerate(raw):
            if not isinstance(record, dict):
                rejected_records.append((idx, str(record), "No es un objeto JSON"))
                rejected.append({"index": idx, "raw": str(record)})
                continue

            is_valid, reason = validate_transaction(record, idx)
            if is_valid:
                valid_records.append(record)
            else:
                rejected_records.append((idx, record, reason))
                rejected.append({**record, "_rejection_reason": reason})

        rows_transformed = len(valid_records)
        log.info("  → Válidos: %d | Rechazados: %d", rows_transformed, len(rejected_records))

        # ── Carga masiva a staging con execute_values ─────────
        if valid_records:
            batch_data = [
                (run_id, json.dumps(rec, ensure_ascii=False), str(Config.JSON_TX_FILE))
                for rec in valid_records
            ]

            with conn.cursor() as cur:
                psycopg2.extras.execute_values(
                    cur,
                    """
                    INSERT INTO staging.transacciones_raw
                        (run_id, raw_json, source_file, loaded_at, processed)
                    VALUES %s
                    """,
                    [(rid, psycopg2.extras.Json(json.loads(js)), sf)
                     for rid, js, sf in batch_data],
                    template="(%s, %s, %s, NOW(), FALSE)",
                    page_size=Config.BATCH_SIZE,
                )
            conn.commit()
            log.info("  → %d registros insertados en staging.transacciones_raw", rows_transformed)

        # ── Verificar almacenamiento JSONB ────────────────────
        with conn.cursor() as cur:
            cur.execute("""
                SELECT COUNT(*), COUNT(DISTINCT raw_json->>'customer_id'),
                       MIN((raw_json->>'amount')::numeric),
                       MAX((raw_json->>'amount')::numeric)
                FROM staging.transacciones_raw
                WHERE run_id = %s
            """, (run_id,))
            row = cur.fetchone()
            log.info("  → Staging JSONB: %d registros, %d clientes únicos, "
                     "monto min=%.2f max=%.2f", *row)

        # ── Registrar rechazos ────────────────────────────────
        if rejected_records:
            log_rejected(step_id, run_id, "json", str(Config.JSON_TX_FILE),
                         rejected, "Validación de schema JSON", conn)

        end_step(step_id, conn, "success", rows_extracted, rows_transformed,
                 rows_transformed, len(rejected_records),
                 extra={
                     "file":           str(Config.JSON_TX_FILE),
                     "staging_table":  "staging.transacciones_raw",
                     "valid":          rows_transformed,
                     "rejected":       len(rejected_records),
                     "rejection_rate": round(len(rejected_records)/max(rows_extracted,1)*100, 2),
                 })

        return {
            "extracted": rows_extracted,
            "loaded":    rows_transformed,
            "rejected":  len(rejected_records),
        }

    except Exception as exc:
        conn.rollback()
        import traceback as tb
        end_step(step_id, conn, "error", error_message=str(exc),
                 error_traceback=tb.format_exc())
        raise


# ─────────────────────────────────────────────────────────────
# CONSULTAS DE EJEMPLO SOBRE STAGING JSONB
# ─────────────────────────────────────────────────────────────
def demo_jsonb_queries(conn: psycopg2.extensions.connection) -> None:
    """Muestra consultas analíticas sobre el staging JSONB."""
    queries = {
        "Total por canal (JSONB extract)": """
            SELECT raw_json->>'channel'       AS canal,
                   COUNT(*)                    AS transacciones,
                   ROUND(SUM((raw_json->>'net_amount')::numeric), 2) AS monto_total
            FROM staging.transacciones_raw
            WHERE processed = FALSE
            GROUP BY 1 ORDER BY 3 DESC
        """,
        "Top 5 clientes por monto": """
            SELECT raw_json->>'customer_id'   AS cliente_id,
                   COUNT(*)                    AS tx_count,
                   ROUND(SUM((raw_json->>'amount')::numeric), 2) AS total
            FROM staging.transacciones_raw
            WHERE processed = FALSE
            GROUP BY 1 ORDER BY 3 DESC LIMIT 5
        """,
    }

    log.info("  Demo de queries JSONB sobre staging:")
    with conn.cursor() as cur:
        for nombre, sql in queries.items():
            cur.execute(sql)
            rows = cur.fetchall()
            log.info("  [%s] → %d filas", nombre, len(rows))
            for r in rows[:3]:
                log.debug("    %s", r)


# ─────────────────────────────────────────────────────────────
# PUNTO DE ENTRADA
# ─────────────────────────────────────────────────────────────
def run(run_id: str) -> dict:
    log.info("═" * 55)
    log.info("ESCENARIO 2 — Datos Transaccionales JSON → Staging")
    log.info("═" * 55)

    generate_json_file()

    with get_raw_conn() as conn:
        metrics = load_to_staging(run_id, conn)
        demo_jsonb_queries(conn)

    log.info("Métricas JSON: %s", metrics)
    return {"scenario": "json", **metrics}
