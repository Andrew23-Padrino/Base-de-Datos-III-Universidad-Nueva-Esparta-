# README_FASE3.md — Lab 9: Proyecto Fase 3 Consolidada

**Semana 9 · Integración de Labs 7 + 8 + Mantenimiento Avanzado**  
Stack: Python 3.12 · PostgreSQL 15 · PyArrow · Bash · Docker

---

## 📁 Estructura del Proyecto

```
lab9-fase3/
│
├── sql/
│   ├── 00_cdc_schema.sql          # CDC: campos auditoría + triggers genéricos
│   ├── 01_export_procedures.sql   # SPs: CSV, JSON, Parquet + sp_exportar_todo()
│   ├── 02_backup_log_schema.sql   # Schema de logging de backups
│   └── 03_integration_views.sql   # Vistas: cliente 360°, pipeline health, CDC log
│
├── python/
│   ├── pipeline_integration.py    # Orquestador Python: FDW + ETL + CDC + Export
│   ├── export/
│   │   └── exporter.py            # Exportadores: CSV streaming, JSONL, Parquet Arrow
│   └── utils/ (heredado Lab 8)
│
├── bash/
│   └── backup_manager.sh          # Backups daily/weekly + logging DB + cleanup
│
├── exports/                       # Directorio de salida (auto-creado)
│   ├── csv/
│   ├── json/
│   └── parquet/
│
├── docs/
│   └── ETL_FLOW.md                # Documentación completa del flujo ETL
│
├── AI_USAGE_FASE3.md              # Log de prompts y refinamientos IA
└── README_FASE3.md                # Este archivo
```

---

## 🚀 Instalación

```bash
# Prerrequisito: Labs 7 y 8 instalados (docker-compose up -d, schemas ejecutados)
cd lab9-fase3

# Instalar dependencias Python adicionales
pip install pyarrow fastparquet

# Ejecutar schemas de la Fase 3 (en orden)
psql -d shopdb -f sql/00_cdc_schema.sql
psql -d shopdb -f sql/01_export_procedures.sql
psql -d shopdb -f sql/02_backup_log_schema.sql
psql -d shopdb -f sql/03_integration_views.sql
```

---

## 🏗️ Componentes de la Fase 3

### 1. Change Data Capture (CDC) — `sql/00_cdc_schema.sql`

Auditoría automática de cambios con captura inteligente:

```sql
-- Instalar CDC en una tabla
CALL cdc.install_cdc('public', 'productos_maestros', 'producto_id');

-- Consultar cambios de un registro
SELECT * FROM cdc.v_recent_changes
WHERE full_table = 'public.productos_maestros' LIMIT 10;

-- Columnas más frecuentemente modificadas (7 días)
SELECT * FROM cdc.v_hot_columns;
```

**Características clave:**
- Campos de auditoría: `created_at`, `updated_at`, `updated_by`, `row_version`
- Captura solo columnas que realmente cambian en UPDATE (usando `hstore` diff)
- Nunca aborta la transacción principal (EXCEPTION handler robusto)
- Excluye columnas ETL (`etl_loaded_at`, `etl_updated_at`) del log de cambios

### 2. Exportación — `sql/01_export_procedures.sql` + `python/export/exporter.py`

**SPs PostgreSQL:**
```sql
-- CSV nativo (COPY TO)
CALL exports.sp_export_csv(
    'SELECT * FROM productos_maestros WHERE activo = TRUE',
    '/tmp/productos.csv',
    'export_job_name'
);

-- JSON array pretty-printed
CALL exports.sp_export_json(
    'SELECT sku, nombre, precio_lista FROM productos_maestros',
    '/tmp/catalogo.json',
    'catalogo_export',
    TRUE  -- pretty
);

-- Registrar job Parquet (Python hace la escritura)
CALL exports.sp_export_parquet(
    'SELECT * FROM ventas_historicas',
    '/tmp/ventas.parquet',
    'ventas_export',
    'snappy'
);

-- Exportar todo en los 3 formatos
CALL exports.sp_exportar_todo('/tmp/exports', ARRAY['csv','json','parquet']);
```

**Python (streaming, sin límite de memoria):**
```bash
# Todos los exports del catálogo
python -m python.export.exporter

# Solo Parquet
python -m python.export.exporter --format parquet

# Exportaciones específicas
python -m python.export.exporter --keys ventas_parquet cdc_parquet_gz
```

**Comparación de formatos** (1 000 filas de prueba):

| Formato | Tamaño | Velocidad | Compatibilidad |
|---|---|---|---|
| CSV | 100% (baseline) | Muy rápida | Universal |
| JSONL | 265% | Rápida | Web/APIs |
| Parquet (snappy) | 55% | Rápida lectura | Analytics (Spark, DuckDB) |

### 3. Backups Automatizados — `bash/backup_manager.sh`

```bash
# Backup diario (retención 7 días, formato custom)
bash/backup_manager.sh daily

# Backup semanal (retención 30 días, formato directory + globals)
bash/backup_manager.sh weekly

# Schema DDL only (retención 365 días)
bash/backup_manager.sh schema_only

# Verificar integridad de un archivo
bash/backup_manager.sh verify /backups/daily/shopdb_daily_20260412.dump

# Eliminar expirados
bash/backup_manager.sh cleanup

# Ver historial desde PostgreSQL
bash/backup_manager.sh status
```

**Logging en DB:**
```sql
SELECT * FROM backups.v_backup_dashboard LIMIT 10;
SELECT * FROM backups.v_backup_stats;
```

**Crontab recomendado:**
```
0 2 * * *   /proyecto/bash/backup_manager.sh daily   >> /logs/backup.log 2>&1
0 1 * * 0   /proyecto/bash/backup_manager.sh weekly  >> /logs/backup.log 2>&1
0 3 * * 1   /proyecto/bash/backup_manager.sh cleanup >> /logs/backup.log 2>&1
```

### 4. Vistas de Integración — `sql/03_integration_views.sql`

```sql
-- Dashboard de salud del sistema completo
SELECT * FROM integration.v_pipeline_health;

-- Vista 360° del cliente (PG + MySQL FDW + Mongo FDW)
SELECT * FROM integration.v_cliente_360 ORDER BY lifetime_value_mxn DESC LIMIT 10;

-- Ventas con conversión automática MXN→USD→EUR
SELECT * FROM integration.v_ventas_con_tc WHERE fecha_venta >= '2024-01-01' LIMIT 20;

-- Historial de cambios en productos (CDC)
SELECT * FROM integration.v_producto_changelog
WHERE sku = 'SKU-00001' ORDER BY changed_at DESC;
```

### 5. Orquestador Python — `python/pipeline_integration.py`

```bash
# Ejecución completa: FDW check + ETL + CDC + Exports + Backup
python -m python.pipeline_integration

# Solo verificar conectividad FDW
python -m python.pipeline_integration --skip-etl --skip-cdc --skip-export --skip-backup

# Exports + backup semanal
python -m python.pipeline_integration --skip-fdw --skip-etl --skip-cdc \
    --formats csv parquet --backup-type weekly
```

---

## 📊 Dashboard de Monitoreo

```sql
-- Estado completo del sistema (1 consulta)
SELECT * FROM integration.v_pipeline_health;

-- Últimas 5 ejecuciones ETL
SELECT run_name, status, duration_sec, scenarios_ok, total_rows_out
FROM etl.v_etl_dashboard LIMIT 5;

-- Actividad CDC en 24h
SELECT * FROM cdc.v_activity_summary;

-- Exportaciones recientes
SELECT * FROM exports.v_export_dashboard LIMIT 10;

-- Historial de backups
SELECT * FROM backups.v_backup_dashboard LIMIT 10;

-- Columnas con más cambios (7 días)
SELECT * FROM cdc.v_hot_columns LIMIT 10;
```

---

## ✅ Checklist de Entregables

| Componente | Archivo | Estado |
|---|---|---|
| CDC schema + triggers | `sql/00_cdc_schema.sql` | ✅ |
| SP exportación CSV | `sql/01_export_procedures.sql` | ✅ |
| SP exportación JSON | `sql/01_export_procedures.sql` | ✅ |
| SP exportación Parquet | `sql/01_export_procedures.sql` | ✅ |
| SP maestro `sp_exportar_todo` | `sql/01_export_procedures.sql` | ✅ |
| Logging de backups en DB | `sql/02_backup_log_schema.sql` | ✅ |
| Vistas de integración | `sql/03_integration_views.sql` | ✅ |
| Python exporter CSV streaming | `python/export/exporter.py` | ✅ |
| Python exporter JSON/JSONL | `python/export/exporter.py` | ✅ |
| Python exporter Parquet (PyArrow) | `python/export/exporter.py` | ✅ |
| Backup diario bash | `bash/backup_manager.sh` | ✅ |
| Backup semanal bash | `bash/backup_manager.sh` | ✅ |
| Integración FDW Lab 7 | `python/pipeline_integration.py` | ✅ |
| Integración ETL Lab 8 | `python/pipeline_integration.py` | ✅ |
| Diagrama arquitectura v3 | (inline en chat) | ✅ |
| Documentación ETL Flow | `docs/ETL_FLOW.md` | ✅ |
| AI Usage Log | `AI_USAGE_FASE3.md` | ✅ |
