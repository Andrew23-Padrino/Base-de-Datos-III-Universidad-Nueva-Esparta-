-- ============================================================
-- 03_business_reports.sql
-- 3 Reportes de Negocio Documentados
-- ============================================================

-- ╔══════════════════════════════════════════════════════════╗
-- ║  REPORTE 1: DASHBOARD EJECUTIVO MENSUAL                  ║
-- ║                                                          ║
-- ║  PROPÓSITO: Resumen de KPIs del mes en curso vs mes      ║
-- ║  anterior. Consumido por el equipo directivo cada        ║
-- ║  primer lunes del mes.                                   ║
-- ║                                                          ║
-- ║  FRECUENCIA: Mensual                                     ║
-- ║  DESTINO:    Tableau / Google Data Studio                ║
-- ║  AUTOR:      Equipo BI                                   ║
-- ║  REVISIÓN:   v2.1 — 2025-04-01                           ║
-- ╚══════════════════════════════════════════════════════════╝

WITH period_orders AS (
    SELECT
        o.order_id,
        o.order_date,
        o.total_amount,
        o.discount_amt,
        o.shipping_cost,
        o.status,
        o.customer_id,
        CASE
            WHEN DATE_TRUNC('month', o.order_date) = DATE_TRUNC('month', NOW())
                 THEN 'current'
            WHEN DATE_TRUNC('month', o.order_date) = DATE_TRUNC('month', NOW() - INTERVAL '1 month')
                 THEN 'previous'
        END AS period
    FROM orders o
    WHERE o.order_date >= DATE_TRUNC('month', NOW() - INTERVAL '1 month')
      AND o.status NOT IN ('cancelled','refunded')
),
kpis AS (
    SELECT
        period,
        COUNT(DISTINCT order_id)              AS total_orders,
        COUNT(DISTINCT customer_id)           AS unique_buyers,
        ROUND(SUM(total_amount), 2)           AS gross_revenue,
        ROUND(SUM(discount_amt), 2)           AS total_discounts,
        ROUND(SUM(shipping_cost), 2)          AS total_shipping,
        ROUND(AVG(total_amount), 2)           AS avg_order_value,
        ROUND(SUM(total_amount) /
              NULLIF(COUNT(DISTINCT customer_id), 0), 2) AS revenue_per_buyer
    FROM period_orders
    WHERE period IS NOT NULL
    GROUP BY period
),
new_customers AS (
    SELECT
        CASE
            WHEN DATE_TRUNC('month', c.created_at) = DATE_TRUNC('month', NOW())
                 THEN 'current'
            WHEN DATE_TRUNC('month', c.created_at) = DATE_TRUNC('month', NOW() - INTERVAL '1 month')
                 THEN 'previous'
        END AS period,
        COUNT(*) AS new_customers
    FROM customers c
    WHERE c.created_at >= DATE_TRUNC('month', NOW() - INTERVAL '1 month')
    GROUP BY 1
)
SELECT
    k.period,
    k.total_orders,
    k.unique_buyers,
    k.gross_revenue,
    k.total_discounts,
    ROUND(k.total_discounts / NULLIF(k.gross_revenue, 0) * 100, 2) AS discount_rate_pct,
    k.total_shipping,
    k.avg_order_value,
    k.revenue_per_buyer,
    nc.new_customers,

    -- MoM comparisons (solo para periodo current)
    ROUND(
        (k.gross_revenue - LAG(k.gross_revenue) OVER (ORDER BY k.period DESC))
        / NULLIF(LAG(k.gross_revenue) OVER (ORDER BY k.period DESC), 0) * 100,
    2)                                             AS mom_revenue_pct,

    ROUND(
        (k.avg_order_value - LAG(k.avg_order_value) OVER (ORDER BY k.period DESC))
        / NULLIF(LAG(k.avg_order_value) OVER (ORDER BY k.period DESC), 0) * 100,
    2)                                             AS mom_aov_pct

FROM kpis k
LEFT JOIN new_customers nc ON k.period = nc.period
ORDER BY k.period DESC;


-- ╔══════════════════════════════════════════════════════════╗
-- ║  REPORTE 2: ANÁLISIS DE INVENTARIO Y ALERTAS DE         ║
-- ║  REABASTECIMIENTO                                        ║
-- ║                                                          ║
-- ║  PROPÓSITO: Identificar productos con stock crítico,     ║
-- ║  sobrestock y velocidad de venta proyectada.             ║
-- ║  Permite a Operaciones emitir órdenes de compra antes    ║
-- ║  de llegar a quiebre de stock.                           ║
-- ║                                                          ║
-- ║  FRECUENCIA: Diario (cron 06:00 UTC-6)                   ║
-- ║  DESTINO:    Alerta por email + tabla en dashboard ops    ║
-- ║  REGLA:      Alerta si stock < reorder_level ×2          ║
-- ║  REVISIÓN:   v1.3 — 2025-03-15                           ║
-- ╚══════════════════════════════════════════════════════════╝

WITH daily_sales_velocity AS (
    -- Velocidad de venta promedio diaria (últimos 30 días)
    SELECT
        oi.product_id,
        SUM(oi.quantity)::numeric / 30.0           AS daily_velocity
    FROM order_items oi
    JOIN orders      o  ON oi.order_id = o.order_id
    WHERE o.status NOT IN ('cancelled','refunded')
      AND o.order_date >= NOW() - INTERVAL '30 days'
    GROUP BY oi.product_id
),
sales_trend AS (
    -- Tendencia (últimos 30 vs 31-60 días) para detectar aceleración
    SELECT
        oi.product_id,
        SUM(CASE WHEN o.order_date >= NOW() - INTERVAL '30 days'
                 THEN oi.quantity ELSE 0 END)      AS qty_last_30,
        SUM(CASE WHEN o.order_date BETWEEN NOW() - INTERVAL '60 days'
                                       AND NOW() - INTERVAL '31 days'
                 THEN oi.quantity ELSE 0 END)      AS qty_prev_30
    FROM order_items oi
    JOIN orders      o  ON oi.order_id = o.order_id
    WHERE o.status NOT IN ('cancelled','refunded')
      AND o.order_date >= NOW() - INTERVAL '60 days'
    GROUP BY oi.product_id
)
SELECT
    p.product_id,
    p.sku,
    p.product_name,
    cat.category_name,
    sup.supplier_name,
    sup.contact_email                               AS supplier_email,

    inv.quantity                                    AS current_stock,
    inv.reorder_level,
    inv.last_updated,

    ROUND(COALESCE(dsv.daily_velocity, 0), 2)       AS daily_sales_velocity,

    -- Días de inventario restantes
    CASE
        WHEN COALESCE(dsv.daily_velocity, 0) = 0 THEN NULL
        ELSE ROUND(inv.quantity / dsv.daily_velocity, 0)
    END                                             AS days_of_stock,

    -- Unidades a pedir para cubrir 60 días
    GREATEST(0,
        CEIL(COALESCE(dsv.daily_velocity, 0) * 60) - inv.quantity
    )::int                                          AS suggested_reorder_qty,

    -- Valor del stock actual
    ROUND(inv.quantity * p.cost_price, 2)           AS stock_cost_value,

    -- Tendencia de ventas
    CASE
        WHEN st.qty_prev_30 = 0 AND st.qty_last_30 > 0 THEN 'NUEVA DEMANDA'
        WHEN st.qty_prev_30 = 0 THEN 'SIN MOVIMIENTO'
        WHEN st.qty_last_30 > st.qty_prev_30 * 1.2  THEN 'ACELERANDO ↑'
        WHEN st.qty_last_30 < st.qty_prev_30 * 0.8  THEN 'DESACELERANDO ↓'
        ELSE 'ESTABLE →'
    END                                             AS demand_trend,

    -- Clasificación de alerta
    CASE
        WHEN inv.quantity = 0                               THEN '🔴 QUIEBRE'
        WHEN inv.quantity < inv.reorder_level               THEN '🟠 CRÍTICO'
        WHEN inv.quantity < inv.reorder_level * 2           THEN '🟡 ALERTA'
        WHEN inv.quantity > inv.reorder_level * 10
         AND COALESCE(dsv.daily_velocity, 0) < 0.1         THEN '🔵 SOBRESTOCK'
        ELSE '🟢 NORMAL'
    END                                             AS stock_status

FROM products         p
JOIN categories       cat ON p.category_id  = cat.category_id
JOIN suppliers        sup ON p.supplier_id  = sup.supplier_id
JOIN inventory        inv ON p.product_id   = inv.product_id
LEFT JOIN daily_sales_velocity dsv ON p.product_id = dsv.product_id
LEFT JOIN sales_trend          st  ON p.product_id = st.product_id
WHERE p.is_active = TRUE
ORDER BY
    CASE
        WHEN inv.quantity = 0                    THEN 1
        WHEN inv.quantity < inv.reorder_level    THEN 2
        WHEN inv.quantity < inv.reorder_level*2  THEN 3
        ELSE 4
    END,
    days_of_stock NULLS LAST;


-- ╔══════════════════════════════════════════════════════════╗
-- ║  REPORTE 3: RENDIMIENTO DE CAMPAÑAS PROMOCIONALES       ║
-- ║                                                          ║
-- ║  PROPÓSITO: Medir el ROI de cada campaña promocional,   ║
-- ║  comparando revenue incremental vs descuentos           ║
-- ║  otorgados. Identifica qué promos retienen mejor a      ║
-- ║  clientes a 90 días.                                     ║
-- ║                                                          ║
-- ║  FRECUENCIA: Post-campaña + trimestral                   ║
-- ║  DESTINO:    Equipo de Marketing / CMO                   ║
-- ║  MÉTRICA CLAVE: Retención a 90 días de clientes que      ║
-- ║  usaron la promo                                         ║
-- ║  REVISIÓN:   v1.0 — 2025-02-20                           ║
-- ╚══════════════════════════════════════════════════════════╝

WITH promo_orders AS (
    SELECT
        prom.promo_id,
        prom.promo_name,
        prom.discount_pct,
        prom.start_date,
        prom.end_date,
        o.order_id,
        o.customer_id,
        o.total_amount,
        o.discount_amt,
        o.order_date
    FROM promotions      prom
    JOIN promotion_usage pu  ON prom.promo_id = pu.promo_id
    JOIN orders          o   ON pu.order_id   = o.order_id
    WHERE o.status NOT IN ('cancelled','refunded')
),
retention_check AS (
    -- ¿El cliente volvió a comprar en los 90 días post-promo SIN usar esa promo?
    SELECT DISTINCT
        po.promo_id,
        po.customer_id,
        1 AS retained
    FROM promo_orders po
    JOIN orders o ON po.customer_id = o.customer_id
    WHERE o.order_date > po.order_date
      AND o.order_date <= po.order_date + INTERVAL '90 days'
      AND o.status NOT IN ('cancelled','refunded')
      AND NOT EXISTS (
          SELECT 1 FROM promotion_usage pu2
          WHERE pu2.order_id = o.order_id AND pu2.promo_id = po.promo_id
      )
),
promo_summary AS (
    SELECT
        promo_id,
        promo_name,
        discount_pct,
        start_date,
        end_date,
        DATE_PART('day', end_date::timestamp - start_date::timestamp) + 1
                                                    AS campaign_days,
        COUNT(DISTINCT order_id)                    AS promo_orders,
        COUNT(DISTINCT customer_id)                 AS unique_customers,
        ROUND(SUM(total_amount), 2)                 AS total_revenue,
        ROUND(SUM(discount_amt), 2)                 AS total_discount_given,
        ROUND(AVG(total_amount), 2)                 AS avg_order_value,
        ROUND(SUM(discount_amt) /
              NULLIF(SUM(total_amount + discount_amt), 0) * 100, 2)
                                                    AS effective_discount_rate
    FROM promo_orders
    GROUP BY promo_id, promo_name, discount_pct, start_date, end_date
)
SELECT
    ps.promo_name,
    ps.discount_pct                                 AS advertised_discount_pct,
    ps.effective_discount_rate                      AS actual_discount_rate_pct,
    ps.start_date,
    ps.end_date,
    ps.campaign_days,
    ps.promo_orders,
    ps.unique_customers,
    ps.total_revenue,
    ps.total_discount_given,
    ps.avg_order_value,

    -- Revenue neto (descontando los descuentos otorgados)
    ROUND(ps.total_revenue - ps.total_discount_given, 2)
                                                    AS net_revenue,

    -- Revenue por día de campaña
    ROUND(ps.total_revenue / NULLIF(ps.campaign_days, 0), 2)
                                                    AS revenue_per_campaign_day,

    -- Retención a 90 días
    COUNT(DISTINCT rc.customer_id)                  AS retained_customers_90d,
    ROUND(
        COUNT(DISTINCT rc.customer_id)::numeric /
        NULLIF(ps.unique_customers, 0) * 100, 1
    )                                               AS retention_rate_90d_pct,

    -- Costo por cliente adquirido/retenido
    ROUND(ps.total_discount_given /
          NULLIF(ps.unique_customers, 0), 2)        AS discount_cost_per_customer,

    -- ROI de la promo (revenue neto / descuento dado)
    ROUND(
        (ps.total_revenue - ps.total_discount_given) /
        NULLIF(ps.total_discount_given, 0) * 100, 1
    )                                               AS promo_roi_pct,

    -- Ranking de promos por ROI
    RANK() OVER (ORDER BY
        (ps.total_revenue - ps.total_discount_given) /
        NULLIF(ps.total_discount_given, 0) DESC
    )                                               AS roi_rank

FROM promo_summary ps
LEFT JOIN retention_check rc ON ps.promo_id = rc.promo_id
GROUP BY ps.promo_id, ps.promo_name, ps.discount_pct, ps.effective_discount_rate,
         ps.start_date, ps.end_date, ps.campaign_days, ps.promo_orders,
         ps.unique_customers, ps.total_revenue, ps.total_discount_given,
         ps.avg_order_value
ORDER BY promo_roi_pct DESC NULLS LAST;
