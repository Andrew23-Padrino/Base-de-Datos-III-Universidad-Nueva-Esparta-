-- ============================================================
-- 01_advanced_queries.sql
-- 10 Queries Avanzados — JOINs múltiples, subqueries, EXISTS,
-- CASE, correlaciones y operaciones de conjunto
-- ============================================================

-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-01  Clientes con su historial de compras completo     │
-- │  JOINs: customers → orders → order_items → products     │
-- │          → categories → regions                          │
-- └──────────────────────────────────────────────────────────┘
SELECT
    c.customer_id,
    c.first_name || ' ' || c.last_name          AS full_name,
    c.loyalty_tier,
    r.region_name,
    COUNT(DISTINCT o.order_id)                   AS total_orders,
    COUNT(oi.item_id)                            AS total_line_items,
    SUM(oi.quantity * oi.unit_price * (1 - oi.discount_pct/100))
                                                 AS gross_revenue,
    AVG(o.total_amount)                          AS avg_order_value,
    MAX(o.order_date)                            AS last_order_date,
    STRING_AGG(DISTINCT cat.category_name, ', ') AS categories_purchased
FROM customers c
JOIN regions      r   ON c.region_id    = r.region_id
JOIN orders       o   ON c.customer_id  = o.customer_id
JOIN order_items  oi  ON o.order_id     = oi.order_id
JOIN products     p   ON oi.product_id  = p.product_id
JOIN categories   cat ON p.category_id  = cat.category_id
WHERE o.status NOT IN ('cancelled','refunded')
  AND o.order_date >= NOW() - INTERVAL '1 year'
GROUP BY c.customer_id, c.first_name, c.last_name, c.loyalty_tier, r.region_name
HAVING COUNT(DISTINCT o.order_id) >= 3
ORDER BY gross_revenue DESC
LIMIT 50;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-02  Productos más rentables con margen y rotación     │
-- │  Subquery correlacionado para stock actual               │
-- └──────────────────────────────────────────────────────────┘
SELECT
    p.product_id,
    p.product_name,
    cat.category_name,
    sup.supplier_name,
    p.unit_price,
    p.cost_price,
    ROUND((p.unit_price - p.cost_price) / NULLIF(p.unit_price,0) * 100, 2)
                                        AS margin_pct,
    SUM(oi.quantity)                    AS units_sold,
    SUM(oi.quantity * (p.unit_price - p.cost_price))
                                        AS total_profit,
    (SELECT inv.quantity
     FROM inventory inv
     WHERE inv.product_id = p.product_id) AS stock_available,
    COUNT(DISTINCT oi.order_id)         AS order_appearances
FROM products     p
JOIN categories   cat ON p.category_id  = cat.category_id
JOIN suppliers    sup ON p.supplier_id  = sup.supplier_id
LEFT JOIN order_items oi ON p.product_id = oi.product_id
LEFT JOIN orders      o  ON oi.order_id  = o.order_id
                        AND o.status = 'delivered'
WHERE p.is_active = TRUE
GROUP BY p.product_id, p.product_name, cat.category_name,
         sup.supplier_name, p.unit_price, p.cost_price
ORDER BY total_profit DESC NULLS LAST
LIMIT 30;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-03  Análisis RFM manual (Recency, Frequency, Monetary)│
-- │  Subquery + CASE para segmentar clientes                 │
-- └──────────────────────────────────────────────────────────┘
WITH rfm_raw AS (
    SELECT
        c.customer_id,
        c.first_name || ' ' || c.last_name          AS full_name,
        c.loyalty_tier,
        EXTRACT(DAY FROM NOW() - MAX(o.order_date))  AS recency_days,
        COUNT(DISTINCT o.order_id)                   AS frequency,
        COALESCE(SUM(o.total_amount), 0)             AS monetary
    FROM customers c
    LEFT JOIN orders o ON c.customer_id = o.customer_id
                       AND o.status = 'delivered'
    GROUP BY c.customer_id, c.first_name, c.last_name, c.loyalty_tier
)
SELECT
    customer_id,
    full_name,
    loyalty_tier,
    recency_days,
    frequency,
    ROUND(monetary, 2)  AS monetary,
    CASE
        WHEN recency_days <= 30  AND frequency >= 5 AND monetary >= 5000 THEN 'Campeones'
        WHEN recency_days <= 60  AND frequency >= 3 AND monetary >= 2000 THEN 'Leales'
        WHEN recency_days <= 90  AND frequency >= 2                      THEN 'Potenciales'
        WHEN recency_days > 180  AND frequency >= 3                      THEN 'En Riesgo'
        WHEN recency_days > 365                                          THEN 'Perdidos'
        ELSE 'Nuevos / Ocasionales'
    END                 AS rfm_segment
FROM rfm_raw
ORDER BY monetary DESC;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-04  Órdenes con múltiples proveedores y efectividad   │
-- │  de descuento por promo                                  │
-- └──────────────────────────────────────────────────────────┘
SELECT
    o.order_id,
    o.order_date,
    c.first_name || ' ' || c.last_name  AS customer,
    r.region_name,
    o.status,
    COUNT(DISTINCT p.supplier_id)        AS supplier_count,
    COUNT(oi.item_id)                    AS line_items,
    o.total_amount,
    o.discount_amt,
    ROUND(o.discount_amt / NULLIF(o.total_amount + o.discount_amt, 0) * 100, 2)
                                         AS effective_discount_pct,
    COALESCE(prom.promo_name, 'Sin promo') AS promotion_applied,
    o.shipping_cost
FROM orders      o
JOIN customers   c    ON o.customer_id  = c.customer_id
JOIN regions     r    ON o.region_id    = r.region_id
JOIN order_items oi   ON o.order_id     = oi.order_id
JOIN products    p    ON oi.product_id  = p.product_id
LEFT JOIN promotion_usage pu ON o.order_id   = pu.order_id
LEFT JOIN promotions     prom ON pu.promo_id = prom.promo_id
WHERE o.order_date BETWEEN '2024-01-01' AND '2025-12-31'
GROUP BY o.order_id, o.order_date, c.first_name, c.last_name,
         r.region_name, o.status, o.total_amount, o.discount_amt,
         o.shipping_cost, prom.promo_name
HAVING COUNT(DISTINCT p.supplier_id) >= 2
ORDER BY effective_discount_pct DESC
LIMIT 100;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-05  Productos sin ventas en los últimos 90 días       │
-- │  (inventario muerto) con valor en stock                  │
-- └──────────────────────────────────────────────────────────┘
SELECT
    p.product_id,
    p.sku,
    p.product_name,
    cat.category_name,
    sup.supplier_name,
    p.unit_price,
    inv.quantity        AS stock_qty,
    ROUND(p.unit_price * inv.quantity, 2)  AS stock_value,
    inv.reorder_level,
    COALESCE(last_sale.last_sale_date, 'Sin ventas') ::text AS last_sale_date
FROM products    p
JOIN categories  cat ON p.category_id  = cat.category_id
JOIN suppliers   sup ON p.supplier_id  = sup.supplier_id
JOIN inventory   inv ON p.product_id   = inv.product_id
LEFT JOIN (
    SELECT oi.product_id, MAX(o.order_date)::date AS last_sale_date
    FROM order_items oi
    JOIN orders o ON oi.order_id = o.order_id
    WHERE o.status NOT IN ('cancelled','refunded')
    GROUP BY oi.product_id
) last_sale ON p.product_id = last_sale.product_id
WHERE p.is_active = TRUE
  AND (last_sale.last_sale_date IS NULL
       OR last_sale.last_sale_date < NOW() - INTERVAL '90 days')
  AND inv.quantity > 0
ORDER BY stock_value DESC;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-06  Clientes que compraron A pero nunca B (EXISTS /   │
-- │  NOT EXISTS para análisis de cross-sell)                 │
-- └──────────────────────────────────────────────────────────┘
-- Clientes que compraron Electrónica pero no Ropa
SELECT
    c.customer_id,
    c.first_name || ' ' || c.last_name AS full_name,
    c.email,
    c.loyalty_tier,
    r.region_name
FROM customers c
JOIN regions r ON c.region_id = r.region_id
WHERE EXISTS (
    SELECT 1
    FROM orders o
    JOIN order_items oi  ON o.order_id    = oi.order_id
    JOIN products    p   ON oi.product_id = p.product_id
    JOIN categories  cat ON p.category_id = cat.category_id
    WHERE o.customer_id = c.customer_id
      AND o.status NOT IN ('cancelled','refunded')
      AND cat.parent_id = 1   -- Electrónica
)
AND NOT EXISTS (
    SELECT 1
    FROM orders o
    JOIN order_items oi  ON o.order_id    = oi.order_id
    JOIN products    p   ON oi.product_id = p.product_id
    JOIN categories  cat ON p.category_id = cat.category_id
    WHERE o.customer_id = c.customer_id
      AND o.status NOT IN ('cancelled','refunded')
      AND cat.parent_id = 2   -- Ropa y Moda
)
ORDER BY c.customer_id
LIMIT 200;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-07  Top proveedores por ingresos y calidad (JOIN +    │
-- │  subquery para rating ponderado con reseñas)             │
-- └──────────────────────────────────────────────────────────┘
SELECT
    sup.supplier_id,
    sup.supplier_name,
    sup.country,
    sup.rating                            AS catalog_rating,
    COUNT(DISTINCT p.product_id)          AS products_listed,
    COUNT(DISTINCT oi.order_id)           AS orders_containing,
    SUM(oi.quantity * oi.unit_price)      AS gross_sales,
    ROUND(AVG(rev_agg.avg_rev), 2)        AS avg_product_review,
    ROUND(
        SUM(oi.quantity * oi.unit_price) /
        NULLIF(COUNT(DISTINCT oi.order_id), 0),
    2)                                    AS avg_revenue_per_order
FROM suppliers sup
JOIN products    p   ON sup.supplier_id = p.supplier_id
LEFT JOIN order_items oi ON p.product_id = oi.product_id
LEFT JOIN orders      o  ON oi.order_id  = o.order_id
                        AND o.status NOT IN ('cancelled','refunded')
LEFT JOIN (
    SELECT product_id, AVG(rating) AS avg_rev
    FROM reviews
    GROUP BY product_id
) rev_agg ON p.product_id = rev_agg.product_id
GROUP BY sup.supplier_id, sup.supplier_name, sup.country, sup.rating
ORDER BY gross_sales DESC NULLS LAST;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-08  Análisis de cohortes de adquisición de clientes   │
-- │  (mes de primer pedido vs retención)                     │
-- └──────────────────────────────────────────────────────────┘
WITH first_order AS (
    SELECT customer_id, MIN(order_date) AS first_order_date
    FROM orders
    WHERE status NOT IN ('cancelled','refunded')
    GROUP BY customer_id
),
cohorts AS (
    SELECT
        fo.customer_id,
        DATE_TRUNC('month', fo.first_order_date) AS cohort_month,
        DATE_TRUNC('month', o.order_date)         AS order_month
    FROM first_order fo
    JOIN orders o ON fo.customer_id = o.customer_id
    WHERE o.status NOT IN ('cancelled','refunded')
)
SELECT
    TO_CHAR(cohort_month, 'YYYY-MM')                   AS cohort,
    COUNT(DISTINCT customer_id)                         AS cohort_size,
    COUNT(DISTINCT CASE WHEN order_month = cohort_month
                        THEN customer_id END)           AS month_0,
    COUNT(DISTINCT CASE WHEN order_month = cohort_month + INTERVAL '1 month'
                        THEN customer_id END)           AS month_1,
    COUNT(DISTINCT CASE WHEN order_month = cohort_month + INTERVAL '2 months'
                        THEN customer_id END)           AS month_2,
    COUNT(DISTINCT CASE WHEN order_month = cohort_month + INTERVAL '3 months'
                        THEN customer_id END)           AS month_3,
    COUNT(DISTINCT CASE WHEN order_month = cohort_month + INTERVAL '6 months'
                        THEN customer_id END)           AS month_6
FROM cohorts
GROUP BY cohort_month
ORDER BY cohort_month;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-09  Detección de órdenes anómalas (valor > 3σ del    │
-- │  promedio del cliente — subquery estadístico)            │
-- └──────────────────────────────────────────────────────────┘
WITH customer_stats AS (
    SELECT
        customer_id,
        AVG(total_amount)    AS avg_order,
        STDDEV(total_amount) AS stddev_order,
        COUNT(*)             AS order_count
    FROM orders
    WHERE status NOT IN ('cancelled','refunded')
    GROUP BY customer_id
    HAVING COUNT(*) >= 3
)
SELECT
    o.order_id,
    o.order_date,
    c.first_name || ' ' || c.last_name AS customer,
    o.total_amount,
    ROUND(cs.avg_order, 2)              AS customer_avg,
    ROUND(cs.stddev_order, 2)           AS customer_stddev,
    ROUND((o.total_amount - cs.avg_order) / NULLIF(cs.stddev_order,0), 2)
                                        AS z_score,
    o.status
FROM orders          o
JOIN customers       c  ON o.customer_id = c.customer_id
JOIN customer_stats  cs ON o.customer_id = cs.customer_id
WHERE ABS((o.total_amount - cs.avg_order) / NULLIF(cs.stddev_order, 0)) > 3
ORDER BY z_score DESC;


-- ┌──────────────────────────────────────────────────────────┐
-- │  Q-10  Informe de cancelaciones y reembolsos con         │
-- │  impacto económico por región y categoría                │
-- └──────────────────────────────────────────────────────────┘
SELECT
    r.region_name,
    cat.category_name,
    o.status,
    COUNT(DISTINCT o.order_id)                AS order_count,
    SUM(o.total_amount)                       AS lost_revenue,
    SUM(o.shipping_cost)                      AS lost_shipping,
    ROUND(AVG(o.total_amount), 2)             AS avg_lost_order,
    COUNT(DISTINCT o.customer_id)             AS affected_customers,
    ROUND(
        COUNT(DISTINCT o.order_id)::numeric /
        SUM(COUNT(DISTINCT o.order_id)) OVER (PARTITION BY r.region_name) * 100,
    2)                                        AS pct_of_region_orders
FROM orders      o
JOIN regions     r    ON o.region_id    = r.region_id
JOIN customers   c    ON o.customer_id  = c.customer_id
JOIN order_items oi   ON o.order_id     = oi.order_id
JOIN products    p    ON oi.product_id  = p.product_id
JOIN categories  cat  ON p.category_id  = cat.category_id
WHERE o.status IN ('cancelled','refunded')
GROUP BY r.region_name, cat.category_name, o.status
ORDER BY lost_revenue DESC NULLS LAST;
