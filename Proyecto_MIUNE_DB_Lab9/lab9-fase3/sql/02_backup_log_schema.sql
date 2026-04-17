-- ============================================================
-- sql/02_backup_log_schema.sql
-- Schema de logging de backups en base de datos
-- Permite auditar cada operación de backup desde PostgreSQL
-- ============================================================

CREATE SCHEMA IF NOT EXISTS backups;

-- ─────────────────────────────────────────────────────────────
-- TABLA PRINCIPAL: historial de backups
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS backups.backup_history (
    backup_id       UUID          PRIMARY KEY DEFAULT uuid_generate_v4(),
    backup_type     VARCHAR(20)   NOT NULL CHECK (backup_type IN ('daily','weekly','manual','schema_only')),
    backup_method   VARCHAR(30)   NOT NULL CHECK (backup_method IN ('pg_dump','pg_basebackup','copy','custom')),
    database_name   VARCHAR(100)  NOT NULL,
    host            VARCHAR(200)  NOT NULL,
    started_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    finished_at     TIMESTAMPTZ,
    duration_sec    NUMERIC(10,2),
    status          VARCHAR(20)   NOT NULL DEFAULT 'running'
                    CHECK (status IN ('running','success','error','partial','skipped')),
    -- Métricas del archivo
    output_path     TEXT,
    file_name       TEXT,
    file_size_bytes BIGINT,
    compressed      BOOLEAN       NOT NULL DEFAULT TRUE,
    checksum_md5    TEXT,         -- Para verificar integridad
    checksum_sha256 TEXT,
    -- Retención
    retention_days  INT           NOT NULL DEFAULT 7,
    expires_at      DATE GENERATED ALWAYS AS
                    (started_at::date + retention_days) STORED,
    deleted_at      TIMESTAMPTZ,  -- NULL = aún existe el archivo
    -- Información de la BD al momento del backup
    pg_version      TEXT,
    db_size_bytes   BIGINT,
    table_count     INT,
    -- Errores y contexto
    error_message   TEXT,
    error_code      TEXT,
    script_version  TEXT,
    triggered_by    TEXT          NOT NULL DEFAULT 'cron',
    server_hostname TEXT          DEFAULT inet_server_addr()::TEXT,
    metadata        JSONB         DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_backup_type     ON backups.backup_history (backup_type, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_backup_status   ON backups.backup_history (status, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_backup_expires  ON backups.backup_history (expires_at) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_backup_started  ON backups.backup_history (started_at DESC);

COMMENT ON TABLE backups.backup_history IS
'Historial completo de operaciones de backup. Incluye checksums para
verificación de integridad y columna expires_at para gestión de retención.';

-- ─────────────────────────────────────────────────────────────
-- TABLA: Políticas de retención por tipo de backup
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS backups.retention_policy (
    policy_id       SERIAL        PRIMARY KEY,
    backup_type     VARCHAR(20)   UNIQUE NOT NULL,
    retention_days  INT           NOT NULL,
    min_copies      INT           NOT NULL DEFAULT 1,   -- Mínimo a conservar aunque expiren
    compress        BOOLEAN       NOT NULL DEFAULT TRUE,
    compression_alg VARCHAR(20)   DEFAULT 'gzip',
    storage_path    TEXT          NOT NULL,
    notify_on_fail  BOOLEAN       NOT NULL DEFAULT TRUE,
    updated_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

INSERT INTO backups.retention_policy
    (backup_type, retention_days, min_copies, compress, storage_path)
VALUES
    ('daily',       7,  2, TRUE, '/backups/daily'),
    ('weekly',     30,  4, TRUE, '/backups/weekly'),
    ('manual',     90,  1, TRUE, '/backups/manual'),
    ('schema_only', 365, 5, TRUE, '/backups/schema')
ON CONFLICT (backup_type) DO NOTHING;

-- ─────────────────────────────────────────────────────────────
-- SP: Registrar inicio de backup (llamado desde bash)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION backups.fn_begin_backup(
    p_type        TEXT,
    p_method      TEXT    DEFAULT 'pg_dump',
    p_db          TEXT    DEFAULT current_database(),
    p_output_path TEXT    DEFAULT NULL,
    p_triggered   TEXT    DEFAULT 'cron'
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER AS $$
DECLARE
    v_id        UUID := uuid_generate_v4();
    v_retention INT;
    v_db_size   BIGINT;
    v_tb_count  INT;
BEGIN
    -- Obtener retención según tipo
    SELECT retention_days INTO v_retention
    FROM backups.retention_policy WHERE backup_type = p_type;
    v_retention := COALESCE(v_retention, 7);

    -- Tamaño actual de la BD
    SELECT pg_database_size(current_database()) INTO v_db_size;

    -- Número de tablas
    SELECT COUNT(*) INTO v_tb_count
    FROM information_schema.tables
    WHERE table_schema NOT IN ('pg_catalog','information_schema')
      AND table_type = 'BASE TABLE';

    INSERT INTO backups.backup_history (
        backup_id, backup_type, backup_method, database_name, host,
        status, output_path, retention_days, pg_version,
        db_size_bytes, table_count, triggered_by
    ) VALUES (
        v_id, p_type, p_method, p_db, inet_server_addr()::TEXT,
        'running', p_output_path, v_retention, version(),
        v_db_size, v_tb_count, p_triggered
    );

    RAISE NOTICE '[BACKUP] Job iniciado: % | Tipo: % | DB size: %',
        v_id, p_type, pg_size_pretty(v_db_size);

    RETURN v_id;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- SP: Registrar fin de backup (llamado desde bash)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE backups.sp_end_backup(
    p_backup_id     UUID,
    p_status        TEXT,
    p_file_name     TEXT    DEFAULT NULL,
    p_file_size     BIGINT  DEFAULT NULL,
    p_checksum_md5  TEXT    DEFAULT NULL,
    p_checksum_sha  TEXT    DEFAULT NULL,
    p_error_msg     TEXT    DEFAULT NULL
)
LANGUAGE plpgsql
SECURITY DEFINER AS $$
BEGIN
    UPDATE backups.backup_history SET
        finished_at     = NOW(),
        duration_sec    = ROUND(EXTRACT(EPOCH FROM (NOW() - started_at))::numeric, 2),
        status          = p_status,
        file_name       = p_file_name,
        file_size_bytes = p_file_size,
        checksum_md5    = p_checksum_md5,
        checksum_sha256 = p_checksum_sha,
        error_message   = p_error_msg
    WHERE backup_id = p_backup_id;

    IF p_status = 'success' THEN
        RAISE NOTICE '[BACKUP] ✅ Completado: % | Tamaño: % | Duración: %s seg',
            p_backup_id,
            pg_size_pretty(COALESCE(p_file_size, 0)),
            (SELECT duration_sec FROM backups.backup_history WHERE backup_id = p_backup_id);
    ELSE
        RAISE WARNING '[BACKUP] ❌ Error en %: %', p_backup_id, p_error_msg;
    END IF;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- SP: Limpiar backups expirados del registro
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE backups.sp_purge_expired(
    p_dry_run BOOLEAN DEFAULT FALSE
)
LANGUAGE plpgsql AS $$
DECLARE
    v_count INT;
BEGIN
    IF p_dry_run THEN
        SELECT COUNT(*) INTO v_count
        FROM backups.backup_history
        WHERE expires_at < CURRENT_DATE
          AND deleted_at IS NULL
          AND status = 'success';
        RAISE NOTICE '[BACKUP PURGE] Dry-run: % backups expirados (sin eliminar)', v_count;
    ELSE
        UPDATE backups.backup_history
        SET deleted_at = NOW()
        WHERE expires_at < CURRENT_DATE
          AND deleted_at IS NULL
          AND status = 'success'
          AND backup_id NOT IN (
              -- Preservar mínimo de copias por tipo
              SELECT backup_id FROM (
                  SELECT backup_id,
                         ROW_NUMBER() OVER (PARTITION BY backup_type ORDER BY started_at DESC) AS rn,
                         rp.min_copies
                  FROM backups.backup_history bh
                  JOIN backups.retention_policy rp USING (backup_type)
              ) ranked
              WHERE rn <= min_copies
          );
        GET DIAGNOSTICS v_count = ROW_COUNT;
        RAISE NOTICE '[BACKUP PURGE] % backups marcados como eliminados', v_count;
    END IF;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- VISTAS DE MONITOREO
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW backups.v_backup_dashboard AS
SELECT
    backup_id,
    backup_type,
    backup_method,
    database_name,
    status,
    started_at,
    duration_sec || 's'              AS duration,
    pg_size_pretty(file_size_bytes)  AS file_size,
    pg_size_pretty(db_size_bytes)    AS db_size,
    file_name,
    expires_at,
    CASE WHEN expires_at < CURRENT_DATE THEN '⚠️ EXPIRADO'
         WHEN expires_at = CURRENT_DATE THEN '🟡 HOY'
         ELSE '✅ Vigente'
    END                              AS retention_status,
    error_message,
    triggered_by
FROM backups.backup_history
ORDER BY started_at DESC;

CREATE OR REPLACE VIEW backups.v_backup_stats AS
SELECT
    backup_type,
    COUNT(*)                                              AS total_backups,
    COUNT(*) FILTER (WHERE status = 'success')           AS successful,
    COUNT(*) FILTER (WHERE status = 'error')             AS failed,
    ROUND(AVG(duration_sec)::numeric, 1)                 AS avg_duration_sec,
    pg_size_pretty(AVG(file_size_bytes)::bigint)         AS avg_file_size,
    pg_size_pretty(SUM(file_size_bytes))                 AS total_size_stored,
    MAX(started_at)                                      AS last_backup,
    MIN(started_at)                                      AS first_backup
FROM backups.backup_history
WHERE deleted_at IS NULL
GROUP BY backup_type;
