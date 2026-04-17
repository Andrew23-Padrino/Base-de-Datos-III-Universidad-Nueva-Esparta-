-- ============================================================
-- sql/00_roles_and_users.sql
-- Sistema de Roles — Principio de Mínimo Privilegio
-- Roles: admin_db, api_backend, manager_bi, auditor, etl_worker
-- ============================================================
-- IMPORTANTE: Ejecutar como superusuario (pgadmin / postgres)
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- PASO 0: Extensiones requeridas
-- ─────────────────────────────────────────────────────────────
CREATE EXTENSION IF NOT EXISTS pgcrypto;      -- Encriptación
CREATE EXTENSION IF NOT EXISTS pg_stat_statements; -- Monitoreo de queries
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- ─────────────────────────────────────────────────────────────
-- PASO 1: REVOCAR privilegios por defecto del schema public
-- Nadie hereda acceso sin ser asignado explícitamente
-- ─────────────────────────────────────────────────────────────
REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON DATABASE shopdb FROM PUBLIC;

-- ─────────────────────────────────────────────────────────────
-- PASO 2: DEFINIR ROLES BASE (sin LOGIN — son grupos de permisos)
-- ─────────────────────────────────────────────────────────────

-- ── ROLE: admin_db ────────────────────────────────────────────
-- Acceso total a todos los schemas y tablas
-- Nunca debe usarse en aplicaciones; solo DBA/mantenimiento
DROP ROLE IF EXISTS admin_db;
CREATE ROLE admin_db
    NOLOGIN
    NOINHERIT
    CREATEROLE          -- Puede crear otros roles
    VALID UNTIL 'infinity';

COMMENT ON ROLE admin_db IS
'Administrador de base de datos. Acceso total. NUNCA usar en apps.
Asignar solo a usuarios DBA con contraseñas fuertes y MFA.';

-- ── ROLE: api_backend ─────────────────────────────────────────
-- Rol de la aplicación web/API: SELECT + DML solo en tablas de negocio
-- NO puede: CREATE/DROP, acceder a tablas de auditoría, ver datos de otros tenants (RLS)
DROP ROLE IF EXISTS api_backend;
CREATE ROLE api_backend
    NOLOGIN
    NOINHERIT
    CONNECTION LIMIT -1;

COMMENT ON ROLE api_backend IS
'Backend de la aplicación. Solo DML en tablas de negocio.
RLS activo: ve datos solo del tenant/región asignado.
No puede acceder a tablas de auditoría ni schemas de sistema.';

-- ── ROLE: manager_bi ──────────────────────────────────────────
-- Analistas de negocio: solo SELECT, con RLS activo
-- Puede leer vistas analíticas; no puede modificar datos
DROP ROLE IF EXISTS manager_bi;
CREATE ROLE manager_bi
    NOLOGIN
    NOINHERIT;

COMMENT ON ROLE manager_bi IS
'Manager / BI: solo SELECT en vistas y tablas de negocio.
RLS activo por región. No puede ver datos de otras regiones ni auditoría.';

-- ── ROLE: auditor ─────────────────────────────────────────────
-- Acceso de solo lectura a tablas de auditoría y logs
-- NO puede modificar nada; NO tiene acceso a datos de negocio
DROP ROLE IF EXISTS auditor;
CREATE ROLE auditor
    NOLOGIN
    NOINHERIT;

COMMENT ON ROLE auditor IS
'Auditor de seguridad: SELECT en cdc.change_log, security.audit_log,
etl.etl_runs, backups.backup_history. Sin acceso a datos de negocio.';

-- ── ROLE: etl_worker ──────────────────────────────────────────
-- Proceso ETL automatizado: INSERT/UPDATE en tablas de destino
-- SELECT en staging; no puede leer tablas de negocio sensibles
DROP ROLE IF EXISTS etl_worker;
CREATE ROLE etl_worker
    NOLOGIN
    NOINHERIT;

COMMENT ON ROLE etl_worker IS
'Worker del pipeline ETL. INSERT/UPDATE en tablas destino.
SELECT en staging. Sin acceso a datos sensibles ni a otras regiones.';

-- ── ROLE: readonly_public ─────────────────────────────────────
-- Rol para endpoints de solo lectura (APIs públicas)
-- Acceso solo a vistas públicas, no a tablas base
DROP ROLE IF EXISTS readonly_public;
CREATE ROLE readonly_public
    NOLOGIN
    NOINHERIT;

COMMENT ON ROLE readonly_public IS
'Solo lectura de vistas públicas (catálogo de productos, tipos de cambio).
Sin acceso a datos de clientes, órdenes ni auditoría.';

-- ─────────────────────────────────────────────────────────────
-- PASO 3: SCHEMA de seguridad centralizado
-- ─────────────────────────────────────────────────────────────
CREATE SCHEMA IF NOT EXISTS security;

-- ─────────────────────────────────────────────────────────────
-- PASO 4: ASIGNAR PRIVILEGIOS POR ROL Y SCHEMA
-- Principio de mínimo privilegio: solo lo necesario
-- ─────────────────────────────────────────────────────────────

-- ── admin_db: acceso total ────────────────────────────────────
GRANT ALL ON SCHEMA public, etl, staging, cdc, exports, backups, security TO admin_db;
GRANT ALL ON ALL TABLES    IN SCHEMA public, etl, staging, cdc, exports, backups TO admin_db;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public, etl, staging, cdc, exports, backups TO admin_db;
GRANT ALL ON ALL FUNCTIONS IN SCHEMA public, etl, staging, cdc, exports, backups TO admin_db;
ALTER DEFAULT PRIVILEGES GRANT ALL ON TABLES    TO admin_db;
ALTER DEFAULT PRIVILEGES GRANT ALL ON SEQUENCES TO admin_db;

-- ── api_backend: DML en tablas de negocio ─────────────────────
GRANT USAGE ON SCHEMA public TO api_backend;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
    public.productos_maestros,
    public.clientes_maestros,
    public.ventas_historicas,
    public.tipos_cambio,
    public.orders,
    public.order_items
TO api_backend;
-- FK sequences
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO api_backend;
-- PROHIBIDO: acceso a staging, cdc, backups, security, etl
-- PROHIBIDO: TRUNCATE, DROP, CREATE

-- ── manager_bi: solo SELECT en vistas analíticas ──────────────
GRANT USAGE ON SCHEMA public TO manager_bi;
GRANT SELECT ON TABLE
    public.productos_maestros,
    public.ventas_historicas,
    public.tipos_cambio
TO manager_bi;
-- Acceso a vistas de integración (sin datos sensibles)
GRANT USAGE ON SCHEMA integration TO manager_bi;
GRANT SELECT ON ALL TABLES IN SCHEMA integration TO manager_bi;

-- ── auditor: solo lectura de logs de auditoría ────────────────
GRANT USAGE ON SCHEMA cdc, etl, backups, exports, security TO auditor;
GRANT SELECT ON ALL TABLES IN SCHEMA cdc        TO auditor;
GRANT SELECT ON ALL TABLES IN SCHEMA etl        TO auditor;
GRANT SELECT ON ALL TABLES IN SCHEMA backups    TO auditor;
GRANT SELECT ON ALL TABLES IN SCHEMA exports    TO auditor;
GRANT SELECT ON ALL TABLES IN SCHEMA security   TO auditor;
-- PROHIBIDO: acceso a public (datos de negocio)

-- ── etl_worker: INSERT/UPDATE en tablas ETL destino ───────────
GRANT USAGE ON SCHEMA public, staging, etl TO etl_worker;
GRANT SELECT, INSERT, UPDATE ON TABLE
    public.productos_maestros,
    public.clientes_maestros,
    public.ventas_historicas,
    public.tipos_cambio
TO etl_worker;
GRANT ALL ON TABLE staging.transacciones_raw    TO etl_worker;
GRANT ALL ON TABLE etl.etl_runs                 TO etl_worker;
GRANT ALL ON TABLE etl.etl_step_log             TO etl_worker;
GRANT ALL ON TABLE etl.rejected_rows            TO etl_worker;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public, staging, etl TO etl_worker;
-- PROHIBIDO: DELETE en tablas de negocio, acceso a cdc/security

-- ── readonly_public: solo vistas públicas ─────────────────────
GRANT USAGE ON SCHEMA public TO readonly_public;
GRANT SELECT ON TABLE
    public.productos_maestros,
    public.tipos_cambio
TO readonly_public;

-- ─────────────────────────────────────────────────────────────
-- PASO 5: CREAR USUARIOS REALES con LOGIN
-- Contraseñas encriptadas con SCRAM-SHA-256
-- ─────────────────────────────────────────────────────────────

-- Usuario DBA
DROP USER IF EXISTS dba_admin;
CREATE USER dba_admin
    LOGIN
    PASSWORD 'Adm!nS3cur3_2026#'
    CONNECTION LIMIT 5
    VALID UNTIL '2027-01-01';
GRANT admin_db TO dba_admin;

-- Usuario de aplicación web
DROP USER IF EXISTS app_api;
CREATE USER app_api
    LOGIN
    PASSWORD 'Api@B4ck3nd_Pr0d!'
    CONNECTION LIMIT 50
    VALID UNTIL 'infinity';
GRANT api_backend TO app_api;

-- Analista de negocio región CDMX
DROP USER IF EXISTS ana_cdmx;
CREATE USER ana_cdmx
    LOGIN
    PASSWORD 'Mngr#2026_CDMX$'
    CONNECTION LIMIT 10;
GRANT manager_bi TO ana_cdmx;

-- Analista de negocio región Jalisco
DROP USER IF EXISTS ana_jalisco;
CREATE USER ana_jalisco
    LOGIN
    PASSWORD 'Mngr#2026_JAL$'
    CONNECTION LIMIT 10;
GRANT manager_bi TO ana_jalisco;

-- Auditor de seguridad
DROP USER IF EXISTS sec_auditor;
CREATE USER sec_auditor
    LOGIN
    PASSWORD 'Aud!t0r_S3c_2026#'
    CONNECTION LIMIT 3;
GRANT auditor TO sec_auditor;

-- Worker ETL (proceso automático)
DROP USER IF EXISTS etl_process;
CREATE USER etl_process
    LOGIN
    PASSWORD 'ETL_W0rk3r_Pr0c!'
    CONNECTION LIMIT 20;
GRANT etl_worker TO etl_process;

-- API pública (lectura del catálogo)
DROP USER IF EXISTS public_api;
CREATE USER public_api
    LOGIN
    PASSWORD 'Publ!c_R34d_0nly#'
    CONNECTION LIMIT 100;
GRANT readonly_public TO public_api;

-- ─────────────────────────────────────────────────────────────
-- PASO 6: METADATOS DE USUARIOS EN TABLA DE SEGURIDAD
-- Para auditoría y gestión de accesos
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS security.db_users (
    user_id         SERIAL        PRIMARY KEY,
    db_username     VARCHAR(100)  UNIQUE NOT NULL,
    role_assigned   VARCHAR(100)  NOT NULL,
    full_name       VARCHAR(200),
    email           VARCHAR(200),
    department      VARCHAR(100),
    region_access   TEXT[],        -- NULL = todas las regiones
    purpose         TEXT,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    expires_at      DATE,
    is_active       BOOLEAN       NOT NULL DEFAULT TRUE,
    last_activity   TIMESTAMPTZ,
    notes           TEXT
);

INSERT INTO security.db_users
    (db_username, role_assigned, full_name, email, department, region_access, purpose)
VALUES
    ('dba_admin',    'admin_db',       'DBA Principal',           'dba@empresa.mx',       'TI',       NULL,                        'Administración y mantenimiento de BD'),
    ('app_api',      'api_backend',    'API Backend (Sistema)',   'devops@empresa.mx',    'TI',       NULL,                        'Conexión de la aplicación web al backend'),
    ('ana_cdmx',     'manager_bi',     'Analista BI - CDMX',     'ana.cdmx@empresa.mx',  'Ventas',   ARRAY['CDMX','Jalisco'],     'Análisis de ventas regionales'),
    ('ana_jalisco',  'manager_bi',     'Analista BI - Jalisco',  'ana.jal@empresa.mx',   'Ventas',   ARRAY['Jalisco','Puebla'],   'Reportes de zona occidente'),
    ('sec_auditor',  'auditor',        'Auditor de Seguridad',   'audit@empresa.mx',     'Legal',    NULL,                        'Revisión de logs y cumplimiento normativo'),
    ('etl_process',  'etl_worker',     'ETL Pipeline (Sistema)', 'infra@empresa.mx',     'TI',       NULL,                        'Carga automatizada de datos'),
    ('public_api',   'readonly_public','API Catálogo Público',   'api@empresa.mx',       'TI',       NULL,                        'Lectura del catálogo de productos')
ON CONFLICT (db_username) DO UPDATE SET role_assigned = EXCLUDED.role_assigned;

-- ─────────────────────────────────────────────────────────────
-- PASO 7: FUNCIÓN DE CONTEXTO DE SESIÓN
-- Permite que RLS y auditoría sepan qué usuario y región está activo
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION security.set_session_context(
    p_username TEXT,
    p_region   TEXT DEFAULT NULL,
    p_app_name TEXT DEFAULT 'unknown'
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER AS $$
BEGIN
    PERFORM set_config('app.current_user',   p_username, FALSE);
    PERFORM set_config('app.current_region', COALESCE(p_region, ''), FALSE);
    PERFORM set_config('app.app_name',       p_app_name, FALSE);
    PERFORM set_config('app.session_start',  NOW()::TEXT, FALSE);
END;
$$;

GRANT EXECUTE ON FUNCTION security.set_session_context TO api_backend, manager_bi, etl_worker;

-- ─────────────────────────────────────────────────────────────
-- PASO 8: VISTA DE AUDITORÍA DE PERMISOS (para el auditor)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW security.v_role_privileges AS
SELECT
    grantee,
    table_schema,
    table_name,
    string_agg(privilege_type, ', ' ORDER BY privilege_type) AS privileges,
    is_grantable
FROM information_schema.role_table_grants
WHERE grantee NOT IN ('PUBLIC', 'postgres')
  AND table_schema NOT IN ('pg_catalog', 'information_schema')
GROUP BY grantee, table_schema, table_name, is_grantable
ORDER BY grantee, table_schema, table_name;

COMMENT ON VIEW security.v_role_privileges IS
'Mapa completo de privilegios por rol. Solo accesible por auditor y admin_db.';

GRANT SELECT ON security.v_role_privileges TO auditor, admin_db;
