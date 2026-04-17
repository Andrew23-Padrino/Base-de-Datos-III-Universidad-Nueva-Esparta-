"""
python/pipeline_integration.py
Orquestador de integración completa — Fases 7 + 8 + 9
Combina FDW, ETL pipeline, exports, CDC monitoring y backup logging.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
import uuid
from datetime import datetime
from pathlib import Path

import psycopg2
from sqlalchemy import create_engine, text

ROOT   = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))

from export.exporter import run_all_exports, OUT_DIR

# ── Config ────────────────────────────────────────────────────
PG_URL = os.getenv("PG_URL",
    "postgresql+psycopg2://pgadmin:pgSecret123!@localhost:5432/shopdb")
PG_DSN = os.getenv("PG_DSN",
    "host=localhost port=5432 dbname=shopdb user=pgadmin password=pgSecret123!")


def _engine():
    return create_engine(PG_URL, pool_pre_ping=True, echo=False)


def _sql(stmt: str, **kw) -> list:
    with _engine().connect() as c:
        rows = c.execute(text(stmt), kw).fetchall()
    return rows


def section(title: str) -> None:
    print(f"\n{'═'*58}")
    print(f"  {title}")
    print(f"{'═'*58}")


# ─────────────────────────────────────────────────────────────
# 1. VERIFICAR CONECTIVIDAD FDW (Lab 7)
# ─────────────────────────────────────────────────────────────
def check_fdw_connectivity() -> dict:
    """Verifica que los schemas FDW de Lab 7 sean accesibles."""
    section("VERIFICACIÓN FDW — Lab 7")
    results = {}

    checks = {
        "fdw_mysql.customers":   "SELECT COUNT(*) FROM fdw_mysql.customers",
        "fdw_mysql.campaigns":   "SELECT COUNT(*) FROM fdw_mysql.campaigns",
        "fdw_mongo.events":      "SELECT COUNT(*) FROM fdw_mongo.events",
        "fdw_mongo.sessions":    "SELECT COUNT(*) FROM fdw_mongo.sessions",
    }

    for name, query in checks.items():
        try:
            rows = _sql(query)
            count = rows[0][0]
            print(f"  ✅ {name:<35} → {count:,} registros")
            results[name] = {"status": "ok", "count": count}
        except Exception as exc:
            print(f"  ❌ {name:<35} → {exc}")
            results[name] = {"status": "error", "error": str(exc)}

    return results


# ─────────────────────────────────────────────────────────────
# 2. EJECUTAR ETL PIPELINE (Lab 8) via SP orquestador
# ─────────────────────────────────────────────────────────────
def run_etl_pipeline(
    run_csv: bool = True, run_json: bool = True,
    run_excel: bool = True, run_api: bool = True,
) -> dict:
    """Invoca el SP orquestador del Lab 8."""
    section("ETL PIPELINE — Lab 8")

    try:
        with _engine().connect() as conn:
            conn.execute(text("""
                CALL etl.sp_ejecutar_etl_completo(
                    p_triggered_by => 'integration_fase3',
                    p_run_csv   => :csv,
                    p_run_json  => :json,
                    p_run_excel => :excel,
                    p_run_api   => :api,
                    p_dry_run   => false
                )
            """), {"csv": run_csv, "json": run_json,
                   "excel": run_excel, "api": run_api})
            conn.commit()
        print("  ✅ ETL SP ejecutado")
        return {"status": "ok"}
    except Exception as exc:
        print(f"  ⚠ SP no disponible ({exc}) — verificar Lab 8 schema")
        return {"status": "skipped", "reason": str(exc)}


# ─────────────────────────────────────────────────────────────
# 3. MONITOREO CDC — Lab 9
# ─────────────────────────────────────────────────────────────
def check_cdc_status() -> dict:
    """Consulta el estado de CDC: cambios recientes por tabla."""
    section("CHANGE DATA CAPTURE — Lab 9")

    try:
        rows = _sql("""
            SELECT full_table, inserts_24h, updates_24h, deletes_24h,
                   total_changes_24h, last_change
            FROM cdc.v_activity_summary
            LIMIT 10
        """)

        if not rows:
            print("  ℹ Sin cambios CDC en las últimas 24h")
            return {"changes_24h": 0}

        total = 0
        for r in rows:
            print(f"  {r[0]:<35} I:{r[1]:>4}  U:{r[2]:>4}  D:{r[3]:>4}  "
                  f"Total:{r[4]:>5}  Último:{r[5]}")
            total += r[4]

        print(f"\n  Total cambios 24h: {total:,}")
        return {"changes_24h": total, "tables": len(rows)}

    except Exception as exc:
        print(f"  ⚠ CDC no disponible: {exc}")
        return {"status": "unavailable"}


# ─────────────────────────────────────────────────────────────
# 4. EXPORTACIONES — Lab 9
# ─────────────────────────────────────────────────────────────
def run_exports(formats: list[str] | None = None) -> dict:
    """Ejecuta las exportaciones en los formatos indicados."""
    section("EXPORTACIONES CSV / JSON / PARQUET — Lab 9")

    try:
        results = run_all_exports(
            base_dir = OUT_DIR,
            formats  = formats,
        )
        ok  = sum(1 for r in results if r.get("status") == "ok")
        err = len(results) - ok
        print(f"\n  Resultado: {ok} OK / {err} ERROR")
        return {"exports": len(results), "ok": ok, "error": err}
    except Exception as exc:
        print(f"  ❌ Error en exportaciones: {exc}")
        return {"status": "error", "error": str(exc)}


# ─────────────────────────────────────────────────────────────
# 5. BACKUP (invoca el script bash)
# ─────────────────────────────────────────────────────────────
def run_backup(backup_type: str = "daily") -> dict:
    """Invoca backup_manager.sh para ejecutar un backup."""
    section(f"BACKUP {backup_type.upper()} — Lab 9")

    script = ROOT.parent / "bash" / "backup_manager.sh"
    if not script.exists():
        print(f"  ⚠ Script no encontrado: {script}")
        return {"status": "skipped"}

    try:
        result = subprocess.run(
            ["bash", str(script), backup_type],
            capture_output=True, text=True, timeout=300
        )
        # Mostrar output del bash
        for line in (result.stdout + result.stderr).split("\n"):
            if line.strip():
                print(f"  {line}")

        if result.returncode == 0:
            return {"status": "success"}
        else:
            return {"status": "error", "code": result.returncode}
    except subprocess.TimeoutExpired:
        print("  ❌ Timeout en backup (> 300s)")
        return {"status": "timeout"}
    except Exception as exc:
        print(f"  ⚠ No se pudo ejecutar backup script: {exc}")
        return {"status": "skipped", "reason": str(exc)}


# ─────────────────────────────────────────────────────────────
# 6. REPORTE FINAL DE ESTADO DEL SISTEMA
# ─────────────────────────────────────────────────────────────
def system_health_report() -> None:
    """Consulta v_pipeline_health y muestra el estado completo."""
    section("REPORTE DE SALUD DEL SISTEMA")
    try:
        rows = _sql("SELECT * FROM integration.v_pipeline_health")
        if rows:
            r = rows[0]
            cols = [
                "checked_at", "etl_ultimo_status", "etl_ultima_ejecucion",
                "etl_duracion_seg", "etl_filas_cargadas", "etl_escenarios",
                "cdc_cambios_24h", "cdc_inserts_24h", "cdc_updates_24h",
                "backup_ultimo_status", "backup_tipo", "backup_tamaño",
                "export_ultimo_status", "export_formato", "export_filas",
            ]
            for col, val in zip(cols, r):
                if val is not None:
                    print(f"  {col:<30} {val}")
    except Exception as exc:
        print(f"  ⚠ Vista de salud no disponible: {exc}")
        print("  → Ejecutar sql/03_integration_views.sql primero")


# ─────────────────────────────────────────────────────────────
# ORQUESTADOR PRINCIPAL
# ─────────────────────────────────────────────────────────────
def run_full_integration(
    skip_fdw:    bool = False,
    skip_etl:    bool = False,
    skip_cdc:    bool = False,
    skip_export: bool = False,
    skip_backup: bool = False,
    backup_type: str  = "daily",
    export_formats: list[str] | None = None,
) -> dict:
    t0      = time.monotonic()
    summary = {}

    print(f"\n{'╔' + '═'*56 + '╗'}")
    print(f"║  INTEGRACIÓN COMPLETA — FASE 3 · Lab 9                ║")
    print(f"║  {datetime.now().strftime('%Y-%m-%d %H:%M:%S'):<53} ║")
    print(f"{'╚' + '═'*56 + '╝'}")

    if not skip_fdw:
        summary["fdw"]    = check_fdw_connectivity()
    if not skip_etl:
        summary["etl"]    = run_etl_pipeline()
    if not skip_cdc:
        summary["cdc"]    = check_cdc_status()
    if not skip_export:
        summary["export"] = run_exports(export_formats)
    if not skip_backup:
        summary["backup"] = run_backup(backup_type)

    system_health_report()

    elapsed = round(time.monotonic() - t0, 2)

    print(f"\n{'═'*58}")
    print(f"  INTEGRACIÓN COMPLETADA en {elapsed}s")
    print(f"{'═'*58}")
    for component, result in summary.items():
        status = result.get("status", "ok")
        icon   = "✅" if status in ("ok","success") else "⚠️"
        print(f"  {icon} {component:<12} {status}")
    print(f"{'═'*58}\n")

    return {"elapsed": elapsed, "components": summary}


# ─────────────────────────────────────────────────────────────
# CLI
# ─────────────────────────────────────────────────────────────
if __name__ == "__main__":
    p = argparse.ArgumentParser(description="Lab 9 — Integración Fase 3")
    p.add_argument("--skip-fdw",    action="store_true")
    p.add_argument("--skip-etl",    action="store_true")
    p.add_argument("--skip-cdc",    action="store_true")
    p.add_argument("--skip-export", action="store_true")
    p.add_argument("--skip-backup", action="store_true")
    p.add_argument("--backup-type", default="daily", choices=["daily","weekly","schema_only"])
    p.add_argument("--formats",     nargs="+", choices=["csv","json","parquet"])
    args = p.parse_args()

    result = run_full_integration(
        skip_fdw     = args.skip_fdw,
        skip_etl     = args.skip_etl,
        skip_cdc     = args.skip_cdc,
        skip_export  = args.skip_export,
        skip_backup  = args.skip_backup,
        backup_type  = args.backup_type,
        export_formats = args.formats,
    )
    sys.exit(0)
