-- ============================================================
-- 02_analytical_queries.sql
-- 5 Queries Analíticos — Window Functions + CTEs
-- ============================================================

-- ┌──────────────────────────────────────────────────────────┐
-- │  A-01  Ranking de ventas por producto con ventanas de    │
-- │  comparación mensual y acumulado anual                   │
-- └──────────────────────────────────────────────────────────┘
WITH monthly_sales AS (
    SELECT
        p.product_id,
        p.product_name,
        cat.category_name,
        DATE_TRUNC('month', o.order_date)           AS sale_month,
        SUM(oi.quantity * oi.unit_price * (1 - oi.discount_pct/100))
                                                    AS monthly_revenue,
        SUM(oi.quantity)                            AS units_sold
    FROM order_items  oi
    JOIN orders       o   ON oi.order_id    = o.order_id
    JOIN products     p   ON oi.product_id  = p.product_id
    JOIN categories   cat ON p.category_id  = cat.category_id
    WHERE o.status NOT IN ('cancelled','refunded')
    GROUP BY p.product_id, p.product_name, cat.category_name,
             DATE_TRUNC('month', o.order_date)
)
SELECT
    product_id,
    product_name,
    category_name,
    TO_CHAR(sale_month,'YYYY-MM')       AS month,
    ROUND(monthly_revenue, 2)           AS revenue,
    units_sold,

    -- Ranking dentro de la categoría por mes
    RANK() OVER (
        PARTITION BY category_name, sale_month
        ORDER BY monthly_revenue DESC
    )                                   AS rank_in_category,

    -- Variación respecto al mes anterior
    ROUND(
        monthly_revenue -
        LAG(monthly_revenue) OVER (PARTITION BY product_id ORDER BY sale_month),
    2)                                  AS mom_revenue_diff,

    -- % variación MoM
    ROUND(
        (monthly_revenue -
         LAG(monthly_revenue) OVER (PARTITION BY product_id ORDER BY sale_month))
        / NULLIF(LAG(monthly_revenue) OVER (
                     PARTITION BY product_id ORDER BY sale_month), 0) * 100,
    2)                                  AS mom_pct_change,

    -- Acumulado anual (YTD)
    SUM(monthly_revenue) OVER (
        PARTITION BY product_id, EXTRACT(YEAR FROM sale_month)
        ORDER BY sale_month
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    )                                   AS ytd_revenue,

    -- Media móvil 3 meses
    ROUND(
        AVG(monthly_revenue) OVER (
            PARTITION BY product_id
            ORDER BY sale_month
            ROWS BETWEEN 2 PRECEDING AND CURRENT ROW
        ),
    2)                                  AS ma3_revenue

FROM monthly_sales
ORDER BY category_name, sale_month, rank_in_category;


-- ┌──────────────────────────────────────────────────────────┐
-- │  A-02  Percentiles de valor de cliente (NTILE) y         │
-- │  detección de outliers con PERCENT_RANK                  │
-- └──────────────────────────────────────────────────────────┘
WITH customer_ltv AS (
    SELECT
        c.customer_id,
        c.first_name || ' ' || c.last_name         AS full_name,
        c.loyalty_tier,
        r.region_name,
        COUNT(DISTINCT o.order_id)                  AS total_orders,
        COALESCE(SUM(o.total_amount), 0)            AS lifetime_value,
        COALESCE(AVG(o.total_amount), 0)            AS avg_order_value,
        COALESCE(MIN(o.order_date), c.created_at)   AS first_purchase,
        MAX(o.order_date)                           AS last_purchase
    FROM customers c
    JOIN regions r ON c.region_id = r.region_id
    LEFT JOIN orders o ON c.customer_id = o.customer_id
                       AND o.status NOT IN ('cancelled','refunded')
    GROUP BY c.customer_id, c.first_name, c.last_name,
             c.loyalty_tier, r.region_name, c.created_at
)
SELECT
    customer_id,
    full_name,
    loyalty_tier,
    region_name,
    total_orders,
    ROUND(lifetime_value, 2)            AS ltv,
    ROUND(avg_order_value, 2)           AS aov,

    -- Cuartil de LTV global
    NTILE(4) OVER (ORDER BY lifetime_value)         AS ltv_quartile,

    -- Decil por región
    NTILE(10) OVER (
        PARTITION BY region_name ORDER BY lifetime_value
    )                                               AS ltv_decile_region,

    -- Percent rank global (0-1)
    ROUND(PERCENT_RANK() OVER (ORDER BY lifetime_value)::numeric, 4)
                                                    AS ltv_percent_rank,

    -- Cume dist: fracción de clientes con LTV ≤ este
    ROUND(CUME_DIST() OVER (ORDER BY lifetime_value)::numeric, 4)
                                                    AS ltv_cume_dist,

    -- Diferencia con el primer/último de su cuartil
    lifetime_value - FIRST_VALUE(lifetime_value) OVER (
        PARTITION BY NTILE(4) OVER (ORDER BY lifetime_value)
        ORDER BY lifetime_value
    )                                               AS diff_from_quartile_min

FROM customer_ltv
ORDER BY lifetime_value DESC;


-- ┌──────────────────────────────────────────────────────────┐
-- │  A-03  CTE recursiva: categorías y árbol de ventas       │
-- │  acumulado en toda la jerarquía                          │
-- └──────────────────────────────────────────────────────────┘
WITH RECURSIVE category_tree AS (
    -- Nodo raíz
    SELECT
        category_id,
        category_name,
        parent_id,
        category_name                       AS full_path,
        0                                   AS depth
    FROM categories
    WHERE parent_id IS NULL

    UNION ALL

    -- Hijos
    SELECT
        c.category_id,
        c.category_name,
        c.parent_id,
        ct.full_path || ' > ' || c.category_name AS full_path,
        ct.depth + 1
    FROM categories c
    JOIN category_tree ct ON c.parent_id = ct.category_id
),
category_sales AS (
    SELECT
        p.category_id,
        SUM(oi.quantity * oi.unit_price * (1 - oi.discount_pct/100)) AS total_revenue,
        COUNT(DISTINCT oi.order_id)                                    AS orders_count
    FROM order_items oi
    JOIN products    p ON oi.product_id = p.product_id
    JOIN orders      o ON oi.order_id   = o.order_id
    WHERE o.status NOT IN ('cancelled','refunded')
    GROUP BY p.category_id
)
SELECT
    ct.category_id,
    ct.full_path,
    ct.depth,
    ROUND(COALESCE(cs.total_revenue, 0), 2)          AS direct_revenue,
    COALESCE(cs.orders_count, 0)                      AS direct_orders,

    -- Acumulado por nivel usando SUM con ventana
    ROUND(
        SUM(COALESCE(cs.total_revenue, 0)) OVER (
            PARTITION BY ct.depth
        ),
    2)                                                AS level_total_revenue,

    -- Participación en el nivel
    ROUND(
        COALESCE(cs.total_revenue, 0) /
        NULLIF(SUM(COALESCE(cs.total_revenue, 0)) OVER (
                   PARTITION BY ct.depth), 0) * 100,
    2)                                                AS pct_of_level

FROM category_tree ct
LEFT JOIN category_sales cs ON ct.category_id = cs.category_id
ORDER BY ct.depth, direct_revenue DESC NULLS LAST;


-- ┌──────────────────────────────────────────────────────────┐
-- │  A-04  Análisis de sesgo en reseñas: distribución y     │
-- │  comparación con ventas reales usando LEAD/LAG           │
-- └──────────────────────────────────────────────────────────┘
WITH review_stats AS (
    SELECT
        p.product_id,
        p.product_name,
        cat.category_name,
        COUNT(rev.review_id)                        AS review_count,
        ROUND(AVG(rev.rating), 2)                   AS avg_rating,
        ROUND(STDDEV(rev.rating)::numeric, 2)       AS rating_stddev,
        COUNT(CASE WHEN rev.rating >= 4 THEN 1 END) AS positive_reviews,
        COUNT(CASE WHEN rev.rating <= 2 THEN 1 END) AS negative_reviews,
        SUM(oi.quantity)                            AS total_units_sold,
        SUM(oi.quantity * oi.unit_price)            AS total_revenue
    FROM products    p
    JOIN categories  cat ON p.category_id  = cat.category_id
    LEFT JOIN reviews      rev ON p.product_id  = rev.product_id
    LEFT JOIN order_items  oi  ON p.product_id  = oi.product_id
    LEFT JOIN orders       o   ON oi.order_id   = o.order_id
                               AND o.status NOT IN ('cancelled','refunded')
    GROUP BY p.product_id, p.product_name, cat.category_name
    HAVING COUNT(rev.review_id) >= 3
)
SELECT
    product_id,
    product_name,
    category_name,
    review_count,
    avg_rating,
    rating_stddev,
    positive_reviews,
    negative_reviews,
    ROUND(positive_reviews::numeric / NULLIF(review_count,0) * 100, 1)
                                                    AS positive_pct,
    total_units_sold,
    ROUND(total_revenue, 2)                         AS total_revenue,

    -- Rank por rating dentro de la categoría
    RANK() OVER (PARTITION BY category_name ORDER BY avg_rating DESC)
                                                    AS rating_rank_in_cat,

    -- Rank por ventas dentro de la categoría
    RANK() OVER (PARTITION BY category_name ORDER BY total_revenue DESC)
                                                    AS sales_rank_in_cat,

    -- Diferencia de ranking (¿los mejor calificados son los más vendidos?)
    RANK() OVER (PARTITION BY category_name ORDER BY avg_rating DESC) -
    RANK() OVER (PARTITION BY category_name ORDER BY total_revenue DESC)
                                                    AS rank_gap,

    -- Tendencia: producto anterior en ventas
    LAG(product_name) OVER (
        PARTITION BY category_name ORDER BY total_revenue DESC
    )                                               AS prev_product_by_sales,

    -- Siguiente producto en ventas
    LEAD(product_name) OVER (
        PARTITION BY category_name ORDER BY total_revenue DESC
    )                                               AS next_product_by_sales

FROM review_stats
ORDER BY category_name, sales_rank_in_cat;


-- ┌──────────────────────────────────────────────────────────┐
-- │  A-05  Análisis de canasta de mercado: productos        │
-- │  frecuentemente comprados juntos (ventanas + CTEs)      │
-- └──────────────────────────────────────────────────────────┘
WITH basket AS (
    -- Pares de productos en la misma orden
    SELECT
        oi1.product_id   AS product_a,
        oi2.product_id   AS product_b,
        COUNT(*)         AS co_occurrences
    FROM order_items oi1
    JOIN order_items oi2 ON oi1.order_id = oi2.order_id
                        AND oi1.product_id < oi2.product_id  -- evitar duplicados
    JOIN orders o ON oi1.order_id = o.order_id
    WHERE o.status NOT IN ('cancelled','refunded')
    GROUP BY oi1.product_id, oi2.product_id
    HAVING COUNT(*) >= 5
),
product_freq AS (
    SELECT oi.product_id, COUNT(DISTINCT oi.order_id) AS order_count
    FROM order_items oi
    JOIN orders o ON oi.order_id = o.order_id
    WHERE o.status NOT IN ('cancelled','refunded')
    GROUP BY oi.product_id
),
total_orders AS (
    SELECT COUNT(DISTINCT order_id) AS n
    FROM orders
    WHERE status NOT IN ('cancelled','refunded')
)
SELECT
    pa.product_name                             AS product_a,
    pb.product_name                             AS product_b,
    b.co_occurrences,
    ROUND(b.co_occurrences::numeric / tot.n, 4)  AS support,

    -- Confidence: P(B|A)
    ROUND(b.co_occurrences::numeric / fa.order_count, 4)
                                                AS confidence_a_to_b,

    -- Lift: support / (P(A)*P(B))
    ROUND(
        (b.co_occurrences::numeric / tot.n) /
        ((fa.order_count::numeric / tot.n) *
         (fb.order_count::numeric / tot.n)),
    4)                                          AS lift,

    -- Ranking por lift dentro del par de categorías
    RANK() OVER (
        PARTITION BY ca.category_name
        ORDER BY
            (b.co_occurrences::numeric / tot.n) /
            NULLIF(
                (fa.order_count::numeric / tot.n) *
                (fb.order_count::numeric / tot.n), 0
            ) DESC
    )                                           AS lift_rank_in_category

FROM basket              b
JOIN products   pa  ON b.product_a = pa.product_id
JOIN products   pb  ON b.product_b = pb.product_id
JOIN categories ca  ON pa.category_id = ca.category_id
JOIN product_freq fa ON b.product_a = fa.product_id
JOIN product_freq fb ON b.product_b = fb.product_id
CROSS JOIN total_orders tot
ORDER BY lift DESC
LIMIT 50;
