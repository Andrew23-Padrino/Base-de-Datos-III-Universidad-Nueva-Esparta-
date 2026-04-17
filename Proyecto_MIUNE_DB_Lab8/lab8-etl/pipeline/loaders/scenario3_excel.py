"""
pipeline/loaders/scenario3_excel.py
Escenario 3 — Datos Históricos Excel (multi-hoja)
Implementa:
  · Generación de Excel con múltiples hojas (una por año/región)
  · Lectura y limpieza de cada hoja con pandas
  · Consolidación en un único DataFrame normalizado
  · Detección y corrección de tipos mixtos, celdas vacías y outliers
  · Carga a public.ventas_historicas con deduplicación por UNIQUE
  · Informe de transformaciones aplicadas por hoja
"""
from __future__ import annotations

import io
import json
import random
from datetime import date
from typing import Any

import numpy as np
import pandas as pd
import psycopg2
import psycopg2.extras

from pipeline.utils.config import Config
from pipeline.utils.db import begin_step, end_step, log_rejected, get_raw_conn
from pipeline.utils.logger import get_logger

log = get_logger("etl.excel", Config.LOG_DIR, Config.LOG_LEVEL)

# ─────────────────────────────────────────────────────────────
# GENERACIÓN DEL EXCEL DE PRUEBA (multi-hoja)
# ─────────────────────────────────────────────────────────────
REGIONES = ["CDMX","Jalisco","Nuevo León","Puebla","Yucatán"]
CANALES  = ["Tienda Física","E-Commerce","Mayoreo","Exportación"]
SKUS     = [f"SKU-{i:05d}" for i in range(1, 51)]
PRODS    = {f"SKU-{i:05d}": f"Producto {i}" for i in range(1, 51)}


def _make_sheet_data(anio: int, region: str, n_rows: int = 200) -> list[dict]:
    """Genera datos de ventas para una hoja específica."""
    rows = []
    for _ in range(n_rows):
        mes    = random.randint(1, 12)
        dia    = random.randint(1, 28)
        sku    = random.choice(SKUS)
        canal  = random.choice(CANALES)
        qty    = round(random.uniform(1, 500), 2)
        precio = round(random.uniform(50, 3000), 4)
        desc   = round(random.uniform(0, 25), 3)
        bruto  = round(qty * precio, 4)
        neto   = round(bruto * (1 - desc / 100), 4)

        rows.append({
            "Fecha":            date(anio, mes, dia).isoformat(),
            "Región":           region,
            "Canal de Venta":   canal,
            "SKU":              sku,
            "Producto":         PRODS[sku],
            "Categoría":        random.choice(["Electrónica","Ropa","Hogar","Deportes","Libros"]),
            "ID Cliente":       random.randint(1, 1000),
            "Cantidad":         qty,
            "Precio Unitario":  precio,
            "Descuento %":      desc,
            "Importe Bruto":    bruto,
            "Importe Neto":     neto if random.random() > 0.1 else None,  # 10% sin neto
            "Moneda":           "MXN",
        })

    # Inyectar errores deliberados (~5%)
    for i in random.sample(range(len(rows)), k=max(1, len(rows)//20)):
        choice = random.randint(0, 3)
        if choice == 0:
            rows[i]["Cantidad"] = "N/A"            # tipo mixto
        elif choice == 1:
            rows[i]["Precio Unitario"] = -abs(rows[i]["Precio Unitario"])   # negativo
        elif choice == 2:
            rows[i]["Fecha"] = "fecha incorrecta"  # fecha inválida
        else:
            rows[i]["SKU"] = ""                    # SKU vacío

    return rows


def generate_excel_file() -> None:
    """Genera el Excel con múltiples hojas (2 años × 3 regiones = 6 hojas)."""
    Config.ensure_dirs()
    out_path = Config.EXCEL_HIST_FILE
    if out_path.exists():
        log.info("Archivo Excel ya existe: %s", out_path)
        return

    log.info("Generando Excel histórico en %s", out_path)
    hojas: dict[str, pd.DataFrame] = {}

    for anio in [2023, 2024]:
        for region in ["CDMX", "Jalisco", "Nuevo León"]:
            nombre_hoja = f"{anio}_{region.replace(' ','_')}"
            datos = _make_sheet_data(anio, region, n_rows=300)
            hojas[nombre_hoja] = pd.DataFrame(datos)

    # Agregar una hoja de resumen (no de datos, para probar filtrado de hojas)
    hojas["RESUMEN"] = pd.DataFrame({
        "Descripción": ["Datos de ventas históricas 2023-2024"],
        "Generado":    [date.today().isoformat()],
        "Hojas de datos": [5],
    })

    with pd.ExcelWriter(out_path, engine="openpyxl") as writer:
        for nombre, df in hojas.items():
            df.to_excel(writer, sheet_name=nombre, index=False)

    log.info("  → Excel creado: %s hojas, %.1f KB", len(hojas),
             out_path.stat().st_size / 1024)


# ─────────────────────────────────────────────────────────────
# LIMPIEZA DE UNA HOJA
# ─────────────────────────────────────────────────────────────
COLUMN_MAP = {
    "Fecha":            "fecha_venta",
    "Región":           "region",
    "Canal de Venta":   "canal_venta",
    "SKU":              "sku",
    "Producto":         "producto",
    "Categoría":        "categoria",
    "ID Cliente":       "cliente_id",
    "Cantidad":         "cantidad",
    "Precio Unitario":  "precio_unitario",
    "Descuento %":      "descuento_pct",
    "Importe Bruto":    "importe_bruto",
    "Importe Neto":     "importe_neto",
    "Moneda":           "moneda",
}


def clean_sheet(df: pd.DataFrame, sheet_name: str) -> tuple[pd.DataFrame, list[dict], dict]:
    """
    Limpia una hoja del Excel y retorna:
    - DataFrame limpio
    - Lista de filas rechazadas
    - Dict de transformaciones aplicadas
    """
    transformations: dict[str, Any] = {
        "sheet": sheet_name, "original_rows": len(df), "steps": []
    }
    rejected = []

    # ── 1. Renombrar columnas ─────────────────────────────────
    df = df.rename(columns={k: v for k, v in COLUMN_MAP.items() if k in df.columns})
    existing_cols = set(df.columns)
    expected_cols = set(COLUMN_MAP.values())
    missing_cols = expected_cols - existing_cols
    if missing_cols:
        log.warning("  Hoja %s: columnas faltantes: %s", sheet_name, missing_cols)

    # ── 2. Eliminar filas completamente vacías ────────────────
    before = len(df)
    df = df.dropna(how="all")
    dropped = before - len(df)
    if dropped:
        transformations["steps"].append(f"Eliminadas {dropped} filas completamente vacías")

    # ── 3. Extraer año y mes de la fecha ─────────────────────
    df["fecha_venta"] = pd.to_datetime(df["fecha_venta"], errors="coerce", dayfirst=False)
    bad_dates = df["fecha_venta"].isna()
    if bad_dates.sum() > 0:
        bad_df = df[bad_dates].copy()
        bad_df["_rejection_reason"] = "fecha_venta inválida"
        rejected.extend(bad_df.to_dict("records"))
        transformations["steps"].append(f"Rechazadas {bad_dates.sum()} filas por fecha inválida")
    df = df[~bad_dates].copy()

    df["periodo_anio"] = df["fecha_venta"].dt.year.astype("Int16")
    df["periodo_mes"]  = df["fecha_venta"].dt.month.astype("Int8")
    df["fecha_venta"]  = df["fecha_venta"].dt.date

    # ── 4. Coerción numérica ──────────────────────────────────
    for col in ["cantidad", "precio_unitario", "descuento_pct", "importe_bruto", "importe_neto"]:
        if col in df.columns:
            df[col] = pd.to_numeric(df[col], errors="coerce")

    # ── 5. Rechazar negativos ─────────────────────────────────
    mask_neg = (df["precio_unitario"] < 0) | (df["cantidad"] < 0)
    if "precio_unitario" in df.columns and "cantidad" in df.columns:
        bad_neg = df[mask_neg]
        if len(bad_neg):
            bad_neg = bad_neg.copy()
            bad_neg["_rejection_reason"] = "precio_unitario o cantidad negativos"
            rejected.extend(bad_neg.to_dict("records"))
            df = df[~mask_neg]
            transformations["steps"].append(
                f"Rechazadas {len(bad_neg)} filas por valores negativos"
            )

    # ── 6. SKU vacío → rechazar ───────────────────────────────
    if "sku" in df.columns:
        df["sku"] = df["sku"].astype(str).str.strip()
        mask_empty_sku = df["sku"].eq("") | df["sku"].eq("nan")
        bad_sku = df[mask_empty_sku].copy()
        if len(bad_sku):
            bad_sku["_rejection_reason"] = "SKU vacío"
            rejected.extend(bad_sku.to_dict("records"))
            df = df[~mask_empty_sku]
            transformations["steps"].append(
                f"Rechazadas {len(bad_sku)} filas por SKU vacío"
            )

    # ── 7. Calcular importe_neto cuando es nulo ───────────────
    if "importe_neto" in df.columns and "importe_bruto" in df.columns:
        mask_null_neto = df["importe_neto"].isna()
        df.loc[mask_null_neto, "importe_neto"] = (
            df.loc[mask_null_neto, "importe_bruto"] *
            (1 - df.loc[mask_null_neto, "descuento_pct"].fillna(0) / 100)
        ).round(4)
        if mask_null_neto.sum():
            transformations["steps"].append(
                f"Calculado importe_neto para {mask_null_neto.sum()} filas"
            )

    # ── 8. Rellenar valores por defecto ──────────────────────
    df["moneda"]       = df.get("moneda", pd.Series(["MXN"] * len(df))).fillna("MXN")
    df["descuento_pct"] = df["descuento_pct"].fillna(0)
    df["hoja_origen"]  = sheet_name

    # ── 9. Convertir tipos para PG ───────────────────────────
    df["cliente_id"] = pd.to_numeric(df.get("cliente_id", pd.Series()), errors="coerce").astype("Int64")

    transformations["final_rows"]  = len(df)
    transformations["rejected"]    = len(rejected)
    transformations["valid_ratio"] = round(len(df) / max(transformations["original_rows"], 1), 4)

    log.debug("  Hoja '%s': %d → %d válidas (%d rechazadas)",
              sheet_name, transformations["original_rows"], len(df), len(rejected))

    return df, rejected, transformations


# ─────────────────────────────────────────────────────────────
# CARGA A public.ventas_historicas
# ─────────────────────────────────────────────────────────────
LOAD_COLS = [
    "periodo_anio", "periodo_mes", "fecha_venta", "region", "canal_venta",
    "sku", "producto", "categoria", "cliente_id", "cantidad", "precio_unitario",
    "descuento_pct", "importe_bruto", "importe_neto", "moneda", "hoja_origen",
]


def load_excel(run_id: str, conn: psycopg2.extensions.connection) -> dict:
    """Lee todas las hojas del Excel, las limpia y carga a ventas_historicas."""
    step_id = begin_step(run_id, "excel", "load_excel_multisheet", conn)
    all_rejected: list[dict] = []
    all_transforms: list[dict] = []
    total_extracted = total_loaded = 0

    try:
        log.info("── Leyendo Excel desde %s", Config.EXCEL_HIST_FILE)
        xl = pd.ExcelFile(Config.EXCEL_HIST_FILE, engine="openpyxl")

        # Filtrar hojas que NO son de datos (p.ej. RESUMEN, INFO, ...)
        data_sheets = [s for s in xl.sheet_names if not s.upper().startswith("RESUMEN")]
        log.info("  → Hojas de datos detectadas: %s", data_sheets)

        consolidated_frames = []

        for sheet in data_sheets:
            log.info("  Procesando hoja: '%s'", sheet)
            raw_df  = xl.parse(sheet, dtype=str)
            cleaned, rejected, transforms = clean_sheet(raw_df, sheet)

            total_extracted += transforms["original_rows"]
            all_rejected.extend(rejected)
            all_transforms.append(transforms)

            if len(cleaned) > 0:
                consolidated_frames.append(cleaned)

        if not consolidated_frames:
            raise ValueError("Sin datos válidos en ninguna hoja del Excel")

        # ── Consolidar todas las hojas ────────────────────────
        df_all = pd.concat(consolidated_frames, ignore_index=True)
        log.info("  → Consolidado: %d filas de %d hojas", len(df_all), len(consolidated_frames))

        # ── Deduplicar antes de cargar ────────────────────────
        dup_key = ["periodo_anio","periodo_mes","region","canal_venta","sku","cliente_id"]
        before  = len(df_all)
        df_all  = df_all.drop_duplicates(subset=[c for c in dup_key if c in df_all.columns])
        dups    = before - len(df_all)
        if dups:
            log.info("  → %d duplicados eliminados en consolidación", dups)

        rows_transformed = len(df_all)

        # ── Insertar en lotes (batch_size) ────────────────────
        df_all["etl_run_id"] = run_id
        df_all["etl_source"] = "excel_historico"

        # Preparar columnas destino
        insert_cols = LOAD_COLS + ["etl_run_id", "etl_source"]

        rows_loaded = 0
        for start in range(0, rows_transformed, Config.BATCH_SIZE):
            batch = df_all.iloc[start : start + Config.BATCH_SIZE]

            # Convertir a lista de tuplas, respetando NaN → None
            records = [
                tuple(None if pd.isna(v) else v for v in row)
                for row in batch[insert_cols].itertuples(index=False, name=None)
            ]

            with conn.cursor() as cur:
                psycopg2.extras.execute_values(
                    cur,
                    f"""
                    INSERT INTO public.ventas_historicas ({", ".join(insert_cols)})
                    VALUES %s
                    ON CONFLICT (periodo_anio, periodo_mes, region, canal_venta, sku, cliente_id)
                    DO UPDATE SET
                        cantidad        = EXCLUDED.cantidad,
                        precio_unitario = EXCLUDED.precio_unitario,
                        importe_bruto   = EXCLUDED.importe_bruto,
                        importe_neto    = EXCLUDED.importe_neto,
                        etl_run_id      = EXCLUDED.etl_run_id
                    """,
                    records,
                    page_size=Config.BATCH_SIZE,
                )
                rows_loaded += cur.rowcount

            conn.commit()
            log.info("  → Lote %d–%d cargado (%d filas)",
                     start + 1, min(start + Config.BATCH_SIZE, rows_transformed), cur.rowcount)

        total_loaded = rows_loaded

        # Registrar rechazos
        if all_rejected:
            log_rejected(step_id, run_id, "excel", str(Config.EXCEL_HIST_FILE),
                         all_rejected, "Validación de datos Excel", conn)

        end_step(
            step_id, conn, "success",
            rows_extracted=total_extracted,
            rows_transformed=rows_transformed,
            rows_loaded=total_loaded,
            rows_rejected=len(all_rejected),
            extra={
                "sheets_processed": len(data_sheets),
                "sheets":           all_transforms,
                "duplicates_removed": dups,
            },
        )

        log.info("  ✅ Excel: %d extraídos, %d cargados, %d rechazados",
                 total_extracted, total_loaded, len(all_rejected))

        return {
            "extracted":   total_extracted,
            "transformed": rows_transformed,
            "loaded":      total_loaded,
            "rejected":    len(all_rejected),
            "sheets":      len(data_sheets),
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
def run(run_id: str) -> dict:
    log.info("═" * 55)
    log.info("ESCENARIO 3 — Datos Históricos Excel (multi-hoja)")
    log.info("═" * 55)

    generate_excel_file()

    with get_raw_conn() as conn:
        metrics = load_excel(run_id, conn)

    log.info("Métricas Excel: %s", metrics)
    return {"scenario": "excel", **metrics}
