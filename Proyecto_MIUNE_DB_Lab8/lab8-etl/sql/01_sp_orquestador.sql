-- ============================================================
-- sql/01_sp_orquestador.sql
-- Stored Procedure Orquestador: sp_ejecutar_etl_completo()
-- Coordina los 4 escenarios de importación y consolida logging
-- ============================================================

CREATE OR REPLACE PROCEDURE etl.sp_ejecutar_etl_completo(
    p_triggered_by   TEXT    DEFAULT 'manual',
    p_run_csv        BOOLEAN DEFAULT TRUE,
    p_run_json       BOOLEAN DEFAULT TRUE,
    p_run_excel      BOOLEAN DEFAULT TRUE,
    p_run_api        BOOLEAN DEFAULT TRUE,
    p_dry_run        BOOLEAN DEFAULT FALSE   -- TRUE: solo valida, no escribe
)
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
    v_run_id         UUID    := uuid_generate_v4();
    v_started        TIMESTAMPTZ := NOW();
    v_scenarios_ok   INT     := 0;
    v_scenarios_err  INT     := 0;
    v_total_in       BIGINT  := 0;
    v_total_out      BIGINT  := 0;
    v_errors         TEXT[]  := ARRAY[]::TEXT[];

    -- Contadores por escenario
    v_rows_in        BIGINT;
    v_rows_out       BIGINT;
    v_step_id        BIGINT;
    v_err_msg        TEXT;

    -- Estado de tablas destino antes del run
    v_pre_productos  BIGINT;
    v_pre_clientes   BIGINT;
    v_pre_ventas     BIGINT;
    v_pre_tc         BIGINT;
    v_pre_staging    BIGINT;
BEGIN
    -- ══════════════════════════════════════════════════════════
    --  INICIALIZACIÓN
    -- ══════════════════════════════════════════════════════════
    IF p_dry_run THEN
        RAISE NOTICE '═══════════════════════════════════════════════════════';
        RAISE NOTICE '  ETL DRY RUN — Sin escrituras a producción';
        RAISE NOTICE '═══════════════════════════════════════════════════════';
    END IF;

    RAISE NOTICE '════════════════════════════════════════════════════════';
    RAISE NOTICE '  INICIO ETL COMPLETO — run_id: %', v_run_id;
    RAISE NOTICE '  Hora: % | Disparado por: %', NOW(), p_triggered_by;
    RAISE NOTICE '════════════════════════════════════════════════════════';

    -- Snapshot de filas antes del run (baseline para métricas)
    SELECT COUNT(*) INTO v_pre_productos FROM public.productos_maestros;
    SELECT COUNT(*) INTO v_pre_clientes  FROM public.clientes_maestros;
    SELECT COUNT(*) INTO v_pre_ventas    FROM public.ventas_historicas;
    SELECT COUNT(*) INTO v_pre_tc        FROM public.tipos_cambio;
    SELECT COUNT(*) INTO v_pre_staging   FROM staging.transacciones_raw;

    -- Registrar inicio del run maestro
    INSERT INTO etl.etl_runs (run_id, run_name, triggered_by, started_at, status, metadata)
    VALUES (
        v_run_id,
        'ETL_COMPLETO_' || TO_CHAR(NOW(), 'YYYYMMDD_HH24MISS'),
        p_triggered_by,
        v_started,
        'running',
        jsonb_build_object(
            'dry_run',       p_dry_run,
            'scenarios',     jsonb_build_object(
                'csv',   p_run_csv,
                'json',  p_run_json,
                'excel', p_run_excel,
                'api',   p_run_api
            ),
            'baseline', jsonb_build_object(
                'productos',  v_pre_productos,
                'clientes',   v_pre_clientes,
                'ventas',     v_pre_ventas,
                'tipos_cambio', v_pre_tc,
                'staging_tx', v_pre_staging
            )
        )
    );

    -- ══════════════════════════════════════════════════════════
    --  ESCENARIO 1: DATOS MAESTROS CSV
    -- ══════════════════════════════════════════════════════════
    IF p_run_csv THEN
        RAISE NOTICE '';
        RAISE NOTICE '▶ [1/4] Escenario CSV — Datos Maestros';
        BEGIN
            INSERT INTO etl.etl_step_log
                (run_id, scenario, step_name, started_at, status)
            VALUES (v_run_id, 'csv', 'sp_csv_pre_check', NOW(), 'running')
            RETURNING step_id INTO v_step_id;

            -- Validar que la tabla destino existe y está accesible
            SELECT COUNT(*) INTO v_rows_in FROM public.productos_maestros;
            SELECT COUNT(*) INTO v_rows_out FROM public.clientes_maestros;

            -- Nota: la carga real la hace Python con COPY + UPSERT
            -- Este SP registra el contexto y puede hacer validaciones post-carga
            RAISE NOTICE '  ✓ Tablas destino: productos_maestros=%, clientes_maestros=%',
                v_rows_in, v_rows_out;

            -- Limpieza de datos inválidos post-carga (sanidad)
            IF NOT p_dry_run THEN
                -- Marcar inactivos los productos con precio_lista = 0 y sin costo
                UPDATE public.productos_maestros
                SET activo = FALSE, etl_updated_at = NOW()
                WHERE precio_lista = 0 AND costo = 0 AND activo = TRUE
                  AND etl_run_id = v_run_id;

                GET DIAGNOSTICS v_rows_out = ROW_COUNT;
                IF v_rows_out > 0 THEN
                    RAISE WARNING '  ⚠ % productos marcados inactivos (precio=0 y costo=0)', v_rows_out;
                END IF;
            END IF;

            -- Log paso exitoso
            UPDATE etl.etl_step_log
            SET finished_at = NOW(), status = 'success',
                rows_extracted = v_rows_in, rows_loaded = v_rows_in
            WHERE step_id = v_step_id;

            v_scenarios_ok  := v_scenarios_ok + 1;
            RAISE NOTICE '  ✅ Escenario CSV completado';

        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_err_msg = MESSAGE_TEXT;
            UPDATE etl.etl_step_log
            SET finished_at = NOW(), status = 'error',
                error_message = v_err_msg
            WHERE step_id = v_step_id;
            v_scenarios_err := v_scenarios_err + 1;
            v_errors := v_errors || ('CSV: ' || v_err_msg);
            RAISE WARNING '  ❌ Escenario CSV falló: %', v_err_msg;
        END;
    ELSE
        RAISE NOTICE '  ⏭ Escenario CSV omitido (p_run_csv=FALSE)';
    END IF;

    -- ══════════════════════════════════════════════════════════
    --  ESCENARIO 2: DATOS TRANSACCIONALES JSON → STAGING
    -- ══════════════════════════════════════════════════════════
    IF p_run_json THEN
        RAISE NOTICE '';
        RAISE NOTICE '▶ [2/4] Escenario JSON — Datos Transaccionales (Staging)';
        BEGIN
            INSERT INTO etl.etl_step_log
                (run_id, scenario, step_name, started_at, status)
            VALUES (v_run_id, 'json', 'sp_json_staging_promote', NOW(), 'running')
            RETURNING step_id INTO v_step_id;

            -- Promover staging no procesado al run actual
            SELECT COUNT(*) INTO v_rows_in
            FROM staging.transacciones_raw
            WHERE processed = FALSE;

            RAISE NOTICE '  → Registros en staging pendientes de procesar: %', v_rows_in;

            IF NOT p_dry_run AND v_rows_in > 0 THEN
                -- Validar JSON mínimo: debe tener transaction_id y amount
                UPDATE staging.transacciones_raw
                SET processing_error = 'Missing required fields: transaction_id or amount',
                    processed        = TRUE,
                    processed_at     = NOW()
                WHERE processed = FALSE
                  AND (
                      raw_json->>'transaction_id' IS NULL
                   OR raw_json->>'amount'         IS NULL
                  );

                GET DIAGNOSTICS v_rows_out = ROW_COUNT;
                IF v_rows_out > 0 THEN
                    RAISE WARNING '  ⚠ % registros JSON rechazados: campos requeridos ausentes', v_rows_out;
                    INSERT INTO etl.rejected_rows (step_id, run_id, scenario, source_file,
                                                    raw_data, rejection_reason)
                    SELECT v_step_id, v_run_id, 'json', source_file,
                           raw_json, 'Missing transaction_id or amount'
                    FROM staging.transacciones_raw
                    WHERE processed = TRUE AND processing_error IS NOT NULL
                      AND processed_at >= NOW() - INTERVAL '1 minute';
                END IF;

                -- Marcar el resto como procesados correctamente
                UPDATE staging.transacciones_raw
                SET processed = TRUE, processed_at = NOW(), run_id = v_run_id
                WHERE processed = FALSE;
            END IF;

            SELECT COUNT(*) INTO v_rows_out
            FROM staging.transacciones_raw WHERE run_id = v_run_id;

            UPDATE etl.etl_step_log
            SET finished_at = NOW(), status = 'success',
                rows_extracted  = v_rows_in,
                rows_loaded     = v_rows_out,
                rows_rejected   = GREATEST(0, v_rows_in - v_rows_out)
            WHERE step_id = v_step_id;

            v_total_in  := v_total_in  + v_rows_in;
            v_total_out := v_total_out + v_rows_out;
            v_scenarios_ok := v_scenarios_ok + 1;
            RAISE NOTICE '  ✅ Escenario JSON completado. Staging procesado: %', v_rows_out;

        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_err_msg = MESSAGE_TEXT;
            UPDATE etl.etl_step_log
            SET finished_at = NOW(), status = 'error', error_message = v_err_msg
            WHERE step_id = v_step_id;
            v_scenarios_err := v_scenarios_err + 1;
            v_errors := v_errors || ('JSON: ' || v_err_msg);
            RAISE WARNING '  ❌ Escenario JSON falló: %', v_err_msg;
        END;
    END IF;

    -- ══════════════════════════════════════════════════════════
    --  ESCENARIO 3: DATOS HISTÓRICOS EXCEL
    -- ══════════════════════════════════════════════════════════
    IF p_run_excel THEN
        RAISE NOTICE '';
        RAISE NOTICE '▶ [3/4] Escenario Excel — Datos Históricos';
        BEGIN
            INSERT INTO etl.etl_step_log
                (run_id, scenario, step_name, started_at, status)
            VALUES (v_run_id, 'excel', 'sp_excel_post_consolidation', NOW(), 'running')
            RETURNING step_id INTO v_step_id;

            SELECT COUNT(*) INTO v_rows_in  FROM public.ventas_historicas;
            SELECT COUNT(*) INTO v_rows_out
            FROM public.ventas_historicas WHERE etl_run_id = v_run_id;

            RAISE NOTICE '  → Total ventas históricas acumuladas: % | Este run: %',
                v_rows_in, v_rows_out;

            -- Post-procesamiento: calcular importe_neto si es NULL
            IF NOT p_dry_run THEN
                UPDATE public.ventas_historicas
                SET importe_neto = ROUND(
                        importe_bruto * (1 - COALESCE(descuento_pct, 0) / 100),
                    4)
                WHERE importe_neto IS NULL
                  AND etl_run_id = v_run_id;

                GET DIAGNOSTICS v_rows_out = ROW_COUNT;
                IF v_rows_out > 0 THEN
                    RAISE NOTICE '  → % filas con importe_neto calculado', v_rows_out;
                END IF;
            END IF;

            UPDATE etl.etl_step_log
            SET finished_at = NOW(), status = 'success',
                rows_extracted  = v_rows_in,
                rows_loaded     = v_rows_out
            WHERE step_id = v_step_id;

            v_total_in  := v_total_in  + v_rows_in;
            v_total_out := v_total_out + v_rows_out;
            v_scenarios_ok := v_scenarios_ok + 1;
            RAISE NOTICE '  ✅ Escenario Excel completado';

        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_err_msg = MESSAGE_TEXT;
            UPDATE etl.etl_step_log
            SET finished_at = NOW(), status = 'error', error_message = v_err_msg
            WHERE step_id = v_step_id;
            v_scenarios_err := v_scenarios_err + 1;
            v_errors := v_errors || ('Excel: ' || v_err_msg);
            RAISE WARNING '  ❌ Escenario Excel falló: %', v_err_msg;
        END;
    END IF;

    -- ══════════════════════════════════════════════════════════
    --  ESCENARIO 4: API REST — TIPOS DE CAMBIO
    -- ══════════════════════════════════════════════════════════
    IF p_run_api THEN
        RAISE NOTICE '';
        RAISE NOTICE '▶ [4/4] Escenario API — Tipos de Cambio';
        BEGIN
            INSERT INTO etl.etl_step_log
                (run_id, scenario, step_name, started_at, status)
            VALUES (v_run_id, 'api', 'sp_api_post_validation', NOW(), 'running')
            RETURNING step_id INTO v_step_id;

            SELECT COUNT(*) INTO v_rows_out
            FROM public.tipos_cambio WHERE etl_run_id = v_run_id;

            RAISE NOTICE '  → Tipos de cambio cargados en este run: %', v_rows_out;

            -- Validar que los tipos de cambio estén en rangos razonables
            IF NOT p_dry_run THEN
                -- Detectar tasas extremas (posible error de API)
                INSERT INTO etl.rejected_rows
                    (run_id, scenario, source_file, raw_data, rejection_reason)
                SELECT v_run_id, 'api', 'openexchangerates.org',
                       jsonb_build_object(
                           'fecha', fecha,
                           'target', target_currency,
                           'tasa', tasa
                       ),
                       'Tasa fuera de rango: ' || tasa::text
                FROM public.tipos_cambio
                WHERE etl_run_id = v_run_id
                  AND (tasa <= 0 OR tasa > 1000000);

                GET DIAGNOSTICS v_rows_in = ROW_COUNT;
                IF v_rows_in > 0 THEN
                    RAISE WARNING '  ⚠ % tasas de cambio con valores sospechosos detectadas', v_rows_in;
                END IF;
            END IF;

            UPDATE etl.etl_step_log
            SET finished_at = NOW(), status = 'success',
                rows_loaded = v_rows_out
            WHERE step_id = v_step_id;

            v_total_out := v_total_out + v_rows_out;
            v_scenarios_ok := v_scenarios_ok + 1;
            RAISE NOTICE '  ✅ Escenario API completado';

        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_err_msg = MESSAGE_TEXT;
            UPDATE etl.etl_step_log
            SET finished_at = NOW(), status = 'error', error_message = v_err_msg
            WHERE step_id = v_step_id;
            v_scenarios_err := v_scenarios_err + 1;
            v_errors := v_errors || ('API: ' || v_err_msg);
            RAISE WARNING '  ❌ Escenario API falló: %', v_err_msg;
        END;
    END IF;

    -- ══════════════════════════════════════════════════════════
    --  CIERRE Y REPORTE FINAL
    -- ══════════════════════════════════════════════════════════
    DECLARE
        v_final_status  VARCHAR(20);
        v_duration_sec  NUMERIC;
    BEGIN
        v_final_status := CASE
            WHEN v_scenarios_err = 0                         THEN 'success'
            WHEN v_scenarios_ok  = 0                         THEN 'error'
            ELSE 'partial'
        END;

        v_duration_sec := ROUND(EXTRACT(EPOCH FROM (NOW() - v_started))::numeric, 2);

        UPDATE etl.etl_runs SET
            finished_at      = NOW(),
            status           = v_final_status,
            scenarios_total  = (CASE WHEN p_run_csv   THEN 1 ELSE 0 END +
                                CASE WHEN p_run_json  THEN 1 ELSE 0 END +
                                CASE WHEN p_run_excel THEN 1 ELSE 0 END +
                                CASE WHEN p_run_api   THEN 1 ELSE 0 END),
            scenarios_ok     = v_scenarios_ok,
            scenarios_err    = v_scenarios_err,
            total_rows_in    = v_total_in,
            total_rows_out   = v_total_out,
            error_summary    = CASE WHEN array_length(v_errors,1) > 0
                                    THEN array_to_string(v_errors, ' | ')
                                    ELSE NULL END,
            metadata         = metadata || jsonb_build_object(
                'duration_sec', v_duration_sec,
                'dry_run',      p_dry_run,
                'delta', jsonb_build_object(
                    'productos_nuevos',
                    (SELECT COUNT(*) FROM public.productos_maestros) - v_pre_productos,
                    'clientes_nuevos',
                    (SELECT COUNT(*) FROM public.clientes_maestros)  - v_pre_clientes,
                    'ventas_nuevas',
                    (SELECT COUNT(*) FROM public.ventas_historicas)  - v_pre_ventas,
                    'tipos_cambio_nuevos',
                    (SELECT COUNT(*) FROM public.tipos_cambio)       - v_pre_tc
                )
            )
        WHERE run_id = v_run_id;

        RAISE NOTICE '';
        RAISE NOTICE '════════════════════════════════════════════════════════';
        RAISE NOTICE '  ETL COMPLETADO — %', UPPER(v_final_status);
        RAISE NOTICE '  run_id:     %', v_run_id;
        RAISE NOTICE '  Duración:   % seg', v_duration_sec;
        RAISE NOTICE '  Escenarios: OK=% | ERR=%', v_scenarios_ok, v_scenarios_err;
        RAISE NOTICE '  Filas in:   % | Filas out: %', v_total_in, v_total_out;
        IF array_length(v_errors,1) > 0 THEN
            RAISE NOTICE '  Errores:    %', array_to_string(v_errors, ' | ');
        END IF;
        RAISE NOTICE '════════════════════════════════════════════════════════';

        -- Retornar run_id para que el caller pueda consultarlo
        RAISE NOTICE 'Consultar resultados: SELECT * FROM etl.v_etl_dashboard WHERE run_id = ''%'';', v_run_id;
    END;

END;
$$;

COMMENT ON PROCEDURE etl.sp_ejecutar_etl_completo IS
'Orquestador central del ETL. Coordina los 4 escenarios de importación,
registra logging detallado en etl.etl_runs / etl_step_log, y genera
métricas de delta por tabla. Soporta dry_run y activación selectiva
de escenarios con p_run_csv, p_run_json, p_run_excel, p_run_api.';


-- ─────────────────────────────────────────────────────────────
-- PROCEDURE AUXILIAR: Limpiar runs antiguos (mantenimiento)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE etl.sp_limpiar_runs_antiguos(
    p_dias_retener INT DEFAULT 30
)
LANGUAGE plpgsql AS $$
DECLARE
    v_deleted_runs  INT;
    v_deleted_rows  INT;
BEGIN
    DELETE FROM etl.etl_runs
    WHERE started_at < NOW() - (p_dias_retener || ' days')::interval
      AND status IN ('success');

    GET DIAGNOSTICS v_deleted_runs = ROW_COUNT;

    DELETE FROM etl.rejected_rows
    WHERE rejected_at < NOW() - (p_dias_retener || ' days')::interval;

    GET DIAGNOSTICS v_deleted_rows = ROW_COUNT;

    RAISE NOTICE 'Limpieza: % runs eliminados, % filas rechazadas eliminadas',
        v_deleted_runs, v_deleted_rows;
END;
$$;
