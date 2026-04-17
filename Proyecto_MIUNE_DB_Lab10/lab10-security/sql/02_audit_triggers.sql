-- ============================================================
-- sql/02_audit_triggers.sql
-- Auditoría con Triggers: tabla genérica + triggers en 3 tablas
-- Tablas auditadas: productos_maestros, clientes_maestros, orders
-- Formato: JSONB con estado completo antes/después
-- ============================================================
-- DIFERENCIA con CDC del Lab 9:
--   Lab 9 (cdc.change_log): captura solo columnas que cambiaron
--   Este Lab 10 (security.audit_log): captura el registro COMPLETO
--   en formato JSONB para compliance y no repudio legal.
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- TABLA GENÉRICA DE AUDITORÍA
-- Inmutable: solo INSERT, nunca UPDATE o DELETE (append-only)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS security.audit_log (
    audit_id        BIGSERIAL     PRIMARY KEY,
    audit_uuid      UUID          NOT NULL DEFAULT uuid_generate_v4(),
    -- ¿Qué tabla y registro?
    table_schema    VARCHAR(100)  NOT NULL,
    table_name      VARCHAR(200)  NOT NULL,
    operation       VARCHAR(10)   NOT NULL CHECK (operation IN ('INSERT','UPDATE','DELETE','TRUNCATE')),
    record_pk       TEXT          NOT NULL,   -- PK como string para cualquier tipo
    -- ¿Quién lo hizo?
    db_user         TEXT          NOT NULL DEFAULT current_user,
    app_user        TEXT,                     -- Usuario de la aplicación (set_config)
    client_ip       INET          DEFAULT inet_client_addr(),
    app_name        TEXT          DEFAULT current_setting('application_name', TRUE),
    session_pid     INT           NOT NULL DEFAULT pg_backend_pid(),
    -- ¿Cuándo?
    event_time      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    transaction_id  BIGINT        NOT NULL DEFAULT txid_current(),
    -- ¿Qué cambió? (JSONB completo del registro)
    row_before      JSONB,        -- Estado COMPLETO antes del cambio (NULL en INSERT)
    row_after       JSONB,        -- Estado COMPLETO después del cambio (NULL en DELETE)
    -- Contexto adicional
    query_hash      TEXT,         -- Hash MD5 de la query (sin parámetros)
    changed_fields  TEXT[],       -- Columnas que cambiaron (solo UPDATE)
    risk_level      VARCHAR(10)   DEFAULT 'LOW' CHECK (risk_level IN ('LOW','MEDIUM','HIGH','CRITICAL')),
    notes           TEXT
);

-- Índices para consultas de auditoría frecuentes
CREATE INDEX IF NOT EXISTS idx_audit_table      ON security.audit_log (table_schema, table_name, event_time DESC);
CREATE INDEX IF NOT EXISTS idx_audit_record     ON security.audit_log (table_name, record_pk, event_time DESC);
CREATE INDEX IF NOT EXISTS idx_audit_user       ON security.audit_log (db_user, event_time DESC);
CREATE INDEX IF NOT EXISTS idx_audit_operation  ON security.audit_log (operation, event_time DESC);
CREATE INDEX IF NOT EXISTS idx_audit_time       ON security.audit_log (event_time DESC);
CREATE INDEX IF NOT EXISTS idx_audit_txn        ON security.audit_log (transaction_id);
CREATE INDEX IF NOT EXISTS idx_audit_risk       ON security.audit_log (risk_level) WHERE risk_level IN ('HIGH','CRITICAL');
CREATE INDEX IF NOT EXISTS idx_audit_row_before ON security.audit_log USING GIN (row_before);
CREATE INDEX IF NOT EXISTS idx_audit_row_after  ON security.audit_log USING GIN (row_after);

-- REVOKE UPDATE/DELETE: la tabla es append-only
REVOKE UPDATE, DELETE, TRUNCATE ON security.audit_log FROM PUBLIC;
REVOKE UPDATE, DELETE, TRUNCATE ON security.audit_log FROM admin_db;

COMMENT ON TABLE security.audit_log IS
'Log de auditoría inmutable (append-only). Registra estado COMPLETO
antes y después de cada operación DML. Formato JSONB para flexibilidad.
Restricción: ni admin_db puede actualizar o borrar registros.
Diseñado para compliance (GDPR, SOC2, ISO 27001).';

-- ─────────────────────────────────────────────────────────────
-- FUNCIÓN GENÉRICA DE TRIGGER DE AUDITORÍA
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION security.fn_audit_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = security, public
AS $$
DECLARE
    v_pk_col         TEXT   := TG_ARGV[0];         -- PK pasada como argumento
    v_risk_level     TEXT   := COALESCE(TG_ARGV[1], 'LOW'); -- Riesgo de la operación
    v_record_pk      TEXT;
    v_row_before     JSONB  := NULL;
    v_row_after      JSONB  := NULL;
    v_changed_fields TEXT[];
    v_app_user       TEXT;
    v_query_hash     TEXT;
BEGIN
    -- Contexto de aplicación (set_config desde la app)
    v_app_user := current_setting('app.current_user', TRUE);

    -- Hash de la query actual para correlación
    v_query_hash := md5(current_query());

    -- Serializar OLD/NEW a JSONB completo
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        v_row_before := to_jsonb(OLD);
        EXECUTE format('SELECT ($1).%I::TEXT', v_pk_col) INTO v_record_pk USING OLD;
    END IF;

    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        v_row_after := to_jsonb(NEW);
        EXECUTE format('SELECT ($1).%I::TEXT', v_pk_col) INTO v_record_pk USING NEW;
    END IF;

    -- Calcular campos que cambiaron (solo para UPDATE)
    IF TG_OP = 'UPDATE' THEN
        SELECT ARRAY(
            SELECT key
            FROM jsonb_each(v_row_before) jb
            WHERE jb.value IS DISTINCT FROM v_row_after->jb.key
        ) INTO v_changed_fields;
    END IF;

    -- Elevar nivel de riesgo automáticamente en operaciones críticas
    IF TG_OP = 'DELETE' AND v_risk_level = 'LOW' THEN
        v_risk_level := 'MEDIUM';
    END IF;

    -- Detectar cambios en columnas críticas → elevar riesgo
    IF TG_OP = 'UPDATE' AND v_changed_fields && ARRAY['precio_lista','costo','activo','email','rfc'] THEN
        v_risk_level := 'HIGH';
    END IF;

    -- Insertar en el log de auditoría
    INSERT INTO security.audit_log (
        table_schema, table_name, operation, record_pk,
        db_user, app_user, client_ip, session_pid,
        event_time, transaction_id,
        row_before, row_after, changed_fields,
        query_hash, risk_level
    ) VALUES (
        TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP, v_record_pk,
        current_user, v_app_user, inet_client_addr(), pg_backend_pid(),
        NOW(), txid_current(),
        v_row_before, v_row_after, v_changed_fields,
        v_query_hash, v_risk_level
    );

    RETURN COALESCE(NEW, OLD);

EXCEPTION WHEN OTHERS THEN
    -- NUNCA fallar la transacción principal por error de auditoría
    RAISE WARNING '[AUDIT] Error en trigger de auditoría (%.%): %',
        TG_TABLE_SCHEMA, TG_TABLE_NAME, SQLERRM;
    RETURN COALESCE(NEW, OLD);
END;
$$;

COMMENT ON FUNCTION security.fn_audit_trigger() IS
'Trigger genérico de auditoría. Argumentos: (pk_column, risk_level).
Registra el registro COMPLETO antes y después de cada operación.
Eleva automáticamente el riesgo para DELETE y cambios en campos críticos.';

-- ─────────────────────────────────────────────────────────────
-- INSTALACIÓN DE TRIGGERS EN 3 TABLAS CRÍTICAS
-- ─────────────────────────────────────────────────────────────

-- ── TABLA 1: public.productos_maestros ───────────────────────
-- Crítica: cambios de precio, costo y estado activo/inactivo
DROP TRIGGER IF EXISTS trg_audit_productos ON public.productos_maestros;
CREATE TRIGGER trg_audit_productos
    AFTER INSERT OR UPDATE OR DELETE
    ON public.productos_maestros
    FOR EACH ROW
    EXECUTE FUNCTION security.fn_audit_trigger('producto_id', 'MEDIUM');

COMMENT ON TRIGGER trg_audit_productos ON public.productos_maestros IS
'Auditoría completa de productos. Eleva a HIGH si cambian precio_lista, costo o activo.';

-- ── TABLA 2: public.clientes_maestros ────────────────────────
-- Crítica: contiene PII (email, RFC, teléfono) — GDPR relevante
DROP TRIGGER IF EXISTS trg_audit_clientes ON public.clientes_maestros;
CREATE TRIGGER trg_audit_clientes
    AFTER INSERT OR UPDATE OR DELETE
    ON public.clientes_maestros
    FOR EACH ROW
    EXECUTE FUNCTION security.fn_audit_trigger('cliente_id', 'HIGH');

COMMENT ON TRIGGER trg_audit_clientes ON public.clientes_maestros IS
'Auditoría de datos PII de clientes. Nivel de riesgo base: HIGH (GDPR).
Registra estado COMPLETO antes/después para no repudio legal.';

-- ── TABLA 3: public.orders (transacciones financieras) ───────
-- Crítica: cancelaciones, montos, estados — impacto financiero
DROP TRIGGER IF EXISTS trg_audit_orders ON public.orders;
CREATE TRIGGER trg_audit_orders
    AFTER INSERT OR UPDATE OR DELETE
    ON public.orders
    FOR EACH ROW
    EXECUTE FUNCTION security.fn_audit_trigger('order_id', 'HIGH');

COMMENT ON TRIGGER trg_audit_orders ON public.orders IS
'Auditoría de transacciones financieras. Nivel HIGH: cualquier cambio
en monto, estado o cancelación se registra con el registro completo.';

-- ─────────────────────────────────────────────────────────────
-- VISTAS DE CONSULTA DE AUDITORÍA
-- ─────────────────────────────────────────────────────────────

-- Vista: últimas operaciones de alto riesgo
CREATE OR REPLACE VIEW security.v_high_risk_events AS
SELECT
    audit_id,
    event_time,
    table_name,
    operation,
    record_pk,
    db_user,
    COALESCE(app_user, 'N/A')               AS app_user,
    client_ip::TEXT,
    risk_level,
    changed_fields,
    -- Extracto de cambios críticos en productos
    CASE WHEN table_name = 'productos_maestros' THEN
        jsonb_build_object(
            'precio_antes', row_before->>'precio_lista',
            'precio_despues', row_after->>'precio_lista',
            'activo_antes', row_before->>'activo',
            'activo_despues', row_after->>'activo'
        )
    ELSE NULL END                            AS cambios_producto,
    event_time::date                         AS fecha_evento
FROM security.audit_log
WHERE risk_level IN ('HIGH','CRITICAL')
ORDER BY event_time DESC;

-- Vista: actividad sospechosa (muchas operaciones en poco tiempo)
CREATE OR REPLACE VIEW security.v_suspicious_activity AS
SELECT
    db_user,
    client_ip::TEXT,
    DATE_TRUNC('hour', event_time)           AS hour_bucket,
    COUNT(*)                                  AS ops_count,
    COUNT(*) FILTER (WHERE operation = 'DELETE') AS delete_count,
    COUNT(*) FILTER (WHERE operation = 'UPDATE') AS update_count,
    COUNT(DISTINCT table_name)               AS tables_touched,
    MIN(event_time)                          AS first_op,
    MAX(event_time)                          AS last_op
FROM security.audit_log
WHERE event_time >= NOW() - INTERVAL '24 hours'
GROUP BY db_user, client_ip, DATE_TRUNC('hour', event_time)
HAVING COUNT(*) > 100   -- Más de 100 ops/hora = sospechoso
    OR COUNT(*) FILTER (WHERE operation = 'DELETE') > 10
ORDER BY ops_count DESC;

-- Vista: resumen de actividad de auditoría
CREATE OR REPLACE VIEW security.v_audit_summary AS
SELECT
    table_name,
    operation,
    risk_level,
    COUNT(*)                                 AS event_count,
    COUNT(DISTINCT db_user)                  AS distinct_users,
    MIN(event_time)                          AS first_event,
    MAX(event_time)                          AS last_event
FROM security.audit_log
WHERE event_time >= NOW() - INTERVAL '7 days'
GROUP BY table_name, operation, risk_level
ORDER BY event_count DESC;

-- Otorgar acceso de lectura al auditor
GRANT SELECT ON security.audit_log          TO auditor;
GRANT SELECT ON security.v_high_risk_events TO auditor;
GRANT SELECT ON security.v_suspicious_activity TO auditor;
GRANT SELECT ON security.v_audit_summary    TO auditor;
GRANT SELECT ON security.audit_log          TO admin_db;

COMMENT ON VIEW security.v_high_risk_events    IS 'Eventos de riesgo HIGH/CRITICAL en la última semana';
COMMENT ON VIEW security.v_suspicious_activity IS 'Usuarios con >100 ops/hora o >10 DELETEs en 24h';
COMMENT ON VIEW security.v_audit_summary       IS 'Resumen de auditoría por tabla y operación (7 días)';
