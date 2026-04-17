-- ============================================================
-- sql/04_security_hardening.sql
-- Endurecimiento adicional: password policies, connection limits,
-- monitoreo de seguridad y vistas de estado del sistema
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- TABLA: Intentos de acceso fallidos (login failure tracking)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS security.access_log (
    log_id          BIGSERIAL     PRIMARY KEY,
    event_type      VARCHAR(30)   NOT NULL CHECK (event_type IN (
                        'LOGIN_SUCCESS','LOGIN_FAILURE','PERMISSION_DENIED',
                        'PRIVILEGE_ESCALATION','POLICY_VIOLATION','SESSION_TIMEOUT'
                    )),
    db_username     VARCHAR(100),
    client_ip       INET,
    client_host     TEXT,
    session_pid     INT,
    event_time      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    db_name         TEXT          DEFAULT current_database(),
    application     TEXT,
    error_code      TEXT,
    error_message   TEXT,
    extra_context   JSONB         DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_access_log_time    ON security.access_log (event_time DESC);
CREATE INDEX IF NOT EXISTS idx_access_log_user    ON security.access_log (db_username, event_time DESC);
CREATE INDEX IF NOT EXISTS idx_access_log_event   ON security.access_log (event_type, event_time DESC);
CREATE INDEX IF NOT EXISTS idx_access_log_ip      ON security.access_log (client_ip, event_time DESC);

GRANT INSERT ON security.access_log TO api_backend, manager_bi, etl_worker, PUBLIC;
GRANT SELECT ON security.access_log TO auditor, admin_db;

COMMENT ON TABLE security.access_log IS
'Registro de eventos de acceso: logins exitosos/fallidos, errores de permisos.
Alimentado por la aplicación y por triggers de error de PG.';

-- ─────────────────────────────────────────────────────────────
-- FUNCIÓN: Registrar evento de acceso (llamada desde la app)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION security.fn_log_access_event(
    p_event_type    TEXT,
    p_username      TEXT   DEFAULT NULL,
    p_client_ip     TEXT   DEFAULT NULL,
    p_error_msg     TEXT   DEFAULT NULL,
    p_context       JSONB  DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER AS $$
BEGIN
    INSERT INTO security.access_log (
        event_type, db_username, client_ip, session_pid,
        application, error_message, extra_context
    ) VALUES (
        p_event_type,
        COALESCE(p_username, current_user),
        p_client_ip::INET,
        pg_backend_pid(),
        current_setting('application_name', TRUE),
        p_error_msg,
        COALESCE(p_context, '{}'::jsonb)
    );
END;
$$;

GRANT EXECUTE ON FUNCTION security.fn_log_access_event TO PUBLIC;

-- ─────────────────────────────────────────────────────────────
-- POLÍTICAS DE CONTRASEÑA (enforced via constraints de rol)
-- ─────────────────────────────────────────────────────────────
-- Nota: PostgreSQL no tiene password policy nativa como Oracle.
-- Se implementa a nivel de función que valida antes de crear/cambiar.

CREATE OR REPLACE FUNCTION security.fn_validate_password(
    p_password TEXT,
    p_username TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER AS $$
BEGIN
    -- Longitud mínima: 12 caracteres
    IF length(p_password) < 12 THEN
        RAISE EXCEPTION 'La contraseña debe tener al menos 12 caracteres'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Debe contener al menos 1 mayúscula
    IF p_password !~ '[A-Z]' THEN
        RAISE EXCEPTION 'La contraseña debe contener al menos una mayúscula'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Debe contener al menos 1 minúscula
    IF p_password !~ '[a-z]' THEN
        RAISE EXCEPTION 'La contraseña debe contener al menos una minúscula'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Debe contener al menos 1 dígito
    IF p_password !~ '[0-9]' THEN
        RAISE EXCEPTION 'La contraseña debe contener al menos un dígito'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Debe contener al menos 1 carácter especial
    IF p_password !~ '[!@#$%^&*()_+\-=\[\]{}|;:,.<>?]' THEN
        RAISE EXCEPTION 'La contraseña debe contener al menos un carácter especial'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- No debe contener el username
    IF p_username IS NOT NULL AND lower(p_password) LIKE '%' || lower(p_username) || '%' THEN
        RAISE EXCEPTION 'La contraseña no puede contener el nombre de usuario'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    RETURN TRUE;
END;
$$;

GRANT EXECUTE ON FUNCTION security.fn_validate_password TO admin_db;

-- ─────────────────────────────────────────────────────────────
-- CONFIGURACIÓN RECOMENDADA DE POSTGRESQL (postgresql.conf)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS security.pg_config_recommendations (
    config_id       SERIAL        PRIMARY KEY,
    parameter       VARCHAR(100)  UNIQUE NOT NULL,
    recommended     TEXT          NOT NULL,
    current_value   TEXT,
    category        VARCHAR(50),
    reason          TEXT,
    risk_if_ignored VARCHAR(20)   DEFAULT 'MEDIUM'
);

INSERT INTO security.pg_config_recommendations
    (parameter, recommended, category, reason, risk_if_ignored)
VALUES
    ('ssl',                          'on',                  'Conexión',    'Cifrado en tránsito obligatorio', 'CRITICAL'),
    ('password_encryption',          'scram-sha-256',        'Auth',        'SHA-256 vs MD5 obsoleto', 'HIGH'),
    ('log_connections',              'on',                  'Logging',     'Auditar todos los logins', 'MEDIUM'),
    ('log_disconnections',           'on',                  'Logging',     'Detectar sesiones largas', 'LOW'),
    ('log_duration',                 'on',                  'Logging',     'Detectar queries lentos', 'LOW'),
    ('log_statement',                'ddl',                 'Logging',     'Auditar cambios de schema', 'HIGH'),
    ('log_min_duration_statement',   '1000',                'Logging',     'Queries > 1s → investigar', 'MEDIUM'),
    ('shared_preload_libraries',     'pg_stat_statements',  'Monitoreo',   'Análisis de queries en producción', 'LOW'),
    ('log_lock_waits',               'on',                  'Logging',     'Detectar deadlocks', 'MEDIUM'),
    ('idle_in_transaction_session_timeout', '300000',       'Sesiones',    'Cerrar sesiones inactivas 5min', 'HIGH'),
    ('statement_timeout',            '30000',               'Sesiones',    'Máx 30s por query (anti DoS)', 'MEDIUM'),
    ('max_connections',              '200',                 'Performance', 'Limitar conexiones totales', 'MEDIUM'),
    ('track_activities',             'on',                  'Monitoreo',   'Visibilidad de queries activos', 'LOW'),
    ('row_security',                 'on',                  'Seguridad',   'Habilitar RLS globalmente', 'CRITICAL')
ON CONFLICT (parameter) DO UPDATE SET recommended = EXCLUDED.recommended;

-- Actualizar valores actuales
UPDATE security.pg_config_recommendations AS r
SET current_value = (
    SELECT current_setting(r.parameter, TRUE)
);

GRANT SELECT ON security.pg_config_recommendations TO auditor, admin_db;

-- ─────────────────────────────────────────────────────────────
-- VISTA: Dashboard de seguridad completo
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW security.v_security_dashboard AS
WITH rls_status AS (
    SELECT
        schemaname || '.' || tablename   AS full_table,
        rowsecurity                       AS rls_enabled,
        forcerowsecurity                  AS rls_forced
    FROM pg_tables
    WHERE schemaname = 'public'
),
policy_count AS (
    SELECT
        schemaname || '.' || tablename   AS full_table,
        COUNT(*)                          AS policy_count
    FROM pg_policies
    WHERE schemaname = 'public'
    GROUP BY 1
),
audit_coverage AS (
    SELECT DISTINCT
        event_object_schema || '.' || event_object_table AS full_table,
        TRUE                                              AS has_audit_trigger
    FROM information_schema.triggers
    WHERE trigger_name LIKE 'trg_audit_%'
      AND event_object_schema = 'public'
),
high_risk_24h AS (
    SELECT COUNT(*) AS cnt
    FROM security.audit_log
    WHERE risk_level IN ('HIGH','CRITICAL')
      AND event_time >= NOW() - INTERVAL '24 hours'
),
config_issues AS (
    SELECT COUNT(*) AS cnt
    FROM security.pg_config_recommendations
    WHERE current_value != recommended
      AND risk_if_ignored IN ('HIGH','CRITICAL')
)
SELECT
    rs.full_table,
    rs.rls_enabled,
    rs.rls_forced,
    COALESCE(pc.policy_count, 0)     AS rls_policies,
    COALESCE(ac.has_audit_trigger, FALSE) AS audit_trigger,
    hr.cnt                           AS high_risk_events_24h,
    ci.cnt                           AS critical_config_mismatches
FROM rls_status rs
LEFT JOIN policy_count   pc ON rs.full_table = pc.full_table
LEFT JOIN audit_coverage ac ON rs.full_table = ac.full_table
CROSS JOIN high_risk_24h hr
CROSS JOIN config_issues  ci
ORDER BY rs.full_table;

GRANT SELECT ON security.v_security_dashboard TO auditor, admin_db;

COMMENT ON VIEW security.v_security_dashboard IS
'Dashboard de postura de seguridad: RLS, triggers de auditoría,
eventos de alto riesgo y configuración incorrecta. Solo para auditor/admin.';

-- ─────────────────────────────────────────────────────────────
-- SCRIPT DE VERIFICACIÓN DE SEGURIDAD (health check)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION security.fn_security_health_check()
RETURNS TABLE (
    check_name  TEXT,
    status      TEXT,
    detail      TEXT,
    severity    TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER AS $$
BEGIN
    -- Check 1: RLS habilitado en tablas críticas
    RETURN QUERY
    SELECT
        'RLS en ' || tablename,
        CASE WHEN rowsecurity THEN 'PASS' ELSE 'FAIL' END,
        CASE WHEN rowsecurity
             THEN 'RLS activo en ' || tablename
             ELSE 'CRÍTICO: ' || tablename || ' sin RLS'
        END,
        CASE WHEN rowsecurity THEN 'OK' ELSE 'CRITICAL' END
    FROM pg_tables
    WHERE tablename IN ('ventas_historicas','clientes_maestros','orders')
      AND schemaname = 'public';

    -- Check 2: pgcrypto instalado
    RETURN QUERY
    SELECT
        'pgcrypto extension',
        CASE WHEN EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pgcrypto')
             THEN 'PASS' ELSE 'FAIL' END,
        'Extensión de cifrado',
        CASE WHEN EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pgcrypto')
             THEN 'OK' ELSE 'HIGH' END;

    -- Check 3: Usuarios con contraseña MD5 (inseguro)
    RETURN QUERY
    SELECT
        'Password encryption',
        CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'WARN' END,
        'Usuarios con MD5: ' || COUNT(*)::TEXT,
        CASE WHEN COUNT(*) = 0 THEN 'OK' ELSE 'HIGH' END
    FROM pg_shadow
    WHERE passwd LIKE 'md5%';

    -- Check 4: Roles sin password (inseguro para roles con LOGIN)
    RETURN QUERY
    SELECT
        'Roles sin contraseña',
        CASE WHEN COUNT(*) = 0 THEN 'PASS' ELSE 'WARN' END,
        'Usuarios LOGIN sin passwd: ' || COUNT(*)::TEXT,
        CASE WHEN COUNT(*) = 0 THEN 'OK' ELSE 'CRITICAL' END
    FROM pg_roles r
    JOIN pg_shadow s ON r.rolname = s.usename
    WHERE r.rolcanlogin = TRUE
      AND (s.passwd IS NULL OR s.passwd = '');

    -- Check 5: Tablas críticas sin trigger de auditoría
    RETURN QUERY
    SELECT
        'Audit triggers',
        CASE WHEN COUNT(*) >= 3 THEN 'PASS' ELSE 'WARN' END,
        'Tablas con auditoría: ' || COUNT(*)::TEXT || ' de 3 requeridas',
        CASE WHEN COUNT(*) >= 3 THEN 'OK' ELSE 'MEDIUM' END
    FROM information_schema.triggers
    WHERE trigger_name LIKE 'trg_audit_%'
      AND event_object_schema = 'public';

    -- Check 6: SSL activo
    RETURN QUERY
    SELECT
        'SSL connection',
        CASE WHEN current_setting('ssl', TRUE) = 'on' THEN 'PASS' ELSE 'WARN' END,
        'ssl=' || COALESCE(current_setting('ssl', TRUE), 'off'),
        CASE WHEN current_setting('ssl', TRUE) = 'on' THEN 'OK' ELSE 'CRITICAL' END;

    -- Check 7: statement_timeout configurado
    RETURN QUERY
    SELECT
        'Statement timeout',
        CASE WHEN current_setting('statement_timeout', TRUE) != '0'
             THEN 'PASS' ELSE 'WARN' END,
        'timeout=' || COALESCE(current_setting('statement_timeout', TRUE), '0'),
        CASE WHEN current_setting('statement_timeout', TRUE) != '0'
             THEN 'OK' ELSE 'MEDIUM' END;
END;
$$;

GRANT EXECUTE ON FUNCTION security.fn_security_health_check TO auditor, admin_db;
