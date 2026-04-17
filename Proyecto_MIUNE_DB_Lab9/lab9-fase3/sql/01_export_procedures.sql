-- ============================================================
-- sql/01_export_procedures.sql
-- Stored Procedures de Exportación: CSV, JSON, Parquet
-- El SP coordina el proceso; Python maneja la escritura física
-- ============================================================

CREATE SCHEMA IF NOT EXISTS exports;

-- ─────────────────────────────────────────────────────────────
-- TABLA DE CONTROL DE EXPORTACIONES
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS exports.export_jobs (
    job_id          UUID          PRIMARY KEY DEFAULT uuid_generate_v4(),
    job_name        VARCHAR(200)  NOT NULL,
    export_format   VARCHAR(20)   NOT NULL CHECK (export_format IN ('csv','json','parquet','xlsx')),
    source_query    TEXT          NOT NULL,
    output_path     TEXT,
    compression     VARCHAR(20)   DEFAULT 'none' CHECK (compression IN ('none','gzip','snappy','lz4')),
    triggered_by    VARCHAR(100)  DEFAULT current_user,
    started_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    finished_at     TIMESTAMPTZ,
    status          VARCHAR(20)   NOT NULL DEFAULT 'pending'
                    CHECK (status IN ('pending','running','success','error')),
    rows_exported   BIGINT        DEFAULT 0,
    file_size_bytes BIGINT        DEFAULT 0,
    duration_ms     INT,
    error_message   TEXT,
    metadata        JSONB         DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_export_jobs_status  ON exports.export_jobs (status, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_export_jobs_format  ON exports.export_jobs (export_format, started_at DESC);

-- ─────────────────────────────────────────────────────────────
-- SP: Preparar y registrar un job de exportación CSV
-- La escritura física la realiza Python con COPY TO o pandas
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE exports.sp_export_csv(
    p_query       TEXT,
    p_output_path TEXT,
    p_job_name    TEXT    DEFAULT 'export_csv',
    p_delimiter   TEXT    DEFAULT ',',
    p_header      BOOLEAN DEFAULT TRUE,
    p_encoding    TEXT    DEFAULT 'UTF8'
)
LANGUAGE plpgsql
SECURITY DEFINER AS $$
DECLARE
    v_job_id    UUID    := uuid_generate_v4();
    v_row_count BIGINT  := 0;
    v_tmp_table TEXT    := 'tmp_export_' || replace(v_job_id::text, '-', '_');
    v_err_msg   TEXT;
BEGIN
    RAISE NOTICE '[EXPORT CSV] Iniciando job: %', p_job_name;
    RAISE NOTICE '[EXPORT CSV] Output: %', p_output_path;

    -- Registrar inicio del job
    INSERT INTO exports.export_jobs
        (job_id, job_name, export_format, source_query, output_path, status, metadata)
    VALUES (
        v_job_id, p_job_name, 'csv', p_query, p_output_path, 'running',
        jsonb_build_object(
            'delimiter', p_delimiter,
            'header',    p_header,
            'encoding',  p_encoding
        )
    );

    BEGIN
        -- Validar que la query es ejecutable y contar filas
        EXECUTE format('CREATE TEMP TABLE %I AS %s', v_tmp_table, p_query);
        EXECUTE format('SELECT COUNT(*) FROM %I', v_tmp_table) INTO v_row_count;

        RAISE NOTICE '[EXPORT CSV] Filas a exportar: %', v_row_count;

        -- Exportar con COPY TO (PostgreSQL nativo, máxima velocidad)
        EXECUTE format(
            'COPY %I TO %L WITH (FORMAT CSV, HEADER %s, DELIMITER %L, ENCODING %L)',
            v_tmp_table, p_output_path,
            CASE WHEN p_header THEN 'TRUE' ELSE 'FALSE' END,
            p_delimiter, p_encoding
        );

        -- Actualizar job como exitoso
        UPDATE exports.export_jobs SET
            finished_at   = NOW(),
            status        = 'success',
            rows_exported = v_row_count,
            duration_ms   = EXTRACT(MILLISECONDS FROM (NOW() - started_at))::INT
        WHERE job_id = v_job_id;

        RAISE NOTICE '[EXPORT CSV] ✅ Completado. Filas: % | Path: %', v_row_count, p_output_path;

    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_err_msg = MESSAGE_TEXT;

        UPDATE exports.export_jobs SET
            finished_at   = NOW(),
            status        = 'error',
            error_message = v_err_msg
        WHERE job_id = v_job_id;

        RAISE WARNING '[EXPORT CSV] ❌ Error: %', v_err_msg;
    END;

    -- Limpiar tabla temporal
    EXECUTE format('DROP TABLE IF EXISTS %I', v_tmp_table);

END;
$$;

-- ─────────────────────────────────────────────────────────────
-- SP: Exportar a JSON (usando json_agg + COPY)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE exports.sp_export_json(
    p_query       TEXT,
    p_output_path TEXT,
    p_job_name    TEXT    DEFAULT 'export_json',
    p_pretty      BOOLEAN DEFAULT FALSE,
    p_root_key    TEXT    DEFAULT 'data'
)
LANGUAGE plpgsql
SECURITY DEFINER AS $$
DECLARE
    v_job_id    UUID   := uuid_generate_v4();
    v_row_count BIGINT := 0;
    v_json_file TEXT;
    v_err_msg   TEXT;
BEGIN
    RAISE NOTICE '[EXPORT JSON] Iniciando job: %', p_job_name;

    INSERT INTO exports.export_jobs
        (job_id, job_name, export_format, source_query, output_path, status, metadata)
    VALUES (
        v_job_id, p_job_name, 'json', p_query, p_output_path, 'running',
        jsonb_build_object('pretty', p_pretty, 'root_key', p_root_key)
    );

    BEGIN
        -- Contar filas fuente
        EXECUTE 'SELECT COUNT(*) FROM (' || p_query || ') _q' INTO v_row_count;

        -- Generar JSON y exportar con COPY
        -- La función json_agg convierte todo el resultado en un array JSON
        IF p_pretty THEN
            EXECUTE format(
                'COPY (SELECT jsonb_pretty(jsonb_build_object(%L, json_agg(row_to_json(t)))) '
                '      FROM (%s) t) '
                'TO %L',
                p_root_key, p_query, p_output_path
            );
        ELSE
            EXECUTE format(
                'COPY (SELECT json_build_object(%L, json_agg(row_to_json(t))) '
                '      FROM (%s) t) '
                'TO %L',
                p_root_key, p_query, p_output_path
            );
        END IF;

        UPDATE exports.export_jobs SET
            finished_at   = NOW(),
            status        = 'success',
            rows_exported = v_row_count,
            duration_ms   = EXTRACT(MILLISECONDS FROM (NOW() - started_at))::INT
        WHERE job_id = v_job_id;

        RAISE NOTICE '[EXPORT JSON] ✅ % filas → %', v_row_count, p_output_path;

    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_err_msg = MESSAGE_TEXT;
        UPDATE exports.export_jobs SET
            finished_at = NOW(), status = 'error', error_message = v_err_msg
        WHERE job_id = v_job_id;
        RAISE WARNING '[EXPORT JSON] ❌ %', v_err_msg;
    END;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- SP: Exportar snapshot para Parquet (vía Python + Arrow)
-- Este SP prepara la query y registra el job; Python hace la escritura
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE exports.sp_export_parquet(
    p_query       TEXT,
    p_output_path TEXT,
    p_job_name    TEXT    DEFAULT 'export_parquet',
    p_compression TEXT    DEFAULT 'snappy',
    p_row_group   INT     DEFAULT 100000
)
LANGUAGE plpgsql
SECURITY DEFINER AS $$
DECLARE
    v_job_id UUID := uuid_generate_v4();
    v_row_count BIGINT;
BEGIN
    -- Parquet requiere escritura binaria, Python hace el trabajo pesado
    -- Este SP solo registra el job y prepara la vista temporal
    EXECUTE 'SELECT COUNT(*) FROM (' || p_query || ') _q' INTO v_row_count;

    INSERT INTO exports.export_jobs
        (job_id, job_name, export_format, source_query, output_path,
         compression, status, rows_exported, metadata)
    VALUES (
        v_job_id, p_job_name, 'parquet', p_query, p_output_path,
        p_compression, 'pending', v_row_count,
        jsonb_build_object(
            'row_group_size', p_row_group,
            'compression',    p_compression,
            'estimated_rows', v_row_count,
            'note', 'Python handler required for binary Parquet write'
        )
    );

    RAISE NOTICE '[EXPORT PARQUET] Job registrado: % (% filas)', v_job_id, v_row_count;
    RAISE NOTICE '[EXPORT PARQUET] Output: % | Compresión: %', p_output_path, p_compression;
    RAISE NOTICE '[EXPORT PARQUET] Ejecutar Python: python -m python.export.export_parquet --job-id %', v_job_id;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- SP MAESTRO: Exportación completa de todos los datasets
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE exports.sp_exportar_todo(
    p_base_path   TEXT    DEFAULT '/tmp/exports',
    p_formats     TEXT[]  DEFAULT ARRAY['csv','json','parquet'],
    p_triggered_by TEXT   DEFAULT current_user
)
LANGUAGE plpgsql AS $$
DECLARE
    v_today TEXT := TO_CHAR(NOW(), 'YYYY-MM-DD');
    v_ts    TEXT := TO_CHAR(NOW(), 'YYYYMMDD_HH24MISS');
BEGIN
    RAISE NOTICE '════════════════════════════════════════════';
    RAISE NOTICE '  EXPORTACIÓN COMPLETA — %', NOW();
    RAISE NOTICE '  Base path: %', p_base_path;
    RAISE NOTICE '  Formatos: %', array_to_string(p_formats, ', ');
    RAISE NOTICE '════════════════════════════════════════════';

    -- ── CSV ──────────────────────────────────────────────────
    IF 'csv' = ANY(p_formats) THEN

        CALL exports.sp_export_csv(
            'SELECT * FROM public.productos_maestros WHERE activo = TRUE',
            p_base_path || '/csv/productos_' || v_ts || '.csv',
            'productos_activos_' || v_ts
        );

        CALL exports.sp_export_csv(
            'SELECT * FROM public.clientes_maestros WHERE activo = TRUE',
            p_base_path || '/csv/clientes_' || v_ts || '.csv',
            'clientes_activos_' || v_ts
        );

        CALL exports.sp_export_csv(
            'SELECT * FROM public.tipos_cambio WHERE fecha >= CURRENT_DATE - 30',
            p_base_path || '/csv/tipos_cambio_' || v_ts || '.csv',
            'tipos_cambio_30d_' || v_ts
        );

        CALL exports.sp_export_csv(
            'SELECT * FROM public.ventas_historicas ORDER BY periodo_anio, periodo_mes',
            p_base_path || '/csv/ventas_historicas_' || v_ts || '.csv',
            'ventas_historicas_' || v_ts
        );

    END IF;

    -- ── JSON ─────────────────────────────────────────────────
    IF 'json' = ANY(p_formats) THEN

        CALL exports.sp_export_json(
            $$SELECT p.sku, p.nombre, p.categoria, p.precio_lista,
                     p.costo, p.proveedor, p.activo
              FROM public.productos_maestros p
              WHERE p.activo = TRUE
              ORDER BY p.categoria, p.sku$$,
            p_base_path || '/json/catalogo_productos_' || v_ts || '.json',
            'catalogo_productos_' || v_ts,
            TRUE   -- pretty
        );

        CALL exports.sp_export_json(
            $$SELECT tc.fecha, tc.base_currency, tc.target_currency, tc.tasa
              FROM public.tipos_cambio tc
              WHERE tc.fecha >= CURRENT_DATE - 7
              ORDER BY tc.fecha DESC, tc.target_currency$$,
            p_base_path || '/json/tipos_cambio_7d_' || v_ts || '.json',
            'tipos_cambio_7d_' || v_ts,
            FALSE
        );

    END IF;

    -- ── Parquet (registrar jobs para Python) ─────────────────
    IF 'parquet' = ANY(p_formats) THEN

        CALL exports.sp_export_parquet(
            'SELECT * FROM public.ventas_historicas ORDER BY periodo_anio, periodo_mes',
            p_base_path || '/parquet/ventas_historicas_' || v_ts || '.parquet',
            'ventas_hist_parquet_' || v_ts,
            'snappy'
        );

        CALL exports.sp_export_parquet(
            'SELECT * FROM cdc.change_log WHERE changed_at >= NOW() - INTERVAL ''30 days''',
            p_base_path || '/parquet/cdc_log_30d_' || v_ts || '.parquet',
            'cdc_log_30d_' || v_ts,
            'gzip'
        );

    END IF;

    RAISE NOTICE '════════════════════════════════════════════';
    RAISE NOTICE '  Exportación registrada. Ver: SELECT * FROM exports.export_jobs ORDER BY started_at DESC LIMIT 10;';
    RAISE NOTICE '════════════════════════════════════════════';
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- VISTA DE MONITOREO DE EXPORTACIONES
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW exports.v_export_dashboard AS
SELECT
    job_id,
    job_name,
    export_format,
    status,
    rows_exported,
    pg_size_pretty(file_size_bytes)          AS file_size,
    duration_ms || ' ms'                     AS duration,
    started_at,
    finished_at,
    output_path,
    error_message
FROM exports.export_jobs
ORDER BY started_at DESC;

COMMENT ON VIEW exports.v_export_dashboard IS 'Dashboard de jobs de exportación con métricas de performance';
