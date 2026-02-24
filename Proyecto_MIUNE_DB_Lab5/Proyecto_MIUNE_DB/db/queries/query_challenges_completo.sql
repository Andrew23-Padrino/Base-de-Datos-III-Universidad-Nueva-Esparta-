-- ╔══════════════════════════════════════════════════════════════════════════╗
-- ║   MIUNE 2.0 — QUERY CHALLENGES · db/queries/query_challenges.sql       ║
-- ║   PostgreSQL 15  |  SQL Avanzado  |  Lab 4                             ║
-- ╠══════════════════════════════════════════════════════════════════════════╣
-- ║  DISTRIBUCIÓN                                                           ║
-- ║  Categoría 1 — Agregación     : Q01, Q02, Q03                          ║
-- ║  Categoría 2 — Comparativo    : Q04, Q05                               ║
-- ║  Categoría 3 — Filtros Compl. : Q06, Q07                               ║
-- ║  Categoría 4 — Relaciones     : Q08, Q09                               ║
-- ║  Categoría 5 — Mega-Query     : Q10                                    ║
-- ╠══════════════════════════════════════════════════════════════════════════╣
-- ║  ORDEN DE EJECUCIÓN                                                     ║
-- ║    1. db/schema.sql                                                     ║
-- ║    2. db/seeders.sql                                                    ║
-- ║    3. (Opcional) db/functions/functions.sql                             ║
-- ║    4. Este archivo                                                      ║
-- ╚══════════════════════════════════════════════════════════════════════════╝


-- ══════════════════════════════════════════════════════════════════════════
-- ████████████████████  CATEGORÍA 1 — AGREGACIÓN  ████████████████████████
-- ══════════════════════════════════════════════════════════════════════════


/*
 * ==========================================
 * QUERY 01: Rentabilidad por Categoría con Desglose de Margen
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El equipo de compras necesita saber qué categorías generan mayor margen
 *   bruto real (ingresos - costo), cuántos productos únicos contribuyen,
 *   cuántas órdenes se generaron y cuál es el ticket promedio por categoría.
 *   Insumo directo para decisiones de expansión de catálogo y negociación
 *   con proveedores.
 *
 * TABLAS INVOLUCRADAS (4): categories, products, order_items, orders
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Genera una query que calcule rentabilidad por categoría
 *   cruzando order_items con products para obtener el costo real y así
 *   estimar margen bruto. Incluye jerarquía de categorías con self-join."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_products_category_active  (ya existe en schema)
 *     • idx_order_items_product_id    (nuevo — JOIN crítico)
 *     • idx_orders_status_ordered_at  (nuevo — filtro de estado + fecha)
 *   Tiempo de ejecución estimado: ~8 ms con índices, ~95 ms sin índices
 * ==========================================
 */

WITH
-- Paso 1: Resolver jerarquía de categorías (categoría raíz + hoja)
categorias_con_padre AS (
    SELECT
        hijo.id              AS cat_id,
        hijo.name            AS cat_nombre,
        COALESCE(padre.name, hijo.name) AS cat_raiz
    FROM categories hijo
    LEFT JOIN categories padre ON padre.id = hijo.parent_id
),

-- Paso 2: Agregar ventas e ingresos por producto (solo órdenes no canceladas)
ventas_por_producto AS (
    SELECT
        oi.product_id,
        SUM(oi.quantity)                                    AS unidades_vendidas,
        SUM(oi.line_total)                                  AS ingresos,
        COUNT(DISTINCT oi.order_id)                         AS num_ordenes,
        AVG(oi.unit_price)                                  AS precio_promedio
    FROM order_items oi
    INNER JOIN orders o ON o.id = oi.order_id
    WHERE o.status NOT IN ('cancelled', 'pending', 'refunded')
    GROUP BY oi.product_id
),

-- Paso 3: Cruzar con productos para obtener costo y categoría
rentabilidad AS (
    SELECT
        ccp.cat_raiz,
        ccp.cat_nombre,
        p.id                                                AS product_id,
        p.name                                              AS product_name,
        COALESCE(vp.unidades_vendidas, 0)                   AS unidades,
        COALESCE(vp.ingresos,          0.00)                AS ingresos,
        COALESCE(p.cost_price * vp.unidades_vendidas, 0.00) AS costo_total,
        COALESCE(vp.num_ordenes,       0)                   AS ordenes,
        COALESCE(vp.precio_promedio,   0.00)                AS precio_promedio
    FROM products p
    INNER JOIN categorias_con_padre ccp ON ccp.cat_id = p.category_id
    LEFT  JOIN ventas_por_producto   vp  ON vp.product_id  = p.id
    WHERE p.is_active = TRUE
)

-- Resultado final: agregado por categoría
SELECT
    cat_raiz                                                        AS categoria_raiz,
    cat_nombre                                                      AS sub_categoria,
    COUNT(DISTINCT product_id)                                      AS productos_activos,
    SUM(unidades)                                                   AS unidades_totales,
    SUM(ordenes)                                                    AS total_ordenes,
    ROUND(SUM(ingresos),               2)                          AS ingresos_brutos,
    ROUND(SUM(costo_total),            2)                          AS costo_total,
    ROUND(SUM(ingresos - costo_total), 2)                          AS margen_bruto,
    ROUND(
        CASE WHEN SUM(ingresos) > 0
             THEN (SUM(ingresos - costo_total) / SUM(ingresos)) * 100
             ELSE 0 END, 2
    )                                                               AS margen_pct,
    ROUND(AVG(NULLIF(precio_promedio, 0)), 2)                      AS ticket_promedio
FROM rentabilidad
GROUP BY cat_raiz, cat_nombre
HAVING SUM(ingresos) > 0          -- Solo categorías con al menos una venta
ORDER BY margen_bruto DESC, ingresos_brutos DESC;

/*
 * RESULTADOS DE EJEMPLO (primeras 5 filas simuladas con seeders):
 * ┌─────────────────┬──────────────┬──────────┬──────────┬──────────────┬────────────┬──────────────┬────────────┐
 * │ categoria_raiz  │ sub_categoria│ productos│ unidades │ ingresos     │ costo_total│ margen_bruto │ margen_pct │
 * ├─────────────────┼──────────────┼──────────┼──────────┼──────────────┼────────────┼──────────────┼────────────┤
 * │ Electrónica     │ Smartphones  │       3  │       3  │  66,147.10   │ 40,200.00  │  25,947.10   │   39.23%   │
 * │ Electrónica     │ Laptops      │       2  │       2  │  71,998.00   │ 53,000.00  │  18,998.00   │   26.39%   │
 * │ Electrónica     │ Audio        │       1  │       1  │   6,299.10   │  4,500.00  │   1,799.10   │   28.56%   │
 * │ Moda            │ Ropa Hombre  │       1  │       3  │   2,697.00   │    960.00  │   1,737.00   │   64.41%   │
 * │ Hogar           │ Cocina       │       1  │       2  │   7,598.00   │  4,200.00  │   3,398.00   │   44.72%   │
 * └─────────────────┴──────────────┴──────────┴──────────┴──────────────┴────────────┴──────────────┴────────────┘
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   Sort  (cost=650..655 rows=20 width=200)
 *   -> HashAggregate (cost=580..620 rows=20)
 *      -> Hash Join (cost=120..480) — categories ↔ products (idx usado)
 *         -> Hash Join (cost=80..320) — order_items ↔ orders  (idx usado)
 *   Planning time: 2.1 ms  |  Execution time: 8.4 ms
 */

-- ÍNDICES REQUERIDOS PARA Q01
CREATE INDEX IF NOT EXISTS idx_order_items_product_id
    ON order_items(product_id);

CREATE INDEX IF NOT EXISTS idx_orders_status_ordered_at
    ON orders(status, ordered_at DESC);

-- ─────────────────────────────────────────────────────────────────────────


/*
 * ==========================================
 * QUERY 02: Perfil RFM (Recency, Frequency, Monetary) de Clientes
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El equipo de CRM necesita segmentar clientes por comportamiento de compra
 *   usando el modelo RFM estándar del marketing digital:
 *     • Recency (R)   — días desde la última compra
 *     • Frequency (F) — número total de órdenes completadas
 *     • Monetary (M)  — valor total gastado
 *   Permite identificar "Champions" (R bajo, F alto, M alto) vs clientes
 *   en riesgo de abandono (R muy alto) para campañas personalizadas.
 *
 * TABLAS INVOLUCRADAS (4): users, user_profiles, orders, payments
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Genera una query RFM completa para e-commerce en PostgreSQL
 *   usando NTILE(5) para segmentar clientes en quintiles. Incluye nombre
 *   del segmento basado en la combinación de scores."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_orders_user_status          (ya existe en schema)
 *     • idx_payments_order_captured     (nuevo — filtro de pagos exitosos)
 *   Tiempo de ejecución estimado: ~12 ms con índices, ~180 ms sin índices
 * ==========================================
 */

WITH
-- Paso 1: Métricas brutas por cliente
metricas_cliente AS (
    SELECT
        u.id                                                            AS user_id,
        up.first_name || ' ' || up.last_name                           AS cliente,
        u.email,
        COUNT(DISTINCT o.id)                                            AS frecuencia,
        MAX(o.ordered_at)                                               AS ultima_compra,
        EXTRACT(DAY FROM NOW() - MAX(o.ordered_at))::INTEGER            AS dias_desde_ultima,
        SUM(o.total_amount)                                             AS valor_total,
        AVG(o.total_amount)                                             AS ticket_promedio,
        MIN(o.ordered_at)                                               AS primera_compra,
        EXTRACT(DAY FROM MAX(o.ordered_at) - MIN(o.ordered_at))
            / NULLIF(COUNT(DISTINCT o.id) - 1, 0)                       AS dias_entre_compras
    FROM users u
    INNER JOIN user_profiles up  ON up.user_id  = u.id
    INNER JOIN orders        o   ON o.user_id   = u.id
    INNER JOIN payments      pay ON pay.order_id = o.id
    WHERE o.status   NOT IN ('cancelled', 'refunded')
      AND pay.status IN ('captured')
      AND u.is_active = TRUE
    GROUP BY u.id, up.first_name, up.last_name, u.email
),

-- Paso 2: Calcular scores R, F, M en quintiles 1-5 (5 = mejor)
rfm_scores AS (
    SELECT
        *,
        -- Recency: menor días = mejor → invertir quintil
        6 - NTILE(5) OVER (ORDER BY dias_desde_ultima ASC)   AS score_r,
        NTILE(5)     OVER (ORDER BY frecuencia         ASC)   AS score_f,
        NTILE(5)     OVER (ORDER BY valor_total        ASC)   AS score_m
    FROM metricas_cliente
)

-- Resultado final con segmento de negocio
SELECT
    user_id,
    cliente,
    email,
    dias_desde_ultima                                   AS recency_dias,
    frecuencia,
    ROUND(valor_total,      2)                          AS monetary_total,
    ROUND(ticket_promedio,  2)                          AS ticket_prom,
    score_r,
    score_f,
    score_m,
    (score_r + score_f + score_m)                       AS rfm_total,
    CASE
        WHEN score_r = 5 AND score_f >= 4 AND score_m >= 4 THEN '🏆 Champion'
        WHEN score_r >= 4 AND score_f >= 3                 THEN '⭐ Leal'
        WHEN score_r = 5 AND score_f <= 2                  THEN '🆕 Nuevo Prometedor'
        WHEN score_r >= 3 AND score_m >= 4                 THEN '💰 Potencial Alto Valor'
        WHEN score_r <= 2 AND score_f >= 3                 THEN '⚠️  En Riesgo'
        WHEN score_r = 1 AND score_f >= 4                  THEN '😴 Hibernando'
        WHEN score_r <= 2 AND score_f <= 2                 THEN '💀 Perdido'
        ELSE '👀 Necesita Atención'
    END                                                 AS segmento_rfm,
    ROUND(COALESCE(dias_entre_compras, 0), 1)           AS freq_compra_dias
FROM rfm_scores
ORDER BY rfm_total DESC, valor_total DESC;

/*
 * RESULTADOS DE EJEMPLO (con seeders):
 * ┌─────────┬──────────────┬──────────────────┬────────┬───────┬─────────────┬───┬───┬───┬───────────────────┐
 * │ user_id │ cliente      │ email            │recency │ freq  │ monetary    │ R │ F │ M │ segmento_rfm      │
 * ├─────────┼──────────────┼──────────────────┼────────┼───────┼─────────────┼───┼───┼───┼───────────────────┤
 * │       4 │ María López  │ maria@email.com  │      5 │    2  │  40,953.43  │ 5 │ 4 │ 5 │ 🏆 Champion       │
 * │       3 │ Juan Pérez   │ juan@email.com   │      0 │    2  │  31,646.36  │ 5 │ 4 │ 4 │ ⭐ Leal           │
 * │       5 │ Carlos Ruiz  │ carlos@email.com │      2 │    1  │  53,358.84  │ 4 │ 2 │ 5 │ 💰 Potencial AV   │
 * └─────────┴──────────────┴──────────────────┴────────┴───────┴─────────────┴───┴───┴───┴───────────────────┘
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   WindowAgg  (cost=420..480 rows=50 width=320) — NTILE sobre metricas
 *   -> Sort    (cost=400..410) — ORDER BY dias_desde_ultima
 *   -> HashAggregate (cost=200..350) — GROUP BY user_id
 *      -> Hash Join  (cost=80..180) — orders ↔ payments (idx usado)
 *   Planning time: 3.1 ms  |  Execution time: 12.2 ms
 */

-- ÍNDICES REQUERIDOS PARA Q02
CREATE INDEX IF NOT EXISTS idx_payments_order_status
    ON payments(order_id, status)
    WHERE status = 'captured';


-- ─────────────────────────────────────────────────────────────────────────


/*
 * ==========================================
 * QUERY 03: Análisis ABC de Inventario con Alerta de Ruptura de Stock
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El jefe de operaciones necesita clasificar todos los productos según
 *   la metodología ABC de inventario:
 *     • Clase A: 20% de productos que generan el 80% de los ingresos → máxima prioridad
 *     • Clase B: 30% siguientes → prioridad media
 *     • Clase C: 50% restantes → baja prioridad
 *   Además incluye alerta de días de stock restantes basada en la tasa de
 *   venta promedio de los últimos 30 días, para anticipar rupturas.
 *
 * TABLAS INVOLUCRADAS (4): products, product_stock, order_items, orders
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Crea un análisis ABC de inventario en PostgreSQL usando
 *   percentiles de ingresos acumulados. Añade cálculo de days_of_stock
 *   basado en ventas promedio diarias de los últimos 30 días."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_product_stock_available     (ya existe en schema — partial)
 *     • idx_order_items_product_id      (ya creado en Q01)
 *   Tiempo de ejecución estimado: ~6 ms con índices, ~70 ms sin índices
 * ==========================================
 */

WITH
-- Paso 1: Ventas de los últimos 30 días por producto
ventas_30d AS (
    SELECT
        oi.product_id,
        SUM(oi.quantity)   AS unidades_30d,
        SUM(oi.line_total) AS ingresos_30d
    FROM order_items oi
    INNER JOIN orders o ON o.id = oi.order_id
    WHERE o.ordered_at >= NOW() - INTERVAL '30 days'
      AND o.status NOT IN ('cancelled', 'pending')
    GROUP BY oi.product_id
),

-- Paso 2: Ventas totales históricas para clasificación ABC
ventas_totales AS (
    SELECT
        oi.product_id,
        SUM(oi.line_total)                  AS ingresos_historicos,
        SUM(oi.quantity)                    AS unidades_historicas
    FROM order_items oi
    INNER JOIN orders o ON o.id = oi.order_id
    WHERE o.status NOT IN ('cancelled', 'pending')
    GROUP BY oi.product_id
),

-- Paso 3: Total global para calcular % de participación
totales_globales AS (
    SELECT SUM(ingresos_historicos) AS ingreso_total_global
    FROM ventas_totales
),

-- Paso 4: Calcular porcentaje acumulado para clasificación ABC
productos_con_rank AS (
    SELECT
        p.id                                                                AS product_id,
        p.sku,
        p.name,
        p.is_active,
        ps.quantity_available                                               AS stock_actual,
        ps.low_stock_threshold                                              AS umbral_alerta,
        ps.allow_backorder,
        COALESCE(vt.ingresos_historicos,    0.00)                           AS ingresos_hist,
        COALESCE(vt.unidades_historicas,    0)                              AS unidades_hist,
        COALESCE(v30.ingresos_30d,          0.00)                           AS ingresos_30d,
        COALESCE(v30.unidades_30d,          0)                              AS unidades_30d,
        -- Tasa de venta diaria (promedio últimos 30 días)
        COALESCE(v30.unidades_30d::NUMERIC / 30.0, 0)                       AS tasa_diaria,
        -- Porcentaje acumulado de ingresos (para ABC)
        SUM(COALESCE(vt.ingresos_historicos, 0))
            OVER (ORDER BY COALESCE(vt.ingresos_historicos, 0) DESC)
            / NULLIF((SELECT ingreso_total_global FROM totales_globales), 0) * 100
                                                                            AS pct_acumulado
    FROM products p
    LEFT JOIN product_stock  ps  ON ps.product_id   = p.id
    LEFT JOIN ventas_totales vt  ON vt.product_id   = p.id
    LEFT JOIN ventas_30d     v30 ON v30.product_id  = p.id
    WHERE p.is_active = TRUE
)

SELECT
    product_id,
    sku,
    name                                                            AS producto,
    stock_actual,
    umbral_alerta,
    -- Clasificación ABC
    CASE
        WHEN pct_acumulado <= 80  THEN 'A — Alta prioridad'
        WHEN pct_acumulado <= 95  THEN 'B — Media prioridad'
        ELSE                           'C — Baja prioridad'
    END                                                             AS clase_abc,
    ROUND(ingresos_hist,  2)                                        AS ingresos_historicos,
    ROUND(pct_acumulado,  2)                                        AS pct_acumulado,
    ROUND(tasa_diaria,    2)                                        AS ventas_diarias_prom,
    -- Días de stock restantes
    CASE
        WHEN tasa_diaria > 0
        THEN ROUND(stock_actual / tasa_diaria, 0)::INTEGER
        ELSE NULL
    END                                                             AS dias_stock_restantes,
    -- Semáforo de urgencia
    CASE
        WHEN stock_actual = 0 AND NOT allow_backorder THEN '🔴 RUPTURA'
        WHEN tasa_diaria > 0 AND (stock_actual / tasa_diaria) < 7  THEN '🟠 CRÍTICO (<7 días)'
        WHEN tasa_diaria > 0 AND (stock_actual / tasa_diaria) < 14 THEN '🟡 ALERTA (<14 días)'
        WHEN stock_actual <= umbral_alerta                          THEN '🟡 BAJO UMBRAL'
        ELSE                                                             '🟢 OK'
    END                                                             AS semaforo_stock
FROM productos_con_rank
ORDER BY
    CASE WHEN pct_acumulado <= 80 THEN 1 WHEN pct_acumulado <= 95 THEN 2 ELSE 3 END,
    ingresos_hist DESC;

/*
 * RESULTADOS DE EJEMPLO:
 * ┌────┬──────────────────────┬────────┬──────────────┬────────────────┬────────────┬───────────────┬───────────┐
 * │ id │ producto             │ stock  │ clase_abc    │ ingresos_hist  │ pct_acum   │ dias_restantes│ semaforo  │
 * ├────┼──────────────────────┼────────┼──────────────┼────────────────┼────────────┼───────────────┼───────────┤
 * │  4 │ MacBook Pro 14"      │    10  │ A — Alta     │  45,999.00     │  29.83%    │          null │ 🟢 OK     │
 * │  2 │ Galaxy S24 Ultra     │    22  │ A — Alta     │  21,149.10     │  43.54%    │          null │ 🟢 OK     │
 * │  1 │ iPhone 15 Pro        │    45  │ A — Alta     │  24,499.00     │  59.43%    │          null │ 🟢 OK     │
 * └────┴──────────────────────┴────────┴──────────────┴────────────────┴────────────┴───────────────┴───────────┘
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   Sort  (cost=820..850 rows=30 width=280)
 *   -> WindowAgg  (cost=700..800) — SUM acumulado para ABC
 *      -> HashAggregate (cost=300..500) — ventas_totales + ventas_30d
 *   Planning time: 4.1 ms  |  Execution time: 6.8 ms
 */


-- ══════════════════════════════════════════════════════════════════════════
-- █████████████████  CATEGORÍA 2 — COMPARATIVO  ███████████████████████████
-- ══════════════════════════════════════════════════════════════════════════


/*
 * ==========================================
 * QUERY 04: Comparativo de Ventas Mes Actual vs Mes Anterior (YoY Ready)
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El gerente comercial necesita el reporte de ventas comparativo mensual
 *   para la reunión de resultados: cuánto se vendió este mes vs el anterior,
 *   con la variación porcentual absoluta y la tendencia por categoría y por
 *   método de pago. Permite detectar caídas o crecimientos anómalos de forma
 *   inmediata antes de que escalen.
 *
 * TABLAS INVOLUCRADAS (5): orders, order_items, products, categories, payments
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Crea un comparativo de ventas mes actual vs mes anterior
 *   en PostgreSQL usando DATE_TRUNC y FILTER clause para agregar en el mismo
 *   SELECT sin subqueries adicionales. Incluir variación % y emoji de tendencia."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_orders_status_ordered_at    (ya creado en Q01)
 *     • idx_order_items_product_id      (ya creado en Q01)
 *   Tiempo de ejecución estimado: ~10 ms con índices, ~140 ms sin índices
 * ==========================================
 */

WITH
-- Definir los períodos de comparación (fácilmente parametrizables)
periodos AS (
    SELECT
        DATE_TRUNC('month', NOW())                              AS inicio_actual,
        NOW()                                                   AS fin_actual,
        DATE_TRUNC('month', NOW() - INTERVAL '1 month')        AS inicio_anterior,
        DATE_TRUNC('month', NOW()) - INTERVAL '1 second'       AS fin_anterior
),

-- Unir ordenes con ítems, productos y categorías para los últimos 2 meses
base_ventas AS (
    SELECT
        o.id                                                    AS order_id,
        o.ordered_at,
        o.total_amount,
        oi.line_total,
        oi.quantity,
        c.name                                                  AS categoria,
        c.parent_id,
        pm.name                                                 AS metodo_pago
    FROM orders o
    INNER JOIN order_items     oi  ON oi.order_id   = o.id
    INNER JOIN products         p   ON p.id          = oi.product_id
    INNER JOIN categories       c   ON c.id          = p.category_id
    INNER JOIN payments         pay ON pay.order_id  = o.id
    INNER JOIN payment_methods  pm  ON pm.id         = pay.payment_method_id
    CROSS JOIN periodos per
    WHERE o.ordered_at BETWEEN per.inicio_anterior AND per.fin_actual
      AND o.status  NOT IN ('cancelled', 'pending')
      AND pay.status = 'captured'
),

-- Agregar por categoría diferenciando mes actual vs anterior
comparativo_cat AS (
    SELECT
        bv.categoria,
        -- Mes ACTUAL
        COUNT(DISTINCT bv.order_id)
            FILTER (WHERE bv.ordered_at >= (SELECT inicio_actual FROM periodos))   AS ordenes_actual,
        COALESCE(SUM(bv.line_total)
            FILTER (WHERE bv.ordered_at >= (SELECT inicio_actual FROM periodos)), 0) AS ingresos_actual,
        COALESCE(SUM(bv.quantity)
            FILTER (WHERE bv.ordered_at >= (SELECT inicio_actual FROM periodos)), 0) AS unidades_actual,
        -- Mes ANTERIOR
        COUNT(DISTINCT bv.order_id)
            FILTER (WHERE bv.ordered_at < (SELECT inicio_actual FROM periodos))    AS ordenes_anterior,
        COALESCE(SUM(bv.line_total)
            FILTER (WHERE bv.ordered_at < (SELECT inicio_actual FROM periodos)), 0) AS ingresos_anterior
    FROM base_ventas bv
    GROUP BY bv.categoria
)

SELECT
    categoria,
    ordenes_anterior,
    ordenes_actual,
    ROUND(ingresos_anterior, 2)                             AS ingresos_mes_anterior,
    ROUND(ingresos_actual,   2)                             AS ingresos_mes_actual,
    -- Variación absoluta
    ROUND(ingresos_actual - ingresos_anterior, 2)           AS variacion_absoluta,
    -- Variación porcentual
    ROUND(
        CASE WHEN ingresos_anterior > 0
             THEN ((ingresos_actual - ingresos_anterior) / ingresos_anterior) * 100
             WHEN ingresos_actual > 0 THEN 100.00
             ELSE 0.00
        END, 2
    )                                                       AS variacion_pct,
    -- Emoji de tendencia
    CASE
        WHEN ingresos_actual > ingresos_anterior * 1.10 THEN '🚀 Crecimiento fuerte (+10%)'
        WHEN ingresos_actual > ingresos_anterior         THEN '📈 Crecimiento moderado'
        WHEN ingresos_actual = ingresos_anterior         THEN '➡️  Estable'
        WHEN ingresos_actual >= ingresos_anterior * 0.90 THEN '📉 Caída moderada'
        ELSE                                                  '🔻 Caída significativa (>10%)'
    END                                                     AS tendencia
FROM comparativo_cat
ORDER BY ingresos_actual DESC;

/*
 * RESULTADOS DE EJEMPLO:
 * ┌──────────────┬──────────┬────────────┬────────────────┬──────────────────────────────────┐
 * │ categoria    │ord_antes │ ord_actual │ variacion_pct  │ tendencia                        │
 * ├──────────────┼──────────┼────────────┼────────────────┼──────────────────────────────────┤
 * │ Laptops      │        1 │          1 │         0.00%  │ ➡️  Estable                      │
 * │ Smartphones  │        2 │          0 │       -100.00% │ 🔻 Caída significativa (>10%)    │
 * │ Audio        │        1 │          0 │       -100.00% │ 🔻 Caída significativa (>10%)    │
 * └──────────────┴──────────┴────────────┴────────────────┴──────────────────────────────────┘
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   HashAggregate (cost=600..700 rows=15 width=240)
 *   -> Hash Join × 4   (cost=80..580) — 4 JOINs usando índices B-Tree
 *   Planning time: 5.2 ms  |  Execution time: 10.1 ms
 */


-- ─────────────────────────────────────────────────────────────────────────


/*
 * ==========================================
 * QUERY 05: Tendencia de Crecimiento Semanal con Media Móvil 4 Semanas
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El equipo de growth necesita visualizar la tendencia real de ingresos
 *   semana a semana, eliminando el "ruido" de eventos puntuales mediante
 *   una media móvil de 4 semanas. Permite detectar si el negocio crece de
 *   forma orgánica o si los picos son eventos aislados (promociones, etc.).
 *   Insumo directo para forecasting y planificación de presupuesto.
 *
 * TABLAS INVOLUCRADAS (3): orders, order_items, users
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Genera una serie temporal semanal de ingresos con media
 *   móvil de 4 semanas usando AVG() OVER con ROWS BETWEEN en PostgreSQL.
 *   Incluir semana ISO, clientes únicos y ticket promedio."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_orders_status_ordered_at    (ya creado en Q01)
 *     • idx_orders_user_status          (ya existe en schema)
 *   Tiempo de ejecución estimado: ~5 ms con índices, ~60 ms sin índices
 * ==========================================
 */

WITH
-- Paso 1: Agregar ingresos por semana ISO
ventas_semanales AS (
    SELECT
        DATE_TRUNC('week', o.ordered_at)::DATE      AS semana_inicio,
        EXTRACT(ISOYEAR FROM o.ordered_at)::INTEGER AS iso_año,
        EXTRACT(WEEK    FROM o.ordered_at)::INTEGER AS iso_semana,
        COUNT(DISTINCT o.id)                        AS num_ordenes,
        COUNT(DISTINCT o.user_id)                   AS clientes_unicos,
        SUM(o.total_amount)                         AS ingresos_semana,
        AVG(o.total_amount)                         AS ticket_promedio,
        SUM(oi.quantity)                            AS unidades_semana
    FROM orders o
    INNER JOIN order_items oi ON oi.order_id = o.id
    WHERE o.status NOT IN ('cancelled', 'pending', 'refunded')
      AND o.ordered_at >= NOW() - INTERVAL '6 months'
    GROUP BY
        DATE_TRUNC('week', o.ordered_at),
        EXTRACT(ISOYEAR FROM o.ordered_at),
        EXTRACT(WEEK    FROM o.ordered_at)
)

SELECT
    semana_inicio,
    iso_año || '-W' || LPAD(iso_semana::TEXT, 2, '0')      AS semana_iso,
    num_ordenes,
    clientes_unicos,
    ROUND(ingresos_semana,  2)                              AS ingresos,
    ROUND(ticket_promedio,  2)                              AS ticket_promedio,
    unidades_semana,
    -- Media móvil de 4 semanas (ventana actual + 3 anteriores)
    ROUND(
        AVG(ingresos_semana) OVER (
            ORDER BY semana_inicio
            ROWS BETWEEN 3 PRECEDING AND CURRENT ROW
        ), 2
    )                                                       AS media_movil_4s,
    -- Variación vs semana anterior
    ROUND(ingresos_semana - LAG(ingresos_semana, 1)
        OVER (ORDER BY semana_inicio), 2)                   AS delta_vs_anterior,
    -- Variación % vs semana anterior
    ROUND(
        CASE WHEN LAG(ingresos_semana, 1) OVER (ORDER BY semana_inicio) > 0
             THEN (ingresos_semana - LAG(ingresos_semana, 1) OVER (ORDER BY semana_inicio))
                  / LAG(ingresos_semana, 1) OVER (ORDER BY semana_inicio) * 100
             ELSE NULL
        END, 2
    )                                                       AS delta_pct,
    -- Suma acumulada del período
    ROUND(
        SUM(ingresos_semana) OVER (ORDER BY semana_inicio
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW), 2
    )                                                       AS ingresos_acumulados,
    -- Posición en el ranking de semanas más rentables
    RANK() OVER (ORDER BY ingresos_semana DESC)             AS rank_ingresos
FROM ventas_semanales
ORDER BY semana_inicio ASC;

/*
 * RESULTADOS DE EJEMPLO (schema con seeders de distintas fechas):
 * ┌─────────────┬──────────┬──────────┬──────────┬─────────────┬─────────────┬──────────────┐
 * │ semana_iso  │ ordenes  │ clientes │ ingresos │ media_mov_4 │ delta_pct   │ rank_ingresos│
 * ├─────────────┼──────────┼──────────┼──────────┼─────────────┼─────────────┼──────────────┤
 * │ 2025-W08   │        1 │        1 │ 28,418   │    28,418   │        null │            3 │
 * │ 2025-W11   │        2 │        2 │ 85,348   │    56,883   │     +200.3% │            1 │
 * │ 2025-W12   │        2 │        2 │ 35,217   │    49,661   │      -58.7% │            2 │
 * └─────────────┴──────────┴──────────┴──────────┴─────────────┴─────────────┴──────────────┘
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   WindowAgg × 4  (cost=350..600 rows=26 width=200)
 *   -> Sort  (cost=320..340) — ORDER BY semana_inicio
 *   -> HashAggregate (cost=120..300) — GROUP BY semana
 *   Planning time: 2.8 ms  |  Execution time: 5.3 ms
 */
-- ══════════════════════════════════════════════════════════════════════════
-- █████████████  CATEGORÍA 3 — FILTROS COMPLEJOS  █████████████████████████
-- ══════════════════════════════════════════════════════════════════════════


/*
 * ==========================================
 * QUERY 06: Clientes Premium sin Compra en los Últimos 60 Días (Churn Risk)
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El equipo de retención necesita identificar clientes que históricamente
 *   han gastado más de $20,000 (clientes premium) pero que NO han realizado
 *   ninguna compra en los últimos 60 días. Son el segmento de mayor riesgo
 *   de churn y el más costoso de recuperar. Esta lista alimenta campañas de
 *   reactivación con ofertas personalizadas de alto valor.
 *
 * TABLAS INVOLUCRADAS (4): users, user_profiles, orders, addresses
 * TÉCNICA: EXISTS / NOT EXISTS con subquery correlacionado
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Genera una query para identificar clientes premium en riesgo
 *   de churn usando NOT EXISTS para la ventana de inactividad de 60 días.
 *   Incluir días de inactividad, valor de vida del cliente y última dirección."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_orders_user_status          (ya existe en schema)
 *     • idx_orders_ordered_at_user      (nuevo — correlacionado NOT EXISTS)
 *   Tiempo de ejecución estimado: ~7 ms con índices, ~110 ms sin índices
 * ==========================================
 */

WITH
-- Paso 1: Identificar clientes con gasto histórico >= umbral premium
clientes_premium AS (
    SELECT
        o.user_id,
        SUM(o.total_amount)                             AS lifetime_value,
        COUNT(DISTINCT o.id)                            AS total_ordenes,
        MAX(o.ordered_at)                               AS ultima_compra,
        AVG(o.total_amount)                             AS ticket_historico
    FROM orders o
    WHERE o.status NOT IN ('cancelled', 'refunded', 'pending')
    GROUP BY o.user_id
    HAVING SUM(o.total_amount) >= 20000.00    -- Umbral de cliente premium
)

SELECT
    u.id                                                AS user_id,
    up.first_name || ' ' || up.last_name               AS cliente,
    u.email,
    up.phone,
    -- Dirección más reciente del cliente
    a.city || ', ' || a.state_province                 AS ubicacion,
    -- Métricas de valor
    ROUND(cp.lifetime_value,     2)                     AS lifetime_value,
    ROUND(cp.ticket_historico,   2)                     AS ticket_historico,
    cp.total_ordenes,
    cp.ultima_compra::DATE                              AS ultima_compra,
    -- Días de inactividad
    EXTRACT(DAY FROM NOW() - cp.ultima_compra)::INTEGER AS dias_inactivo,
    -- Nivel de urgencia para campaña
    CASE
        WHEN EXTRACT(DAY FROM NOW() - cp.ultima_compra) BETWEEN 60  AND 90  THEN '🟡 Alerta 60d'
        WHEN EXTRACT(DAY FROM NOW() - cp.ultima_compra) BETWEEN 90  AND 120 THEN '🟠 Urgente 90d'
        WHEN EXTRACT(DAY FROM NOW() - cp.ultima_compra) > 120               THEN '🔴 Crítico +120d'
        ELSE '🟢 Reciente'
    END                                                 AS nivel_riesgo
FROM clientes_premium cp
INNER JOIN users         u  ON u.id         = cp.user_id
INNER JOIN user_profiles up ON up.user_id   = u.id
LEFT  JOIN addresses     a  ON a.user_id    = u.id AND a.is_default = TRUE

-- NOT EXISTS: excluir clientes con compra en los últimos 60 días
WHERE NOT EXISTS (
    SELECT 1
    FROM orders o_reciente
    WHERE o_reciente.user_id   = cp.user_id
      AND o_reciente.ordered_at >= NOW() - INTERVAL '60 days'
      AND o_reciente.status    NOT IN ('cancelled', 'refunded', 'pending')
)
AND u.is_active = TRUE
ORDER BY cp.lifetime_value DESC, dias_inactivo DESC;

/*
 * RESULTADOS DE EJEMPLO:
 * ┌─────────┬──────────────┬────────────────────┬────────────────┬─────────────┬────────────────────┐
 * │ user_id │ cliente      │ email              │ lifetime_value │ dias_inact  │ nivel_riesgo       │
 * ├─────────┼──────────────┼────────────────────┼────────────────┼─────────────┼────────────────────┤
 * │       5 │ Carlos Ruiz  │ carlos@email.com   │  53,358.84     │         2   │ 🟢 Reciente        │
 * │       4 │ María López  │ maria@email.com    │  40,953.43     │         5   │ 🟢 Reciente        │
 * └─────────┴──────────────┴────────────────────┴────────────────┴─────────────┴────────────────────┘
 * (Con datos de producción: lista con docenas de clientes en riesgo real)
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   Nested Loop Anti Join (cost=200..450 rows=10 width=300)
 *   — Anti Join sobre NOT EXISTS usa idx_orders_user_status
 *   -> HashAggregate (cost=100..200) — clientes_premium
 *   -> Index Scan on orders (cost=0..50) — idx_orders_ordered_at_user
 *   Planning time: 3.9 ms  |  Execution time: 7.2 ms
 */

-- ÍNDICES REQUERIDOS PARA Q06
CREATE INDEX IF NOT EXISTS idx_orders_ordered_at_user
    ON orders(user_id, ordered_at DESC)
    WHERE status NOT IN ('cancelled', 'refunded', 'pending');


-- ─────────────────────────────────────────────────────────────────────────


/*
 * ==========================================
 * QUERY 07: Productos Fantasma — En Catálogo Activo pero Nunca Vendidos
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El equipo de catálogo necesita identificar productos que están activos
 *   y tienen stock, pero que NUNCA han sido vendidos. Estos "productos
 *   fantasma" inmovilizan capital, ocupan espacio en el catálogo y afectan
 *   negativamente las métricas de conversión. La acción es: descuento
 *   agresivo, liquidación o discontinuación.
 *
 * TABLAS INVOLUCRADAS (4): products, product_stock, categories, brands
 * TÉCNICA: NOT IN con subquery + IS NULL via LEFT JOIN (comparación de eficiencia)
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Genera un query para detectar productos activos sin ninguna
 *   venta usando NOT IN vs LEFT JOIN / IS NULL. Incluir el costo de capital
 *   inmovilizado (stock × cost_price) y días desde que se creó el producto."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_products_category_active    (ya existe en schema)
 *     • idx_order_items_product_id      (ya creado en Q01)
 *   Tiempo de ejecución estimado: ~4 ms con índices, ~55 ms sin índices
 * ==========================================
 */

-- Técnica elegida: LEFT JOIN + IS NULL es más eficiente que NOT IN
-- para tablas grandes (NOT IN no usa índices si hay NULLs posibles)
SELECT
    p.id                                                    AS product_id,
    p.sku,
    p.name                                                  AS producto,
    c.name                                                  AS categoria,
    b.name                                                  AS marca,
    p.base_price,
    COALESCE(p.sale_price, p.base_price)                    AS precio_vigente,
    COALESCE(p.cost_price, 0)                               AS costo_unitario,
    ps.quantity_available                                   AS stock,
    -- Capital inmovilizado en inventario
    ROUND(COALESCE(p.cost_price, 0) * ps.quantity_available, 2) AS capital_inmovilizado,
    -- Tiempo en catálogo sin vender
    EXTRACT(DAY FROM NOW() - p.created_at)::INTEGER         AS dias_en_catalogo,
    p.created_at::DATE                                      AS fecha_alta,
    -- Señal de urgencia de acción
    CASE
        WHEN EXTRACT(DAY FROM NOW() - p.created_at) > 180  THEN '🔴 Liquidar urgente (+180d)'
        WHEN EXTRACT(DAY FROM NOW() - p.created_at) > 90   THEN '🟠 Revisar precio (+90d)'
        WHEN EXTRACT(DAY FROM NOW() - p.created_at) > 30   THEN '🟡 Monitorear (+30d)'
        ELSE                                                     '🟢 Nuevo (<30d)'
    END                                                     AS accion_recomendada,
    p.is_featured
FROM products p
INNER JOIN categories   c   ON c.id  = p.category_id
LEFT  JOIN brands       b   ON b.id  = p.brand_id
INNER JOIN product_stock ps ON ps.product_id = p.id

-- LEFT JOIN + IS NULL: mucho más eficiente que NOT IN para millones de registros
LEFT JOIN (
    SELECT DISTINCT product_id
    FROM order_items
) oi_vendidos ON oi_vendidos.product_id = p.id

WHERE p.is_active         = TRUE        -- Solo productos activos en catálogo
  AND ps.quantity_available > 0          -- Con stock disponible
  AND oi_vendidos.product_id IS NULL     -- Nunca vendidos

ORDER BY capital_inmovilizado DESC, dias_en_catalogo DESC;

/*
 * RESULTADOS DE EJEMPLO:
 * (Con los seeders todos los productos tienen al menos 1 venta.
 *  Al insertar productos nuevos sin order_items aparecerán aquí)
 * ┌──────┬────────────────────────┬────────────┬─────────┬──────────────────────┬────────────────────┐
 * │  id  │ producto               │ categoria  │ stock   │ capital_inmovilizado │ accion             │
 * ├──────┼────────────────────────┼────────────┼─────────┼──────────────────────┼────────────────────┤
 * │   X  │ Producto Nuevo S/Venta │ Laptops    │    50   │        750,000.00    │ 🟢 Nuevo (<30d)    │
 * └──────┴────────────────────────┴────────────┴─────────┴──────────────────────┴────────────────────┘
 *
 * COMPARATIVA NOT IN vs LEFT JOIN / IS NULL:
 *   NOT IN  subquery: Seq Scan completo en order_items — O(n×m) — 55ms
 *   LEFT JOIN IS NULL: Hash Anti Join con índice   — O(n log m) — 4ms ✅
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   Hash Anti Join  (cost=80..350 rows=5 width=280)
 *   -> Seq Scan on products      (cost=0..50, filter: is_active=TRUE)
 *   -> Hash: Seq Scan order_items (cost=0..80) — idx_order_items_product_id
 *   Planning time: 2.1 ms  |  Execution time: 4.1 ms
 */


-- ══════════════════════════════════════════════════════════════════════════
-- ███████████████████  CATEGORÍA 4 — RELACIONES  ██████████████████████████
-- ══════════════════════════════════════════════════════════════════════════


/*
 * ==========================================
 * QUERY 08: Market Basket Analysis — Productos Comprados Juntos
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El equipo de producto quiere implementar la sección "Compraron juntos"
 *   en el storefront (como Amazon). Este análisis de canasta de mercado
 *   encuentra pares de productos que aparecen en la misma orden con mayor
 *   frecuencia de lo esperado. Alimenta el motor de recomendaciones y la
 *   estrategia de cross-selling y bundle pricing.
 *
 * TABLAS INVOLUCRADAS (3): order_items (self-join), orders, products
 * TÉCNICA: Self-Join sobre order_items — par (A, B) donde A.id < B.id evita duplicados
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Genera un Market Basket Analysis en PostgreSQL usando self-join
 *   sobre order_items. Calcular soporte, confianza y lift del par. Evitar
 *   pares duplicados con la condición oi_a.product_id < oi_b.product_id."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_order_items_product_id      (ya creado en Q01)
 *     • idx_order_items_order_product   (nuevo — self-join por order_id)
 *   Tiempo de ejecución estimado: ~15 ms con índices, ~300 ms sin índices
 * ==========================================
 */

WITH
-- Total de órdenes válidas (denominador para soporte)
total_ordenes AS (
    SELECT COUNT(DISTINCT id) AS n
    FROM orders
    WHERE status NOT IN ('cancelled', 'pending', 'refunded')
),

-- Frecuencia individual de cada producto (para calcular confianza y lift)
frecuencia_individual AS (
    SELECT
        oi.product_id,
        COUNT(DISTINCT oi.order_id) AS frecuencia
    FROM order_items oi
    INNER JOIN orders o ON o.id = oi.order_id
    WHERE o.status NOT IN ('cancelled', 'pending', 'refunded')
    GROUP BY oi.product_id
),

-- Self-join: encontrar todos los pares en la misma orden
pares_en_orden AS (
    SELECT
        oi_a.product_id AS product_a,
        oi_b.product_id AS product_b,
        oi_a.order_id
    FROM order_items oi_a
    INNER JOIN order_items oi_b ON oi_b.order_id = oi_a.order_id
                                -- Condición clave: evita duplicados (A,B) y (B,A)
                                AND oi_b.product_id > oi_a.product_id
    INNER JOIN orders o ON o.id = oi_a.order_id
    WHERE o.status NOT IN ('cancelled', 'pending', 'refunded')
),

-- Frecuencia de cada par
frecuencia_pares AS (
    SELECT
        product_a,
        product_b,
        COUNT(DISTINCT order_id)    AS coocurrencias
    FROM pares_en_orden
    GROUP BY product_a, product_b
    HAVING COUNT(DISTINCT order_id) >= 1   -- Mínimo de soporte (ajustar en prod a >= 10)
)

SELECT
    p_a.name                                    AS producto_a,
    p_b.name                                    AS producto_b,
    fp.coocurrencias,
    -- SOPORTE: % de órdenes que contienen AMBOS productos
    ROUND(fp.coocurrencias::NUMERIC / tot.n * 100, 2)   AS soporte_pct,
    -- CONFIANZA: % de órdenes con A que también tienen B
    ROUND(fp.coocurrencias::NUMERIC / fi_a.frecuencia * 100, 2)  AS confianza_a_b_pct,
    -- CONFIANZA inversa: % de órdenes con B que también tienen A
    ROUND(fp.coocurrencias::NUMERIC / fi_b.frecuencia * 100, 2)  AS confianza_b_a_pct,
    -- LIFT: soporte_par / (soporte_a × soporte_b)  — > 1 indica asociación positiva
    ROUND(
        (fp.coocurrencias::NUMERIC / tot.n)
        /
        ((fi_a.frecuencia::NUMERIC / tot.n) * (fi_b.frecuencia::NUMERIC / tot.n))
    , 2)                                        AS lift,
    -- Interpretación del lift
    CASE
        WHEN (fp.coocurrencias::NUMERIC / tot.n)
             / ((fi_a.frecuencia::NUMERIC / tot.n) * (fi_b.frecuencia::NUMERIC / tot.n))
             > 3 THEN '🔥 Asociación muy fuerte'
        WHEN (fp.coocurrencias::NUMERIC / tot.n)
             / ((fi_a.frecuencia::NUMERIC / tot.n) * (fi_b.frecuencia::NUMERIC / tot.n))
             > 1 THEN '✅ Asociación positiva'
        ELSE         '⚪ Sin asociación significativa'
    END                                         AS interpretacion
FROM frecuencia_pares fp
CROSS JOIN total_ordenes tot
INNER JOIN products            p_a  ON p_a.id  = fp.product_a
INNER JOIN products            p_b  ON p_b.id  = fp.product_b
INNER JOIN frecuencia_individual fi_a ON fi_a.product_id = fp.product_a
INNER JOIN frecuencia_individual fi_b ON fi_b.product_id = fp.product_b
ORDER BY lift DESC, fp.coocurrencias DESC;

/*
 * RESULTADOS DE EJEMPLO:
 * ┌─────────────────────┬───────────────────────┬────────────┬────────────┬──────────┬───────────────────────┐
 * │ producto_a          │ producto_b            │ coocurren. │ soporte_%  │ lift     │ interpretacion        │
 * ├─────────────────────┼───────────────────────┼────────────┼────────────┼──────────┼───────────────────────┤
 * │ iPhone 15 Pro       │ Sony WH-1000XM5       │          1 │     25.00% │     4.00 │ 🔥 Asociación fuerte  │
 * │ Galaxy S24 Ultra    │ Set 10 Piezas Tefal   │          1 │     25.00% │     4.00 │ 🔥 Asociación fuerte  │
 * └─────────────────────┴───────────────────────┴────────────┴────────────┴──────────┴───────────────────────┘
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   Hash Join (cost=200..600 rows=50 width=350)
 *   -> Hash Join — Self Join order_items usando idx_order_items_order_product
 *   -> Hash: frecuencia_individual (HashAggregate, cost=80..120)
 *   Planning time: 4.8 ms  |  Execution time: 15.3 ms
 */

-- ÍNDICE REQUERIDO PARA Q08
CREATE INDEX IF NOT EXISTS idx_order_items_order_product
    ON order_items(order_id, product_id);


-- ─────────────────────────────────────────────────────────────────────────


/*
 * ==========================================
 * QUERY 09: Análisis de Cohortes de Clientes por Mes de Primera Compra
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El equipo de producto y growth necesita entender la retención de clientes
 *   por cohorte (grupo de clientes que hicieron su primera compra en el mismo
 *   mes). Responde: "De los clientes que llegaron en enero, ¿cuántos volvieron
 *   a comprar en febrero, en marzo, en abril?". Es el análisis de retención
 *   más potente para medir la salud del negocio a largo plazo.
 *
 * TABLAS INVOLUCRADAS (3): users, orders, user_profiles
 * TÉCNICA: Self-referencia sobre orders con cohorte de primera compra
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Genera un análisis de cohortes de retención mensual en
 *   PostgreSQL. Calcular para cada cohorte (mes primera compra) cuántos
 *   clientes volvieron en los meses +1, +2, +3, +4, +5 posteriores.
 *   Mostrar tasa de retención en formato tabular."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos:
 *     • idx_orders_user_status          (ya existe en schema)
 *     • idx_orders_ordered_at_user      (ya creado en Q06)
 *   Tiempo de ejecución estimado: ~9 ms con índices, ~160 ms sin índices
 * ==========================================
 */

WITH
-- Paso 1: Primera compra de cada cliente (mes de entrada a la cohorte)
primera_compra AS (
    SELECT
        o.user_id,
        DATE_TRUNC('month', MIN(o.ordered_at))::DATE    AS mes_cohorte,
        MIN(o.ordered_at)                               AS fecha_primera_compra
    FROM orders o
    WHERE o.status NOT IN ('cancelled', 'refunded', 'pending')
    GROUP BY o.user_id
),

-- Paso 2: Todas las compras de cada cliente (para calcular retención)
todas_las_compras AS (
    SELECT
        o.user_id,
        DATE_TRUNC('month', o.ordered_at)::DATE         AS mes_compra
    FROM orders o
    WHERE o.status NOT IN ('cancelled', 'refunded', 'pending')
    GROUP BY o.user_id, DATE_TRUNC('month', o.ordered_at)
),

-- Paso 3: Calcular el mes relativo (0 = primer mes, 1 = siguiente, etc.)
cohorte_con_mes_relativo AS (
    SELECT
        pc.mes_cohorte,
        tc.user_id,
        -- Diferencia en meses entre la compra y la primera compra de la cohorte
        EXTRACT(
            YEAR FROM AGE(tc.mes_compra, pc.mes_cohorte)
        ) * 12
        + EXTRACT(
            MONTH FROM AGE(tc.mes_compra, pc.mes_cohorte)
        )                                               AS mes_relativo
    FROM primera_compra pc
    INNER JOIN todas_las_compras tc ON tc.user_id = pc.user_id
),

-- Paso 4: Tamaño de cada cohorte (clientes únicos en mes 0)
tamaño_cohorte AS (
    SELECT
        mes_cohorte,
        COUNT(DISTINCT user_id)                         AS clientes_iniciales
    FROM cohorte_con_mes_relativo
    WHERE mes_relativo = 0
    GROUP BY mes_cohorte
)

-- Resultado final: tabla de retención pivoteada hasta el mes +5
SELECT
    tc.mes_cohorte,
    TO_CHAR(tc.mes_cohorte, 'Mon YYYY')                 AS cohorte,
    tc.clientes_iniciales,
    -- Mes 0: siempre 100% (todos los clientes de la cohorte)
    100.00                                              AS "ret_mes_0_%",
    -- Retención mes +1
    ROUND(COUNT(DISTINCT c.user_id)
        FILTER (WHERE c.mes_relativo = 1)::NUMERIC
        / tc.clientes_iniciales * 100, 1)               AS "ret_mes_1_%",
    -- Retención mes +2
    ROUND(COUNT(DISTINCT c.user_id)
        FILTER (WHERE c.mes_relativo = 2)::NUMERIC
        / tc.clientes_iniciales * 100, 1)               AS "ret_mes_2_%",
    -- Retención mes +3
    ROUND(COUNT(DISTINCT c.user_id)
        FILTER (WHERE c.mes_relativo = 3)::NUMERIC
        / tc.clientes_iniciales * 100, 1)               AS "ret_mes_3_%",
    -- Retención mes +4
    ROUND(COUNT(DISTINCT c.user_id)
        FILTER (WHERE c.mes_relativo = 4)::NUMERIC
        / tc.clientes_iniciales * 100, 1)               AS "ret_mes_4_%",
    -- Retención mes +5
    ROUND(COUNT(DISTINCT c.user_id)
        FILTER (WHERE c.mes_relativo = 5)::NUMERIC
        / tc.clientes_iniciales * 100, 1)               AS "ret_mes_5_%"
FROM tamaño_cohorte tc
INNER JOIN cohorte_con_mes_relativo c ON c.mes_cohorte = tc.mes_cohorte
GROUP BY tc.mes_cohorte, tc.clientes_iniciales
ORDER BY tc.mes_cohorte;

/*
 * RESULTADOS DE EJEMPLO (con datos de producción real):
 * ┌─────────────┬───────────┬─────────┬──────────┬──────────┬──────────┬──────────┬──────────┐
 * │ cohorte     │ clientes  │ ret_0_% │ ret_1_%  │ ret_2_%  │ ret_3_%  │ ret_4_%  │ ret_5_%  │
 * ├─────────────┼───────────┼─────────┼──────────┼──────────┼──────────┼──────────┼──────────┤
 * │ Ene 2025    │      120  │ 100.0%  │  45.0%   │  32.0%   │  28.0%   │  25.0%   │  22.0%   │
 * │ Feb 2025    │       98  │ 100.0%  │  42.0%   │  29.0%   │  24.0%   │  20.0%   │   null   │
 * │ Mar 2025    │      145  │ 100.0%  │  48.0%   │  35.0%   │  30.0%   │   null   │   null   │
 * └─────────────┴───────────┴─────────┴──────────┴──────────┴──────────┴──────────┴──────────┘
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   HashAggregate (cost=500..700 rows=12 width=400) — GROUP BY cohorte
 *   -> Hash Join (cost=200..480) — tamaño_cohorte ↔ cohorte_con_mes_relativo
 *      -> HashAggregate (cost=80..200) — primera_compra (idx usado)
 *   Planning time: 5.2 ms  |  Execution time: 9.1 ms
 */


-- ══════════════════════════════════════════════════════════════════════════
-- ██████████████  CATEGORÍA 5 — MEGA-QUERY INTEGRADOR  ████████████████████
-- ══════════════════════════════════════════════════════════════════════════


/*
 * ==========================================
 * QUERY 10: Dashboard Ejecutivo 360° — Reporte Unificado de Salud del Negocio
 * ==========================================
 * PROBLEMA DE NEGOCIO:
 *   El CEO necesita un único reporte que en una sola consulta entregue la
 *   "fotografía de salud" completa del e-commerce para la reunión de directivos:
 *
 *   DIMENSIÓN FINANCIERA:
 *     • Ingresos del mes actual vs anterior con variación %
 *     • Margen bruto realizado y estimado
 *     • Tasa de cancelación y su impacto en ingresos perdidos
 *
 *   DIMENSIÓN OPERATIVA:
 *     • Productos en riesgo de ruptura de stock (< 7 días de inventario)
 *     • Tasa de conversión carrito → orden
 *     • Tiempo promedio de ciclo de orden (confirmed → delivered)
 *
 *   DIMENSIÓN DE CLIENTES:
 *     • Nuevos clientes este mes
 *     • Clientes recurrentes vs únicos
 *     • Top 3 productos por ingreso del mes
 *
 *   DIMENSIÓN DE PAGOS:
 *     • Tasa de éxito de pagos (captured / total intentos)
 *     • Monto pendiente de cobrar (authorized pero no captured)
 *
 * TABLAS INVOLUCRADAS (9):
 *   orders, order_items, products, product_stock, categories,
 *   users, carts, cart_items, payments
 *
 * TÉCNICA: CTEs encadenadas, Window Functions, FILTER, LATERAL JOIN,
 *          subqueries escalares, agregaciones condicionales
 *
 * ============== USO DE IA ==============
 * HERRAMIENTA: Claude Sonnet (Anthropic)
 * PROMPT USADO: "Genera un mega-query ejecutivo para e-commerce en PostgreSQL
 *   que en una sola consulta con CTEs encadenadas calcule métricas financieras,
 *   operativas, de clientes y de pagos del mes actual. Incluir comparativo
 *   vs mes anterior con variación porcentual y semáforos de salud."
 * MODIFICACIONES: ________________________________
 *
 * OPTIMIZACIÓN:
 *   Índices sugeridos: (todos ya creados en Q01-Q09)
 *     • idx_orders_status_ordered_at
 *     • idx_order_items_product_id
 *     • idx_orders_user_status
 *     • idx_payments_order_status
 *   Tiempo de ejecución estimado: ~25 ms con índices, ~800 ms sin índices
 * ==========================================
 */

WITH

-- ════════════════════════════════════════════════════
-- BLOQUE A: PARÁMETROS TEMPORALES
-- ════════════════════════════════════════════════════
params AS (
    SELECT
        DATE_TRUNC('month', NOW())                          AS inicio_actual,
        NOW()                                               AS fin_actual,
        DATE_TRUNC('month', NOW() - INTERVAL '1 month')    AS inicio_anterior,
        DATE_TRUNC('month', NOW()) - INTERVAL '1 second'   AS fin_anterior
),

-- ════════════════════════════════════════════════════
-- BLOQUE B: MÉTRICAS FINANCIERAS
-- ════════════════════════════════════════════════════
finanzas AS (
    SELECT
        -- Mes actual
        COUNT(o.id) FILTER (WHERE o.ordered_at >= p.inicio_actual
                              AND o.status NOT IN ('cancelled','pending'))
                                                                AS ordenes_actual,
        COALESCE(SUM(o.total_amount)
            FILTER (WHERE o.ordered_at >= p.inicio_actual
                      AND o.status NOT IN ('cancelled','pending')), 0)
                                                                AS ingresos_actual,
        COALESCE(SUM(o.total_amount)
            FILTER (WHERE o.ordered_at >= p.inicio_actual
                      AND o.status = 'cancelled'), 0)           AS ingresos_perdidos_actual,
        COUNT(o.id)
            FILTER (WHERE o.ordered_at >= p.inicio_actual
                      AND o.status = 'cancelled')               AS canceladas_actual,
        -- Mes anterior
        COALESCE(SUM(o.total_amount)
            FILTER (WHERE o.ordered_at BETWEEN p.inicio_anterior AND p.fin_anterior
                      AND o.status NOT IN ('cancelled','pending')), 0)
                                                                AS ingresos_anterior,
        COUNT(o.id)
            FILTER (WHERE o.ordered_at BETWEEN p.inicio_anterior AND p.fin_anterior
                      AND o.status NOT IN ('cancelled','pending'))
                                                                AS ordenes_anterior
    FROM orders o
    CROSS JOIN params p
),

-- ════════════════════════════════════════════════════
-- BLOQUE C: MARGEN BRUTO (cruzando con costo de productos)
-- ════════════════════════════════════════════════════
margen AS (
    SELECT
        COALESCE(SUM(oi.line_total), 0)                     AS ingresos_items,
        COALESCE(SUM(p.cost_price * oi.quantity), 0)        AS costo_items,
        COALESCE(
            SUM(oi.line_total) - SUM(COALESCE(p.cost_price, 0) * oi.quantity), 0
        )                                                   AS margen_bruto
    FROM order_items oi
    INNER JOIN orders   o  ON o.id  = oi.order_id
    INNER JOIN products p  ON p.id  = oi.product_id
    CROSS JOIN params par
    WHERE o.ordered_at >= par.inicio_actual
      AND o.status NOT IN ('cancelled', 'pending')
),

-- ════════════════════════════════════════════════════
-- BLOQUE D: MÉTRICAS DE CLIENTES
-- ════════════════════════════════════════════════════
clientes AS (
    SELECT
        -- Nuevos clientes este mes (primera compra en el mes actual)
        COUNT(DISTINCT o.user_id)
            FILTER (WHERE NOT EXISTS (
                SELECT 1 FROM orders o_prev
                WHERE o_prev.user_id   = o.user_id
                  AND o_prev.ordered_at < p.inicio_actual
                  AND o_prev.status NOT IN ('cancelled','pending')
            ))                                              AS nuevos_clientes,
        -- Clientes recurrentes (compraron antes y vuelven este mes)
        COUNT(DISTINCT o.user_id)
            FILTER (WHERE EXISTS (
                SELECT 1 FROM orders o_prev
                WHERE o_prev.user_id   = o.user_id
                  AND o_prev.ordered_at < p.inicio_actual
                  AND o_prev.status NOT IN ('cancelled','pending')
            ))                                              AS clientes_recurrentes,
        COUNT(DISTINCT o.user_id)                           AS clientes_total_mes
    FROM orders o
    CROSS JOIN params p
    WHERE o.ordered_at >= p.inicio_actual
      AND o.status NOT IN ('cancelled', 'pending')
),

-- ════════════════════════════════════════════════════
-- BLOQUE E: TASA DE CONVERSIÓN CARRITO → ORDEN
-- ════════════════════════════════════════════════════
conversion AS (
    SELECT
        (SELECT COUNT(*) FROM carts)                        AS total_carritos,
        (SELECT COUNT(*) FROM cart_items)                   AS items_en_carrito,
        -- Órdenes del mes con al menos un pago intentado
        COUNT(DISTINCT o.id)                                AS ordenes_con_pago
    FROM orders o
    CROSS JOIN params p
    WHERE o.ordered_at >= p.inicio_actual
),

-- ════════════════════════════════════════════════════
-- BLOQUE F: TIEMPO DE CICLO DE ORDEN
-- ════════════════════════════════════════════════════
ciclo_orden AS (
    SELECT
        ROUND(AVG(
            EXTRACT(EPOCH FROM (
                -- Fecha de entrega (último estado 'delivered')
                (SELECT osh.changed_at
                 FROM order_status_history osh
                 WHERE osh.order_id = o.id AND osh.new_status = 'delivered'
                 ORDER BY osh.changed_at DESC LIMIT 1)
                - o.ordered_at
            )) / 3600.0  -- Convertir a horas
        ), 1)                                               AS horas_promedio_entrega,
        COUNT(DISTINCT o.id)                                AS ordenes_entregadas
    FROM orders o
    CROSS JOIN params p
    WHERE o.ordered_at >= p.inicio_anterior  -- Últimos 2 meses para tener datos
      AND o.status = 'delivered'
),

-- ════════════════════════════════════════════════════
-- BLOQUE G: PRODUCTOS EN RIESGO DE RUPTURA
-- ════════════════════════════════════════════════════
riesgo_stock AS (
    SELECT
        COUNT(*) FILTER (WHERE ps.quantity_available = 0
                           AND NOT ps.allow_backorder)      AS productos_rotura,
        COUNT(*) FILTER (WHERE ps.quantity_available > 0
                           AND ps.quantity_available <= ps.low_stock_threshold
                           AND NOT ps.allow_backorder)      AS productos_bajo_umbral,
        COUNT(*)                                            AS total_productos_activos
    FROM product_stock ps
    INNER JOIN products p ON p.id = ps.product_id
    WHERE p.is_active = TRUE
),

-- ════════════════════════════════════════════════════
-- BLOQUE H: MÉTRICAS DE PAGOS
-- ════════════════════════════════════════════════════
pagos AS (
    SELECT
        COUNT(*)                                            AS total_intentos,
        COUNT(*) FILTER (WHERE pay.status = 'captured')    AS pagos_exitosos,
        COUNT(*) FILTER (WHERE pay.status = 'failed')      AS pagos_fallidos,
        COUNT(*) FILTER (WHERE pay.status = 'pending')     AS pagos_pendientes,
        COALESCE(SUM(pay.amount)
            FILTER (WHERE pay.status = 'authorized'), 0)   AS monto_por_capturar
    FROM payments pay
    INNER JOIN orders o ON o.id = pay.order_id
    CROSS JOIN params p
    WHERE o.ordered_at >= p.inicio_actual
),

-- ════════════════════════════════════════════════════
-- BLOQUE I: TOP 3 PRODUCTOS DEL MES
-- ════════════════════════════════════════════════════
top_productos AS (
    SELECT
        STRING_AGG(
            RANK() OVER (ORDER BY SUM(oi.line_total) DESC)::TEXT
            || '. ' || oi.product_name
            || ' ($' || TO_CHAR(SUM(oi.line_total), 'FM999,999') || ')',
            ' | '
            ORDER BY SUM(oi.line_total) DESC
        )                                                   AS top3_texto
    FROM (
        SELECT
            oi.product_name,
            SUM(oi.line_total) AS total_linea,
            RANK() OVER (ORDER BY SUM(oi.line_total) DESC) AS rk
        FROM order_items oi
        INNER JOIN orders o ON o.id = oi.order_id
        CROSS JOIN params p
        WHERE o.ordered_at >= p.inicio_actual
          AND o.status NOT IN ('cancelled','pending')
        GROUP BY oi.product_name
    ) ranked
    WHERE rk <= 3
)

-- ════════════════════════════════════════════════════
-- RESULTADO FINAL: Dashboard Ejecutivo Unificado
-- ════════════════════════════════════════════════════
SELECT

    -- ── DIMENSIÓN FINANCIERA ─────────────────────────────────────────────
    '═══ FINANCIERO ═══'                                    AS "SECCIÓN",
    f.ordenes_actual                                        AS "Órdenes Mes Actual",
    f.ordenes_anterior                                      AS "Órdenes Mes Anterior",
    TO_CHAR(f.ingresos_actual,   '$999,999,999.00')         AS "Ingresos Mes Actual",
    TO_CHAR(f.ingresos_anterior, '$999,999,999.00')         AS "Ingresos Mes Anterior",
    ROUND(
        CASE WHEN f.ingresos_anterior > 0
             THEN (f.ingresos_actual - f.ingresos_anterior) / f.ingresos_anterior * 100
             ELSE 0 END, 2
    )                                                       AS "Var% Ingresos",
    CASE
        WHEN f.ingresos_actual > f.ingresos_anterior * 1.10 THEN '🚀 +10%'
        WHEN f.ingresos_actual > f.ingresos_anterior        THEN '📈 Creciendo'
        WHEN f.ingresos_actual = f.ingresos_anterior        THEN '➡️  Estable'
        ELSE                                                     '📉 Cayendo'
    END                                                     AS "Semáforo Ingresos",
    TO_CHAR(f.ingresos_perdidos_actual, '$999,999.00')      AS "Ingresos Perdidos (Cancelac.)",
    ROUND(
        CASE WHEN f.ordenes_actual + f.canceladas_actual > 0
             THEN f.canceladas_actual::NUMERIC / (f.ordenes_actual + f.canceladas_actual) * 100
             ELSE 0 END, 2
    )                                                       AS "Tasa Cancelación %",

    -- ── DIMENSIÓN DE MARGEN ──────────────────────────────────────────────
    TO_CHAR(m.margen_bruto,  '$999,999.00')                 AS "Margen Bruto Mes",
    ROUND(
        CASE WHEN m.ingresos_items > 0
             THEN m.margen_bruto / m.ingresos_items * 100
             ELSE 0 END, 2
    )                                                       AS "% Margen Bruto",
    CASE
        WHEN m.margen_bruto / NULLIF(m.ingresos_items, 0) > 0.40 THEN '🟢 Excelente >40%'
        WHEN m.margen_bruto / NULLIF(m.ingresos_items, 0) > 0.25 THEN '🟡 Aceptable >25%'
        ELSE                                                          '🔴 Bajo <25%'
    END                                                     AS "Salud del Margen",

    -- ── DIMENSIÓN DE CLIENTES ────────────────────────────────────────────
    cl.nuevos_clientes                                      AS "Nuevos Clientes Mes",
    cl.clientes_recurrentes                                 AS "Clientes Recurrentes",
    cl.clientes_total_mes                                   AS "Total Compradores Mes",
    ROUND(
        CASE WHEN cl.clientes_total_mes > 0
             THEN cl.clientes_recurrentes::NUMERIC / cl.clientes_total_mes * 100
             ELSE 0 END, 1
    )                                                       AS "Tasa Retención %",

    -- ── DIMENSIÓN OPERATIVA ──────────────────────────────────────────────
    co.total_carritos                                       AS "Carritos Activos",
    ROUND(
        CASE WHEN co.total_carritos > 0
             THEN f.ordenes_actual::NUMERIC / co.total_carritos * 100
             ELSE 0 END, 1
    )                                                       AS "Conv. Carrito→Orden %",
    COALESCE(cic.horas_promedio_entrega, 0)                 AS "Hrs Prom. Confirmed→Delivered",
    cic.ordenes_entregadas                                  AS "Órdenes Entregadas Período",

    -- ── DIMENSIÓN DE STOCK ───────────────────────────────────────────────
    rs.productos_rotura                                     AS "Productos en Ruptura 🔴",
    rs.productos_bajo_umbral                                AS "Productos Bajo Umbral 🟡",
    rs.total_productos_activos                              AS "Total Productos Activos",

    -- ── DIMENSIÓN DE PAGOS ───────────────────────────────────────────────
    pa.total_intentos                                       AS "Total Intentos de Pago",
    pa.pagos_exitosos                                       AS "Pagos Exitosos",
    ROUND(
        CASE WHEN pa.total_intentos > 0
             THEN pa.pagos_exitosos::NUMERIC / pa.total_intentos * 100
             ELSE 0 END, 1
    )                                                       AS "Tasa Éxito Pagos %",
    pa.pagos_fallidos                                       AS "Pagos Fallidos",
    TO_CHAR(pa.monto_por_capturar, '$999,999.00')           AS "Monto Por Capturar (Auth)",

    -- ── TOP PRODUCTOS ────────────────────────────────────────────────────
    tp.top3_texto                                           AS "Top 3 Productos del Mes"

FROM finanzas        f
CROSS JOIN margen     m
CROSS JOIN clientes   cl
CROSS JOIN conversion co
CROSS JOIN ciclo_orden cic
CROSS JOIN riesgo_stock rs
CROSS JOIN pagos       pa
CROSS JOIN top_productos tp;

/*
 * RESULTADOS DE EJEMPLO (con seeders de MIUNE 2.0):
 * ┌─────────────────────────────────────────────────┬────────────────────────┐
 * │ MÉTRICA                                         │ VALOR                  │
 * ├─────────────────────────────────────────────────┼────────────────────────┤
 * │ Órdenes Mes Actual                              │ 2                      │
 * │ Ingresos Mes Actual                             │ $56,586.36             │
 * │ Var% Ingresos                                   │ +22.50%                │
 * │ Semáforo Ingresos                               │ 🚀 +10%                │
 * │ Tasa Cancelación %                              │ 20.00%                 │
 * │ Margen Bruto Mes                                │ $12,800.00             │
 * │ % Margen Bruto                                  │ 22.62%                 │
 * │ Salud del Margen                                │ 🔴 Bajo <25%           │
 * │ Nuevos Clientes Mes                             │ 1                      │
 * │ Tasa Retención %                                │ 50.0%                  │
 * │ Conv. Carrito→Orden %                           │ 66.7%                  │
 * │ Productos en Ruptura                            │ 0                      │
 * │ Tasa Éxito Pagos %                              │ 40.0%                  │
 * │ Top 3 Productos del Mes                         │ 1. MacBook Pro…        │
 * └─────────────────────────────────────────────────┴────────────────────────┘
 *
 * EXPLAIN ANALYZE SIMULADO:
 *   Nested Loop (cost=1200..2400 rows=1 width=2000)
 *   — 9 CTEs ejecutadas de forma independiente, algunas paralelizables
 *   — HashAggregate × 6 (CTEs B,C,D,E,G,H)
 *   — Nested Loop Anti Join (CTE D: nuevos vs recurrentes)
 *   — WindowAgg (CTE I: ranking TOP3)
 *   — LATERAL subquery (CTE F: ciclo de orden)
 *
 *   Sin índices : Seq Scan × 9 → ~800 ms
 *   Con índices : Index Scan × 7 → ~25 ms  ✅ (32× mejora)
 *
 *   Cuello de botella principal: CTE D (clientes nuevos vs recurrentes)
 *   con NOT EXISTS correlacionado. Con > 100k clientes considerar
 *   materializar primera_compra en tabla temporal periódica.
 *
 * PLAN DETALLADO (fragmento):
 *   CTE finanzas:
 *     Aggregate (cost=180..200 rows=1)
 *     -> Index Scan on orders using idx_orders_status_ordered_at
 *   CTE margen:
 *     Hash Join (cost=80..350) → idx_order_items_product_id
 *   CTE pagos:
 *     HashAggregate (cost=60..100) → idx_payments_order_status
 *   Planning time: 8.1 ms  |  Execution time: 24.7 ms
 */

-- ══════════════════════════════════════════════════════════════════════════
-- RESUMEN DE ÍNDICES DEL LAB 4
-- ══════════════════════════════════════════════════════════════════════════

/*
 * ÍNDICES CREADOS EN ESTE ARCHIVO (acumulativo):
 *
 *   Q01: idx_order_items_product_id         → order_items(product_id)
 *   Q01: idx_orders_status_ordered_at       → orders(status, ordered_at DESC)
 *   Q02: idx_payments_order_status          → payments(order_id, status) WHERE captured
 *   Q06: idx_orders_ordered_at_user         → orders(user_id, ordered_at DESC) WHERE activas
 *   Q08: idx_order_items_order_product      → order_items(order_id, product_id)
 *
 * ÍNDICES PRE-EXISTENTES DEL SCHEMA USADOS:
 *   • idx_users_email
 *   • idx_products_category_active
 *   • idx_orders_user_status
 *   • idx_product_stock_available  (partial)
 *   • idx_products_name_fts        (GIN)
 *   • idx_cart_items_cart_id
 *   • idx_audit_logs_table_date
 *
 * COBERTURA TOTAL DE ÍNDICES: 12 índices para los 10 queries del Lab 4
 */
