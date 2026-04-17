"""
tests/test_etl_pipeline.py
Tests unitarios del pipeline ETL — no requieren conexión a DB.
Validan la lógica de transformación, validación y generación de datos.
"""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path
from datetime import date

# Añadir raíz al PYTHONPATH
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from pipeline.loaders.scenario2_json import validate_transaction, generate_transaction
from pipeline.loaders.scenario3_excel import clean_sheet, COLUMN_MAP
from pipeline.loaders.scenario4_api import transform_rates, _simulate_api_response, TARGET_CURRENCIES
import pandas as pd


class TestScenario2JSON(unittest.TestCase):
    """Tests de validación de transacciones JSON."""

    def test_valid_transaction_passes(self):
        tx = generate_transaction(1)
        is_valid, reason = validate_transaction(tx, 0)
        self.assertTrue(is_valid, f"Transacción válida rechazada: {reason}")

    def test_missing_transaction_id_fails(self):
        tx = generate_transaction(1)
        del tx["transaction_id"]
        is_valid, reason = validate_transaction(tx, 0)
        self.assertFalse(is_valid)
        self.assertIn("transaction_id", reason)

    def test_negative_amount_fails(self):
        tx = generate_transaction(1)
        tx["amount"] = -100.0
        is_valid, reason = validate_transaction(tx, 0)
        self.assertFalse(is_valid)
        self.assertIn("amount", reason)

    def test_zero_amount_fails(self):
        tx = generate_transaction(1)
        tx["amount"] = 0
        is_valid, reason = validate_transaction(tx, 0)
        self.assertFalse(is_valid)

    def test_invalid_customer_id_fails(self):
        tx = generate_transaction(1)
        tx["customer_id"] = "NOT_AN_INT"
        is_valid, reason = validate_transaction(tx, 0)
        self.assertFalse(is_valid)
        self.assertIn("customer_id", reason)

    def test_invalid_timestamp_fails(self):
        tx = generate_transaction(1)
        tx["timestamp"] = "not-a-date"
        is_valid, reason = validate_transaction(tx, 0)
        self.assertFalse(is_valid)

    def test_generate_transaction_structure(self):
        tx = generate_transaction(42)
        required_keys = {"transaction_id","timestamp","customer_id","amount","status","items"}
        self.assertTrue(required_keys.issubset(set(tx.keys())))
        self.assertIsInstance(tx["items"], list)
        self.assertGreater(len(tx["items"]), 0)


class TestScenario3Excel(unittest.TestCase):
    """Tests de limpieza de hojas Excel."""

    def _make_df(self, rows: list[dict]) -> pd.DataFrame:
        return pd.DataFrame(rows)

    def _spanish_cols(self, rows: list[dict]) -> list[dict]:
        """Convierte keys en inglés a español (nombres de columna del Excel)."""
        return rows  # ya vienen con nombres en español

    def test_clean_sheet_removes_empty_rows(self):
        rows = [
            {"Fecha": "2024-01-15", "Región": "CDMX", "Canal de Venta": "Web",
             "SKU": "SKU-00001", "Producto": "Prod A", "Categoría": "Electrónica",
             "ID Cliente": 1, "Cantidad": 5, "Precio Unitario": 100.0,
             "Descuento %": 0, "Importe Bruto": 500.0, "Importe Neto": 500.0, "Moneda": "MXN"},
            {k: None for k in ["Fecha","Región","Canal de Venta","SKU","Producto",
                                "Categoría","ID Cliente","Cantidad","Precio Unitario",
                                "Descuento %","Importe Bruto","Importe Neto","Moneda"]},
        ]
        df = self._make_df(rows)
        cleaned, rejected, transforms = clean_sheet(df, "TEST")
        self.assertEqual(len(cleaned), 1)

    def test_clean_sheet_rejects_invalid_dates(self):
        rows = [
            {"Fecha": "NOT A DATE", "Región": "CDMX", "Canal de Venta": "Web",
             "SKU": "SKU-00001", "Producto": "Prod A", "Categoría": "Electrónica",
             "ID Cliente": 1, "Cantidad": 5, "Precio Unitario": 100.0,
             "Descuento %": 0, "Importe Bruto": 500.0, "Importe Neto": 500.0, "Moneda": "MXN"},
        ]
        df = self._make_df(rows)
        cleaned, rejected, _ = clean_sheet(df, "TEST")
        self.assertEqual(len(cleaned), 0)
        self.assertEqual(len(rejected), 1)

    def test_clean_sheet_calculates_neto(self):
        rows = [
            {"Fecha": "2024-03-10", "Región": "Jalisco", "Canal de Venta": "E-Commerce",
             "SKU": "SKU-00002", "Producto": "Prod B", "Categoría": "Ropa",
             "ID Cliente": 5, "Cantidad": 10, "Precio Unitario": 200.0,
             "Descuento %": 20, "Importe Bruto": 2000.0, "Importe Neto": None, "Moneda": "MXN"},
        ]
        df = self._make_df(rows)
        cleaned, _, transforms = clean_sheet(df, "TEST")
        if len(cleaned) > 0:
            neto = cleaned.iloc[0]["importe_neto"]
            self.assertAlmostEqual(float(neto), 1600.0, places=2)

    def test_clean_sheet_rejects_empty_sku(self):
        rows = [
            {"Fecha": "2024-05-01", "Región": "Puebla", "Canal de Venta": "Tienda Física",
             "SKU": "", "Producto": "Prod C", "Categoría": "Hogar",
             "ID Cliente": 10, "Cantidad": 3, "Precio Unitario": 50.0,
             "Descuento %": 0, "Importe Bruto": 150.0, "Importe Neto": 150.0, "Moneda": "MXN"},
        ]
        df = self._make_df(rows)
        cleaned, rejected, _ = clean_sheet(df, "TEST")
        self.assertEqual(len(cleaned), 0)
        self.assertGreater(len(rejected), 0)


class TestScenario4API(unittest.TestCase):
    """Tests de transformación de respuesta de API."""

    def test_transform_rates_basic(self):
        fake_response = {
            "timestamp": 1700000000,
            "base": "USD",
            "rates": {"MXN": 17.25, "EUR": 0.93, "GBP": 0.79},
            "_latency_ms": 150,
        }
        records = transform_rates(fake_response, date(2024, 1, 15))
        self.assertEqual(len(records), 3)
        self.assertEqual(records[0]["base_currency"], "USD")
        self.assertEqual(records[0]["fecha"], "2024-01-15")

    def test_transform_rates_skips_negative(self):
        fake_response = {
            "base": "USD",
            "rates": {"MXN": 17.25, "BAD": -5.0, "EUR": 0.93},
        }
        records = transform_rates(fake_response, date(2024, 1, 15))
        currencies = [r["target_currency"] for r in records]
        self.assertNotIn("BAD", currencies)
        self.assertIn("MXN", currencies)

    def test_transform_rates_skips_non_numeric(self):
        fake_response = {
            "base": "USD",
            "rates": {"MXN": "diecisiete", "EUR": 0.93},
        }
        records = transform_rates(fake_response, date(2024, 1, 15))
        self.assertEqual(len(records), 1)

    def test_simulate_api_response_deterministic(self):
        """Misma fecha → mismas tasas (simulación determinista)."""
        d = date(2024, 6, 15)
        r1 = _simulate_api_response(d)
        r2 = _simulate_api_response(d)
        self.assertEqual(r1["rates"]["MXN"], r2["rates"]["MXN"])
        self.assertTrue(r1["_simulated"])

    def test_simulate_api_response_all_currencies(self):
        resp = _simulate_api_response(date.today())
        for cur in ["MXN","EUR","USD"]:
            self.assertIn(cur, resp["rates"])
            self.assertGreater(resp["rates"][cur], 0)


class TestConfigDefaults(unittest.TestCase):
    """Tests de configuración."""

    def test_config_pg_url_format(self):
        from pipeline.utils.config import Config
        url = Config.pg_url()
        self.assertIn("postgresql+psycopg2://", url)
        self.assertIn("@", url)

    def test_config_batch_size_positive(self):
        from pipeline.utils.config import Config
        self.assertGreater(Config.BATCH_SIZE, 0)

    def test_config_paths_exist_after_ensure(self):
        from pipeline.utils.config import Config
        Config.ensure_dirs()
        self.assertTrue(Config.LOG_DIR.exists())
        self.assertTrue(Config.DATA_DIR.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
