# AI_USAGE_LOG.md — Lab 8: Data Import Pipeline

**Proyecto:** Semana 8 — Pipeline de Importación de Datos  
**Stack:** Python 3.12 · pandas · SQLAlchemy · psycopg2 · PostgreSQL 15  
**Herramienta IA:** Claude Sonnet (Anthropic)  
**Fecha:** 2026-04-12

---

## Metodología de Trabajo

El proceso de desarrollo siguió 5 etapas iterativas:

1. **Prompt de diseño** → Esqueleto de arquitectura generado  
2. **Revisión técnica** → Identificación de errores y omisiones  
3. **Prompt de refinamiento** → Corrección específica  
4. **Validación con tests** → 19 tests unitarios sin DB  
5. **Demo dry-run** → Ejecución completa sin PostgreSQL

---

## SESIÓN 1 — Arquitectura general y schema SQL

### Prompt 1.1 — Diseño inicial del schema

```
"Diseña el schema PostgreSQL para un pipeline ETL de 4 escenarios
(CSV, JSON, Excel, API). Necesito:
- Tabla maestra de ejecuciones (etl_runs) con run_id UUID
- Log detallado por paso (etl_step_log) con métricas de filas
- Tabla de filas rechazadas (rejected_rows) para auditoría
- Tablas staging para JSON crudo en JSONB
- Tablas destino para cada escenario con columnas etl_*"
```

**Código generado:** Estructura correcta, pero con estos problemas:

- ❌ `duration_ms` definido como columna regular — la IA no usó `GENERATED ALWAYS AS`
- ❌ `etl_step_log` usaba `TIMESTAMP` sin zona horaria
- ❌ Faltaba `ON DELETE CASCADE` en las FK de `rejected_rows`

**Correcciones manuales:**
```sql
-- IA generó:
duration_ms INT,

-- Corrección con columna generada:
duration_ms INT GENERATED ALWAYS AS (
    EXTRACT(MILLISECONDS FROM (finished_at - started_at))::int
) STORED,
```

**Prompt 1.2 — Refinamiento de tipos:**
```
"Cambia todos los TIMESTAMP a TIMESTAMPTZ. Agrega GENERATED ALWAYS AS
para duration_ms. Agrega ON DELETE CASCADE en rejected_rows. La tabla
ventas_historicas necesita un UNIQUE compuesto para soportar UPSERT."
```

**Adición manual:** El índice `idx_staging_tx_json ON staging.transacciones_raw USING GIN (raw_json)`
no fue generado por la IA. Es crítico para queries analíticos sobre JSONB.

---

## SESIÓN 2 — Stored Procedure Orquestador

### Prompt 2.1 — SP orquestador en PL/pgSQL

```
"Crea sp_ejecutar_etl_completo() en PostgreSQL que:
1. Registre inicio/fin del run en etl.etl_runs con UUID
2. Ejecute validaciones post-carga para cada escenario
3. Maneje errores por escenario sin abortar los demás (EXCEPTION por bloque)
4. Soporte p_dry_run para modo de solo validación
5. Soporte activación selectiva: p_run_csv, p_run_json, p_run_excel, p_run_api
6. Al finalizar: calcule delta de filas por tabla y reporte en RAISE NOTICE"
```

**Problema crítico de transacciones:** La IA no consideró que en PostgreSQL
los `EXCEPTION` dentro de un bloque hacen rollback del bloque pero NO del
procedimiento completo. Generó código que asumía que podía hacer `COMMIT`
parciales dentro de bloques `EXCEPTION`.

**Corrección:** En PL/pgSQL, los `COMMIT` explícitos solo funcionan en
`PROCEDURE` (no `FUNCTION`). Se usó `BEGIN...EXCEPTION...END` por escenario
sin `COMMIT` intermedio, dejando que el bloque externo controle la transacción.

```sql
-- IA generó (problemático):
BEGIN
    -- operación...
    COMMIT;  -- ❌ No válido aquí en contexto de función
EXCEPTION WHEN OTHERS THEN
    ROLLBACK;  -- ❌ Tampoco válido
END;

-- Corrección: PROCEDURE con manejo por bloque
BEGIN
    UPDATE etl.etl_step_log SET status='error'... WHERE step_id=v_step_id;
    v_scenarios_err := v_scenarios_err + 1;
    -- No COMMIT aquí; el PROCEDURE lo maneja
EXCEPTION WHEN OTHERS THEN ...
END;
```

**Prompt 2.2 — DECLARE anidado para validaciones:**
```
"Necesito agregar validaciones post-carga dentro del bloque de cada
escenario (detectar huérfanos, rangos inválidos). En PL/pgSQL, ¿cómo
declaro variables locales dentro de un sub-bloque DECLARE?"
```

La IA no recordó la sintaxis correcta de sub-bloques en PL/pgSQL:

```sql
-- IA generó (inválido):
BEGIN
    DECLARE v_count INT;  -- ❌ DECLARE va antes del BEGIN del sub-bloque
    SELECT COUNT(*) INTO v_count FROM ...;
END;

-- Corrección:
DECLARE
    v_count INT;
BEGIN
    SELECT COUNT(*) INTO v_count FROM ...;
END;
```

---

## SESIÓN 3 — Escenario 1: CSV con COPY + UPSERT

### Prompt 3.1 — Diseño del loader CSV

```
"Implementa la carga masiva de un CSV de productos usando PostgreSQL COPY
en lugar de INSERT fila por fila. El proceso debe:
1. Leer con pandas y validar tipos/rangos
2. Usar COPY a tabla temporal con buffer io.StringIO
3. Hacer UPSERT desde la temporal a la tabla destino (ON CONFLICT DO UPDATE)
4. Actualizar solo filas con cambios reales (IS DISTINCT FROM)
5. Registrar filas rechazadas en etl.rejected_rows
6. Retornar (extracted, loaded, rejected) para métricas"
```

**Problema con NULL en COPY:** La IA generó el buffer COPY con `\N` para NULL,
pero la opción `NULL ''` en `copy_expert` espera string vacío:

```python
# IA generó:
buffer.write(f"{value if value is not None else r'\N'}\t")

# Corrección: usar string vacío con NULL '' en COPY:
cur.copy_expert("COPY tmp FROM STDIN WITH (FORMAT text, NULL '')", buffer)
# Y en el buffer:
buffer.write(f"{row.get('peso_kg', '') or ''}\t")  # Vacío → NULL en PG
```

**Problema de UPSERT con IS DISTINCT FROM:** La IA usó `!=` en lugar de
`IS DISTINCT FROM`, lo que falla cuando alguno de los valores es NULL:

```sql
-- IA generó (falla con NULLs):
WHERE productos_maestros.precio_lista != EXCLUDED.precio_lista

-- Corrección:
WHERE productos_maestros.precio_lista IS DISTINCT FROM EXCLUDED.precio_lista
```

**Adición manual:** La condición `WHERE` en el `ON CONFLICT DO UPDATE` para
evitar escrituras innecesarias (only-write-if-changed) no fue generada por la IA.
Se añadió manualmente como optimización de performance.

---

## SESIÓN 4 — Escenario 2: JSON a JSONB Staging

### Prompt 4.1 — Loader JSON con validación por fila

```
"Implementa la carga de un archivo JSON de transacciones a staging JSONB.
Cada registro debe validarse individualmente (campos requeridos, tipos,
rangos). Los inválidos van a etl.rejected_rows. Usa execute_values de
psycopg2 para inserción masiva. Incluye queries demo de JSONB (->>, ->,
#>>) para mostrar las capacidades del formato."
```

**Problema con `psycopg2.extras.Json`:** La IA pasó el JSON directamente como
string a `execute_values`, lo que causaba que PostgreSQL lo tratara como TEXT
en lugar de JSONB:

```python
# IA generó (inserta como TEXT, no JSONB):
(run_id, json.dumps(record), source_file)

# Corrección: usar psycopg2.extras.Json para que psycopg2 sepa el tipo:
(run_id, psycopg2.extras.Json(record), source_file)
```

**Adición manual:** El índice `GIN (properties)` en `events_cache` y la demostración
de queries JSONB con operadores `->`, `->>`, `#>>` no fueron generados espontáneamente.
Se solicitaron explícitamente en un segundo prompt.

---

## SESIÓN 5 — Escenario 3: Excel Multi-Hoja

### Prompt 5.1 — Loader Excel con limpieza por hoja

```
"Diseña el procesador de Excel multi-hoja que:
1. Filtre hojas que NO son de datos (ej. RESUMEN, INFO)
2. Limpie cada hoja: renombrar columnas, convertir tipos, detectar
   fechas inválidas, rechazar precios negativos, calcular importe_neto
   cuando es NULL
3. Consolide todas las hojas en un único DataFrame
4. Elimine duplicados por la clave natural antes de cargar
5. Inserte en lotes con ON CONFLICT DO UPDATE
6. Registre transformaciones aplicadas por hoja en el log"
```

**Problema de `pd.to_numeric` con tipos mixtos:** El Excel generado tiene
celdas con `"N/A"` mezcladas con números. La IA generó conversión directa
que causaba `ValueError`:

```python
# IA generó (falla con 'N/A'):
df["cantidad"] = df["cantidad"].astype(float)

# Corrección: usar errors='coerce' para convertir inválidos a NaN:
df["cantidad"] = pd.to_numeric(df["cantidad"], errors="coerce")
```

**Problema de dtypes en `itertuples`:** La IA usó `df.values.tolist()` para
preparar los registros para `execute_values`, lo que no convierte `pd.NA` a
`None` (psycopg2 no entiende `pd.NA`):

```python
# IA generó (falla con pd.NA):
records = [tuple(row) for row in df[cols].values.tolist()]

# Corrección: convertir NaN/NA a None explícitamente:
records = [
    tuple(None if pd.isna(v) else v for v in row)
    for row in batch[insert_cols].itertuples(index=False, name=None)
]
```

**Adición manual:** El filtrado de hojas no-datos (`not s.upper().startswith("RESUMEN")`)
y el informe de transformaciones por hoja (`transformations["steps"]`) fueron
añadidos manualmente. La IA procesaba todas las hojas sin discriminar.

---

## SESIÓN 6 — Escenario 4: API REST con Retry

### Prompt 6.1 — Cliente HTTP con tenacity

```
"Implementa el consumo de Open Exchange Rates API con:
1. Retry exponencial con tenacity para errores de red (no para 4xx)
2. Fallback a datos simulados deterministas cuando no hay API key
3. Soporte de backfill: cargar los últimos N días de historial
4. UPSERT con deduplicación por (fecha, base_currency, target_currency)
5. Logging de latencia de cada request
6. Manejo específico de HTTP 401 (API key inválida) y 429 (rate limit)"
```

**Problema con `retry_if_exception_type`:** La IA configuró el retry para
CUALQUIER excepción incluyendo `HTTPError` de 401/429, lo que causaba reintentos
inútiles para errores de autenticación:

```python
# IA generó (reintenta 401 y 429 innecesariamente):
retry=retry_if_exception_type(Exception)

# Corrección: solo reintentar errores de RED, no HTTP:
retry=retry_if_exception_type((requests.Timeout, requests.ConnectionError))
# Los HTTPError se capturan en el caller con lógica específica por código
```

**Simulación determinista:** La IA generó tasas aleatorias sin semilla, lo que
producía resultados diferentes en cada ejecución. Para reproducibilidad en tests:

```python
# IA generó:
rates[cur] = round(base * random.uniform(0.98, 1.02), 6)

# Corrección: semilla determinista basada en la fecha:
seed = int(target_date.strftime("%Y%m%d"))
rng  = random.Random(seed)
rates[cur] = round(base * rng.uniform(0.98, 1.02), 6)
```

**Adición manual:** El `time.sleep(0.3)` entre peticiones de días distintos para
respetar rate limits no fue generado. La IA asumía llamadas paralelas.

---

## SESIÓN 7 — Tests Unitarios

### Prompt 7.1 — Tests sin conexión a DB

```
"Escribe tests unitarios con unittest para las funciones de validación
y transformación de los 4 escenarios. Los tests NO deben requerir
conexión a PostgreSQL. Cubre: validaciones JSON, limpieza Excel,
transformación API, configuración. Incluye casos negativos (inputs
inválidos) y casos de borde (NaN, None, string vacío)."
```

**Problema con `pd.isna` en tests:** La IA generó tests que comparaban
`cleaned.iloc[0]["importe_neto"] == 1600.0` directamente, sin considerar
que pandas puede retornar `numpy.float64` que no es comparable con `==`:

```python
# IA generó (puede fallar por tipo):
self.assertEqual(cleaned.iloc[0]["importe_neto"], 1600.0)

# Corrección: usar assertAlmostEqual con float():
self.assertAlmostEqual(float(cleaned.iloc[0]["importe_neto"]), 1600.0, places=2)
```

**Adición de `test_clean_sheet_calculates_neto`:** La IA no incluyó el test
del cálculo automático de `importe_neto`. Se añadió manualmente por ser
la transformación más importante del Escenario 3.

---

## RESUMEN DE PATRONES DE ERROR Y CORRECCIÓN

| Área | Error de la IA | Corrección aplicada |
|---|---|---|
| SQL tipos | `TIMESTAMP` sin zona | `TIMESTAMPTZ` en todos los campos |
| SQL generadas | Columna `duration_ms` regular | `GENERATED ALWAYS AS ... STORED` |
| PL/pgSQL | `COMMIT` dentro de `EXCEPTION` | Manejo por bloque sin COMMIT intermedio |
| PL/pgSQL | `DECLARE` dentro de `BEGIN` | Mover al bloque `DECLARE` correcto |
| psycopg2 COPY | NULL como `\N` | `NULL ''` + string vacío en buffer |
| SQL UPSERT | `!=` con posibles NULLs | `IS DISTINCT FROM` |
| psycopg2 JSONB | String crudo como JSONB | `psycopg2.extras.Json(record)` |
| pandas NaN | `df.values.tolist()` con `pd.NA` | Conversión explícita `None if pd.isna(v)` |
| tenacity | Retry en `HTTPError` 401/429 | Solo retry en `Timeout`/`ConnectionError` |
| API simulación | Tasas aleatorias sin semilla | `random.Random(seed_from_date)` |
| tests | `assertEqual` con `numpy.float64` | `assertAlmostEqual` con `float()` |

---

## LECCIONES DEL LAB 8

1. **La IA domina la estructura pero no los detalles de tipo en DB**: `TIMESTAMPTZ`
   vs `TIMESTAMP`, `IS DISTINCT FROM` vs `!=`, y `GENERATED ALWAYS AS` son patrones
   que la IA omite consistentemente en el primer intento.

2. **psycopg2 tiene sus propias reglas de serialización**: `psycopg2.extras.Json`,
   `execute_values` y `copy_expert` tienen comportamientos no triviales que la IA
   suele ignorar. Siempre revisar la documentación de psycopg2 directamente.

3. **pandas y PostgreSQL no hablan el mismo idioma de nulos**: `pd.NA`, `np.nan`,
   `None` y `NULL` de SQL son 4 cosas distintas. La IA siempre asume que son
   intercambiables.

4. **Los tests aceleran la corrección**: Los 19 tests unitarios (sin DB) permitieron
   detectar 5 bugs antes de conectar a PostgreSQL, ahorrando ciclos de debug largos.

5. **tenacity es poderoso pero requiere configuración cuidadosa**: La IA tiende a
   configurar retry demasiado agresivo. Siempre especificar exactamente qué
   excepciones deben reintentarse.
