"""
pipeline/utils/db.py
Gestión de conexiones SQLAlchemy y psycopg2, y helpers de logging ETL.
"""
from __future__ import annotations

import traceback
import uuid
from contextlib import contextmanager
from typing import Generator, Optional

import psycopg2
import psycopg2.extras
from sqlalchemy import create_engine, text
from sqlalchemy.engine import Engine
from sqlalchemy.orm import sessionmaker, Session

from .config import Config
from .logger import get_logger

log = get_logger("db", Config.LOG_DIR, Config.LOG_LEVEL)

# ── Engine SQLAlchemy (pool compartido) ───────────────────────
_engine: Optional[Engine] = None


def get_engine(pool_size: int = 5, max_overflow: int = 10) -> Engine:
    """Retorna el engine SQLAlchemy (singleton con pool de conexiones)."""
    global _engine
    if _engine is None:
        _engine = create_engine(
            Config.pg_url(),
            pool_size=pool_size,
            max_overflow=max_overflow,
            pool_pre_ping=True,        # Detecta conexiones muertas automáticamente
            connect_args={"options": "-csearch_path=public,etl,staging"},
            echo=False,
        )
        log.debug("Engine SQLAlchemy creado: %s", Config.pg_url().split("@")[1])
    return _engine


@contextmanager
def get_session() -> Generator[Session, None, None]:
    """Context manager que provee una sesión SQLAlchemy con auto-commit/rollback."""
    SessionLocal = sessionmaker(bind=get_engine(), autocommit=False, autoflush=False)
    session = SessionLocal()
    try:
        yield session
        session.commit()
    except Exception:
        session.rollback()
        raise
    finally:
        session.close()


@contextmanager
def get_raw_conn() -> Generator[psycopg2.extensions.connection, None, None]:
    """
    Context manager para conexión psycopg2 directa.
    Usado en COPY y operaciones bulk que requieren el cursor nativo.
    """
    conn = psycopg2.connect(Config.pg_dsn())
    try:
        conn.autocommit = False
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


# ── Helpers de logging ETL ────────────────────────────────────

def begin_step(
    run_id: str,
    scenario: str,
    step_name: str,
    conn: psycopg2.extensions.connection,
) -> int:
    """Inserta un registro en etl.etl_step_log y retorna el step_id."""
    with conn.cursor() as cur:
        cur.execute(
            """
            INSERT INTO etl.etl_step_log
                (run_id, scenario, step_name, started_at, status)
            VALUES (%s, %s, %s, NOW(), 'running')
            RETURNING step_id
            """,
            (run_id, scenario, step_name),
        )
        step_id = cur.fetchone()[0]
    conn.commit()
    log.debug("Step '%s' iniciado (id=%s)", step_name, step_id)
    return step_id


def end_step(
    step_id: int,
    conn: psycopg2.extensions.connection,
    status: str = "success",
    rows_extracted: int = 0,
    rows_transformed: int = 0,
    rows_loaded: int = 0,
    rows_rejected: int = 0,
    extra: dict | None = None,
    error_message: str | None = None,
    error_traceback: str | None = None,
) -> None:
    """Actualiza el step en etl.etl_step_log con métricas finales."""
    import json
    with conn.cursor() as cur:
        cur.execute(
            """
            UPDATE etl.etl_step_log SET
                finished_at      = NOW(),
                status           = %s,
                rows_extracted   = %s,
                rows_transformed = %s,
                rows_loaded      = %s,
                rows_rejected    = %s,
                extra            = %s::jsonb,
                error_message    = %s,
                error_traceback  = %s
            WHERE step_id = %s
            """,
            (
                status,
                rows_extracted, rows_transformed, rows_loaded, rows_rejected,
                json.dumps(extra or {}),
                error_message,
                error_traceback,
                step_id,
            ),
        )
    conn.commit()
    log.debug("Step %s finalizado: status=%s, loaded=%d", step_id, status, rows_loaded)


def log_rejected(
    step_id: int,
    run_id: str,
    scenario: str,
    source_file: str,
    rows: list[dict],
    reason: str,
    conn: psycopg2.extensions.connection,
) -> None:
    """Inserta filas rechazadas en etl.rejected_rows usando execute_values."""
    import json
    records = [
        (step_id, run_id, scenario, source_file, i, json.dumps(r), reason)
        for i, r in enumerate(rows)
    ]
    with conn.cursor() as cur:
        psycopg2.extras.execute_values(
            cur,
            """
            INSERT INTO etl.rejected_rows
                (step_id, run_id, scenario, source_file, row_number, raw_data, rejection_reason)
            VALUES %s
            """,
            records,
        )
    conn.commit()
    log.warning("Registradas %d filas rechazadas (%s): %s", len(rows), scenario, reason)
