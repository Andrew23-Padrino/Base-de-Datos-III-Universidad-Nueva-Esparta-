# AI_USAGE_FASE3.md — Lab 9: Entrega Proyecto Fase 3

**Proyecto:** Semana 9 — Consolidación Fase 3  
**Stack:** PostgreSQL 15 · Python 3.12 · PyArrow · Bash · CDC  
**Herramienta IA:** Claude Sonnet (Anthropic)  
**Fecha:** 2026-04-12

---

## Metodología

1. **Prompt de diseño** → Código inicial generado  
2. **Revisión técnica** → Identificar errores y omisiones críticas  
3. **Prompt de refinamiento** → Corrección específica por componente  
4. **Validación funcional** → Prueba en entorno sin DB + revisión SQL  
5. **Documentación** → Anotación de decisiones de diseño

---

## SESIÓN 1 — CDC con hstore

### Prompt 1.1 — Trigger genérico CDC

```
"Diseña un sistema CDC en PostgreSQL que capture solo las columnas
que realmente cambian en un UPDATE, sin registrar filas donde ningún
campo relevante fue modificado. El trigger debe ser genérico (instalable
en cualquier tabla) y nunca abortar la transacción principal en caso de
error interno."
```

**Código generado:** Estructura de trigger correcta, pero con 3 problemas críticos:

**Problema 1:** La IA usó `row_to_json(OLD)` para comparar OLD vs NEW, lo que incluye TODAS las columnas, incluyendo `updated_at`. Esto significa que cualquier UPDATE (aunque no cambie ningún dato real) siempre se registraría porque `updated_at` siempre cambia.

**Corrección:** Usar `hstore` para comparar solo columnas relevantes, excluyendo explícitamente `updated_at`, `etl_loaded_at`, etc.:
```sql
-- IA generó (registra siempre porque updated_at cambia):
IF row_to_json(NEW) != row_to_json(OLD) THEN

-- Corrección con hstore diff:
v_diff_hstore := v_new_hstore - v_old_hstore;
v_diff_cols   := ARRAY(SELECT key FROM each(v_diff_hstore)
                        WHERE key != ALL(v_excluded));
IF array_length(v_diff_cols, 1) IS NULL THEN
    RETURN NEW;  -- Sin cambios reales → no auditar
END IF;
```

**Problema 2:** La IA generó `EXECUTE` con concatenación directa de string para obtener la PK:
```sql
-- IA generó (SQL injection posible):
EXECUTE 'SELECT ' || pk_col || '::TEXT FROM ...'

-- Corrección con format() para escapar el identificador:
EXECUTE format('SELECT ($1).%I::TEXT', v_config.pk_column)
USING COALESCE(NEW, OLD);
```

**Problema 3:** El trigger no manejaba el caso de `DELETE` donde `NEW` es NULL:
```sql
-- IA generó (falla en DELETE porque NEW=NULL):
v_new_json := to_jsonb(NEW);
-- Luego intenta remover columnas de un NULL

-- Corrección:
IF NEW IS NOT NULL THEN
    v_new_json := to_jsonb(NEW);
    ...
END IF;
```

**Adición manual:** El bloque `EXCEPTION WHEN OTHERS THEN RETURN COALESCE(NEW, OLD)` no fue generado. Es crítico para cumplir el requisito de "nunca abortar la transacción principal".

---

## SESIÓN 2 — Stored Procedures de Exportación

### Prompt 2.1 — SP de exportación CSV con COPY

```
"Crea stored procedures PostgreSQL para exportar datos a CSV, JSON y
Parquet. Para CSV usa COPY TO nativo. Para JSON usa json_agg. Para
Parquet solo registra el job (Python hace la escritura binaria). Todos
los jobs deben quedar registrados en exports.export_jobs con métricas."
```

**Problema con COPY y tabla temporal:** La IA generó `COPY (SELECT ...) TO` directamente con la query, pero PostgreSQL no permite subqueries arbitrarias en `COPY ... TO`. Requiere una tabla o vista:

```sql
-- IA generó (inválido):
COPY (p_query) TO p_output_path WITH CSV;

-- Corrección: crear tabla temporal primero:
EXECUTE format('CREATE TEMP TABLE %I AS %s', v_tmp_table, p_query);
EXECUTE format('COPY %I TO %L WITH (FORMAT CSV, HEADER TRUE)', v_tmp_table, p_output_path);
```

**Problema con JSON export:** La IA usó `json_build_object` directamente con la query como subconsulta, pero la subconsulta necesita un alias:

```sql
-- IA generó (error: subquery sin alias):
SELECT json_build_object('data', json_agg(row_to_json(SELECT ...)))

-- Corrección con alias t:
SELECT json_build_object(%L, json_agg(row_to_json(t)))
FROM (%s) t
```

**Prompt 2.2 — `sp_exportar_todo()` con rutas dinámicas:**
```
"El SP maestro debe construir rutas con timestamp para evitar
sobreescribir archivos anteriores. Usa TO_CHAR(NOW(), 'YYYYMMDD_HH24MISS')
como sufijo. Activa los 3 formatos condicionalmente con un array
p_formats TEXT[]."
```

La IA usó `CONCAT` con corchetes para verificar el array, que no es sintaxis válida en PL/pgSQL:
```sql
-- IA generó (inválido):
IF p_formats @> ARRAY['csv'] THEN

-- Corrección (sintaxis correcta):
IF 'csv' = ANY(p_formats) THEN
```

---

## SESIÓN 3 — Python Exporter (CSV, JSON, Parquet)

### Prompt 3.1 — Exportador streaming con PyArrow

```
"Implementa un exportador Python que soporte CSV, JSON y Parquet con
chunking para datasets grandes. Para Parquet usa PyArrow con escritura
en Row Groups por chunk (sin cargar todo en memoria). Incluye cálculo
de checksums y registro en la tabla exports.export_jobs."
```

**Problema con PyArrow y tipos mixed:** La IA generó la conversión directa de DataFrame a `pa.Table.from_pandas` sin limpiar columnas `object` que contienen valores mixtos (strings + None + int). PyArrow falla con type inference en estos casos:

```python
# IA generó (falla con tipos mixtos):
table = pa.Table.from_pandas(chunk, preserve_index=False)

# Corrección: convertir object a string antes de Arrow:
for col in chunk.select_dtypes(include=["object"]).columns:
    chunk[col] = chunk[col].astype(str).replace("None", pd.NA)
table = pa.Table.from_pandas(chunk, preserve_index=False)
```

**Problema con `ParquetWriter` y schema:** La IA creaba el writer con el schema del primer chunk y luego falseaba si chunks posteriores tenían esquemas ligeramente distintos (por NULL inference):

```python
# Corrección: usar schema=None y dejar que PyArrow unifique:
if writer is None:
    writer = pq.ParquetWriter(str(output), schema=table.schema, compression=compression)
# Cada chunk puede tener schema compatible (no idéntico)
```

**Problema con JSON y fechas:** `json.dumps` falla con `datetime` objects de pandas:

```python
# IA generó (falla con datetime):
json.dumps(row.to_dict())

# Corrección: default=str para tipos no serializables:
json.dumps(row.where(pd.notnull(row), None).to_dict(), default=str)
```

---

## SESIÓN 4 — Backup Bash Script

### Prompt 4.1 — Script bash con logging en DB

```
"Crea un script bash de backup que soporte daily y weekly con
pg_dump. El script debe:
1. Registrar inicio/fin en PostgreSQL usando funciones del schema backups.*
2. Calcular MD5 y SHA-256 del archivo resultante
3. Eliminar backups expirados automáticamente
4. Usar set -euo pipefail para robustez
5. Soportar macOS y Linux para compute_checksums"
```

**Problema con `PGPASSWORD` y heredocs:** La IA usó variables de entorno directamente dentro de `COPY` commands de `psql`, lo que expone la contraseña en argumentos del proceso:

```bash
# IA generó (contraseña visible en ps aux):
psql -U "${PG_USER}" -W "${PG_PASSWORD}" ...

# Corrección: usar PGPASSWORD como variable de entorno:
export PGPASSWORD="${PG_PASSWORD}"
psql -U "${PG_USER}" ...
```

**Problema con `stat` multiplataforma:** `stat -c%s` (Linux) no funciona en macOS donde es `stat -f%z`:

```bash
# IA generó (solo Linux):
file_size=$(stat -c%s "${fpath}")

# Corrección multiplataforma:
file_size=$(stat -c%s "${fpath}" 2>/dev/null || stat -f%z "${fpath}")
```

**Problema con pg_dump `--jobs` en formato custom:** El flag `--jobs` solo funciona con `--format=directory`, no con `--format=custom`:

```bash
# IA generó (inválido para format=custom):
pg_dump --format=custom --jobs=4 ...

# Corrección: jobs solo en weekly con format=directory:
pg_dump --format=directory --jobs=2 ...
```

**Adición manual:** El `MANIFEST.json` en backups semanales no fue generado por la IA. Se añadió para documentar qué archivos componen cada backup semanal y facilitar la restauración.

---

## SESIÓN 5 — Vistas de Integración

### Prompt 5.1 — Vista de salud del pipeline

```
"Crea una vista integration.v_pipeline_health que combine en una sola
fila el estado del ETL (último run), CDC (cambios 24h), backup (último
exitoso) y exportaciones (último job). Debe ser útil para un dashboard
de monitoreo."
```

**Problema con múltiples `LIMIT 1` en CTEs:** La IA generó JOIN de CTEs que usan `LIMIT 1` con un `JOIN` simple, pero si alguna CTE retorna 0 filas, el JOIN elimina la fila completa:

```sql
-- IA generó (pierde fila si backup está vacío):
FROM etl_latest el
JOIN backup_latest bl ON TRUE
JOIN export_latest xl ON TRUE

-- Corrección: LEFT JOIN para preservar la fila aunque no haya backups:
FROM etl_latest el
CROSS JOIN cdc_24h cc
LEFT JOIN backup_latest bl ON TRUE
LEFT JOIN export_latest  xl ON TRUE
```

---

## RESUMEN DE PATRONES DE ERROR

| Componente | Error IA | Corrección |
|---|---|---|
| CDC trigger | `row_to_json` incluye `updated_at` → siempre registra | `hstore` diff excluyendo columnas de auditoría |
| CDC trigger | `EXECUTE 'SELECT ' \|\| col` (SQL injection) | `format('SELECT ($1).%I', col) USING rec` |
| CDC trigger | No maneja `NEW IS NULL` en DELETE | `IF NEW IS NOT NULL THEN ... END IF` |
| Export SP | `COPY (query) TO` directo inválido | `CREATE TEMP TABLE AS query; COPY tmp TO` |
| Export SP | `json_agg(row_to_json(SELECT ...))` sin alias | `FROM (p_query) t` con alias |
| Export SP | `'csv' IN p_formats` inválido en PL/pgSQL | `'csv' = ANY(p_formats)` |
| Python Parquet | `pa.Table.from_pandas` falla con mixed types | Limpiar `object` columns a `str` antes |
| Python JSON | `json.dumps(dict)` falla con datetime | `default=str` en dumps |
| Bash backup | `stat -c%s` no multiplataforma | Fallback `\|\|` con `stat -f%z` para macOS |
| Bash backup | `--jobs=4` con `--format=custom` | `--jobs` solo con `--format=directory` |
| Integration view | `JOIN` elimina filas cuando CTE vacía | `LEFT JOIN` para CTEs opcionales |

---

## Lecciones del Lab 9

1. **El CDC con hstore es la optimización más importante**: La diferencia entre registrar CADA UPDATE y registrar SOLO cambios reales hace la diferencia entre un log de 1M filas/día y uno de 10K filas/día.

2. **Los SP de exportación tienen límites claros**: PostgreSQL puede hacer CSV y JSON nativo con `COPY TO` y `json_agg`. Parquet SIEMPRE requiere un motor externo (Python/Arrow) porque es binario.

3. **Los scripts bash necesitan ser multiplataforma desde el inicio**: La IA siempre asume Linux. Cualquier script que pueda ejecutarse en macOS necesita fallbacks en `stat`, `md5sum`, `date`, etc.

4. **Las vistas de integración son las más fáciles de debuggear**: La IA genera buena lógica de negocio, el problema es casi siempre el tipo de JOIN (INNER vs LEFT vs CROSS) cuando alguna fuente puede estar vacía.

5. **`format()` en PL/pgSQL es siempre mejor que concatenación**: La IA tiende a concatenar strings directamente en `EXECUTE`. `format()` con `%I` y `%L` es la forma correcta de prevenir SQL injection en código dinámico.
