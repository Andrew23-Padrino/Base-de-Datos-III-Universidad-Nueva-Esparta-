-- ============================================================
-- sql/03_integration_views.sql
-- Vistas de Integración: consolida FDW (Lab 7) + ETL (Lab 8)
-- Provee una capa semántica unificada para analítica
-- ============================================================

CREATE SCHEMA IF NOT EXISTS integration;

-- ─────────────────────────────────────────────────────────────
-- VISTA 1: Cliente 360° — Fusiona PG + MySQL FDW + Mongo FDW
-- (Equivalente al Query Federado Q1 del Lab 7, materializable)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW integration.v_cliente_360 AS
WITH pg_orders AS (
    SELECT
        external_customer_id                    AS customer_id,
        COUNT(DISTINCT order_id)                AS total_ordenes,
        ROUND(SUM(total_amount)::numeric, 2)    AS lifetime_value,
        ROUND(AVG(total_amount)::numeric, 2)    AS ticket_promedio,
        MAX(order_date)                         AS ultima_compra,
        COUNT(*) FILTER (WHERE status = 'delivered')  AS ordenes_entregadas,
        COUNT(*) FILTER (WHERE status IN ('cancelled','refunded')) AS ordenes_canceladas
    FROM public.orders
    WHERE status NOT IN ('cancelled','refunded')
    GROUP BY external_customer_id
),
mysql_profile AS (
    -- FDW a MySQL (Lab 7) — simulado en fdw_mysql schema
    SELECT
        c.customer_id,
        c.first_name || ' ' || c.last_name  AS nombre_completo,
        c.email,
        c.loyalty_tier,
        c.region,
        c.acquisition_channel,
        COUNT(DISTINCT t.ticket_id)          AS tickets_soporte,
        ROUND(AVG(t.satisfaction)::numeric, 2) AS satisfaccion_promedio,
        COUNT(DISTINCT cc.campaign_id)       AS campañas_recibidas
    FROM fdw_mysql.customers c
    LEFT JOIN fdw_mysql.customer_support_tickets t  ON c.customer_id = t.customer_id
    LEFT JOIN fdw_mysql.customer_campaigns       cc ON c.customer_id = cc.customer_id
    WHERE c.is_active = TRUE
    GROUP BY c.customer_id, c.first_name, c.last_name, c.email,
             c.loyalty_tier, c.region, c.acquisition_channel
),
mongo_events AS (
    -- FDW a MongoDB (Lab 7) — simulado en fdw_mongo schema
    SELECT
        e.customer_id,
        COUNT(*)                                            AS eventos_30d,
        COUNT(*) FILTER (WHERE e.event_type = 'purchase')  AS compras_digitales,
        COUNT(*) FILTER (WHERE e.event_type = 'add_to_cart') AS carritos_creados,
        COUNT(*) FILTER (WHERE e.event_type = 'checkout_abandon') AS carritos_abandonados,
        MODE() WITHIN GROUP (ORDER BY e.properties->>'device') AS dispositivo_favorito
    FROM fdw_mongo.events e
    WHERE e.event_timestamp >= NOW() - INTERVAL '30 days'
    GROUP BY e.customer_id
),
-- Clientes del ETL Lab 8 (cache local sincronizado)
etl_cache AS (
    SELECT customer_id, total_mysql_orders, synced_at
    FROM public.customers_cache
)
SELECT
    COALESCE(mp.customer_id, ec.customer_id)    AS customer_id,
    mp.nombre_completo,
    mp.email,
    mp.loyalty_tier,
    mp.region,
    mp.acquisition_channel,
    -- Transacciones (PG Lab 7)
    COALESCE(po.total_ordenes, 0)               AS total_ordenes_pg,
    COALESCE(po.lifetime_value, 0)              AS lifetime_value_mxn,
    COALESCE(po.ticket_promedio, 0)             AS ticket_promedio_mxn,
    po.ultima_compra,
    -- CRM (MySQL via FDW)
    COALESCE(mp.tickets_soporte, 0)             AS tickets_soporte,
    mp.satisfaccion_promedio,
    COALESCE(mp.campañas_recibidas, 0)          AS campañas_recibidas,
    -- Comportamiento digital (MongoDB via FDW)
    COALESCE(me.eventos_30d, 0)                 AS eventos_digitales_30d,
    COALESCE(me.carritos_creados, 0)            AS carritos_creados_30d,
    COALESCE(me.carritos_abandonados, 0)        AS carritos_abandonados_30d,
    me.dispositivo_favorito,
    -- ETL cache (Lab 8 sincronización)
    ec.total_mysql_orders                       AS ordenes_sync_mysql,
    ec.synced_at                                AS ultima_sincronizacion,
    -- Score de salud del cliente
    ROUND((
        COALESCE(po.lifetime_value, 0)   * 0.40 +
        COALESCE(me.eventos_30d, 0)      * 0.25 +
        COALESCE(po.total_ordenes, 0)    * 10   * 0.35
    )::numeric, 2)                              AS health_score,
    NOW()                                       AS calculado_en
FROM mysql_profile mp
FULL OUTER JOIN pg_orders  po ON mp.customer_id = po.customer_id
LEFT JOIN mongo_events     me ON mp.customer_id = me.customer_id
LEFT JOIN etl_cache        ec ON mp.customer_id = ec.customer_id;

COMMENT ON VIEW integration.v_cliente_360 IS
'Vista unificada del cliente combinando PostgreSQL (transacciones),
MySQL FDW (CRM), MongoDB FDW (eventos digitales) y cache ETL Lab 8.';

-- ─────────────────────────────────────────────────────────────
-- VISTA 2: Pipeline de Auditoría — Estado ETL + CDC
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW integration.v_pipeline_health AS
WITH etl_latest AS (
    SELECT
        status,
        started_at,
        finished_at,
        total_rows_in,
        total_rows_out,
        scenarios_ok,
        scenarios_err,
        EXTRACT(EPOCH FROM (finished_at - started_at)) AS duration_sec
    FROM etl.etl_runs
    ORDER BY started_at DESC
    LIMIT 1
),
cdc_24h AS (
    SELECT
        COUNT(*) FILTER (WHERE operation = 'I') AS inserts,
        COUNT(*) FILTER (WHERE operation = 'U') AS updates,
        COUNT(*) FILTER (WHERE operation = 'D') AS deletes,
        COUNT(*)                                AS total_changes
    FROM cdc.change_log
    WHERE changed_at >= NOW() - INTERVAL '24 hours'
),
backup_latest AS (
    SELECT status, started_at, backup_type, pg_size_pretty(file_size_bytes) AS size
    FROM backups.backup_history
    ORDER BY started_at DESC LIMIT 1
),
export_latest AS (
    SELECT status, started_at, export_format, rows_exported
    FROM exports.export_jobs
    ORDER BY started_at DESC LIMIT 1
)
SELECT
    NOW()                                       AS checked_at,
    -- ETL Status
    el.status                                   AS etl_ultimo_status,
    el.started_at                               AS etl_ultima_ejecucion,
    ROUND(el.duration_sec::numeric, 1)          AS etl_duracion_seg,
    el.total_rows_out                           AS etl_filas_cargadas,
    el.scenarios_ok || '/' || (el.scenarios_ok + el.scenarios_err) AS etl_escenarios,
    -- CDC Status
    cc.total_changes                            AS cdc_cambios_24h,
    cc.inserts                                  AS cdc_inserts_24h,
    cc.updates                                  AS cdc_updates_24h,
    cc.deletes                                  AS cdc_deletes_24h,
    -- Backup Status
    bl.status                                   AS backup_ultimo_status,
    bl.started_at                               AS backup_ultima_ejecucion,
    bl.backup_type                              AS backup_tipo,
    bl.size                                     AS backup_tamaño,
    -- Export Status
    xl.status                                   AS export_ultimo_status,
    xl.started_at                               AS export_ultima_ejecucion,
    xl.export_format                            AS export_formato,
    xl.rows_exported                            AS export_filas
FROM etl_latest el
CROSS JOIN cdc_24h cc
LEFT JOIN backup_latest bl ON TRUE
LEFT JOIN export_latest  xl ON TRUE;

COMMENT ON VIEW integration.v_pipeline_health IS
'Dashboard unificado del estado del pipeline: ETL + CDC + Backups + Exports.';

-- ─────────────────────────────────────────────────────────────
-- VISTA 3: Ventas con conversión de moneda (API tipos de cambio)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW integration.v_ventas_con_tc AS
SELECT
    vh.venta_id,
    vh.fecha_venta,
    vh.periodo_anio,
    vh.periodo_mes,
    vh.region,
    vh.canal_venta,
    vh.sku,
    vh.producto,
    vh.categoria,
    vh.cantidad,
    vh.importe_neto                                         AS importe_mxn,
    -- Conversión a USD usando el tipo de cambio del día de la venta
    ROUND((vh.importe_neto / NULLIF(tc_mxn.tasa, 0))::numeric, 4) AS importe_usd,
    -- Conversión a EUR
    ROUND((vh.importe_neto / NULLIF(tc_mxn.tasa, 0) * tc_eur.tasa)::numeric, 4) AS importe_eur,
    tc_mxn.tasa                                            AS tc_mxn_por_usd,
    tc_mxn.fuente_api                                      AS fuente_tc
FROM public.ventas_historicas vh
LEFT JOIN public.tipos_cambio tc_mxn
    ON tc_mxn.target_currency = 'MXN'
   AND tc_mxn.base_currency   = 'USD'
   AND tc_mxn.fecha           = vh.fecha_venta
LEFT JOIN public.tipos_cambio tc_eur
    ON tc_eur.target_currency = 'EUR'
   AND tc_eur.base_currency   = 'USD'
   AND tc_eur.fecha           = vh.fecha_venta;

COMMENT ON VIEW integration.v_ventas_con_tc IS
'Ventas históricas con conversión automática MXN→USD→EUR usando
los tipos de cambio cargados por el Escenario 4 del ETL Lab 8.';

-- ─────────────────────────────────────────────────────────────
-- VISTA 4: Historial de cambios por producto (CDC + maestros)
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW integration.v_producto_changelog AS
SELECT
    cl.change_id,
    cl.changed_at,
    CASE cl.operation
        WHEN 'I' THEN '🟢 CREADO'
        WHEN 'U' THEN '🟡 MODIFICADO'
        WHEN 'D' THEN '🔴 ELIMINADO'
    END                                     AS evento,
    pm.sku,
    pm.nombre,
    pm.categoria,
    cl.diff_columns                         AS campos_modificados,
    cl.old_values                           AS valores_anteriores,
    cl.new_values                           AS valores_nuevos,
    cl.changed_by                           AS modificado_por
FROM cdc.change_log cl
LEFT JOIN public.productos_maestros pm
    ON pm.producto_id::TEXT = cl.record_id
WHERE cl.table_name = 'productos_maestros'
ORDER BY cl.changed_at DESC;

COMMENT ON VIEW integration.v_producto_changelog IS
'Historial de cambios en productos usando CDC. Muestra qué columnas
cambiaron, los valores antes/después y quién realizó el cambio.';
