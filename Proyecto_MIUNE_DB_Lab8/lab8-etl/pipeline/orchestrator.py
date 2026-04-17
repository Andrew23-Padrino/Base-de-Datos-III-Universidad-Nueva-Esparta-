"""
pipeline/orchestrator.py
Orquestador Python del ETL — punto de entrada principal.
Llama a los 4 escenarios en orden, gestiona el run_id,
invoca el SP de PostgreSQL al final y genera el reporte.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
import traceback
import uuid
from datetime import datetime
from typing import Optional

import psycopg2
from sqlalchemy import text

from pipeline.utils.config import Config
from pipeline.utils.db import get_raw_conn, get_engine
from pipeline.utils.logger import get_logger

# Importar escenarios
from pipeline.loaders import scenario1_csv, scenario2_json, scenario3_excel, scenario4_api

log = get_logger("etl.orchestrator", Config.LOG_DIR, Config.LOG_LEVEL)


# ─────────────────────────────────────────────────────────────
# INICIALIZAR BASE DE DATOS (ejecutar schema SQL si es necesario)
# ─────────────────────────────────────────────────────────────
def _init_db() -> bool:
    """Verifica que las tablas ETL existan; si no, crea el schema."""
    engine = get_engine()
    try:
        with engine.connect() as conn:
            result = conn.execute(text(
                "SELECT COUNT(*) FROM information_schema.tables "
                "WHERE table_schema = 'etl' AND table_name = 'etl_runs'"
            ))
            exists = result.scalar() > 0

        if not exists:
            log.info("Tablas ETL no encontradas. Ejecutando 00_etl_schema.sql...")
            schema_file = Config.DATA_DIR.parent / "sql" / "00_etl_schema.sql"
            if schema_file.exists():
                sql = schema_file.read_text(encoding="utf-8")
                with engine.connect() as conn:
                    conn.execute(text(sql))
                    conn.commit()
                log.info("  → Schema ETL creado correctamente")
            else:
                log.warning("  Archivo SQL no encontrado: %s", schema_file)
                log.warning("  Ejecutar manualmente: psql -d shopdb -f sql/00_etl_schema.sql")
                return False
        return True
    except Exception as exc:
        log.error("Error verificando/creando schema ETL: %s", exc)
        return False


# ─────────────────────────────────────────────────────────────
# REGISTRAR RUN INICIAL EN etl.etl_runs
# ─────────────────────────────────────────────────────────────
def _register_run(run_id: str, triggered_by: str, config: dict) -> None:
    """Crea el registro maestro del run en PostgreSQL."""
    with get_raw_conn() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """
                INSERT INTO etl.etl_runs
                    (run_id, run_name, triggered_by, started_at, status, metadata)
                VALUES (%s, %s, %s, NOW(), 'running', %s::jsonb)
                """,
                (
                    run_id,
                    f"ETL_PYTHON_{datetime.now().strftime('%Y%m%d_%H%M%S')}",
                    triggered_by,
                    json.dumps(config),
                ),
            )
        conn.commit()
    log.info("Run registrado: %s", run_id)


# ─────────────────────────────────────────────────────────────
# INVOCAR EL SP ORQUESTADOR EN POSTGRESQL
# ─────────────────────────────────────────────────────────────
def _call_sp_orchestrator(
    run_csv: bool, run_json: bool, run_excel: bool, run_api: bool,
    triggered_by: str, dry_run: bool,
) -> None:
    """Llama al stored procedure sp_ejecutar_etl_completo() en PostgreSQL."""
    log.info("Invocando sp_ejecutar_etl_completo()...")
    engine = get_engine()
    with engine.connect() as conn:
        conn.execute(
            text("""
                CALL etl.sp_ejecutar_etl_completo(
                    p_triggered_by => :by,
                    p_run_csv      => :csv,
                    p_run_json     => :json,
                    p_run_excel    => :excel,
                    p_run_api      => :api,
                    p_dry_run      => :dry
                )
            """),
            {
                "by":    triggered_by,
                "csv":   run_csv,
                "json":  run_json,
                "excel": run_excel,
                "api":   run_api,
                "dry":   dry_run,
            },
        )
        conn.commit()
    log.info("  → SP completado")


# ─────────────────────────────────────────────────────────────
# REPORTE FINAL
# ─────────────────────────────────────────────────────────────
def _print_final_report(run_id: str, all_metrics: list[dict], elapsed: float) -> None:
    """Imprime reporte resumen del pipeline completo."""
    total_loaded = sum(m.get("total_loaded", m.get("loaded", 0)) for m in all_metrics)
    total_rejected = sum(m.get("rejected", 0) for m in all_metrics)

    border = "═" * 60
    log.info(border)
    log.info("  PIPELINE ETL COMPLETADO")
    log.info("  run_id:        %s", run_id)
    log.info("  Duración:      %.2f segundos", elapsed)
    log.info("  Total cargado: %d filas", total_loaded)
    log.info("  Rechazadas:    %d filas", total_rejected)
    log.info(border)

    for m in all_metrics:
        sc = m.get("scenario", "?")
        log.info("  %-8s → cargadas: %-6d  rechazadas: %d",
                 sc.upper(),
                 m.get("total_loaded", m.get("loaded", 0)),
                 m.get("rejected", 0))

    log.info(border)
    log.info("Dashboard: SELECT * FROM etl.v_etl_dashboard LIMIT 5;")
    log.info(border)


# ─────────────────────────────────────────────────────────────
# FUNCIÓN PRINCIPAL
# ─────────────────────────────────────────────────────────────
def run_pipeline(
    run_csv:      bool = True,
    run_json:     bool = True,
    run_excel:    bool = True,
    run_api:      bool = True,
    triggered_by: str  = "python_cli",
    dry_run:      bool = False,
    api_days:     int  = 7,
) -> dict:
    """
    Ejecuta el pipeline ETL completo.
    Retorna dict con métricas de todos los escenarios.
    """
    Config.ensure_dirs()
    run_id     = str(uuid.uuid4())
    t_start    = time.monotonic()
    all_metrics: list[dict] = []
    errors:      list[str]  = []

    log.info("╔" + "═" * 58 + "╗")
    log.info("║  PIPELINE ETL — LAB 8 · Semana 8                       ║")
    log.info("║  run_id: %-47s ║", run_id[:36])
    log.info("╚" + "═" * 58 + "╝")

    # Inicializar schema si es necesario
    _init_db()

    # Registrar run en DB
    _register_run(run_id, triggered_by, {
        "dry_run": dry_run,
        "scenarios": {"csv": run_csv, "json": run_json, "excel": run_excel, "api": run_api},
        "api_days": api_days,
    })

    # ── Escenario 1: CSV ──────────────────────────────────────
    if run_csv:
        try:
            log.info("\n▶ [1/4] Iniciando Escenario CSV...")
            m = scenario1_csv.run(run_id)
            all_metrics.append(m)
        except Exception as exc:
            errors.append(f"CSV: {exc}")
            log.error("❌ Escenario CSV falló: %s", exc)
            log.debug(traceback.format_exc())

    # ── Escenario 2: JSON ─────────────────────────────────────
    if run_json:
        try:
            log.info("\n▶ [2/4] Iniciando Escenario JSON...")
            m = scenario2_json.run(run_id)
            all_metrics.append(m)
        except Exception as exc:
            errors.append(f"JSON: {exc}")
            log.error("❌ Escenario JSON falló: %s", exc)
            log.debug(traceback.format_exc())

    # ── Escenario 3: Excel ────────────────────────────────────
    if run_excel:
        try:
            log.info("\n▶ [3/4] Iniciando Escenario Excel...")
            m = scenario3_excel.run(run_id)
            all_metrics.append(m)
        except Exception as exc:
            errors.append(f"Excel: {exc}")
            log.error("❌ Escenario Excel falló: %s", exc)
            log.debug(traceback.format_exc())

    # ── Escenario 4: API ──────────────────────────────────────
    if run_api:
        try:
            log.info("\n▶ [4/4] Iniciando Escenario API...")
            m = scenario4_api.run(run_id, days_history=api_days)
            all_metrics.append(m)
        except Exception as exc:
            errors.append(f"API: {exc}")
            log.error("❌ Escenario API falló: %s", exc)
            log.debug(traceback.format_exc())

    # ── Invocar SP orquestador en PostgreSQL ──────────────────
    try:
        _call_sp_orchestrator(run_csv, run_json, run_excel, run_api,
                               triggered_by, dry_run)
    except Exception as exc:
        log.warning("SP orquestador no invocable (¿ejecutaste 01_sp_orquestador.sql?): %s", exc)

    elapsed = time.monotonic() - t_start
    _print_final_report(run_id, all_metrics, elapsed)

    return {
        "run_id":      run_id,
        "elapsed_sec": round(elapsed, 2),
        "scenarios":   all_metrics,
        "errors":      errors,
        "status":      "error" if len(errors) == len(all_metrics) else
                       "partial" if errors else "success",
    }


# ─────────────────────────────────────────────────────────────
# CLI
# ─────────────────────────────────────────────────────────────
def _parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Lab 8 — Data Import Pipeline ETL",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Ejemplos:
  python -m pipeline.orchestrator                    # Todos los escenarios
  python -m pipeline.orchestrator --only csv json    # Solo CSV y JSON
  python -m pipeline.orchestrator --dry-run          # Sin escritura a DB
  python -m pipeline.orchestrator --api-days 30      # API: últimos 30 días
        """,
    )
    p.add_argument("--only", nargs="+", choices=["csv","json","excel","api"],
                   help="Ejecutar solo los escenarios indicados")
    p.add_argument("--skip", nargs="+", choices=["csv","json","excel","api"],
                   help="Omitir escenarios indicados")
    p.add_argument("--dry-run", action="store_true",
                   help="Validar sin escribir a producción")
    p.add_argument("--api-days", type=int, default=7,
                   help="Días de historial para la API (default: 7)")
    p.add_argument("--triggered-by", default="python_cli",
                   help="Origen del trigger (default: python_cli)")
    return p.parse_args()


if __name__ == "__main__":
    args = _parse_args()

    active = {"csv", "json", "excel", "api"}
    if args.only:
        active = set(args.only)
    if args.skip:
        active -= set(args.skip)

    result = run_pipeline(
        run_csv      = "csv"   in active,
        run_json     = "json"  in active,
        run_excel    = "excel" in active,
        run_api      = "api"   in active,
        triggered_by = args.triggered_by,
        dry_run      = args.dry_run,
        api_days     = args.api_days,
    )

    sys.exit(0 if result["status"] == "success" else 1)
