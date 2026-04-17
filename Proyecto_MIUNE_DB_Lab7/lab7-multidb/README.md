# Lab 7 — Multi-Database Integration 🗄️↔️🗄️↔️🗄️

**Semana 7 · Arquitectura Multi-Motor de Base de Datos**  
Stack: PostgreSQL 15 · MySQL 8 · MongoDB 7 · Docker · FDW

---

## 📁 Estructura del Repositorio

```
lab7-multidb/
├── docker-compose.yml                    # 3 BDs + UIs opcionales en red interna
│
├── postgres/
│   ├── init/
│   │   └── 01_pg_schema.sql             # Schema hub + datos semilla + tablas de cache
│   └── fdw/
│       ├── 01_install_fdw.sql           # Extensiones + schemas fdw_mysql/fdw_mongo
│       ├── 02_mysql_fdw.sql             # FDW real (Sección A) + simulado (Sección B)
│       └── 03_mongo_fdw.sql             # FDW real (Sección A) + simulado (Sección B)
│
├── mysql/
│   └── init/
│       └── 01_mysql_schema.sql          # CRM: clientes, campañas, tickets + usuario fdw_reader
│
├── mongo/
│   └── init/
│       └── 01_mongo_schema.js           # Eventos, sesiones, TTL index + usuario fdw_reader
│
├── queries/
│   └── 04_cross_db_queries.sql          # 3 queries federados cross-database
│
├── sync/
│   └── 05_sync_procedures.sql           # 3 stored procedures + sistema de logging
│
├── diagram/
│   └── architecture_diagram.html        # Diagrama interactivo de arquitectura
│
├── AI_USAGE_LAB7.md                     # Log de prompts y refinamientos de IA
└── README.md                            # Este archivo
```

---

## 🏗️ Arquitectura

```
┌─────────────────── docker network: multidb-net (172.28.0.0/16) ───────────────────┐
│                                                                                    │
│              ┌─────────────────────────────────┐                                  │
│              │      PostgreSQL 15  (HUB)        │                                  │
│              │      172.28.1.10 : 5432          │                                  │
│              │  ┌─────────────┐ ┌────────────┐  │                                  │
│              │  │ postgres_fdw│ │ mongo_fdw  │  │                                  │
│              │  └──────┬──────┘ └─────┬──────┘  │                                  │
│              │         │              │          │                                  │
│              └─────────┼──────────────┼──────────┘                                  │
│                        │              │                                             │
│          mysql_fdw     │              │   mongo_fdw                                 │
│      ┌─────────────────┘              └─────────────────┐                           │
│      ▼                                                  ▼                           │
│  ┌──────────────────────┐              ┌──────────────────────────┐                 │
│  │   MySQL 8   (CRM)    │              │  MongoDB 7  (Analytics)  │                 │
│  │   172.28.1.20:3306   │              │  172.28.1.30:27017       │                 │
│  │  customers·campaigns │              │  events·sessions         │                 │
│  │  support_tickets     │              │  product_views_hourly    │                 │
│  └──────────────────────┘              └──────────────────────────┘                 │
│                                                                                    │
│              ┌─────────────────────────────────┐                                  │
│              │    Sync Layer  (PL/pgSQL)        │                                  │
│              │  sync_customers_from_mysql       │                                  │
│              │  ingest_mongo_events             │                                  │
│              │  run_full_sync · sync_log        │                                  │
│              └─────────────────────────────────┘                                  │
└────────────────────────────────────────────────────────────────────────────────────┘
```

---

## 🚀 Instalación Rápida

```bash
# 1. Clonar / descomprimir el repositorio
cd lab7-multidb

# 2. Levantar los 3 contenedores de base de datos
docker compose up -d

# 3. Esperar a que todos estén healthy (~30 segundos para MySQL)
docker compose ps

# 4. Ejecutar scripts FDW en PostgreSQL (orden importa)
docker exec -it pg_hub psql -U pgadmin -d shopdb -f /fdw/01_install_fdw.sql
docker exec -it pg_hub psql -U pgadmin -d shopdb -f /fdw/02_mysql_fdw.sql
docker exec -it pg_hub psql -U pgadmin -d shopdb -f /fdw/03_mongo_fdw.sql

# 5. Crear el schema sync y los stored procedures
docker exec -it pg_hub psql -U pgadmin -d shopdb -f /sync/05_sync_procedures.sql

# 6. Ejecutar queries federados
docker exec -it pg_hub psql -U pgadmin -d shopdb -f /queries/04_cross_db_queries.sql
```

### Con UIs de administración (opcional)

```bash
docker compose --profile tools up -d
# pgAdmin → http://localhost:5050  (admin@shopmetrics.local / adminUI2024!)
# mongo-express → http://localhost:8081  (meadmin / mepass123)
```

---

## 🔌 Cadenas de Conexión

| Motor     | Host interno    | Puerto | Usuario      | Contraseña       | Base de datos  |
|-----------|-----------------|--------|--------------|------------------|----------------|
| PostgreSQL| `pg_hub`        | 5432   | `pgadmin`    | `pgSecret123!`   | `shopdb`       |
| MySQL     | `mysql_crm`     | 3306   | `crm_user`   | `crmSecret456!`  | `crm_db`       |
| MySQL FDW | `mysql_crm`     | 3306   | `fdw_reader` | `fdwRead2024!`   | `crm_db`       |
| MongoDB   | `mongo_events`  | 27017  | `mongoadmin` | `mongoSecret789!`| `analytics_db` |
| Mongo FDW | `mongo_events`  | 27017  | `fdw_reader` | `mongoFdw2024!`  | `analytics_db` |

---

## 📋 Inventario de Entregables

### 1. docker-compose.yml

| Servicio       | Imagen              | IP interna   | Notas                              |
|----------------|---------------------|--------------|------------------------------------|
| `postgres`     | postgres:15-alpine  | 172.28.1.10  | Hub FDW, logging, cache            |
| `mysql`        | mysql:8.0           | 172.28.1.20  | CRM, binlog habilitado             |
| `mongodb`      | mongo:7.0           | 172.28.1.30  | Analytics, TTL index               |
| `pgadmin`      | dpage/pgadmin4      | —            | Solo con `--profile tools`         |
| `mongo-express`| mongo-express       | —            | Solo con `--profile tools`         |

### 2. FDW Scripts (`postgres/fdw/`)

Cada script tiene **Sección A** (FDW real, requiere extensión compilada) y **Sección B** 
(simulación con tablas locales, funciona con imagen estándar).

| Archivo              | Propósito                                    |
|----------------------|----------------------------------------------|
| `01_install_fdw.sql` | Extensiones + schemas + rol `fdw_role`       |
| `02_mysql_fdw.sql`   | Server foráneo MySQL + tablas `fdw_mysql.*`  |
| `03_mongo_fdw.sql`   | Server foráneo MongoDB + tablas `fdw_mongo.*`|

### 3. Queries Federados (`queries/04_cross_db_queries.sql`)

| ID | Nombre                                    | Fuentes cruzadas               |
|----|-------------------------------------------|--------------------------------|
| Q1 | Vista 360° del Cliente                    | PG + MySQL + MongoDB           |
| Q2 | Análisis de Conversión de Campañas        | MySQL → MongoDB → PostgreSQL   |
| Q3 | Ranking Hot Products                      | MongoDB + PostgreSQL + MySQL   |

### 4. Stored Procedures (`sync/05_sync_procedures.sql`)

| Procedure / Función                 | Descripción                                      |
|-------------------------------------|--------------------------------------------------|
| `sync.begin_job()`                  | Registra inicio en `sync_log`, retorna `log_id`  |
| `sync.end_job()`                    | Marca éxito con métricas de filas                |
| `sync.log_error()`                  | Registra error o estado parcial                  |
| `sync.sync_customers_from_mysql()`  | Incremental/full, UPSERT, validación huérfanos   |
| `sync.ingest_mongo_events()`        | Deduplicación por `mongo_id`, limpieza TTL       |
| `sync.run_full_sync()`              | Orquestador: llama a ambos, continúa si uno falla|
| `sync.v_sync_summary`               | Vista: resumen de jobs de las últimas 24h        |
| `sync.v_recent_errors`              | Vista: errores y parciales de los últimos 7 días |

**Errores manejados específicamente:**
- `fdw_error` — motor externo caído o credenciales inválidas
- `data_exception` — tipos de datos incompatibles
- `not_null_violation` / `check_violation` — datos sucios
- `OTHERS` — catch-all con contexto SQLSTATE

---

## ⚙️ Configuración PostgreSQL Recomendada

```ini
# postgresql.conf para el contenedor hub
shared_preload_libraries = ''          # FDW no requiere preload
max_connections          = 200
work_mem                 = 64MB        # Para queries federados con sorts
log_statement            = ddl
log_min_duration_statement = 500       # Log queries > 500ms
```

---

## 🗒️ Notas de Implementación

### Por qué dos secciones (A y B) en los FDW

`mysql_fdw` y `mongo_fdw` no están incluidos en `postgres:15-alpine`. 
En producción se usaría una imagen con las extensiones compiladas (ej. `supabase/postgres`).
La Sección B permite ejecutar y probar todos los queries cross-db sin necesidad de compilar.

### Usuarios con permisos mínimos

Cada motor tiene un usuario `fdw_reader` con permisos `SELECT` únicamente. El usuario
de aplicación no tiene acceso al FDW directamente; todo pasa por PostgreSQL como hub.

### TTL en MongoDB

El campo `timestamp` en `events` tiene un TTL index de 90 días (`expireAfterSeconds: 7776000`).
La tabla `events_cache` en PostgreSQL tiene su propia política de expiración gestionada por
el procedure `ingest_mongo_events` (limpia filas > 24h en cada ejecución).
