# Documentación del Flujo ETL — Fase 3 Consolidada
## Labs 7 + 8 + 9: Multi-DB · Import Pipeline · Mantenimiento

---

## Visión General del Sistema

Este documento consolida el flujo completo de datos de las tres fases del proyecto, describiendo cada etapa desde la ingesta hasta la exportación y el mantenimiento automatizado.

```
FUENTES EXTERNAS           NÚCLEO POSTGRESQL              SALIDAS
────────────────          ──────────────────────         ────────
MySQL (CRM)     ──FDW──▶  ETL Pipeline (Lab 8)  ──────▶  CSV
MongoDB (Events)──FDW──▶  CDC + Triggers         ──────▶  JSON / JSONL
API REST        ──HTTP──▶  Staging JSONB          ──────▶  Parquet
Archivos locales──────────▶ Tablas destino        ──────▶  Backups (pg_dump)
CSV / JSON / Excel          SP Orquestadores
```

---

## Lab 7: Integración Multi-Database (FDW)

### Arquitectura de red

Tres contenedores Docker en la red `multidb-net (172.28.0.0/16)`:

| Contenedor | Motor | IP | Rol |
|---|---|---|---|
| `pg_hub` | PostgreSQL 15 | 172.28.1.10 | Orquestador central y hub FDW |
| `mysql_crm` | MySQL 8 | 172.28.1.20 | Sistema CRM (clientes, campañas) |
| `mongo_events` | MongoDB 7 | 172.28.1.30 | Analytics de comportamiento |

### Foreign Data Wrappers

Los FDW exponen las tablas foráneas en schemas separados dentro de PostgreSQL:

**`fdw_mysql.*`** (via `mysql_fdw`):
- `customers` — 200 clientes con tier de lealtad y región
- `campaigns` — campañas de marketing con presupuesto y target
- `customer_campaigns` — interacciones (apertura, click, conversión)
- `customer_support_tickets` — tickets con prioridad y satisfacción

**`fdw_mongo.*`** (via `mongo_fdw`):
- `events` — 5 000 eventos de comportamiento (TTL 90 días)
- `sessions` — 200 sesiones con duración y dispositivo

### Queries federados (3 cross-database)

**Q1 — Vista 360° del cliente**: Une PG (transacciones) + MySQL FDW (CRM) + Mongo FDW (eventos digitales) en un solo query para construir el perfil completo del cliente con `health_score` calculado.

**Q2 — Análisis de conversión de campañas**: Traza el funnel MySQL (envío/apertura) → MongoDB (comportamiento digital) → PostgreSQL (orden real), calculando ROI cruzado.

**Q3 — Hot Products Ranking**: Combina demanda digital (MongoDB), ventas reales (PostgreSQL) y perfil del comprador (MySQL) con `hot_score` compuesto y Window Functions.

---

## Lab 8: Data Import Pipeline (4 Escenarios ETL)

### Escenario 1 — Datos Maestros CSV

**Método**: `COPY` nativo de PostgreSQL + `UPSERT`  
**Flujo**:
1. Leer CSV con `pandas`, validar tipos y rangos
2. Convertir a buffer `io.StringIO` con formato TSV
3. `COPY tmp_table FROM STDIN` (carga masiva, sin overhead de INSERT)
4. `INSERT ... ON CONFLICT (sku) DO UPDATE SET ... WHERE IS DISTINCT FROM`
5. Rechazos → `etl.rejected_rows`

**Optimización clave**: Solo actualiza filas cuando hay cambios reales (`IS DISTINCT FROM`), evitando escrituras innecesarias en tablas con muchas re-ejecuciones.

**Tablas**: `public.productos_maestros` (500 SKUs), `public.clientes_maestros` (1 000 clientes)

### Escenario 2 — Datos Transaccionales JSON → JSONB Staging

**Método**: `psycopg2.extras.execute_values` + tipo `psycopg2.extras.Json`  
**Flujo**:
1. Parsear JSON completo en memoria
2. Validar cada registro: campos requeridos (`transaction_id`, `customer_id`, `amount`, `timestamp`, `status`), tipos y rangos
3. Inserción masiva en `staging.transacciones_raw` como JSONB
4. El SP orquestador promueve/valida el staging post-carga

**Capacidades JSONB**:
```sql
SELECT raw_json->>'channel' AS canal,
       SUM((raw_json->>'net_amount')::numeric) AS total
FROM staging.transacciones_raw
WHERE processed = FALSE GROUP BY 1;
```

**Tabla**: `staging.transacciones_raw` con índice GIN en `raw_json`

### Escenario 3 — Datos Históricos Excel (Multi-Hoja)

**Método**: `pd.ExcelFile` + `openpyxl` + `execute_values` por lotes  
**Flujo por hoja**:
1. Filtrar hojas de datos vs hojas de resumen
2. Renombrar columnas (español → snake_case)
3. 9 pasos de limpieza: fechas, tipos mixtos, negativos, SKU vacío, importe_neto calculado
4. Consolidar con `pd.concat`, deduplicar por clave natural
5. Cargar en lotes de `ETL_BATCH_SIZE` con `ON CONFLICT DO UPDATE`

**Hojas procesadas**: `2023_CDMX`, `2023_Jalisco`, `2023_Nuevo_León`, `2024_CDMX`, `2024_Jalisco`, `2024_Nuevo_León`

**Tabla**: `public.ventas_historicas` con UNIQUE por (año, mes, región, canal, SKU, cliente)

### Escenario 4 — API REST: Tipos de Cambio Diarios

**Método**: `requests` + `tenacity` + UPSERT  
**Flujo**:
1. Verificar API key (Open Exchange Rates) → fallback a datos simulados deterministas
2. Retry exponencial: 3 intentos, 2s→4s→8s (solo para `Timeout`/`ConnectionError`)
3. Transformar respuesta: filtrar tasas negativas y no-numéricas
4. UPSERT por `(fecha, base_currency, target_currency)`
5. Backfill de N días históricos (`--api-days` parámetro CLI)

**Tabla**: `public.tipos_cambio` con 15 pares de monedas por fecha

### SP Orquestador — `sp_ejecutar_etl_completo()`

Coordinador central en PL/pgSQL que:
- Registra el run en `etl.etl_runs` con snapshot de filas previas
- Ejecuta post-validaciones por escenario (registros huérfanos, rangos inválidos)
- Calcula delta de filas nuevas por tabla
- Maneja errores por bloque sin abortar escenarios posteriores
- Soporta `p_dry_run`, activación selectiva y `triggered_by`

```sql
CALL etl.sp_ejecutar_etl_completo(
    p_triggered_by => 'cron_daily',
    p_run_csv   => TRUE,
    p_run_json  => TRUE,
    p_run_excel => TRUE,
    p_run_api   => TRUE,
    p_dry_run   => FALSE
);
```

---

## Lab 9: Mantenimiento y Consolidación

### Change Data Capture (CDC)

**Campos de auditoría** (añadidos automáticamente por `cdc.install_cdc()`):
- `created_at TIMESTAMPTZ` — timestamp de inserción
- `updated_at TIMESTAMPTZ` — timestamp de última modificación
- `updated_by TEXT` — usuario de base de datos que realizó el cambio
- `row_version INT` — contador de versión para optimistic locking

**Triggers instalados**:
- `trg_aud_*` (BEFORE UPDATE): actualiza `updated_at`, `updated_by`, `row_version`
- `trg_cdc_*` (AFTER INSERT/UPDATE/DELETE): registra en `cdc.change_log`

**Optimización clave del CDC**: En UPDATE, usa comparación `hstore` para detectar SOLO las columnas que realmente cambiaron. Si ninguna columna relevante cambió, el trigger retorna `NEW` sin insertar en `change_log`.

```sql
-- Ver qué cambió en un producto específico
SELECT changed_at, diff_columns, old_values, new_values, changed_by
FROM cdc.change_log
WHERE table_name = 'productos_maestros' AND record_id = '42'
ORDER BY changed_at DESC;
```

**Tablas auditadas**: `productos_maestros`, `clientes_maestros`, `ventas_historicas`, `tipos_cambio`

### Exportación de Datos

**Tres formatos implementados** en `python/export/exporter.py`:

**CSV** (`export_csv`):
- Streaming por chunks para datasets grandes
- Soporte de compresión gzip transparente
- Delimitador configurable
- Checksum MD5 y SHA-256 post-escritura

**JSON / JSONL** (`export_json`):
- Modo array (`{"data": [...]}`) para consumo web
- Modo JSON Lines (un objeto por línea) para streaming
- Manejo especial de fechas y valores NULL

**Parquet** (`export_parquet`):
- Escritura columnar con PyArrow por Row Groups
- Compresión: `snappy` (velocidad) o `gzip` (tamaño)
- Preserva tipos de datos originales (DATE, NUMERIC, UUID)
- Compatible con Spark, DuckDB, Pandas, BigQuery

**SP de exportación** en PostgreSQL:
- `sp_export_csv()` — COPY TO nativo de PostgreSQL
- `sp_export_json()` — `json_agg(row_to_json(t))` + COPY
- `sp_export_parquet()` — registra job; Python hace la escritura binaria
- `sp_exportar_todo()` — ejecuta todos los datasets en los 3 formatos

Todos los jobs se registran en `exports.export_jobs` con métricas de duración, tamaño y checksum.

### Backups Automatizados

**Script principal**: `bash/backup_manager.sh`

**Tipos de backup**:

| Tipo | Método | Retención | Compresión | Contenido |
|---|---|---|---|---|
| `daily` | `pg_dump --format=custom` | 7 días | Level 6 | Schema + datos |
| `weekly` | `pg_dump --format=directory` | 30 días | Level 9 (gzip) | Schema + datos + globals |
| `schema_only` | `pg_dump --schema-only` | 365 días | gzip -9 | Solo DDL |

**Logging en base de datos**: cada operación registra en `backups.backup_history`:
- `backup_id` (UUID), tipo, método, base de datos
- Duración, tamaño del archivo, checksums MD5 y SHA-256
- Fecha de expiración calculada con política de retención
- Estado: `running` → `success` / `error`

**Uso con cron**:
```bash
# Backup diario a las 02:00
0 2 * * * /ruta/bash/backup_manager.sh daily >> /logs/backup.log 2>&1

# Backup semanal los domingos a las 01:00
0 1 * * 0 /ruta/bash/backup_manager.sh weekly >> /logs/backup.log 2>&1

# Limpieza de expirados cada lunes a las 03:00
0 3 * * 1 /ruta/bash/backup_manager.sh cleanup >> /logs/backup.log 2>&1
```

### Vistas de Integración

**`integration.v_cliente_360`**: Fusiona PG + MySQL FDW + Mongo FDW + cache ETL para la vista completa del cliente. Incluye `health_score` calculado cross-database.

**`integration.v_pipeline_health`**: Dashboard unificado: estado ETL + CDC últimas 24h + último backup + última exportación. Una fila, toda la salud del sistema.

**`integration.v_ventas_con_tc`**: Ventas históricas con conversión automática MXN→USD→EUR usando los tipos de cambio del Escenario 4.

**`integration.v_producto_changelog`**: Historial completo de cambios en productos usando CDC, con valores antes/después y responsable de cada cambio.

---

## Orquestación Completa — Ejecución

### Python (recomendado para automatización)

```bash
# Ejecutar todo el pipeline + exports + backup
python -m python.pipeline_integration

# Solo ETL + CDC check
python -m python.pipeline_integration --skip-export --skip-backup

# Solo exportaciones en Parquet
python -m python.pipeline_integration --skip-fdw --skip-etl --skip-cdc --skip-backup --formats parquet

# Exportaciones independientes
python -m python.export.exporter --format csv json parquet
```

### PostgreSQL (SPs)

```sql
-- ETL completo
CALL etl.sp_ejecutar_etl_completo();

-- Exportar todo
CALL exports.sp_exportar_todo('/tmp/exports');

-- Ver estado del sistema
SELECT * FROM integration.v_pipeline_health;
SELECT * FROM etl.v_etl_dashboard LIMIT 5;
SELECT * FROM backups.v_backup_stats;
SELECT * FROM cdc.v_activity_summary;
SELECT * FROM exports.v_export_dashboard LIMIT 10;
```

### Bash (backups)

```bash
bash/backup_manager.sh daily        # Backup diario
bash/backup_manager.sh weekly       # Backup semanal
bash/backup_manager.sh status       # Ver historial en DB
bash/backup_manager.sh cleanup      # Eliminar expirados
bash/backup_manager.sh verify <f>   # Verificar integridad
```

---

## Monitoreo de Alertas

Consultas recomendadas para alertas de sistemas:

```sql
-- ¿El último backup fue exitoso?
SELECT status, started_at, duration_sec
FROM backups.backup_history
ORDER BY started_at DESC LIMIT 1;

-- ¿Hay errores de CDC en las últimas 2 horas?
SELECT COUNT(*) FROM cdc.change_log
WHERE changed_at >= NOW() - INTERVAL '2 hours'
AND table_name IS NULL;   -- Indicaría error en trigger

-- ¿El ETL terminó sin errores hoy?
SELECT status, scenarios_err, error_summary
FROM etl.etl_runs
WHERE started_at::date = CURRENT_DATE
ORDER BY started_at DESC LIMIT 1;

-- Exports fallidos en 24h
SELECT job_name, export_format, error_message
FROM exports.export_jobs
WHERE status = 'error'
AND started_at >= NOW() - INTERVAL '24 hours';
```
