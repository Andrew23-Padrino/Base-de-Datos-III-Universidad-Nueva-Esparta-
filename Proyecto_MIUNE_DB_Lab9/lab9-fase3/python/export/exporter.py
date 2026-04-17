"""
python/export/exporter.py
Exportador Python: CSV, JSON y Parquet desde PostgreSQL.
Implementa los 3 formatos con compresión, chunking y métricas.
"""
from __future__ import annotations

import gzip
import hashlib
import io
import json
import os
import time
import uuid
from datetime import datetime
from pathlib import Path
from typing import Iterator, Optional

import pandas as pd
import pyarrow as pa
import pyarrow.parquet as pq
import psycopg2
import psycopg2.extras
from sqlalchemy import create_engine, text

# ─────────────────────────────────────────────────────────────
# CONFIG INLINE (sin depender del módulo externo para portabilidad)
# ─────────────────────────────────────────────────────────────
PG_URL  = os.getenv("PG_URL",
    "postgresql+psycopg2://pgadmin:pgSecret123!@localhost:5432/shopdb")
PG_DSN  = os.getenv("PG_DSN",
    "host=localhost port=5432 dbname=shopdb user=pgadmin password=pgSecret123!")
BATCH   = int(os.getenv("ETL_BATCH_SIZE", "10000"))
LOG_DIR = Path(os.getenv("ETL_LOG_DIR", "./logs"))
OUT_DIR = Path(os.getenv("EXPORT_DIR", "./exports"))


def _engine():
    return create_engine(PG_URL, pool_pre_ping=True, echo=False)


def _checksum(path: Path) -> tuple[str, str]:
    """Calcula MD5 y SHA-256 de un archivo."""
    md5  = hashlib.md5()
    sha  = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            md5.update(chunk)
            sha.update(chunk)
    return md5.hexdigest(), sha.hexdigest()


def _register_start(job_name: str, fmt: str, query: str, out_path: str) -> str:
    """Registra inicio del job en exports.export_jobs."""
    job_id = str(uuid.uuid4())
    try:
        with psycopg2.connect(PG_DSN) as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO exports.export_jobs
                        (job_id, job_name, export_format, source_query, output_path, status)
                    VALUES (%s, %s, %s, %s, %s, 'running')
                """, (job_id, job_name, fmt, query, out_path))
            conn.commit()
    except Exception:
        pass   # No fallar la exportación por un error de log
    return job_id


def _register_end(job_id: str, rows: int, size: int,
                  md5: str = None, sha: str = None,
                  status: str = "success", error: str = None):
    """Actualiza el job con métricas finales."""
    try:
        with psycopg2.connect(PG_DSN) as conn:
            with conn.cursor() as cur:
                cur.execute("""
                    UPDATE exports.export_jobs SET
                        finished_at     = NOW(),
                        status          = %s,
                        rows_exported   = %s,
                        file_size_bytes = %s,
                        checksum_md5    = %s,
                        checksum_sha256 = %s,
                        duration_ms     = EXTRACT(MILLISECONDS FROM (NOW() - started_at))::INT,
                        error_message   = %s
                    WHERE job_id = %s
                """, (status, rows, size, md5, sha, error, job_id))
            conn.commit()
    except Exception:
        pass


def _iter_chunks(query: str, chunksize: int = BATCH) -> Iterator[pd.DataFrame]:
    """Itera sobre el resultado de una query en chunks de `chunksize` filas."""
    engine = _engine()
    for chunk in pd.read_sql(query, engine, chunksize=chunksize):
        yield chunk


# ═════════════════════════════════════════════════════════════
#  EXPORTADOR 1: CSV
# ═════════════════════════════════════════════════════════════
def export_csv(
    query:      str,
    output:     Path | str,
    job_name:   str  = "export_csv",
    compress:   bool = False,
    delimiter:  str  = ",",
    encoding:   str  = "utf-8",
    chunk_size: int  = BATCH,
) -> dict:
    """
    Exporta el resultado de `query` a CSV usando pandas chunking.
    Soporta compresión gzip transparente.

    Returns: dict con métricas (rows, size, duration_ms, checksum)
    """
    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)

    job_id = _register_start(job_name, "csv", query, str(output))
    t0     = time.monotonic()
    total  = 0
    first  = True

    # Determinar modo de apertura (gzip o plain)
    open_fn = gzip.open if compress or str(output).endswith(".gz") else open
    mode    = "wt" if compress or str(output).endswith(".gz") else "w"

    print(f"[CSV] Exportando → {output}")
    try:
        with open_fn(output, mode, encoding=encoding, newline="") as f:
            for chunk in _iter_chunks(query, chunk_size):
                chunk.to_csv(f, index=False, header=first, sep=delimiter)
                total += len(chunk)
                first  = False
                print(f"  → {total:,} filas escritas", end="\r")

        size = output.stat().st_size
        md5, sha = _checksum(output)
        elapsed  = round((time.monotonic() - t0) * 1000)

        print(f"\n[CSV] ✅ {total:,} filas | {size/1024/1024:.2f} MB | {elapsed} ms")

        _register_end(job_id, total, size, md5, sha, "success")

        return {"format": "csv", "job_id": job_id, "rows": total, "size_bytes": size,
                "duration_ms": elapsed, "path": str(output), "md5": md5}

    except Exception as exc:
        _register_end(job_id, total, 0, status="error", error=str(exc))
        raise


# ═════════════════════════════════════════════════════════════
#  EXPORTADOR 2: JSON (streaming por chunks → JSONL o array)
# ═════════════════════════════════════════════════════════════
def export_json(
    query:      str,
    output:     Path | str,
    job_name:   str   = "export_json",
    orient:     str   = "records",   # 'records' | 'lines' (JSONL)
    lines:      bool  = False,        # True → JSON Lines (una línea por registro)
    compress:   bool  = False,
    chunk_size: int   = BATCH,
    date_format: str  = "iso",
) -> dict:
    """
    Exporta a JSON completo o JSON Lines (JSONL).
    JSONL es más eficiente para datasets grandes (streaming-friendly).
    """
    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)

    job_id = _register_start(job_name, "json", query, str(output))
    t0     = time.monotonic()
    total  = 0

    open_fn = gzip.open if compress or str(output).endswith(".gz") else open
    mode    = "wt"

    print(f"[JSON] Exportando → {output} (orient='{orient}', lines={lines})")
    try:
        with open_fn(output, mode, encoding="utf-8") as f:
            if not lines:
                f.write('{"data": [\n')  # Abrir array

            first_chunk = True
            for chunk in _iter_chunks(query, chunk_size):
                # Convertir fechas a ISO string
                for col in chunk.select_dtypes(include=["datetime64[ns, UTC]",
                                                         "datetime64[ns]"]).columns:
                    chunk[col] = chunk[col].dt.strftime("%Y-%m-%dT%H:%M:%S")

                if lines:
                    # JSON Lines: un objeto JSON por línea
                    for _, row in chunk.iterrows():
                        f.write(json.dumps(row.where(pd.notnull(row), None).to_dict(),
                                           ensure_ascii=False, default=str) + "\n")
                else:
                    # JSON array: necesita comas entre chunks
                    records = chunk.where(pd.notnull(chunk), None).to_dict("records")
                    for i, rec in enumerate(records):
                        if not first_chunk or i > 0:
                            f.write(",\n")
                        f.write(json.dumps(rec, ensure_ascii=False, default=str))
                    first_chunk = False

                total += len(chunk)
                print(f"  → {total:,} registros", end="\r")

            if not lines:
                f.write("\n]}")  # Cerrar array

        size     = output.stat().st_size
        md5, sha = _checksum(output)
        elapsed  = round((time.monotonic() - t0) * 1000)

        print(f"\n[JSON] ✅ {total:,} registros | {size/1024/1024:.2f} MB | {elapsed} ms")
        _register_end(job_id, total, size, md5, sha, "success")

        return {"format": "json", "job_id": job_id, "rows": total, "size_bytes": size,
                "duration_ms": elapsed, "path": str(output), "lines": lines}

    except Exception as exc:
        _register_end(job_id, total, 0, status="error", error=str(exc))
        raise


# ═════════════════════════════════════════════════════════════
#  EXPORTADOR 3: Parquet (columnar, comprimido con PyArrow)
# ═════════════════════════════════════════════════════════════
def export_parquet(
    query:          str,
    output:         Path | str,
    job_name:       str = "export_parquet",
    compression:    str = "snappy",   # snappy | gzip | lz4 | brotli | zstd
    row_group_size: int = 100_000,
    chunk_size:     int = BATCH,
    schema:         Optional[pa.Schema] = None,
) -> dict:
    """
    Exporta a Parquet columnar usando PyArrow.
    Escribe en modo streaming (un Row Group por chunk) para evitar
    cargar todo el resultado en memoria.

    Parquet es ideal para:
    - Analítica con columnas selectivas (lectura columnar)
    - Compresión superior (hasta 80% vs CSV)
    - Preservación de tipos de datos nativos
    - Compatibilidad con Spark, Dask, Pandas, DuckDB
    """
    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)

    job_id = _register_start(job_name, "parquet", query, str(output))
    t0     = time.monotonic()
    total  = 0
    writer = None

    print(f"[PARQUET] Exportando → {output} (compresión: {compression})")
    try:
        for chunk in _iter_chunks(query, chunk_size):
            # Convertir tipos problemáticos
            for col in chunk.select_dtypes(include=["object"]).columns:
                chunk[col] = chunk[col].astype(str).replace("None", pd.NA)

            # Convertir chunk a tabla Arrow
            table = pa.Table.from_pandas(chunk, schema=schema, preserve_index=False)

            if writer is None:
                # Crear writer con el schema del primer chunk
                writer = pq.ParquetWriter(
                    str(output),
                    schema=table.schema,
                    compression=compression,
                    use_dictionary=True,
                    write_statistics=True,
                )

            writer.write_table(table)
            total += len(chunk)
            print(f"  → {total:,} filas (row groups escritos)", end="\r")

        if writer:
            writer.close()

        # Metadatos del archivo Parquet
        pq_file = pq.ParquetFile(str(output))
        meta    = pq_file.metadata

        size     = output.stat().st_size
        md5, sha = _checksum(output)
        elapsed  = round((time.monotonic() - t0) * 1000)

        print(f"\n[PARQUET] ✅ {total:,} filas | {size/1024/1024:.2f} MB | "
              f"{meta.num_row_groups} row groups | {elapsed} ms")
        print(f"  Columnas: {meta.num_columns} | Compresión: {compression}")

        _register_end(job_id, total, size, md5, sha, "success",
                      error=None)

        # Actualizar metadata con info Parquet
        try:
            with psycopg2.connect(PG_DSN) as conn:
                with conn.cursor() as cur:
                    cur.execute("""
                        UPDATE exports.export_jobs
                        SET metadata = metadata || %s::jsonb
                        WHERE job_id = %s
                    """, (json.dumps({
                        "row_groups":    meta.num_row_groups,
                        "num_columns":   meta.num_columns,
                        "compression":   compression,
                        "parquet_version": str(meta.format_version),
                    }), job_id))
                conn.commit()
        except Exception:
            pass

        return {
            "format":      "parquet",
            "job_id":      job_id,
            "rows":        total,
            "size_bytes":  size,
            "duration_ms": elapsed,
            "path":        str(output),
            "compression": compression,
            "row_groups":  meta.num_row_groups,
            "md5":         md5,
        }

    except Exception as exc:
        if writer:
            writer.close()
        _register_end(job_id, total, 0, status="error", error=str(exc))
        raise


# ═════════════════════════════════════════════════════════════
#  ORQUESTADOR DE EXPORTACIONES
# ═════════════════════════════════════════════════════════════
EXPORT_CATALOG = {
    "productos_csv": {
        "fn":     "csv",
        "query":  "SELECT * FROM public.productos_maestros WHERE activo = TRUE ORDER BY sku",
        "output": "csv/productos_maestros_{ts}.csv",
        "kwargs": {"compress": False},
    },
    "clientes_csv": {
        "fn":     "csv",
        "query":  "SELECT * FROM public.clientes_maestros WHERE activo = TRUE ORDER BY cliente_id",
        "output": "csv/clientes_maestros_{ts}.csv",
    },
    "ventas_csv_gz": {
        "fn":     "csv",
        "query":  "SELECT * FROM public.ventas_historicas ORDER BY periodo_anio, periodo_mes",
        "output": "csv/ventas_historicas_{ts}.csv.gz",
        "kwargs": {"compress": True},
    },
    "tipos_cambio_json": {
        "fn":     "json",
        "query":  ("SELECT fecha, base_currency, target_currency, tasa, fuente_api "
                   "FROM public.tipos_cambio ORDER BY fecha DESC, target_currency"),
        "output": "json/tipos_cambio_{ts}.json",
        "kwargs": {"lines": False},
    },
    "transacciones_jsonl": {
        "fn":     "json",
        "query":  ("SELECT raw_json, loaded_at, processed "
                   "FROM staging.transacciones_raw WHERE processed = TRUE LIMIT 5000"),
        "output": "json/transacciones_staging_{ts}.jsonl",
        "kwargs": {"lines": True},
    },
    "ventas_parquet": {
        "fn":     "parquet",
        "query":  "SELECT * FROM public.ventas_historicas ORDER BY periodo_anio, periodo_mes",
        "output": "parquet/ventas_historicas_{ts}.parquet",
        "kwargs": {"compression": "snappy"},
    },
    "cdc_parquet_gz": {
        "fn":     "parquet",
        "query":  ("SELECT change_id, table_name, operation, record_id, "
                   "changed_by, changed_at, diff_columns, old_values, new_values "
                   "FROM cdc.change_log "
                   "WHERE changed_at >= NOW() - INTERVAL '30 days'"),
        "output": "parquet/cdc_log_30d_{ts}.parquet",
        "kwargs": {"compression": "gzip"},
    },
}

EXPORT_FNS = {"csv": export_csv, "json": export_json, "parquet": export_parquet}


def run_all_exports(
    base_dir:   Path = OUT_DIR,
    keys:       list[str] | None = None,
    formats:    list[str] | None = None,
) -> list[dict]:
    """
    Ejecuta todas las exportaciones del catálogo (o un subconjunto).
    base_dir: directorio raíz donde se crean los subdirectorios csv/, json/, parquet/
    keys: lista de claves del catálogo a exportar (None = todas)
    formats: filtrar por formato ('csv', 'json', 'parquet')
    """
    ts      = datetime.now().strftime("%Y%m%d_%H%M%S")
    results = []

    catalog = {k: v for k, v in EXPORT_CATALOG.items()
               if (keys is None or k in keys)
               and (formats is None or v["fn"] in formats)}

    print(f"\n{'═'*55}")
    print(f"  EXPORTACIONES — {len(catalog)} jobs | {ts}")
    print(f"{'═'*55}")

    for name, cfg in catalog.items():
        output = base_dir / cfg["output"].format(ts=ts)
        fn     = EXPORT_FNS[cfg["fn"]]
        kwargs = cfg.get("kwargs", {})

        print(f"\n▶ [{cfg['fn'].upper()}] {name}")
        try:
            result = fn(
                query    = cfg["query"],
                output   = output,
                job_name = name,
                **kwargs,
            )
            results.append({"name": name, "status": "ok", **result})
        except Exception as exc:
            print(f"  ❌ {name}: {exc}")
            results.append({"name": name, "status": "error", "error": str(exc)})

    # Resumen
    ok  = sum(1 for r in results if r["status"] == "ok")
    err = len(results) - ok
    total_size = sum(r.get("size_bytes", 0) for r in results if r["status"] == "ok")
    total_rows = sum(r.get("rows", 0) for r in results if r["status"] == "ok")

    print(f"\n{'═'*55}")
    print(f"  RESUMEN: {ok} OK / {err} ERROR")
    print(f"  Filas exportadas: {total_rows:,}")
    print(f"  Tamaño total:     {total_size/1024/1024:.2f} MB")
    print(f"{'═'*55}")

    return results


# ─────────────────────────────────────────────────────────────
# CLI
# ─────────────────────────────────────────────────────────────
if __name__ == "__main__":
    import argparse
    p = argparse.ArgumentParser(description="Lab 9 — Exportador de datos")
    p.add_argument("--format",  nargs="+", choices=["csv","json","parquet"],
                   help="Formatos a exportar (default: todos)")
    p.add_argument("--keys",    nargs="+", help="Claves del catálogo a exportar")
    p.add_argument("--out-dir", default=str(OUT_DIR), help="Directorio de salida")
    args = p.parse_args()

    run_all_exports(
        base_dir = Path(args.out_dir),
        keys     = args.keys,
        formats  = args.format,
    )
