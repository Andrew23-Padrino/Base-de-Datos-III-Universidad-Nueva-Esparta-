-- ============================================================
-- sql/00_cdc_schema.sql
-- Change Data Capture (CDC): campos de auditoría + triggers
-- para capturar SOLO modificaciones reales en los registros
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- SCHEMA DE AUDITORÍA
-- ─────────────────────────────────────────────────────────────
CREATE SCHEMA IF NOT EXISTS cdc;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS hstore;       -- Para comparar filas OLD/NEW

-- ─────────────────────────────────────────────────────────────
-- TABLA MAESTRA DE CAMBIOS (event log immutable)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS cdc.change_log (
    change_id       BIGSERIAL     PRIMARY KEY,
    change_uuid     UUID          NOT NULL DEFAULT uuid_generate_v4(),
    table_schema    VARCHAR(100)  NOT NULL,
    table_name      VARCHAR(200)  NOT NULL,
    operation       CHAR(1)       NOT NULL CHECK (operation IN ('I','U','D')),
    record_id       TEXT          NOT NULL,   -- PK del registro como texto
    changed_by      TEXT          NOT NULL DEFAULT current_user,
    changed_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    session_user    TEXT          NOT NULL DEFAULT session_user,
    app_name        TEXT          DEFAULT current_setting('application_name', TRUE),
    client_addr     INET          DEFAULT inet_client_addr(),
    -- Solo columnas que realmente cambiaron
    old_values      JSONB,                    -- NULL en INSERT
    new_values      JSONB,                    -- NULL en DELETE
    diff_columns    TEXT[],                   -- Columnas que cambiaron (solo UPDATE)
    -- Contexto de transacción
    transaction_id  BIGINT        NOT NULL DEFAULT txid_current(),
    statement_id    INT           NOT NULL DEFAULT 0
);

-- Particionado por mes para performance en tablas grandes
CREATE INDEX IF NOT EXISTS idx_cdc_table_name  ON cdc.change_log (table_schema, table_name, changed_at DESC);
CREATE INDEX IF NOT EXISTS idx_cdc_record_id   ON cdc.change_log (table_name, record_id, changed_at DESC);
CREATE INDEX IF NOT EXISTS idx_cdc_operation   ON cdc.change_log (operation, changed_at DESC);
CREATE INDEX IF NOT EXISTS idx_cdc_changed_by  ON cdc.change_log (changed_by, changed_at DESC);
CREATE INDEX IF NOT EXISTS idx_cdc_changed_at  ON cdc.change_log (changed_at DESC);
CREATE INDEX IF NOT EXISTS idx_cdc_diff_cols   ON cdc.change_log USING GIN (diff_columns);
CREATE INDEX IF NOT EXISTS idx_cdc_old_values  ON cdc.change_log USING GIN (old_values);
CREATE INDEX IF NOT EXISTS idx_cdc_new_values  ON cdc.change_log USING GIN (new_values);

COMMENT ON TABLE cdc.change_log IS
'Log inmutable de todos los cambios (INSERT/UPDATE/DELETE) en tablas auditadas.
Solo captura columnas que realmente cambiaron en UPDATE.';

-- ─────────────────────────────────────────────────────────────
-- TABLA DE CONFIGURACIÓN: qué tablas auditar y cómo
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS cdc.audit_config (
    config_id       SERIAL        PRIMARY KEY,
    table_schema    VARCHAR(100)  NOT NULL DEFAULT 'public',
    table_name      VARCHAR(200)  NOT NULL,
    pk_column       VARCHAR(100)  NOT NULL DEFAULT 'id',
    audit_inserts   BOOLEAN       NOT NULL DEFAULT TRUE,
    audit_updates   BOOLEAN       NOT NULL DEFAULT TRUE,
    audit_deletes   BOOLEAN       NOT NULL DEFAULT TRUE,
    excluded_cols   TEXT[]        DEFAULT ARRAY[]::TEXT[],   -- Cols a NO auditar
    is_active       BOOLEAN       NOT NULL DEFAULT TRUE,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    UNIQUE (table_schema, table_name)
);

INSERT INTO cdc.audit_config
    (table_schema, table_name, pk_column, excluded_cols)
VALUES
    ('public', 'productos_maestros', 'producto_id',
     ARRAY['etl_loaded_at','etl_updated_at']),
    ('public', 'clientes_maestros',  'cliente_id',
     ARRAY['etl_loaded_at','etl_updated_at']),
    ('public', 'ventas_historicas',  'venta_id',
     ARRAY['etl_loaded_at']),
    ('public', 'tipos_cambio',       'tc_id',
     ARRAY['etl_loaded_at'])
ON CONFLICT (table_schema, table_name) DO NOTHING;

-- ─────────────────────────────────────────────────────────────
-- FUNCIÓN GENÉRICA DE TRIGGER CDC
-- Captura SOLO las columnas que realmente cambiaron
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION cdc.fn_capture_changes()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = cdc, public
AS $$
DECLARE
    v_record_id     TEXT;
    v_operation     CHAR(1);
    v_old_json      JSONB;
    v_new_json      JSONB;
    v_diff_cols     TEXT[];
    v_excluded      TEXT[];
    v_config        cdc.audit_config%ROWTYPE;
    v_old_hstore    hstore;
    v_new_hstore    hstore;
    v_diff_hstore   hstore;
    v_col           TEXT;
BEGIN
    -- Leer configuración de auditoría para esta tabla
    SELECT * INTO v_config
    FROM cdc.audit_config
    WHERE table_schema = TG_TABLE_SCHEMA
      AND table_name   = TG_TABLE_NAME
      AND is_active    = TRUE;

    -- Si no hay config activa, no auditar
    IF NOT FOUND THEN
        RETURN COALESCE(NEW, OLD);
    END IF;

    -- Determinar operación
    v_operation := LEFT(TG_OP, 1);   -- I, U, D

    -- Verificar si esta operación está habilitada
    IF (v_operation = 'I' AND NOT v_config.audit_inserts) OR
       (v_operation = 'U' AND NOT v_config.audit_updates) OR
       (v_operation = 'D' AND NOT v_config.audit_deletes) THEN
        RETURN COALESCE(NEW, OLD);
    END IF;

    -- Columnas excluidas de la auditoría
    v_excluded := COALESCE(v_config.excluded_cols, ARRAY[]::TEXT[])
                  || ARRAY['created_at','updated_at','etl_loaded_at','etl_updated_at'];

    -- Obtener PK del registro
    EXECUTE format('SELECT ($1).%I::TEXT', v_config.pk_column)
    INTO v_record_id
    USING COALESCE(NEW, OLD);

    -- Serializar OLD y NEW
    IF OLD IS NOT NULL THEN
        v_old_json := to_jsonb(OLD);
        -- Remover columnas excluidas
        FOREACH v_col IN ARRAY v_excluded LOOP
            v_old_json := v_old_json - v_col;
        END LOOP;
    END IF;

    IF NEW IS NOT NULL THEN
        v_new_json := to_jsonb(NEW);
        FOREACH v_col IN ARRAY v_excluded LOOP
            v_new_json := v_new_json - v_col;
        END LOOP;
    END IF;

    -- Para UPDATE: calcular qué columnas cambiaron usando hstore
    IF v_operation = 'U' THEN
        v_old_hstore := hstore(OLD);
        v_new_hstore := hstore(NEW);

        -- hstore diff: claves donde los valores difieren
        v_diff_hstore := v_new_hstore - v_old_hstore;

        -- Obtener nombres de columnas que cambiaron
        v_diff_cols := ARRAY(
            SELECT key FROM each(v_diff_hstore)
            WHERE key != ALL(v_excluded)
        );

        -- Si NINGUNA columna relevante cambió, no registrar el evento
        IF array_length(v_diff_cols, 1) IS NULL OR array_length(v_diff_cols, 1) = 0 THEN
            RETURN NEW;   -- UPDATE sin cambios reales → no auditar
        END IF;

        -- Solo guardar los valores de las columnas que cambiaron
        v_old_json := (SELECT jsonb_object_agg(key, v_old_json->key)
                       FROM unnest(v_diff_cols) AS key);
        v_new_json := (SELECT jsonb_object_agg(key, v_new_json->key)
                       FROM unnest(v_diff_cols) AS key);
    END IF;

    -- Insertar en el log de cambios
    INSERT INTO cdc.change_log (
        table_schema, table_name, operation, record_id,
        old_values, new_values, diff_columns,
        transaction_id
    ) VALUES (
        TG_TABLE_SCHEMA, TG_TABLE_NAME, v_operation, v_record_id,
        v_old_json, v_new_json, v_diff_cols,
        txid_current()
    );

    RETURN COALESCE(NEW, OLD);

EXCEPTION WHEN OTHERS THEN
    -- Nunca fallar la transacción principal por error de auditoría
    RAISE WARNING 'CDC audit error on %.%: %', TG_TABLE_SCHEMA, TG_TABLE_NAME, SQLERRM;
    RETURN COALESCE(NEW, OLD);
END;
$$;

COMMENT ON FUNCTION cdc.fn_capture_changes() IS
'Trigger genérico de CDC. Captura solo columnas modificadas en UPDATE
usando comparación hstore. Nunca bloquea la transacción principal.';

-- ─────────────────────────────────────────────────────────────
-- FUNCIÓN: Agregar campos de auditoría a una tabla
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION cdc.add_audit_columns(
    p_schema TEXT DEFAULT 'public',
    p_table  TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql AS $$
DECLARE
    v_table TEXT;
BEGIN
    FOR v_table IN
        SELECT table_name FROM information_schema.tables
        WHERE table_schema = p_schema
          AND table_type   = 'BASE TABLE'
          AND (p_table IS NULL OR table_name = p_table)
    LOOP
        -- created_at
        EXECUTE format($$
            ALTER TABLE %I.%I
            ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
        $$, p_schema, v_table);

        -- updated_at
        EXECUTE format($$
            ALTER TABLE %I.%I
            ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
        $$, p_schema, v_table);

        -- updated_by
        EXECUTE format($$
            ALTER TABLE %I.%I
            ADD COLUMN IF NOT EXISTS updated_by TEXT DEFAULT current_user
        $$, p_schema, v_table);

        -- version (optimistic locking)
        EXECUTE format($$
            ALTER TABLE %I.%I
            ADD COLUMN IF NOT EXISTS row_version INT NOT NULL DEFAULT 1
        $$, p_schema, v_table);

        RAISE NOTICE 'Audit columns added to %.%', p_schema, v_table;
    END LOOP;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- FUNCIÓN: Actualizar updated_at y version automáticamente
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION cdc.fn_update_audit_fields()
RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at   := NOW();
    NEW.updated_by   := current_user;
    NEW.row_version  := COALESCE(OLD.row_version, 0) + 1;
    RETURN NEW;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- PROCEDIMIENTO: Instalar CDC en una tabla (audit fields + triggers)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE cdc.install_cdc(
    p_schema    TEXT DEFAULT 'public',
    p_table     TEXT DEFAULT NULL,
    p_pk_col    TEXT DEFAULT 'id'
)
LANGUAGE plpgsql AS $$
DECLARE
    v_table       TEXT;
    v_trigger_cdc TEXT;
    v_trigger_aud TEXT;
BEGIN
    FOR v_table IN
        SELECT table_name FROM information_schema.tables
        WHERE table_schema = p_schema
          AND table_type   = 'BASE TABLE'
          AND (p_table IS NULL OR table_name = p_table)
    LOOP
        v_trigger_cdc := 'trg_cdc_' || v_table;
        v_trigger_aud := 'trg_aud_' || v_table;

        -- 1. Agregar columnas de auditoría
        PERFORM cdc.add_audit_columns(p_schema, v_table);

        -- 2. Trigger para updated_at + version
        EXECUTE format($$
            DROP TRIGGER IF EXISTS %I ON %I.%I;
            CREATE TRIGGER %I
            BEFORE UPDATE ON %I.%I
            FOR EACH ROW EXECUTE FUNCTION cdc.fn_update_audit_fields()
        $$, v_trigger_aud, p_schema, v_table,
            v_trigger_aud, p_schema, v_table);

        -- 3. Trigger CDC (captura de cambios)
        EXECUTE format($$
            DROP TRIGGER IF EXISTS %I ON %I.%I;
            CREATE TRIGGER %I
            AFTER INSERT OR UPDATE OR DELETE ON %I.%I
            FOR EACH ROW EXECUTE FUNCTION cdc.fn_capture_changes()
        $$, v_trigger_cdc, p_schema, v_table,
            v_trigger_cdc, p_schema, v_table);

        -- 4. Registrar en audit_config si no existe
        INSERT INTO cdc.audit_config (table_schema, table_name, pk_column)
        VALUES (p_schema, v_table, p_pk_col)
        ON CONFLICT (table_schema, table_name) DO NOTHING;

        RAISE NOTICE 'CDC instalado en %.% (PK: %)', p_schema, v_table, p_pk_col;
    END LOOP;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- INSTALAR CDC EN TABLAS PRINCIPALES
-- ─────────────────────────────────────────────────────────────
DO $$
BEGIN
    CALL cdc.install_cdc('public', 'productos_maestros', 'producto_id');
    CALL cdc.install_cdc('public', 'clientes_maestros',  'cliente_id');
    CALL cdc.install_cdc('public', 'ventas_historicas',  'venta_id');
    CALL cdc.install_cdc('public', 'tipos_cambio',       'tc_id');
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Tablas de destino no existen aún (ejecutar lab8 schema primero): %', SQLERRM;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- VISTAS DE AUDITORÍA
-- ─────────────────────────────────────────────────────────────

-- Vista: últimos cambios por tabla
CREATE OR REPLACE VIEW cdc.v_recent_changes AS
SELECT
    change_id,
    table_schema || '.' || table_name          AS full_table,
    operation,
    CASE operation
        WHEN 'I' THEN 'INSERT'
        WHEN 'U' THEN 'UPDATE'
        WHEN 'D' THEN 'DELETE'
    END                                        AS op_name,
    record_id,
    changed_by,
    changed_at,
    array_length(diff_columns, 1)              AS cols_changed,
    diff_columns,
    old_values,
    new_values
FROM cdc.change_log
ORDER BY changed_at DESC;

-- Vista: resumen de actividad por tabla (últimas 24h)
CREATE OR REPLACE VIEW cdc.v_activity_summary AS
SELECT
    table_schema || '.' || table_name          AS full_table,
    COUNT(*) FILTER (WHERE operation = 'I')    AS inserts_24h,
    COUNT(*) FILTER (WHERE operation = 'U')    AS updates_24h,
    COUNT(*) FILTER (WHERE operation = 'D')    AS deletes_24h,
    COUNT(*)                                   AS total_changes_24h,
    MAX(changed_at)                            AS last_change,
    COUNT(DISTINCT changed_by)                 AS distinct_users
FROM cdc.change_log
WHERE changed_at >= NOW() - INTERVAL '24 hours'
GROUP BY 1
ORDER BY total_changes_24h DESC;

-- Vista: columnas más frecuentemente modificadas
CREATE OR REPLACE VIEW cdc.v_hot_columns AS
SELECT
    table_schema || '.' || table_name          AS full_table,
    col                                        AS column_name,
    COUNT(*)                                   AS update_count,
    MAX(changed_at)                            AS last_modified
FROM cdc.change_log,
     unnest(diff_columns) AS col
WHERE operation = 'U'
  AND changed_at >= NOW() - INTERVAL '7 days'
GROUP BY 1, 2
ORDER BY update_count DESC;

COMMENT ON VIEW cdc.v_recent_changes  IS 'Últimos cambios en todas las tablas auditadas';
COMMENT ON VIEW cdc.v_activity_summary IS 'Resumen de INSERT/UPDATE/DELETE por tabla en 24h';
COMMENT ON VIEW cdc.v_hot_columns      IS 'Columnas con más modificaciones en 7 días';
