"""
pipeline/loaders/scenario1_csv.py
Escenario 1 — Datos Maestros CSV
Implementa:
  · Generación de archivos CSV de prueba (si no existen)
  · Carga masiva con PostgreSQL COPY (máxima velocidad)
  · UPSERT por conflicto de SKU/cliente_id
  · Validación de tipos y rangos antes de cargar
  · Logging detallado en etl.etl_step_log
"""
from __future__ import annotations

import csv
import io
import random
import uuid
from datetime import date, timedelta
from pathlib import Path
from typing import Tuple

import pandas as pd
import psycopg2
import psycopg2.extras

from pipeline.utils.config import Config
from pipeline.utils.db import begin_step, end_step, log_rejected, get_raw_conn
from pipeline.utils.logger import get_logger

log = get_logger("etl.csv", Config.LOG_DIR, Config.LOG_LEVEL)

# ─────────────────────────────────────────────────────────────
# GENERACIÓN DE DATOS DE PRUEBA
# ─────────────────────────────────────────────────────────────
CATEGORIAS = ["Electrónica", "Ropa y Moda", "Hogar y Jardín", "Deportes", "Libros", "Alimentos"]
SUB_CATS = {
    "Electrónica": ["Smartphones", "Laptops", "Audio", "Cámaras"],
    "Ropa y Moda": ["Hombre", "Mujer", "Calzado", "Accesorios"],
    "Hogar y Jardín": ["Muebles", "Cocina", "Decoración", "Herramientas"],
    "Deportes": ["Fitness", "Ciclismo", "Natación", "Correr"],
    "Libros": ["Ficción", "Técnicos", "Educativos", "Infantiles"],
    "Alimentos": ["Bebidas", "Snacks", "Frescos", "Congelados"],
}
PROVEEDORES = ["TechPro MX", "ModaGlobal", "HomeStyle", "SportMax", "Editorial Norte",
               "Samsung MX", "Apple MX", "Zara Supply", "IKEA Supply", "Bimbo Proveedor"]
REGIONES = ["CDMX", "Jalisco", "Nuevo León", "Puebla", "Yucatán",
            "Querétaro", "Guanajuato", "Veracruz", "Baja California", "Sonora"]
SEGMENTOS = ["Premium", "Estándar", "Económico", "Corporativo", "PYME"]


def generate_csv_files(n_productos: int = 500, n_clientes: int = 1000) -> None:
    """Genera archivos CSV de prueba con datos realistas."""
    Config.ensure_dirs()

    # ── Productos ─────────────────────────────────────────────
    prod_path = Config.CSV_PRODUCTS_FILE
    if not prod_path.exists():
        log.info("Generando %s productos en %s", n_productos, prod_path)
        rows = []
        for i in range(1, n_productos + 1):
            cat = random.choice(CATEGORIAS)
            sub = random.choice(SUB_CATS[cat])
            precio = round(random.uniform(50, 5000), 2)
            costo  = round(precio * random.uniform(0.3, 0.75), 2)
            rows.append({
                "sku":           f"SKU-{i:05d}",
                "nombre":        f"Producto {sub} {i:04d} {random.choice(['Pro','Plus','Lite','Max'])}",
                "categoria":     cat,
                "subcategoria":  sub,
                "precio_lista":  precio,
                "costo":         costo,
                "unidad_medida": random.choice(["PZA", "KG", "LT", "PAR", "CAJA"]),
                "proveedor":     random.choice(PROVEEDORES),
                "pais_origen":   random.choice(["México", "China", "EE.UU.", "Alemania", "Colombia"]),
                "activo":        random.choice(["true", "true", "true", "false"]),
                "peso_kg":       round(random.uniform(0.1, 25), 3),
            })
        pd.DataFrame(rows).to_csv(prod_path, index=False, quoting=csv.QUOTE_NONNUMERIC)
        log.info("  → Archivo de productos creado: %s", prod_path)
    else:
        log.info("Archivo de productos ya existe: %s", prod_path)

    # ── Clientes ──────────────────────────────────────────────
    cust_path = Config.CSV_CUSTOMERS_FILE
    if not cust_path.exists():
        log.info("Generando %s clientes en %s", n_clientes, cust_path)
        nombres   = ["Ana","Luis","María","Carlos","Jorge","Sofía","Pedro","Laura","Diego","Valeria"]
        apellidos = ["García","Martínez","López","Hernández","González","Pérez","Sánchez","Ramírez"]
        rows = []
        for i in range(1, n_clientes + 1):
            nom = random.choice(nombres)
            ape = random.choice(apellidos)
            rows.append({
                "cliente_id":     i,
                "nombre_completo": f"{nom} {ape}",
                "email":          f"cliente{i}@empresa.mx",
                "telefono":       f"55{random.randint(10000000,99999999)}",
                "rfc":            f"{ape[:3].upper()}{nom[0]}{random.randint(800101,991231)}{random.choice('ABCDEFGHIJKLMN')}{random.randint(10,99)}",
                "tipo_persona":   random.choice(["Física","Moral"]),
                "segmento":       random.choice(SEGMENTOS),
                "region":         random.choice(REGIONES),
                "ciudad":         f"Ciudad {random.randint(1,20)}",
                "estado":         random.choice(REGIONES),
                "fecha_alta":     (date(2018,1,1) + timedelta(days=random.randint(0,2000))).isoformat(),
                "activo":         random.choice(["true","true","true","false"]),
            })
        pd.DataFrame(rows).to_csv(cust_path, index=False, quoting=csv.QUOTE_NONNUMERIC)
        log.info("  → Archivo de clientes creado: %s", cust_path)
    else:
        log.info("Archivo de clientes ya existe: %s", cust_path)


# ─────────────────────────────────────────────────────────────
# CARGA DE PRODUCTOS (COPY + UPSERT)
# ─────────────────────────────────────────────────────────────
def load_productos(run_id: str, conn: psycopg2.extensions.connection) -> Tuple[int, int, int]:
    """
    Carga masiva de productos usando COPY a tabla staging temporal,
    luego UPSERT (INSERT ... ON CONFLICT DO UPDATE) a la tabla destino.

    Returns: (rows_extracted, rows_loaded, rows_rejected)
    """
    step_id = begin_step(run_id, "csv", "load_productos_copy_upsert", conn)
    rejected = []

    try:
        log.info("── Cargando productos desde %s", Config.CSV_PRODUCTS_FILE)

        # ── 1. Leer y validar CSV ─────────────────────────────
        df = pd.read_csv(Config.CSV_PRODUCTS_FILE, dtype=str, keep_default_na=False)
        rows_extracted = len(df)
        log.info("  → %d filas leídas del CSV", rows_extracted)

        # Validaciones de calidad
        df.columns = [c.strip().lower() for c in df.columns]
        required = {"sku", "nombre", "categoria", "precio_lista", "costo"}
        missing  = required - set(df.columns)
        if missing:
            raise ValueError(f"Columnas requeridas faltantes: {missing}")

        # Convertir tipos
        df["precio_lista"] = pd.to_numeric(df["precio_lista"], errors="coerce")
        df["costo"]        = pd.to_numeric(df["costo"],        errors="coerce")
        df["peso_kg"]      = pd.to_numeric(df.get("peso_kg", pd.Series(dtype=float)), errors="coerce")
        df["activo"]       = df["activo"].str.lower().isin(["true", "1", "si", "sí", "yes"])

        # Detectar filas inválidas
        mask_invalid = df["sku"].str.strip().eq("") | df["precio_lista"].isna() | df["nombre"].str.strip().eq("")
        invalid_rows = df[mask_invalid]
        if len(invalid_rows) > 0:
            rejected.extend(invalid_rows.to_dict("records"))
            log.warning("  ⚠ %d filas inválidas rechazadas (SKU vacío o precio nulo)", len(invalid_rows))
        df = df[~mask_invalid].copy()

        # Rangos razonables
        mask_price = (df["precio_lista"] < 0) | (df["costo"] < 0)
        bad_price  = df[mask_price]
        if len(bad_price) > 0:
            rejected.extend(bad_price.to_dict("records"))
            df = df[~mask_price].copy()
            log.warning("  ⚠ %d filas con precios negativos rechazadas", len(bad_price))

        rows_transformed = len(df)
        log.info("  → %d filas válidas para cargar", rows_transformed)

        # ── 2. COPY a tabla staging temporal ─────────────────
        with conn.cursor() as cur:
            cur.execute("""
                CREATE TEMP TABLE IF NOT EXISTS tmp_productos (
                    sku           TEXT,
                    nombre        TEXT,
                    categoria     TEXT,
                    subcategoria  TEXT,
                    precio_lista  NUMERIC,
                    costo         NUMERIC,
                    unidad_medida TEXT,
                    proveedor     TEXT,
                    pais_origen   TEXT,
                    activo        BOOLEAN,
                    peso_kg       NUMERIC,
                    etl_run_id    UUID
                ) ON COMMIT PRESERVE ROWS;
                TRUNCATE tmp_productos;
            """)

            # Preparar buffer CSV en memoria para COPY
            buffer = io.StringIO()
            for _, row in df.iterrows():
                buffer.write(
                    f"{row.get('sku','')}\t"
                    f"{row.get('nombre','')}\t"
                    f"{row.get('categoria','')}\t"
                    f"{row.get('subcategoria','')}\t"
                    f"{row.get('precio_lista','')}\t"
                    f"{row.get('costo','')}\t"
                    f"{row.get('unidad_medida','PZA')}\t"
                    f"{row.get('proveedor','')}\t"
                    f"{row.get('pais_origen','')}\t"
                    f"{str(row.get('activo', True)).lower()}\t"
                    f"{row.get('peso_kg', '') or ''}\t"
                    f"{run_id}\n"
                )
            buffer.seek(0)

            # COPY directo desde buffer — mucho más rápido que INSERT fila por fila
            cur.copy_expert(
                "COPY tmp_productos FROM STDIN WITH (FORMAT text, NULL '')",
                buffer,
            )
            log.info("  → COPY completado: %d filas en tabla temporal", rows_transformed)

            # ── 3. UPSERT de staging a tabla destino ──────────
            cur.execute(f"""
                INSERT INTO public.productos_maestros (
                    sku, nombre, categoria, subcategoria, precio_lista, costo,
                    unidad_medida, proveedor, pais_origen, activo, peso_kg,
                    etl_run_id, etl_loaded_at, etl_updated_at
                )
                SELECT
                    sku, nombre, categoria, subcategoria, precio_lista, costo,
                    unidad_medida, proveedor, pais_origen, activo, peso_kg,
                    etl_run_id, NOW(), NOW()
                FROM tmp_productos
                ON CONFLICT (sku) DO UPDATE SET
                    nombre        = EXCLUDED.nombre,
                    categoria     = EXCLUDED.categoria,
                    subcategoria  = EXCLUDED.subcategoria,
                    precio_lista  = EXCLUDED.precio_lista,
                    costo         = EXCLUDED.costo,
                    unidad_medida = EXCLUDED.unidad_medida,
                    proveedor     = EXCLUDED.proveedor,
                    pais_origen   = EXCLUDED.pais_origen,
                    activo        = EXCLUDED.activo,
                    peso_kg       = EXCLUDED.peso_kg,
                    etl_run_id    = EXCLUDED.etl_run_id,
                    etl_updated_at = NOW()
                WHERE  -- Solo actualizar si hay cambios reales (evita escrituras innecesarias)
                    productos_maestros.precio_lista  IS DISTINCT FROM EXCLUDED.precio_lista
                    OR productos_maestros.nombre     IS DISTINCT FROM EXCLUDED.nombre
                    OR productos_maestros.categoria  IS DISTINCT FROM EXCLUDED.categoria
                    OR productos_maestros.activo     IS DISTINCT FROM EXCLUDED.activo;
            """)

            rows_loaded = cur.rowcount
            log.info("  → UPSERT: %d filas afectadas en productos_maestros", rows_loaded)

        conn.commit()

        # Registrar rechazos
        if rejected:
            log_rejected(step_id, run_id, "csv", str(Config.CSV_PRODUCTS_FILE),
                         rejected, "Validación fallida (campos requeridos o rangos)", conn)

        end_step(step_id, conn, "success", rows_extracted, rows_transformed,
                 rows_loaded, len(rejected),
                 extra={"file": str(Config.CSV_PRODUCTS_FILE), "upsert": True})

        return rows_extracted, rows_loaded, len(rejected)

    except Exception as exc:
        conn.rollback()
        import traceback as tb
        end_step(step_id, conn, "error", error_message=str(exc),
                 error_traceback=tb.format_exc())
        raise


# ─────────────────────────────────────────────────────────────
# CARGA DE CLIENTES (COPY + UPSERT)
# ─────────────────────────────────────────────────────────────
def load_clientes(run_id: str, conn: psycopg2.extensions.connection) -> Tuple[int, int, int]:
    """Carga masiva de clientes con COPY + UPSERT."""
    step_id = begin_step(run_id, "csv", "load_clientes_copy_upsert", conn)
    rejected = []

    try:
        log.info("── Cargando clientes desde %s", Config.CSV_CUSTOMERS_FILE)

        df = pd.read_csv(Config.CSV_CUSTOMERS_FILE, dtype=str, keep_default_na=False)
        rows_extracted = len(df)
        df.columns = [c.strip().lower() for c in df.columns]

        # Conversión de tipos
        df["cliente_id"] = pd.to_numeric(df["cliente_id"], errors="coerce").astype("Int64")
        df["activo"]     = df["activo"].str.lower().isin(["true","1","si","sí","yes"])
        df["fecha_alta"] = pd.to_datetime(df["fecha_alta"], errors="coerce").dt.date

        # Rechazar filas sin cliente_id o email
        mask_inv = df["cliente_id"].isna() | df["email"].str.strip().eq("")
        invalid  = df[mask_inv]
        if len(invalid):
            rejected.extend(invalid.to_dict("records"))
        df = df[~mask_inv].copy()
        rows_transformed = len(df)

        # COPY + UPSERT (mismo patrón que productos)
        with conn.cursor() as cur:
            cur.execute("""
                CREATE TEMP TABLE IF NOT EXISTS tmp_clientes (
                    cliente_id      INT,
                    nombre_completo TEXT,
                    email           TEXT,
                    telefono        TEXT,
                    rfc             TEXT,
                    tipo_persona    TEXT,
                    segmento        TEXT,
                    region          TEXT,
                    ciudad          TEXT,
                    estado          TEXT,
                    fecha_alta      DATE,
                    activo          BOOLEAN,
                    etl_run_id      UUID
                ) ON COMMIT PRESERVE ROWS;
                TRUNCATE tmp_clientes;
            """)

            buffer = io.StringIO()
            for _, row in df.iterrows():
                buffer.write(
                    f"{int(row['cliente_id'])}\t"
                    f"{row.get('nombre_completo','')}\t"
                    f"{row.get('email','')}\t"
                    f"{row.get('telefono','')}\t"
                    f"{row.get('rfc','')}\t"
                    f"{row.get('tipo_persona','Física')}\t"
                    f"{row.get('segmento','')}\t"
                    f"{row.get('region','')}\t"
                    f"{row.get('ciudad','')}\t"
                    f"{row.get('estado','')}\t"
                    f"{row.get('fecha_alta','') or ''}\t"
                    f"{str(row.get('activo',True)).lower()}\t"
                    f"{run_id}\n"
                )
            buffer.seek(0)

            cur.copy_expert(
                "COPY tmp_clientes FROM STDIN WITH (FORMAT text, NULL '')",
                buffer,
            )

            cur.execute("""
                INSERT INTO public.clientes_maestros
                    (cliente_id, nombre_completo, email, telefono, rfc, tipo_persona,
                     segmento, region, ciudad, estado, fecha_alta, activo,
                     etl_run_id, etl_loaded_at, etl_updated_at)
                SELECT
                    cliente_id, nombre_completo, email, telefono, rfc, tipo_persona,
                    segmento, region, ciudad, estado, fecha_alta, activo,
                    etl_run_id, NOW(), NOW()
                FROM tmp_clientes
                ON CONFLICT (cliente_id) DO UPDATE SET
                    nombre_completo = EXCLUDED.nombre_completo,
                    email           = EXCLUDED.email,
                    telefono        = EXCLUDED.telefono,
                    segmento        = EXCLUDED.segmento,
                    region          = EXCLUDED.region,
                    activo          = EXCLUDED.activo,
                    etl_run_id      = EXCLUDED.etl_run_id,
                    etl_updated_at  = NOW()
                WHERE clientes_maestros.nombre_completo IS DISTINCT FROM EXCLUDED.nombre_completo
                   OR clientes_maestros.segmento        IS DISTINCT FROM EXCLUDED.segmento
                   OR clientes_maestros.activo          IS DISTINCT FROM EXCLUDED.activo;
            """)
            rows_loaded = cur.rowcount

        conn.commit()

        if rejected:
            log_rejected(step_id, run_id, "csv", str(Config.CSV_CUSTOMERS_FILE),
                         rejected, "cliente_id nulo o email vacío", conn)

        end_step(step_id, conn, "success", rows_extracted, rows_transformed,
                 rows_loaded, len(rejected),
                 extra={"file": str(Config.CSV_CUSTOMERS_FILE)})

        log.info("  ✅ Clientes: %d extraídos, %d cargados, %d rechazados",
                 rows_extracted, rows_loaded, len(rejected))
        return rows_extracted, rows_loaded, len(rejected)

    except Exception as exc:
        conn.rollback()
        import traceback as tb
        end_step(step_id, conn, "error", error_message=str(exc),
                 error_traceback=tb.format_exc())
        raise


# ─────────────────────────────────────────────────────────────
# PUNTO DE ENTRADA DEL ESCENARIO
# ─────────────────────────────────────────────────────────────
def run(run_id: str) -> dict:
    """Ejecuta el escenario completo CSV y retorna métricas."""
    log.info("═" * 55)
    log.info("ESCENARIO 1 — Datos Maestros CSV")
    log.info("═" * 55)

    generate_csv_files()

    with get_raw_conn() as conn:
        ex_p, ld_p, rj_p = load_productos(run_id, conn)
        ex_c, ld_c, rj_c = load_clientes(run_id, conn)

    metrics = {
        "scenario": "csv",
        "productos": {"extracted": ex_p, "loaded": ld_p, "rejected": rj_p},
        "clientes":  {"extracted": ex_c, "loaded": ld_c, "rejected": rj_c},
        "total_loaded": ld_p + ld_c,
    }
    log.info("Métricas CSV: %s", metrics)
    return metrics
