-- ============================================================
-- sync/05_sync_procedures.sql
-- Stored Procedures de Sincronización Multi-Database
-- con Sistema de Logging de Errores Robusto
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- FUNCIÓN AUXILIAR: Registrar inicio de job
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION sync.begin_job(
    p_job_name  TEXT,
    p_source    TEXT,
    p_target    TEXT,
    p_context   JSONB DEFAULT '{}'::jsonb
)
RETURNS BIGINT
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
    v_log_id BIGINT;
BEGIN
    INSERT INTO public.sync_log
        (sync_job, source_db, target_db, started_at, status, extra_context)
    VALUES
        (p_job_name, p_source, p_target, NOW(), 'running', p_context)
    RETURNING log_id INTO v_log_id;

    RAISE NOTICE '[SYNC] Job iniciado: % (log_id=%) | % → %',
        p_job_name, v_log_id, p_source, p_target;

    RETURN v_log_id;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- FUNCIÓN AUXILIAR: Registrar finalización exitosa
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION sync.end_job(
    p_log_id    BIGINT,
    p_inserted  INT DEFAULT 0,
    p_updated   INT DEFAULT 0,
    p_skipped   INT DEFAULT 0,
    p_read      INT DEFAULT 0
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    UPDATE public.sync_log
    SET
        finished_at   = NOW(),
        status        = 'success',
        rows_read     = p_read,
        rows_inserted = p_inserted,
        rows_updated  = p_updated,
        rows_skipped  = p_skipped,
        error_message = NULL
    WHERE log_id = p_log_id;

    RAISE NOTICE '[SYNC] Job % completado | INSERT=% UPDATE=% SKIP=% (%.3f seg)',
        p_log_id, p_inserted, p_updated, p_skipped,
        EXTRACT(EPOCH FROM (NOW() - (SELECT started_at FROM public.sync_log
                                     WHERE log_id = p_log_id)));
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- FUNCIÓN AUXILIAR: Registrar error
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION sync.log_error(
    p_log_id  BIGINT,
    p_message TEXT,
    p_detail  TEXT  DEFAULT NULL,
    p_partial BOOLEAN DEFAULT FALSE
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    UPDATE public.sync_log
    SET
        finished_at   = NOW(),
        status        = CASE WHEN p_partial THEN 'partial' ELSE 'error' END,
        error_message = p_message,
        error_detail  = p_detail
    WHERE log_id = p_log_id;

    RAISE WARNING '[SYNC ERROR] log_id=% | % | %',
        p_log_id, p_message, COALESCE(p_detail, 'sin detalle');
END;
$$;


-- ═════════════════════════════════════════════════════════════
--  PROCEDURE 1: Sincronizar Clientes MySQL → PostgreSQL cache
-- ─────────────────────────────────────────────────────────────
--  Lee fdw_mysql.customers y mantiene public.customers_cache
--  actualizado con solo los registros modificados desde la
--  última sync (incremental por updated_at).
--
--  PARÁMETROS:
--    p_incremental: TRUE = solo cambios recientes
--                   FALSE = resync completo
--    p_batch_size:  Número de filas por commit (control memoria)
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE PROCEDURE sync.sync_customers_from_mysql(
    p_incremental BOOLEAN DEFAULT TRUE,
    p_batch_size  INT     DEFAULT 500
)
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
    v_log_id    BIGINT;
    v_inserted  INT := 0;
    v_updated   INT := 0;
    v_skipped   INT := 0;
    v_read      INT := 0;
    v_cutoff    TIMESTAMPTZ;
    v_batch_ins INT;
    v_batch_upd INT;
    v_err_msg   TEXT;
    v_err_detail TEXT;
    v_err_hint  TEXT;
BEGIN
    -- ── Iniciar log de sincronización ─────────────────────────
    v_log_id := sync.begin_job(
        'sync_customers_mysql_to_pg',
        'mysql:crm_db.customers',
        'pg:public.customers_cache',
        jsonb_build_object(
            'incremental', p_incremental,
            'batch_size',  p_batch_size
        )
    );

    -- ── Determinar ventana de sincronización ──────────────────
    IF p_incremental THEN
        SELECT COALESCE(MAX(mysql_updated_at), '1970-01-01'::timestamptz)
        INTO v_cutoff
        FROM public.customers_cache;

        RAISE NOTICE '[SYNC] Modo incremental. Cutoff: %', v_cutoff;
    ELSE
        v_cutoff := '1970-01-01'::timestamptz;
        RAISE NOTICE '[SYNC] Modo full resync';
    END IF;

    -- ── Bloque principal con manejo de errores ─────────────────
    BEGIN

        -- Contar registros a procesar
        SELECT COUNT(*) INTO v_read
        FROM fdw_mysql.customers
        WHERE updated_at > v_cutoff
          AND is_active = TRUE;

        RAISE NOTICE '[SYNC] Registros a procesar: %', v_read;

        -- ── UPSERT en lotes ────────────────────────────────────
        -- Insertar/actualizar registros de MySQL en la caché PG
        WITH source AS (
            SELECT
                c.customer_id,
                c.first_name || ' ' || c.last_name  AS full_name,
                c.email,
                c.loyalty_tier,
                c.region,
                c.updated_at                         AS mysql_updated_at,
                -- Contar órdenes que tiene en PG (join cross-schema)
                COALESCE(ord.cnt, 0)                 AS total_mysql_orders
            FROM fdw_mysql.customers c
            LEFT JOIN (
                SELECT external_customer_id, COUNT(*) AS cnt
                FROM public.orders
                WHERE status NOT IN ('cancelled','refunded')
                GROUP BY external_customer_id
            ) ord ON c.customer_id = ord.external_customer_id
            WHERE c.updated_at > v_cutoff
              AND c.is_active = TRUE
            LIMIT p_batch_size
        ),
        upsert_result AS (
            INSERT INTO public.customers_cache
                (customer_id, full_name, email, loyalty_tier, region,
                 total_mysql_orders, synced_at, mysql_updated_at)
            SELECT
                customer_id, full_name, email, loyalty_tier, region,
                total_mysql_orders, NOW(), mysql_updated_at
            FROM source
            ON CONFLICT (customer_id) DO UPDATE SET
                full_name          = EXCLUDED.full_name,
                email              = EXCLUDED.email,
                loyalty_tier       = EXCLUDED.loyalty_tier,
                region             = EXCLUDED.region,
                total_mysql_orders = EXCLUDED.total_mysql_orders,
                synced_at          = NOW(),
                mysql_updated_at   = EXCLUDED.mysql_updated_at
            WHERE
                -- Solo actualizar si hay cambios reales (evitar writes innecesarios)
                customers_cache.full_name       IS DISTINCT FROM EXCLUDED.full_name
                OR customers_cache.loyalty_tier IS DISTINCT FROM EXCLUDED.loyalty_tier
                OR customers_cache.region       IS DISTINCT FROM EXCLUDED.region
            RETURNING xmax   -- xmax=0 → INSERT, xmax>0 → UPDATE
        )
        SELECT
            COUNT(*) FILTER (WHERE xmax = 0) AS ins,
            COUNT(*) FILTER (WHERE xmax > 0) AS upd
        INTO v_batch_ins, v_batch_upd
        FROM upsert_result;

        v_inserted := v_inserted + COALESCE(v_batch_ins, 0);
        v_updated  := v_updated  + COALESCE(v_batch_upd, 0);
        v_skipped  := v_read - v_inserted - v_updated;

        -- ── Actualizar log con estado parcial ─────────────────
        UPDATE public.sync_log
        SET rows_read     = v_read,
            rows_inserted = v_inserted,
            rows_updated  = v_updated,
            rows_skipped  = v_skipped
        WHERE log_id = v_log_id;

        -- ── Validación de integridad post-sync ─────────────────
        DECLARE
            v_orphan_count INT;
        BEGIN
            SELECT COUNT(*) INTO v_orphan_count
            FROM public.customers_cache cc
            WHERE NOT EXISTS (
                SELECT 1 FROM fdw_mysql.customers mc
                WHERE mc.customer_id = cc.customer_id
            );

            IF v_orphan_count > 0 THEN
                RAISE WARNING '[SYNC] Detectados % registros huérfanos en cache '
                              '(no existen en MySQL). Considerar limpieza.',
                    v_orphan_count;

                UPDATE public.sync_log
                SET extra_context = extra_context ||
                    jsonb_build_object('orphan_records', v_orphan_count)
                WHERE log_id = v_log_id;
            END IF;
        END;

    EXCEPTION
        -- Error de conexión al FDW (MySQL caído, credenciales incorrectas)
        WHEN fdw_error THEN
            GET STACKED DIAGNOSTICS
                v_err_msg    = MESSAGE_TEXT,
                v_err_detail = PG_EXCEPTION_DETAIL;

            PERFORM sync.log_error(
                v_log_id,
                'FDW connection error to MySQL: ' || v_err_msg,
                v_err_detail,
                FALSE  -- Error total, no parcial
            );
            RAISE; -- Re-raise para que el caller lo sepa

        -- Error de datos (tipo incorrecto, violación de constraint)
        WHEN data_exception OR not_null_violation OR check_violation THEN
            GET STACKED DIAGNOSTICS
                v_err_msg    = MESSAGE_TEXT,
                v_err_detail = PG_EXCEPTION_DETAIL;

            PERFORM sync.log_error(
                v_log_id,
                'Data integrity error during MySQL sync: ' || v_err_msg,
                v_err_detail,
                TRUE  -- Parcial: algo se procesó antes del error
            );

            UPDATE public.sync_log
            SET rows_inserted = v_inserted,
                rows_updated  = v_updated,
                rows_skipped  = v_skipped,
                rows_read     = v_read
            WHERE log_id = v_log_id;

        -- Cualquier otro error
        WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS
                v_err_msg    = MESSAGE_TEXT,
                v_err_detail = PG_EXCEPTION_DETAIL;

            PERFORM sync.log_error(
                v_log_id,
                'Unexpected error in sync_customers_from_mysql: ' || v_err_msg,
                'SQLSTATE: ' || SQLSTATE || ' | ' || COALESCE(v_err_detail, ''),
                v_inserted > 0 OR v_updated > 0  -- Parcial si algo se procesó
            );

            UPDATE public.sync_log
            SET rows_inserted = v_inserted,
                rows_updated  = v_updated
            WHERE log_id = v_log_id;
    END;

    -- ── Registrar éxito ────────────────────────────────────────
    IF (SELECT status FROM public.sync_log WHERE log_id = v_log_id) = 'running' THEN
        PERFORM sync.end_job(v_log_id, v_inserted, v_updated, v_skipped, v_read);
    END IF;

END;
$$;

COMMENT ON PROCEDURE sync.sync_customers_from_mysql IS
'Sincroniza fdw_mysql.customers → public.customers_cache.
Modo incremental: solo filas con updated_at > último sync.
Modo full: resync completo. Logging robusto en sync_log.
Maneja: FDW offline, errores de datos, registros huérfanos.';


-- ═════════════════════════════════════════════════════════════
--  PROCEDURE 2: Ingestar Eventos MongoDB → PostgreSQL cache
-- ─────────────────────────────────────────════════════════════
--  Lee fdw_mongo.events (últimas N horas) y materializa los
--  eventos en public.events_cache para queries rápidos.
--  Incluye deduplicación por mongo_id.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE PROCEDURE sync.ingest_mongo_events(
    p_hours_back  INT DEFAULT 24,
    p_event_types TEXT[] DEFAULT NULL  -- NULL = todos los tipos
)
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
    v_log_id    BIGINT;
    v_inserted  INT := 0;
    v_skipped   INT := 0;
    v_read      INT := 0;
    v_err_msg   TEXT;
    v_err_detail TEXT;
    v_deleted   INT := 0;
BEGIN
    -- ── Iniciar log ────────────────────────────────────────────
    v_log_id := sync.begin_job(
        'ingest_mongo_events',
        'mongo:analytics_db.events',
        'pg:public.events_cache',
        jsonb_build_object(
            'hours_back',  p_hours_back,
            'event_types', COALESCE(p_event_types::text, 'all')
        )
    );

    BEGIN
        -- ── Limpiar cache expirado (>24h) para controlar tamaño ─
        DELETE FROM public.events_cache
        WHERE synced_at < NOW() - INTERVAL '24 hours';

        GET DIAGNOSTICS v_deleted = ROW_COUNT;
        RAISE NOTICE '[SYNC] Eventos expirados eliminados del cache: %', v_deleted;

        -- ── Contar registros fuente ────────────────────────────
        SELECT COUNT(*) INTO v_read
        FROM fdw_mongo.events
        WHERE event_timestamp >= NOW() - (p_hours_back || ' hours')::interval
          AND (p_event_types IS NULL OR event_type = ANY(p_event_types));

        RAISE NOTICE '[SYNC] Eventos a ingestar desde MongoDB: %', v_read;

        -- ── Ingestar con deduplicación por mongo_id ────────────
        WITH new_events AS (
            SELECT
                e._id                AS mongo_id,
                e.customer_id,
                e.event_type,
                e.product_id,
                e.session_id,
                e.event_timestamp,
                e.properties
            FROM fdw_mongo.events e
            WHERE e.event_timestamp >= NOW() - (p_hours_back || ' hours')::interval
              AND (p_event_types IS NULL OR e.event_type = ANY(p_event_types))
              -- Excluir ya existentes (deduplicación)
              AND NOT EXISTS (
                  SELECT 1 FROM public.events_cache ec
                  WHERE ec.mongo_id = e._id
              )
        ),
        inserted AS (
            INSERT INTO public.events_cache
                (mongo_id, customer_id, event_type, product_id, session_id,
                 event_timestamp, properties, synced_at)
            SELECT
                mongo_id, customer_id, event_type, product_id, session_id,
                event_timestamp, properties, NOW()
            FROM new_events
            RETURNING event_id
        )
        SELECT COUNT(*) INTO v_inserted FROM inserted;

        v_skipped := v_read - v_inserted;

        -- ── Validación: detectar eventos sin customer válido ────
        DECLARE
            v_orphan_events INT;
        BEGIN
            SELECT COUNT(*) INTO v_orphan_events
            FROM public.events_cache ec
            WHERE ec.synced_at >= NOW() - INTERVAL '5 minutes'
              AND NOT EXISTS (
                  SELECT 1 FROM fdw_mysql.customers mc
                  WHERE mc.customer_id = ec.customer_id
              )
              AND ec.customer_id IS NOT NULL;

            IF v_orphan_events > 0 THEN
                RAISE WARNING '[SYNC] % eventos con customer_id sin perfil en MySQL. '
                              'Posible lag en sincronización de clientes.',
                    v_orphan_events;

                UPDATE public.sync_log
                SET extra_context = extra_context ||
                    jsonb_build_object(
                        'events_without_mysql_profile', v_orphan_events,
                        'deleted_expired', v_deleted
                    )
                WHERE log_id = v_log_id;
            END IF;
        END;

    EXCEPTION
        WHEN fdw_error THEN
            GET STACKED DIAGNOSTICS
                v_err_msg    = MESSAGE_TEXT,
                v_err_detail = PG_EXCEPTION_DETAIL;

            PERFORM sync.log_error(
                v_log_id,
                'FDW connection error to MongoDB: ' || v_err_msg,
                v_err_detail,
                FALSE
            );
            RAISE;

        WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS
                v_err_msg    = MESSAGE_TEXT,
                v_err_detail = PG_EXCEPTION_DETAIL;

            PERFORM sync.log_error(
                v_log_id,
                'Unexpected error in ingest_mongo_events: ' || v_err_msg,
                'SQLSTATE: ' || SQLSTATE || ' | ' || COALESCE(v_err_detail,''),
                v_inserted > 0
            );
    END;

    -- ── Registrar éxito ────────────────────────────────────────
    IF (SELECT status FROM public.sync_log WHERE log_id = v_log_id) = 'running' THEN
        PERFORM sync.end_job(v_log_id, v_inserted, 0, v_skipped, v_read);
    END IF;
END;
$$;


-- ═════════════════════════════════════════════════════════════
--  PROCEDURE 3: Orquestador de Sync completo (llama a los 2)
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE PROCEDURE sync.run_full_sync(
    p_incremental BOOLEAN DEFAULT TRUE
)
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
    v_master_log_id BIGINT;
    v_start         TIMESTAMPTZ := NOW();
    v_err_msg       TEXT;
BEGIN
    v_master_log_id := sync.begin_job(
        'FULL_SYNC_ORCHESTRATOR',
        'mysql + mongodb',
        'postgresql',
        jsonb_build_object('incremental', p_incremental, 'pid', pg_backend_pid())
    );

    RAISE NOTICE '══════════════════════════════════════════';
    RAISE NOTICE '  INICIO SYNC COMPLETO — %', NOW();
    RAISE NOTICE '══════════════════════════════════════════';

    -- Paso 1: Clientes desde MySQL
    RAISE NOTICE '▶ [1/2] Sincronizando clientes desde MySQL...';
    BEGIN
        CALL sync.sync_customers_from_mysql(p_incremental);
        RAISE NOTICE '✅ [1/2] Clientes OK';
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_err_msg = MESSAGE_TEXT;
        RAISE WARNING '❌ [1/2] Error en sync de clientes: %', v_err_msg;
        -- Continuar con el siguiente paso aunque falle este
    END;

    -- Paso 2: Eventos desde MongoDB
    RAISE NOTICE '▶ [2/2] Ingiriendo eventos desde MongoDB (últimas 24h)...';
    BEGIN
        CALL sync.ingest_mongo_events(24);
        RAISE NOTICE '✅ [2/2] Eventos OK';
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_err_msg = MESSAGE_TEXT;
        RAISE WARNING '❌ [2/2] Error en ingestión de eventos: %', v_err_msg;
    END;

    -- Finalizar log maestro
    PERFORM sync.end_job(
        v_master_log_id,
        p_read := (SELECT COALESCE(SUM(rows_read), 0) FROM public.sync_log
                   WHERE started_at >= v_start AND log_id != v_master_log_id)
    );

    RAISE NOTICE '══════════════════════════════════════════';
    RAISE NOTICE '  SYNC COMPLETO EN %.2f seg',
        EXTRACT(EPOCH FROM (NOW() - v_start));
    RAISE NOTICE '══════════════════════════════════════════';
END;
$$;


-- ─────────────────────────────────────────────────────────────
-- CREAR SCHEMA SYNC (si no existe) y mover funciones
-- ─────────────────────────────────────────────────────────────
CREATE SCHEMA IF NOT EXISTS sync;

-- Re-crear en schema correcto (las funciones arriba usan sync.*)
ALTER FUNCTION sync.begin_job   SET SCHEMA sync;
ALTER FUNCTION sync.end_job     SET SCHEMA sync;
ALTER FUNCTION sync.log_error   SET SCHEMA sync;


-- ─────────────────────────────────────────────────────────────
-- VISTAS DE MONITOREO DEL SISTEMA DE LOGGING
-- ─────────────────────────────────────────────────────────────

-- Vista: Resumen de sync jobs de las últimas 24h
CREATE OR REPLACE VIEW sync.v_sync_summary AS
SELECT
    sync_job,
    source_db,
    target_db,
    COUNT(*)                                              AS total_runs,
    COUNT(*) FILTER (WHERE status = 'success')           AS successful,
    COUNT(*) FILTER (WHERE status = 'error')             AS failed,
    COUNT(*) FILTER (WHERE status = 'partial')           AS partial,
    SUM(rows_inserted)                                    AS total_inserted,
    SUM(rows_updated)                                     AS total_updated,
    ROUND(AVG(EXTRACT(EPOCH FROM (finished_at - started_at))), 2) AS avg_duration_sec,
    MAX(finished_at)                                      AS last_run
FROM public.sync_log
WHERE started_at >= NOW() - INTERVAL '24 hours'
GROUP BY sync_job, source_db, target_db
ORDER BY last_run DESC NULLS LAST;

-- Vista: Errores recientes
CREATE OR REPLACE VIEW sync.v_recent_errors AS
SELECT
    log_id,
    sync_job,
    source_db,
    started_at,
    status,
    error_message,
    LEFT(error_detail, 200)  AS error_detail_truncated,
    extra_context
FROM public.sync_log
WHERE status IN ('error','partial')
  AND started_at >= NOW() - INTERVAL '7 days'
ORDER BY started_at DESC;

COMMENT ON VIEW sync.v_sync_summary IS 'Resumen de jobs de sync ejecutados en las últimas 24h';
COMMENT ON VIEW sync.v_recent_errors IS 'Errores y sincronizaciones parciales de los últimos 7 días';


-- ─────────────────────────────────────────────────────────────
-- PRUEBA DEL SISTEMA DE SYNC
-- ─────────────────────────────────────────────────────────────
DO $$
BEGIN
    CALL sync.run_full_sync(TRUE);

    RAISE NOTICE '';
    RAISE NOTICE '=== Resultado del Sync ===';
END;
$$;

-- Ver resultados del sync
SELECT * FROM sync.v_sync_summary;
SELECT * FROM sync.v_recent_errors LIMIT 10;
