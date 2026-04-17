# README_ETL.md — Lab 8: Data Import Pipeline

**Semana 8 · Pipeline de Importación Automatizada de Datos**  
Stack: Python 3.12 · pandas · SQLAlchemy · psycopg2 · PostgreSQL 15

---

## 📁 Estructura del Proyecto

```
lab8-etl/
│
├── pipeline/                         # Paquete principal Python
│   ├── orchestrator.py               # Punto de entrada CLI y orquestador Python
│   ├── utils/
│   │   ├── config.py                 # Carga de .env y rutas centralizadas
│   │   ├── logger.py                 # Logger con colores (colorlog) + archivo
│   │   └── db.py                     # Engine SQLAlchemy, conexión psycopg2, helpers ETL
│   └── loaders/
│       ├── scenario1_csv.py          # Escenario 1: COPY masivo + UPSERT
│       ├── scenario2_json.py         # Escenario 2: JSON → staging JSONB
│       ├── scenario3_excel.py        # Escenario 3: Excel multi-hoja + consolidación
│       └── scenario4_api.py          # Escenario 4: API REST + retry exponencial
│
├── sql/
│   ├── 00_etl_schema.sql             # Schema completo: tablas ETL, staging, destino
│   └── 01_sp_orquestador.sql         # sp_ejecutar_etl_completo() y auxiliares
│
├── data/
│   ├── csv/
│   │   ├── productos_maestros.csv    # Generado automáticamente (500 productos)
│   │   └── clientes_maestros.csv     # Generado automáticamente (1 000 clientes)
│   ├── json/
│   │   └── transacciones.json        # Generado automáticamente (2 000 tx)
│   └── excel/
│       └── historico_ventas.xlsx     # Generado automáticamente (6 hojas × 300 filas)
│
├── logs/                             # Logs diarios por módulo (auto-creado)
│
├── tests/
│   └── test_etl_pipeline.py          # 19 tests unitarios (sin DB requerida)
│
├── .env.example                      # Plantilla de variables de entorno
├── requirements.txt                  # Dependencias Python
├── AI_USAGE_LOG.md                   # Log de prompts y refinamientos de IA
└── README_ETL.md                     # Este archivo
```

---

## ⚙️ Instalación

```bash
# 1. Clonar / descomprimir el proyecto
cd lab8-etl

# 2. (Recomendado) Crear entorno virtual
python -m venv .venv
source .venv/bin/activate      # Linux/macOS
# .venv\Scripts\activate       # Windows

# 3. Instalar dependencias
pip install -r requirements.txt

# 4. Configurar variables de entorno
cp .env.example .env
# Editar .env con los datos de conexión a PostgreSQL y (opcional) API key

# 5. Inicializar el schema en PostgreSQL
psql -h localhost -U pgadmin -d shopdb -f sql/00_etl_schema.sql
psql -h localhost -U pgadmin -d shopdb -f sql/01_sp_orquestador.sql
```

### Variables de entorno críticas (`.env`)

| Variable | Descripción | Default |
|---|---|---|
| `PG_HOST` | Host PostgreSQL | `localhost` |
| `PG_PORT` | Puerto PostgreSQL | `5432` |
| `PG_DB` | Nombre de la base de datos | `shopdb` |
| `PG_USER` | Usuario PostgreSQL | `pgadmin` |
| `PG_PASSWORD` | Contraseña | `pgSecret123!` |
| `ETL_BATCH_SIZE` | Filas por commit | `1000` |
| `API_KEY` | App ID de Open Exchange Rates | *(vacío = simulado)* |
| `API_MAX_RETRIES` | Intentos HTTP máximos | `3` |

---

## 🚀 Ejecución

### Pipeline completo (los 4 escenarios)
```bash
python -m pipeline.orchestrator
```

### Escenarios selectivos
```bash
# Solo CSV y JSON
python -m pipeline.orchestrator --only csv json

# Omitir API (sin key configurada)
python -m pipeline.orchestrator --skip api

# Modo dry-run (sin escritura a DB)
python -m pipeline.orchestrator --dry-run

# API con historial de 30 días
python -m pipeline.orchestrator --only api --api-days 30
```

### Tests unitarios (sin necesidad de PostgreSQL)
```bash
python -m pytest tests/ -v
```

### Invocar el SP directamente en PostgreSQL
```sql
-- Ejecutar todos los escenarios
CALL etl.sp_ejecutar_etl_completo();

-- Solo CSV y API, en modo dry-run
CALL etl.sp_ejecutar_etl_completo(
    p_triggered_by => 'admin',
    p_run_json     => FALSE,
    p_run_excel    => FALSE,
    p_dry_run      => TRUE
);

-- Ver resultados
SELECT * FROM etl.v_etl_dashboard LIMIT 10;
SELECT * FROM etl.v_recent_errors;
```

---

## 🏗️ Arquitectura del Pipeline

```
                      ┌─────────────────────────────────┐
                      │   orchestrator.py  (Python CLI)  │
                      │   run_pipeline() → 4 escenarios  │
                      └────────────┬────────────────────-┘
                                   │ registra run_id
                                   ▼
                            etl.etl_runs (PG)
                                   │
         ┌─────────────────────────┼───────────────────────┐
         ▼                         ▼                        ▼                        ▼
  ┌─────────────┐         ┌──────────────┐        ┌───────────────┐        ┌─────────────────┐
  │  scenario1  │         │  scenario2   │        │   scenario3   │        │   scenario4     │
  │  CSV COPY   │         │  JSON JSONB  │        │  Excel multi  │        │   API + retry   │
  │  + UPSERT   │         │  → staging   │        │  → ventas_    │        │   → tipos_      │
  └──────┬──────┘         └──────┬───────┘        │  historicas   │        │   cambio        │
         │                       │                └───────┬───────┘        └──────┬──────────┘
         ▼                       ▼                        ▼                        ▼
  productos_maestros    staging.transacciones_    ventas_historicas         tipos_cambio
  clientes_maestros     raw (JSONB)
         │
         └─────────────── etl.etl_step_log (métricas por paso)
                          etl.rejected_rows (auditoría de rechazos)
                                   │
                                   ▼
                    sp_ejecutar_etl_completo() ─── etl.v_etl_dashboard
                    (post-procesamiento SQL)        etl.v_recent_errors
```

---

## 📋 Escenario 1 — Datos Maestros CSV

**Archivos:** `productos_maestros.csv` (500 productos) + `clientes_maestros.csv` (1 000 clientes)

**Flujo:**
1. **Generación automática** de CSVs si no existen (con errores intencionales ~5%)
2. **Validación** con pandas: campos requeridos, tipos numéricos, rangos
3. **COPY** a tabla temporal en memoria (`io.StringIO`) — 10× más rápido que INSERT
4. **UPSERT** de temporal a destino (`ON CONFLICT (sku) DO UPDATE`)
5. Solo actualiza si hay cambios reales (`IS DISTINCT FROM`)
6. Rechazos a `etl.rejected_rows`

**Tablas destino:** `public.productos_maestros`, `public.clientes_maestros`

**Comando COPY utilizado:**
```python
cur.copy_expert("COPY tmp_productos FROM STDIN WITH (FORMAT text, NULL '')", buffer)
```

**UPSERT clave:**
```sql
ON CONFLICT (sku) DO UPDATE SET
    precio_lista = EXCLUDED.precio_lista, ...
WHERE productos_maestros.precio_lista IS DISTINCT FROM EXCLUDED.precio_lista
```

---

## 📋 Escenario 2 — Datos Transaccionales JSON → JSONB Staging

**Archivo:** `transacciones.json` (2 000 registros con estructura anidada)

**Estructura del JSON:**
```json
{
  "transaction_id": "TXN-0000001-A3F2B1",
  "timestamp": "2024-11-15T14:32:11",
  "customer_id": 42,
  "channel": "web",
  "status": "completed",
  "amount": 1250.00,
  "items": [{"sku": "SKU-00015", "cantidad": 2, "precio": 625.0}],
  "metadata": {"session_id": "abc123", "device": "mobile"}
}
```

**Validaciones por registro:**
- Campos requeridos: `transaction_id`, `customer_id`, `amount`, `timestamp`, `status`
- `amount` > 0 (numérico)
- `customer_id` entero positivo
- `timestamp` parseable como ISO-8601

**Inserción masiva:**
```python
psycopg2.extras.execute_values(cur, INSERT_SQL, records, page_size=1000)
```

**Queries JSONB de ejemplo:**
```sql
-- Ventas por canal desde staging JSONB
SELECT raw_json->>'channel' AS canal,
       ROUND(SUM((raw_json->>'net_amount')::numeric), 2) AS monto
FROM staging.transacciones_raw
WHERE processed = FALSE
GROUP BY 1 ORDER BY 2 DESC;
```

---

## 📋 Escenario 3 — Datos Históricos Excel (Multi-Hoja)

**Archivo:** `historico_ventas.xlsx`  
**Hojas:** `2023_CDMX`, `2023_Jalisco`, `2023_Nuevo_León`, `2024_CDMX`, `2024_Jalisco`, `2024_Nuevo_León`, `RESUMEN`

**Pipeline por hoja:**

| Paso | Transformación |
|---|---|
| 1 | Renombrar columnas (español → snake_case) |
| 2 | Eliminar filas completamente vacías |
| 3 | Parsear fechas (errors='coerce') → rechazar inválidas |
| 4 | Extraer `periodo_anio` y `periodo_mes` de fecha |
| 5 | Coerción numérica con `pd.to_numeric(errors='coerce')` |
| 6 | Rechazar cantidades/precios negativos |
| 7 | Rechazar SKU vacío |
| 8 | Calcular `importe_neto` cuando es NULL |
| 9 | Rellenar valores por defecto (moneda='MXN', descuento=0) |

**Consolidación:** `pd.concat()` de todas las hojas válidas  
**Deduplicación:** `drop_duplicates(subset=['periodo_anio','periodo_mes','region','canal_venta','sku','cliente_id'])`  
**Carga:** Lotes de `ETL_BATCH_SIZE` filas con `ON CONFLICT DO UPDATE`

---

## 📋 Escenario 4 — Tiempo Real: API REST de Tipos de Cambio

**API:** [Open Exchange Rates](https://openexchangerates.org) (plan gratuito disponible)  
**Monedas:** 15 pares (MXN, USD, EUR, GBP, JPY, CAD, CHF, CNY, BRL, ARS, COP, CLP, PEN, AUD, HKD)

**Sin API key → Modo Simulado:**
- Tasas basadas en valores reales aproximados
- Variación diaria determinista (semilla = fecha)
- Mismo resultado en cada ejecución del mismo día

**Retry exponencial (tenacity):**
```
Intento 1 → falla → esperar 2s
Intento 2 → falla → esperar 4s
Intento 3 → falla → esperar 8s (máx 30s)
Solo reintenta: Timeout, ConnectionError
No reintenta:   HTTPError 401, 429, 5xx
```

**UPSERT:**
```sql
ON CONFLICT (fecha, base_currency, target_currency) DO UPDATE SET
    tasa = EXCLUDED.tasa
WHERE tipos_cambio.tasa IS DISTINCT FROM EXCLUDED.tasa
```

---

## 🗃️ Stored Procedure Orquestador

### `etl.sp_ejecutar_etl_completo()`

```sql
CALL etl.sp_ejecutar_etl_completo(
    p_triggered_by => 'cron',     -- Quién disparó el job
    p_run_csv      => TRUE,        -- Activar escenario CSV
    p_run_json     => TRUE,        -- Activar escenario JSON
    p_run_excel    => TRUE,        -- Activar escenario Excel
    p_run_api      => TRUE,        -- Activar escenario API
    p_dry_run      => FALSE        -- FALSE = escribe; TRUE = solo valida
);
```

**Responsabilidades del SP:**
1. Crear registro en `etl.etl_runs` con snapshot de filas previas
2. Por cada escenario: registrar paso en `etl_step_log`, ejecutar post-validaciones
3. Detectar registros huérfanos y valores fuera de rango
4. Calcular delta de filas nuevas por tabla
5. Reportar estado final con `RAISE NOTICE`
6. Marcar `status` = `success` / `partial` / `error`

### Funciones auxiliares de logging

| Función | Propósito |
|---|---|
| `etl.sp_limpiar_runs_antiguos(30)` | Elimina runs > N días (mantenimiento) |
| `etl.v_etl_dashboard` | Vista resumida de todas las ejecuciones |
| `etl.v_recent_errors` | Errores de los últimos 7 días |

---

## 📊 Monitoreo y Consultas de Diagnóstico

```sql
-- Últimas 5 ejecuciones con métricas
SELECT run_name, status, duration_sec, scenarios_ok, scenarios_err,
       total_rows_in, total_rows_out, rejected_rows
FROM etl.v_etl_dashboard
LIMIT 5;

-- Errores recientes por escenario
SELECT scenario, step_name, error_message, started_at
FROM etl.v_recent_errors
ORDER BY started_at DESC;

-- Filas rechazadas por escenario
SELECT scenario, rejection_reason, COUNT(*) AS total
FROM etl.rejected_rows
WHERE rejected_at >= NOW() - INTERVAL '24 hours'
GROUP BY 1, 2 ORDER BY 3 DESC;

-- Evolución de tipos de cambio MXN/USD
SELECT fecha, tasa AS mxn_per_usd
FROM public.tipos_cambio
WHERE base_currency = 'USD' AND target_currency = 'MXN'
ORDER BY fecha DESC LIMIT 30;

-- Productos con mayor número de actualizaciones (UPSERT activity)
SELECT sku, nombre, categoria, etl_updated_at
FROM public.productos_maestros
WHERE etl_updated_at > etl_loaded_at
ORDER BY etl_updated_at DESC LIMIT 10;
```

---

## 🧪 Tests

```
19 tests unitarios — sin conexión a PostgreSQL requerida

TestScenario2JSON (7 tests)
  ✓ test_valid_transaction_passes
  ✓ test_missing_transaction_id_fails
  ✓ test_negative_amount_fails
  ✓ test_zero_amount_fails
  ✓ test_invalid_customer_id_fails
  ✓ test_invalid_timestamp_fails
  ✓ test_generate_transaction_structure

TestScenario3Excel (4 tests)
  ✓ test_clean_sheet_removes_empty_rows
  ✓ test_clean_sheet_rejects_invalid_dates
  ✓ test_clean_sheet_calculates_neto
  ✓ test_clean_sheet_rejects_empty_sku

TestScenario4API (5 tests)
  ✓ test_transform_rates_basic
  ✓ test_transform_rates_skips_negative
  ✓ test_transform_rates_skips_non_numeric
  ✓ test_simulate_api_response_deterministic
  ✓ test_simulate_api_response_all_currencies

TestConfigDefaults (3 tests)
  ✓ test_config_pg_url_format
  ✓ test_config_batch_size_positive
  ✓ test_config_paths_exist_after_ensure
```

---

## 📈 Performance Esperado

| Escenario | Registros | Tiempo estimado | Método |
|---|---|---|---|
| CSV Productos | 500 | < 1 seg | COPY + UPSERT |
| CSV Clientes | 1 000 | < 1 seg | COPY + UPSERT |
| JSON Staging | 2 000 | < 2 seg | execute_values |
| Excel (6 hojas) | ~1 800 netos | 3-5 seg | Lotes de 1 000 |
| API (7 días × 15 monedas) | 105 tasas | 2-5 seg | UPSERT individual |

---

## 🔧 Dependencias Clave

| Librería | Versión | Uso principal |
|---|---|---|
| `pandas` | 2.2.3 | Lectura CSV, Excel, transformaciones |
| `sqlalchemy` | 2.0.36 | ORM y conexión pool a PostgreSQL |
| `psycopg2-binary` | 2.9.10 | COPY nativo, execute_values, JSONB |
| `openpyxl` | 3.1.5 | Motor de lectura/escritura Excel |
| `requests` | 2.32.3 | HTTP client para API REST |
| `tenacity` | 9.0.0 | Retry con backoff exponencial |
| `python-dotenv` | 1.0.1 | Carga de variables de entorno |
| `colorlog` | 6.9.0 | Logger con colores en consola |
| `numpy` | 2.1.3 | Operaciones numéricas en pandas |

---

## ⚠️ Consideraciones Importantes

1. **API key de Open Exchange Rates**: Si no se configura, el Escenario 4 usa
   datos simulados deterministas. El pipeline funciona completo en ambos modos.

2. **Generación de datos de prueba**: Los archivos CSV, JSON y Excel se generan
   automáticamente en la primera ejecución. Si ya existen, no se sobreescriben
   (comportamiento idempotente).

3. **UPSERT idempotente**: Todos los cargadores usan `ON CONFLICT DO UPDATE`
   con `IS DISTINCT FROM` para evitar escrituras innecesarias al re-ejecutar.

4. **Logging en archivos**: Los logs se escriben en `./logs/{modulo}_{YYYYMMDD}.log`.
   El nivel se controla con `ETL_LOG_LEVEL` en `.env`.
