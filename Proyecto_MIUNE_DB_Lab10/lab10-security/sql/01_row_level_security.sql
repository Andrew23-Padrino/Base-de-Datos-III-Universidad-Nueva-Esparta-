-- ============================================================
-- sql/01_row_level_security.sql
-- Row Level Security (RLS): políticas de acceso a nivel de fila
-- Tablas: public.ventas_historicas, public.clientes_maestros
-- ============================================================
-- RLS garantiza que incluso con acceso SELECT al schema,
-- cada usuario solo ve las filas que le corresponden.
-- Funciona a nivel de motor; bypassa la lógica de aplicación.
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- TABLA DE CONFIGURACIÓN DE TENANTS / REGIONES
-- Mapea usuarios de DB a regiones permitidas
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS security.region_access (
    access_id       SERIAL        PRIMARY KEY,
    db_username     VARCHAR(100)  NOT NULL,
    region          VARCHAR(100)  NOT NULL,
    granted_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    granted_by      TEXT          NOT NULL DEFAULT current_user,
    is_active       BOOLEAN       NOT NULL DEFAULT TRUE,
    UNIQUE (db_username, region)
);

-- Permisos de regiones por usuario
INSERT INTO security.region_access (db_username, region) VALUES
    ('ana_cdmx',   'CDMX'),
    ('ana_cdmx',   'Jalisco'),
    ('ana_jalisco','Jalisco'),
    ('ana_jalisco','Nuevo León'),
    ('ana_jalisco','Puebla'),
    ('app_api',    'CDMX'),       -- La API puede ver todas
    ('app_api',    'Jalisco'),
    ('app_api',    'Nuevo León'),
    ('app_api',    'Puebla'),
    ('app_api',    'Yucatán'),
    ('app_api',    'Querétaro'),
    ('app_api',    'Guanajuato'),
    ('app_api',    'Veracruz'),
    ('etl_process','CDMX'),       -- ETL escribe en todas
    ('etl_process','Jalisco'),
    ('etl_process','Nuevo León'),
    ('etl_process','Puebla'),
    ('etl_process','Yucatán'),
    ('etl_process','Querétaro'),
    ('etl_process','Guanajuato'),
    ('etl_process','Veracruz')
ON CONFLICT (db_username, region) DO NOTHING;

-- Función auxiliar: ¿El usuario actual puede ver esta región?
CREATE OR REPLACE FUNCTION security.user_can_access_region(p_region TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER AS $$
    SELECT EXISTS (
        SELECT 1
        FROM security.region_access ra
        WHERE ra.db_username = current_user
          AND ra.region      = p_region
          AND ra.is_active   = TRUE
    )
    -- Los superusuarios y admin_db siempre tienen acceso
    OR pg_has_role(current_user, 'admin_db', 'MEMBER')
    OR current_user = 'postgres';
$$;

-- Función auxiliar: ¿El usuario actual puede ver este cliente?
CREATE OR REPLACE FUNCTION security.user_can_access_customer(p_customer_id INT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.clientes_maestros cm
        JOIN security.region_access   ra
          ON ra.region       = cm.region
         AND ra.db_username  = current_user
         AND ra.is_active    = TRUE
        WHERE cm.cliente_id  = p_customer_id
    )
    OR pg_has_role(current_user, 'admin_db', 'MEMBER')
    OR current_user = 'postgres';
$$;

GRANT EXECUTE ON FUNCTION security.user_can_access_region    TO api_backend, manager_bi, etl_worker;
GRANT EXECUTE ON FUNCTION security.user_can_access_customer  TO api_backend, manager_bi, etl_worker;
GRANT SELECT  ON security.region_access TO api_backend, manager_bi, etl_worker, auditor;

-- ═════════════════════════════════════════════════════════════
--  RLS EN: public.ventas_historicas
--  Restricción: cada usuario solo ve ventas de SUS regiones
-- ═════════════════════════════════════════════════════════════

-- Activar RLS en la tabla
ALTER TABLE public.ventas_historicas ENABLE ROW LEVEL SECURITY;

-- admin_db y superusuarios bypassan RLS (comportamiento por defecto de PG)
ALTER TABLE public.ventas_historicas FORCE ROW LEVEL SECURITY;

-- ── Política SELECT: ver solo ventas de regiones autorizadas ──
DROP POLICY IF EXISTS rls_ventas_select ON public.ventas_historicas;
CREATE POLICY rls_ventas_select
    ON public.ventas_historicas
    FOR SELECT
    TO api_backend, manager_bi, readonly_public
    USING (
        security.user_can_access_region(region)
    );

COMMENT ON POLICY rls_ventas_select ON public.ventas_historicas IS
'Restringe SELECT a filas cuya región está en security.region_access
para el usuario actual. admin_db bypassa esta política.';

-- ── Política INSERT: el ETL puede insertar en cualquier región ─
DROP POLICY IF EXISTS rls_ventas_insert ON public.ventas_historicas;
CREATE POLICY rls_ventas_insert
    ON public.ventas_historicas
    FOR INSERT
    TO etl_worker
    WITH CHECK (TRUE);   -- El ETL inserta en todas las regiones

-- ── Política UPDATE: solo actualizar filas de su región ───────
DROP POLICY IF EXISTS rls_ventas_update ON public.ventas_historicas;
CREATE POLICY rls_ventas_update
    ON public.ventas_historicas
    FOR UPDATE
    TO api_backend, etl_worker
    USING (security.user_can_access_region(region))
    WITH CHECK (security.user_can_access_region(region));

-- ── Política DELETE: solo admin puede borrar ──────────────────
DROP POLICY IF EXISTS rls_ventas_delete ON public.ventas_historicas;
CREATE POLICY rls_ventas_delete
    ON public.ventas_historicas
    FOR DELETE
    TO api_backend
    USING (FALSE);   -- api_backend NUNCA puede borrar ventas


-- ═════════════════════════════════════════════════════════════
--  RLS EN: public.clientes_maestros
--  Restricción: usuarios ven clientes solo de SUS regiones
--  ADEMÁS: columnas sensibles (email, RFC) ocultas para manager_bi
-- ═════════════════════════════════════════════════════════════

ALTER TABLE public.clientes_maestros ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.clientes_maestros FORCE ROW LEVEL SECURITY;

-- ── Política SELECT para api_backend ─────────────────────────
DROP POLICY IF EXISTS rls_clientes_select_api ON public.clientes_maestros;
CREATE POLICY rls_clientes_select_api
    ON public.clientes_maestros
    FOR SELECT
    TO api_backend
    USING (
        security.user_can_access_region(region)
        AND activo = TRUE
    );

-- ── Política SELECT para manager_bi ──────────────────────────
DROP POLICY IF EXISTS rls_clientes_select_mgr ON public.clientes_maestros;
CREATE POLICY rls_clientes_select_mgr
    ON public.clientes_maestros
    FOR SELECT
    TO manager_bi
    USING (
        security.user_can_access_region(region)
        AND activo = TRUE
    );

-- ── Política INSERT: solo ETL puede insertar clientes ─────────
DROP POLICY IF EXISTS rls_clientes_insert ON public.clientes_maestros;
CREATE POLICY rls_clientes_insert
    ON public.clientes_maestros
    FOR INSERT
    TO etl_worker
    WITH CHECK (TRUE);

-- ── Política UPDATE: api_backend actualiza solo su región ─────
DROP POLICY IF EXISTS rls_clientes_update ON public.clientes_maestros;
CREATE POLICY rls_clientes_update
    ON public.clientes_maestros
    FOR UPDATE
    TO api_backend
    USING (security.user_can_access_region(region))
    WITH CHECK (security.user_can_access_region(region));

-- ── Política DELETE: nadie puede borrar clientes (soft delete) ─
DROP POLICY IF EXISTS rls_clientes_delete ON public.clientes_maestros;
CREATE POLICY rls_clientes_delete
    ON public.clientes_maestros
    FOR DELETE
    TO api_backend
    USING (FALSE);   -- Usar activo=FALSE en su lugar


-- ═════════════════════════════════════════════════════════════
--  VISTA SEGURA PARA manager_bi: columnas sensibles enmascaradas
--  Los managers ven nombre y región pero NO email, RFC ni teléfono
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE VIEW security.v_clientes_sin_pii AS
SELECT
    cliente_id,
    -- Nombre enmascarado: solo iniciales para manager_bi
    CASE
        WHEN pg_has_role(current_user, 'admin_db', 'MEMBER')
          OR pg_has_role(current_user, 'api_backend', 'MEMBER')
        THEN nombre_completo
        ELSE LEFT(nombre_completo, 1) || '*** ' ||
             SPLIT_PART(nombre_completo, ' ', 2)
    END                                         AS nombre_completo,
    -- Email parcialmente oculto
    CASE
        WHEN pg_has_role(current_user, 'admin_db', 'MEMBER')
          OR pg_has_role(current_user, 'api_backend', 'MEMBER')
        THEN email
        ELSE REGEXP_REPLACE(email, '(?<=^.{3}).+(?=@)', '***')
    END                                         AS email,
    -- RFC: solo primeros 4 chars para managers
    CASE
        WHEN pg_has_role(current_user, 'admin_db', 'MEMBER')
          OR pg_has_role(current_user, 'api_backend', 'MEMBER')
        THEN rfc
        ELSE LEFT(COALESCE(rfc, ''), 4) || '***'
    END                                         AS rfc,
    -- Teléfono: siempre oculto para manager_bi
    CASE
        WHEN pg_has_role(current_user, 'admin_db', 'MEMBER')
          OR pg_has_role(current_user, 'api_backend', 'MEMBER')
        THEN telefono
        ELSE '***'
    END                                         AS telefono,
    tipo_persona,
    segmento,
    region,
    ciudad,
    estado,
    fecha_alta,
    activo
FROM public.clientes_maestros;

GRANT SELECT ON security.v_clientes_sin_pii TO manager_bi, api_backend, auditor;

COMMENT ON VIEW security.v_clientes_sin_pii IS
'Vista de clientes con datos PII enmascarados para roles que no son admin/api.
RLS de la tabla base sigue aplicándose: manager_bi solo ve su región.';


-- ─────────────────────────────────────────────────────────────
-- VERIFICACIÓN: Consultas de prueba para validar RLS
-- ─────────────────────────────────────────────────────────────
-- (Ejecutar como cada usuario para verificar el aislamiento)

-- Como ana_cdmx: debería ver solo CDMX y Jalisco
-- SET SESSION AUTHORIZATION ana_cdmx;
-- SELECT DISTINCT region FROM ventas_historicas;
-- → Solo: CDMX, Jalisco

-- Como ana_jalisco: debería ver solo Jalisco, Nuevo León, Puebla
-- SET SESSION AUTHORIZATION ana_jalisco;
-- SELECT DISTINCT region FROM ventas_historicas;
-- → Solo: Jalisco, Nuevo León, Puebla

-- Como app_api: debería ver todas las regiones
-- SET SESSION AUTHORIZATION app_api;
-- SELECT COUNT(*), region FROM ventas_historicas GROUP BY region;

-- Como sec_auditor: no puede ver ventas (no tiene privilegio)
-- SET SESSION AUTHORIZATION sec_auditor;
-- SELECT * FROM ventas_historicas; -- ERROR: permission denied
