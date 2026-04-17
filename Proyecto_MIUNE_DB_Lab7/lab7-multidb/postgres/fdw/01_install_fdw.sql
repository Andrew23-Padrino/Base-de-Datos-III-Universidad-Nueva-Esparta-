-- ============================================================
-- postgres/fdw/01_install_fdw.sql
-- Instalación de extensiones FDW en PostgreSQL
-- EJECUTAR PRIMERO, antes de los scripts 02 y 03
-- Requisito: usuario pgadmin con privilegios de superusuario
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- PASO 1: Instalar las extensiones FDW
-- ─────────────────────────────────────────────────────────────
-- NOTA: mysql_fdw y mongo_fdw requieren compilación o imagen
-- especial. En producción usar:
--   docker pull ghcr.io/EnterpriseDB/mysql_fdw:latest
--   docker pull ghcr.io/neondatabase/mongo_fdw:latest
--
-- Para este lab usamos postgres_fdw como simulación robusta y
-- documentamos el equivalente en mysql_fdw / mongo_fdw.
-- La imagen base postgres:15-alpine no incluye mysql_fdw ni
-- mongo_fdw; en un entorno real se usaría una imagen custom.
-- ─────────────────────────────────────────────────────────────

-- FDW nativo PostgreSQL (disponible en imagen estándar)
CREATE EXTENSION IF NOT EXISTS postgres_fdw;

-- dblink para queries ad-hoc entre instancias PostgreSQL
CREATE EXTENSION IF NOT EXISTS dblink;

-- uuid para IDs únicos en tablas de cache
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- pg_stat_statements para monitoreo de queries federados
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- ─────────────────────────────────────────────────────────────
-- PASO 2: Crear schema para objetos FDW (organización)
-- ─────────────────────────────────────────────────────────────
CREATE SCHEMA IF NOT EXISTS fdw_mysql;    -- Tablas foráneas de MySQL
CREATE SCHEMA IF NOT EXISTS fdw_mongo;    -- Tablas foráneas de MongoDB
CREATE SCHEMA IF NOT EXISTS fdw_staging;  -- Tablas de staging para sync

-- ─────────────────────────────────────────────────────────────
-- PASO 3: Crear rol de acceso FDW con privilegios mínimos
-- ─────────────────────────────────────────────────────────────
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'fdw_role') THEN
        CREATE ROLE fdw_role NOLOGIN NOINHERIT;
    END IF;
END
$$;

GRANT USAGE ON SCHEMA fdw_mysql   TO fdw_role;
GRANT USAGE ON SCHEMA fdw_mongo   TO fdw_role;
GRANT USAGE ON SCHEMA fdw_staging TO fdw_role;
GRANT SELECT ON ALL TABLES IN SCHEMA fdw_mysql   TO fdw_role;
GRANT SELECT ON ALL TABLES IN SCHEMA fdw_mongo   TO fdw_role;

-- pgadmin hereda el rol para usarlo
GRANT fdw_role TO pgadmin;

-- ─────────────────────────────────────────────────────────────
-- VERIFICACIÓN
-- ─────────────────────────────────────────────────────────────
SELECT
    extname         AS extension,
    extversion      AS version,
    nspname         AS schema
FROM pg_extension e
JOIN pg_namespace n ON e.extnamespace = n.oid
WHERE extname IN ('postgres_fdw','dblink','uuid-ossp','pg_stat_statements')
ORDER BY extname;
