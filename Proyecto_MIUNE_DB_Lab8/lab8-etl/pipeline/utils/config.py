"""
pipeline/utils/config.py
Carga de configuración desde .env y validación de variables requeridas.
"""
from __future__ import annotations

import os
import sys
from pathlib import Path
from dotenv import load_dotenv

# Cargar .env desde la raíz del proyecto
_ROOT = Path(__file__).resolve().parents[2]
load_dotenv(_ROOT / ".env", override=False)
load_dotenv(_ROOT / ".env.example", override=False)   # fallback


class Config:
    """Configuración centralizada del pipeline ETL."""

    # ── PostgreSQL ───────────────────────────────────────────
    PG_HOST:     str = os.getenv("PG_HOST", "localhost")
    PG_PORT:     int = int(os.getenv("PG_PORT", "5432"))
    PG_DB:       str = os.getenv("PG_DB", "shopdb")
    PG_USER:     str = os.getenv("PG_USER", "pgadmin")
    PG_PASSWORD: str = os.getenv("PG_PASSWORD", "pgSecret123!")
    PG_SCHEMA:   str = os.getenv("PG_SCHEMA", "public")

    @classmethod
    def pg_url(cls) -> str:
        """URL de conexión SQLAlchemy para PostgreSQL."""
        return (
            f"postgresql+psycopg2://{cls.PG_USER}:{cls.PG_PASSWORD}"
            f"@{cls.PG_HOST}:{cls.PG_PORT}/{cls.PG_DB}"
        )

    @classmethod
    def pg_dsn(cls) -> str:
        """DSN para psycopg2 directo (usado por COPY)."""
        return (
            f"host={cls.PG_HOST} port={cls.PG_PORT} dbname={cls.PG_DB} "
            f"user={cls.PG_USER} password={cls.PG_PASSWORD}"
        )

    # ── ETL General ──────────────────────────────────────────
    BATCH_SIZE: int = int(os.getenv("ETL_BATCH_SIZE", "1000"))
    LOG_LEVEL:  str = os.getenv("ETL_LOG_LEVEL", "INFO").upper()
    LOG_DIR:    Path = Path(os.getenv("ETL_LOG_DIR", "./logs"))
    DATA_DIR:   Path = Path(os.getenv("ETL_DATA_DIR", "./data"))

    # ── API ──────────────────────────────────────────────────
    API_BASE_URL:      str = os.getenv("API_BASE_URL", "https://openexchangerates.org/api")
    API_KEY:           str = os.getenv("API_KEY", "")
    API_BASE_CURRENCY: str = os.getenv("API_BASE_CURRENCY", "USD")
    API_TIMEOUT:       int = int(os.getenv("API_TIMEOUT", "30"))
    API_MAX_RETRIES:   int = int(os.getenv("API_MAX_RETRIES", "3"))

    # ── Rutas de archivos ────────────────────────────────────
    CSV_PRODUCTS_FILE:   Path = Path(os.getenv("CSV_PRODUCTS_FILE",  "./data/csv/productos_maestros.csv"))
    CSV_CUSTOMERS_FILE:  Path = Path(os.getenv("CSV_CUSTOMERS_FILE", "./data/csv/clientes_maestros.csv"))
    JSON_TX_FILE:        Path = Path(os.getenv("JSON_TRANSACTIONS_FILE", "./data/json/transacciones.json"))
    EXCEL_HIST_FILE:     Path = Path(os.getenv("EXCEL_HISTORICAL_FILE", "./data/excel/historico_ventas.xlsx"))

    @classmethod
    def ensure_dirs(cls) -> None:
        """Crea directorios necesarios si no existen."""
        for d in [cls.LOG_DIR, cls.DATA_DIR,
                  cls.DATA_DIR / "csv",
                  cls.DATA_DIR / "json",
                  cls.DATA_DIR / "excel"]:
            Path(d).mkdir(parents=True, exist_ok=True)
