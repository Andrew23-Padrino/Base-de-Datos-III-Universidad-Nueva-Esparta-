-- ============================================================
-- queries/04_cross_db_queries.sql
-- Queries Federados — Consultas simultáneas a PostgreSQL +
-- MySQL (fdw_mysql) + MongoDB (fdw_mongo)
-- PREREQ: 01_pg_schema.sql, 02_mysql_fdw.sql, 03_mongo_fdw.sql
-- ============================================================

-- ╔══════════════════════════════════════════════════════════╗
-- ║  QUERY FEDERADO 1                                        ║
-- ║  "Vista 360° del Cliente"                                ║
-- ║                                                          ║
-- ║  FUENTES:                                                ║
-- ║  • PostgreSQL (public)  → Órdenes y productos            ║
-- ║  • MySQL (fdw_mysql)    → Perfil CRM, lealtad, tickets   ║
-- ║  • MongoDB (fdw_mongo)  → Eventos digitales, sesiones    ║
-- ║                                                          ║
-- ║  PROPÓSITO: Dashboard de servicio al cliente — muestra   ║
-- ║  en una sola pantalla el historial completo de un        ║
-- ║  cliente sin importar en qué sistema vive cada dato.     ║
-- ╚══════════════════════════════════════════════════════════╝

WITH

-- ── FUENTE 1: PostgreSQL — Historial de compras ──────────────
pg_orders AS (
    SELECT
        o.external_customer_id                   AS customer_id,
        COUNT(DISTINCT o.order_id)               AS total_orders_pg,
        ROUND(SUM(o.total_amount), 2)            AS lifetime_value_pg,
        ROUND(AVG(o.total_amount), 2)            AS avg_order_value,
        MAX(o.order_date)                        AS last_order_date,
        COUNT(DISTINCT CASE WHEN o.status = 'delivered'
                            THEN o.order_id END) AS delivered_orders,
        COUNT(DISTINCT CASE WHEN o.status IN ('cancelled','refunded')
                            THEN o.order_id END) AS cancelled_orders,
        STRING_AGG(DISTINCT o.channel, ', ')     AS channels_used
    FROM public.orders o
    WHERE o.status NOT IN ('cancelled', 'refunded')
    GROUP BY o.external_customer_id
),

-- ── FUENTE 2: MySQL (via FDW) — Perfil CRM ───────────────────
mysql_profile AS (
    SELECT
        c.customer_id,
        c.first_name || ' ' || c.last_name       AS full_name,
        c.email,
        c.loyalty_tier,
        c.region,
        c.acquisition_channel,
        EXTRACT(YEAR FROM AGE(c.birth_date::date)) AS age_years,
        -- Tickets de soporte del cliente
        COUNT(DISTINCT t.ticket_id)               AS total_tickets,
        COUNT(DISTINCT CASE WHEN t.status IN ('open','in_progress')
                            THEN t.ticket_id END) AS open_tickets,
        ROUND(AVG(t.satisfaction), 2)             AS avg_satisfaction,
        -- Campañas recibidas
        COUNT(DISTINCT cc.campaign_id)            AS campaigns_received,
        SUM(CASE WHEN cc.converted THEN 1 ELSE 0 END) AS campaign_conversions
    FROM fdw_mysql.customers c
    LEFT JOIN fdw_mysql.customer_support_tickets t  ON c.customer_id = t.customer_id
    LEFT JOIN fdw_mysql.customer_campaigns       cc ON c.customer_id = cc.customer_id
    WHERE c.is_active = TRUE
    GROUP BY c.customer_id, c.first_name, c.last_name, c.email,
             c.loyalty_tier, c.region, c.acquisition_channel, c.birth_date
),

-- ── FUENTE 3: MongoDB (via FDW) — Comportamiento digital ──────
mongo_behavior AS (
    SELECT
        e.customer_id,
        COUNT(*)                                               AS total_events,
        COUNT(CASE WHEN e.event_type = 'page_view'     THEN 1 END) AS page_views,
        COUNT(CASE WHEN e.event_type = 'product_view'  THEN 1 END) AS product_views,
        COUNT(CASE WHEN e.event_type = 'add_to_cart'   THEN 1 END) AS add_to_cart,
        COUNT(CASE WHEN e.event_type = 'purchase'      THEN 1 END) AS purchases_tracked,
        COUNT(CASE WHEN e.event_type = 'checkout_abandon' THEN 1 END) AS cart_abandons,
        -- Dispositivo más usado
        MODE() WITHIN GROUP (ORDER BY e.properties->>'device')    AS preferred_device,
        -- Canal de referido más frecuente
        MODE() WITHIN GROUP (ORDER BY e.properties->>'referrer')  AS top_referrer,
        MAX(e.event_timestamp)                                     AS last_activity,
        COUNT(DISTINCT e.session_id)                               AS total_sessions
    FROM fdw_mongo.events e
    WHERE e.event_timestamp >= NOW() - INTERVAL '90 days'
    GROUP BY e.customer_id
)

-- ── JOIN FEDERADO FINAL: Une las 3 fuentes ────────────────────
SELECT
    mp.customer_id,
    mp.full_name,
    mp.email,
    mp.loyalty_tier,
    mp.region,
    mp.age_years,
    mp.acquisition_channel,

    -- Datos de PostgreSQL (transacciones)
    COALESCE(po.total_orders_pg, 0)         AS total_orders,
    COALESCE(po.lifetime_value_pg, 0)       AS lifetime_value_mxn,
    COALESCE(po.avg_order_value, 0)         AS avg_order_mxn,
    po.last_order_date,
    COALESCE(po.channels_used, 'N/A')       AS purchase_channels,

    -- Datos de MySQL (CRM)
    COALESCE(mp.total_tickets, 0)           AS support_tickets,
    COALESCE(mp.open_tickets, 0)            AS open_tickets,
    mp.avg_satisfaction,
    COALESCE(mp.campaigns_received, 0)      AS campaigns_received,
    COALESCE(mp.campaign_conversions, 0)    AS campaign_conversions,

    -- Datos de MongoDB (digital)
    COALESCE(mb.total_events, 0)            AS events_90d,
    COALESCE(mb.page_views, 0)             AS page_views_90d,
    COALESCE(mb.add_to_cart, 0)            AS add_to_cart_90d,
    COALESCE(mb.cart_abandons, 0)          AS cart_abandons_90d,
    mb.preferred_device,
    mb.top_referrer,
    mb.last_activity,

    -- Score de engagement calculado cross-db
    ROUND(
        COALESCE(po.lifetime_value_pg, 0) * 0.4 +
        COALESCE(mb.total_events, 0)      * 0.3 +
        COALESCE(po.total_orders_pg, 0)   * 10  * 0.3
    , 2)                                    AS engagement_score,

    -- Alerta de riesgo: sin actividad en 30 días pero con tickets abiertos
    CASE
        WHEN mb.last_activity < NOW() - INTERVAL '30 days'
         AND mp.open_tickets > 0
        THEN '⚠️ EN RIESGO: inactivo + tickets abiertos'
        WHEN po.last_order_date < NOW() - INTERVAL '90 days'
        THEN '🔴 CHURNING: sin compras en 90 días'
        WHEN mb.total_events > 50 AND po.total_orders_pg = 0
        THEN '💡 OPORTUNIDAD: navega pero no compra'
        ELSE '✅ Activo'
    END                                     AS risk_flag

FROM mysql_profile mp
LEFT JOIN pg_orders      po ON mp.customer_id = po.customer_id
LEFT JOIN mongo_behavior mb ON mp.customer_id = mb.customer_id
ORDER BY lifetime_value_mxn DESC NULLS LAST
LIMIT 100;


-- ╔══════════════════════════════════════════════════════════╗
-- ║  QUERY FEDERADO 2                                        ║
-- ║  "Análisis de Conversión de Carrito por Campaña"         ║
-- ║                                                          ║
-- ║  FUENTES:                                                ║
-- ║  • MySQL   → Campañas y quién recibió cada una           ║
-- ║  • MongoDB → Eventos add_to_cart y checkout_abandon      ║
-- ║  • PostgreSQL → Órdenes completadas (conversión final)   ║
-- ║                                                          ║
-- ║  PREGUNTA: ¿Las campañas de MySQL generan eventos en     ║
-- ║  MongoDB que terminan en órdenes reales en PostgreSQL?   ║
-- ╚══════════════════════════════════════════════════════════╝

WITH

-- Clientes que recibieron cada campaña de MySQL
campaign_audience AS (
    SELECT
        camp.campaign_id,
        camp.campaign_name,
        camp.campaign_type,
        camp.start_date,
        camp.end_date,
        camp.budget_mxn,
        cc.customer_id,
        cc.opened,
        cc.clicked,
        cc.converted      AS mysql_converted,
        cc.sent_at
    FROM fdw_mysql.campaigns          camp
    JOIN fdw_mysql.customer_campaigns cc ON camp.campaign_id = cc.campaign_id
),

-- Actividad en MongoDB de esos clientes durante el período de campaña
mongo_funnel AS (
    SELECT
        e.customer_id,
        COUNT(CASE WHEN e.event_type = 'product_view'     THEN 1 END) AS views,
        COUNT(CASE WHEN e.event_type = 'add_to_cart'      THEN 1 END) AS carts,
        COUNT(CASE WHEN e.event_type = 'checkout_start'   THEN 1 END) AS checkouts,
        COUNT(CASE WHEN e.event_type = 'checkout_abandon' THEN 1 END) AS abandons,
        COUNT(CASE WHEN e.event_type = 'purchase'         THEN 1 END) AS mongo_purchases,
        SUM(CASE WHEN e.event_type = 'purchase'
                 THEN (e.properties->>'revenue')::numeric
                 ELSE 0 END)                                           AS mongo_revenue
    FROM fdw_mongo.events e
    GROUP BY e.customer_id
),

-- Órdenes reales en PostgreSQL
pg_conversions AS (
    SELECT
        external_customer_id                 AS customer_id,
        COUNT(*)                             AS real_orders,
        SUM(total_amount)                    AS real_revenue
    FROM public.orders
    WHERE status NOT IN ('cancelled','refunded')
    GROUP BY external_customer_id
)

SELECT
    ca.campaign_name,
    ca.campaign_type,
    ca.start_date,
    ca.end_date,
    ca.budget_mxn,

    -- Métricas de MySQL (envío y apertura)
    COUNT(DISTINCT ca.customer_id)           AS audience_size,
    SUM(CASE WHEN ca.opened THEN 1 ELSE 0 END)            AS emails_opened,
    SUM(CASE WHEN ca.clicked THEN 1 ELSE 0 END)           AS links_clicked,
    SUM(CASE WHEN ca.mysql_converted THEN 1 ELSE 0 END)   AS crm_conversions,

    -- Métricas de MongoDB (comportamiento digital)
    SUM(COALESCE(mf.views, 0))              AS total_product_views,
    SUM(COALESCE(mf.carts, 0))             AS total_add_to_cart,
    SUM(COALESCE(mf.abandons, 0))          AS total_cart_abandons,
    SUM(COALESCE(mf.mongo_purchases, 0))   AS events_purchases_tracked,

    -- Métricas de PostgreSQL (conversión real)
    SUM(COALESCE(pc.real_orders, 0))        AS confirmed_orders_pg,
    ROUND(SUM(COALESCE(pc.real_revenue, 0)), 2) AS confirmed_revenue_pg,

    -- Tasas de conversión cross-database
    ROUND(
        SUM(CASE WHEN ca.opened THEN 1 ELSE 0 END)::numeric /
        NULLIF(COUNT(DISTINCT ca.customer_id), 0) * 100,
    1)                                      AS open_rate_pct,

    ROUND(
        SUM(COALESCE(mf.carts, 0))::numeric /
        NULLIF(SUM(CASE WHEN ca.opened THEN 1 ELSE 0 END), 0) * 100,
    1)                                      AS open_to_cart_pct,

    ROUND(
        SUM(COALESCE(pc.real_orders, 0))::numeric /
        NULLIF(COUNT(DISTINCT ca.customer_id), 0) * 100,
    1)                                      AS audience_to_order_pct,

    -- ROI cruzando presupuesto MySQL con revenue PostgreSQL
    ROUND(
        (SUM(COALESCE(pc.real_revenue, 0)) - ca.budget_mxn) /
        NULLIF(ca.budget_mxn, 0) * 100,
    1)                                      AS campaign_roi_pct

FROM campaign_audience ca
LEFT JOIN mongo_funnel  mf ON ca.customer_id = mf.customer_id
LEFT JOIN pg_conversions pc ON ca.customer_id = pc.customer_id
GROUP BY ca.campaign_id, ca.campaign_name, ca.campaign_type,
         ca.start_date, ca.end_date, ca.budget_mxn
ORDER BY campaign_roi_pct DESC NULLS LAST;


-- ╔══════════════════════════════════════════════════════════╗
-- ║  QUERY FEDERADO 3                                        ║
-- ║  "Ranking de Productos Hot: Tráfico Digital +            ║
-- ║   Compras Reales + Perfil del Comprador"                 ║
-- ║                                                          ║
-- ║  FUENTES:                                                ║
-- ║  • MongoDB   → Vistas, add_to_cart (demanda digital)     ║
-- ║  • PostgreSQL → Unidades vendidas, revenue, margen       ║
-- ║  • MySQL     → Tier del comprador (segmento de calidad)  ║
-- ║                                                          ║
-- ║  PROPÓSITO: Identificar los productos más rentables      ║
-- ║  considerando tanto la demanda online (señal adelantada) ║
-- ║  como las ventas confirmadas y el tipo de comprador.     ║
-- ╚══════════════════════════════════════════════════════════╝

WITH

-- Señal de demanda desde MongoDB
mongo_demand AS (
    SELECT
        e.product_id,
        COUNT(CASE WHEN e.event_type = 'product_view' THEN 1 END) AS views_30d,
        COUNT(CASE WHEN e.event_type = 'add_to_cart'  THEN 1 END) AS carts_30d,
        COUNT(CASE WHEN e.event_type = 'checkout_abandon' THEN 1 END) AS abandons_30d,
        COUNT(DISTINCT e.customer_id)                              AS unique_viewers,
        COUNT(DISTINCT e.session_id)                               AS unique_sessions,
        -- Precio promedio visto por los usuarios
        ROUND(AVG((e.properties->>'price_seen')::numeric
                  FILTER (WHERE e.properties->>'price_seen' IS NOT NULL)), 2) AS avg_price_seen
    FROM fdw_mongo.events e
    WHERE e.product_id IS NOT NULL
      AND e.event_timestamp >= NOW() - INTERVAL '30 days'
    GROUP BY e.product_id
),

-- Ventas reales desde PostgreSQL
pg_sales AS (
    SELECT
        oi.product_id,
        p.product_name,
        p.category,
        p.unit_price,
        p.cost_price,
        ROUND(p.unit_price - p.cost_price, 2)     AS unit_margin,
        ROUND((p.unit_price - p.cost_price) /
              NULLIF(p.unit_price, 0) * 100, 1)   AS margin_pct,
        SUM(oi.quantity)                           AS units_sold_30d,
        ROUND(SUM(oi.quantity * oi.unit_price * (1 - oi.discount_pct/100)), 2)
                                                   AS revenue_30d,
        ROUND(SUM(oi.quantity * (p.unit_price - p.cost_price)), 2)
                                                   AS profit_30d,
        COUNT(DISTINCT o.external_customer_id)     AS unique_buyers_30d
    FROM public.order_items oi
    JOIN public.orders   o ON oi.order_id  = o.order_id
    JOIN public.products p ON oi.product_id = p.product_id
    WHERE o.order_date >= NOW() - INTERVAL '30 days'
      AND o.status NOT IN ('cancelled','refunded')
    GROUP BY oi.product_id, p.product_name, p.category,
             p.unit_price, p.cost_price
),

-- Perfil del comprador desde MySQL
mysql_buyer_profile AS (
    SELECT
        o.product_id,
        -- Distribución por tier de lealtad (viene de MySQL)
        COUNT(DISTINCT CASE WHEN mc.loyalty_tier = 'Platinum' THEN o.buyer END) AS platinum_buyers,
        COUNT(DISTINCT CASE WHEN mc.loyalty_tier = 'Gold'     THEN o.buyer END) AS gold_buyers,
        COUNT(DISTINCT CASE WHEN mc.loyalty_tier = 'Silver'   THEN o.buyer END) AS silver_buyers,
        COUNT(DISTINCT CASE WHEN mc.loyalty_tier = 'Bronze'   THEN o.buyer END) AS bronze_buyers,
        -- Región más frecuente del comprador
        MODE() WITHIN GROUP (ORDER BY mc.region)                 AS top_buyer_region,
        -- Satisfacción promedio del segmento
        ROUND(AVG(t.satisfaction), 2)                            AS buyer_segment_satisfaction
    FROM (
        SELECT DISTINCT oi.product_id, o.external_customer_id AS buyer
        FROM public.order_items oi
        JOIN public.orders o ON oi.order_id = o.order_id
        WHERE o.order_date >= NOW() - INTERVAL '30 days'
    ) o
    LEFT JOIN fdw_mysql.customers mc ON o.buyer = mc.customer_id
    LEFT JOIN fdw_mysql.customer_support_tickets t ON mc.customer_id = t.customer_id
    GROUP BY o.product_id
)

SELECT
    ps.product_id,
    ps.product_name,
    ps.category,
    ps.unit_price,
    ps.margin_pct,

    -- Señales de MongoDB
    COALESCE(md.views_30d, 0)              AS digital_views_30d,
    COALESCE(md.carts_30d, 0)             AS digital_carts_30d,
    COALESCE(md.abandons_30d, 0)          AS cart_abandons_30d,
    COALESCE(md.unique_viewers, 0)         AS unique_viewers_30d,
    -- Tasa de conversión digital (add_to_cart / views)
    ROUND(COALESCE(md.carts_30d, 0)::numeric /
          NULLIF(md.views_30d, 0) * 100, 1) AS digital_conversion_pct,

    -- Ventas de PostgreSQL
    COALESCE(ps.units_sold_30d, 0)        AS units_sold_30d,
    COALESCE(ps.revenue_30d, 0)           AS revenue_30d,
    COALESCE(ps.profit_30d, 0)            AS profit_30d,
    ps.unique_buyers_30d,

    -- Perfil de comprador de MySQL
    COALESCE(mb.platinum_buyers, 0)       AS platinum_buyers,
    COALESCE(mb.gold_buyers, 0)           AS gold_buyers,
    mb.top_buyer_region,
    mb.buyer_segment_satisfaction,

    -- Score compuesto cross-database (demanda × ventas × margen)
    ROUND(
        (COALESCE(md.views_30d, 0)    * 0.10) +
        (COALESCE(md.carts_30d, 0)    * 0.20) +
        (COALESCE(ps.units_sold_30d, 0) * 5   * 0.35) +
        (COALESCE(ps.profit_30d, 0)   * 0.001 * 0.35),
    2)                                     AS hot_score,

    -- Ranking por score
    RANK() OVER (
        PARTITION BY ps.category
        ORDER BY
            (COALESCE(md.views_30d, 0) * 0.10 +
             COALESCE(md.carts_30d, 0) * 0.20 +
             COALESCE(ps.units_sold_30d,0) * 5 * 0.35 +
             COALESCE(ps.profit_30d, 0) * 0.001 * 0.35) DESC
    )                                      AS rank_in_category,

    -- Oportunidad: alta demanda digital pero pocas ventas
    CASE
        WHEN COALESCE(md.carts_30d, 0) > 20
         AND COALESCE(ps.units_sold_30d, 0) < 5
        THEN '🚀 OPORTUNIDAD: alta demanda, pocas ventas'
        WHEN COALESCE(md.abandons_30d, 0) > COALESCE(md.carts_30d, 0) * 0.5
        THEN '⚠️ FRICTION: muchos abandonos de carrito'
        WHEN COALESCE(mb.platinum_buyers, 0) > 0
        THEN '💎 VIP: comprado por clientes Platinum'
        ELSE '→ Normal'
    END                                    AS product_flag

FROM pg_sales              ps
LEFT JOIN mongo_demand      md ON ps.product_id = md.product_id
LEFT JOIN mysql_buyer_profile mb ON ps.product_id = mb.product_id
ORDER BY hot_score DESC NULLS LAST
LIMIT 30;
