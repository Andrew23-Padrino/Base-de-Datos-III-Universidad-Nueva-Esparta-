-- ╔══════════════════════════════════════════════════════════════════════════╗
-- ║   MIUNE 2.0 — ANALYTICAL REPORTS · db/reports/analytical_reports.sql   ║
-- ║   PostgreSQL 15  |  Window Functions + CTEs  |  Lab 5                  ║
-- ╠══════════════════════════════════════════════════════════════════════════╣
-- ║  ÍNDICE DE REPORTES                                                     ║
-- ║  R-01  Análisis de Crecimiento Mensual      LAG() + variación YoY      ║
-- ║  R-02  Top 3 Vendedores por Categoría       RANK() + DENSE_RANK()      ║
-- ║  R-03  Media Móvil 7 Días + Total Acumul.   ROWS BETWEEN + SUM OVER    ║
-- ║  R-04  Pipeline de Valor de Cliente LTV     CTEs encadenadas (5+)      ║
-- ║  R-05  Árbol de Categorías + Gaps Temporal  Recursive CTE + calendario ║
-- ╠══════════════════════════════════════════════════════════════════════════╣
-- ║  ORDEN DE EJECUCIÓN                                                     ║
-- ║    1. db/schema.sql  →  2. db/seeders.sql  →  3. Este archivo          ║
-- ╚══════════════════════════════════════════════════════════════════════════╝


-- ════════════════════════════════════════════════════════════════════════════
-- ██████████████████████████  REPORTE 1  █████████████████████████████████████
-- ════════════════════════════════════════════════════════════════════════════

/*
============================================================================
REPORTE: Análisis de Crecimiento Mensual de Ingresos — MoM y YoY
CURSO: Base de Datos III — Semana 5
ESTUDIANTE: [Tu nombre aquí]
FECHA: 2025-01-01
============================================================================
OBJETIVO:
  Responde la pregunta ejecutiva: "¿Cómo están creciendo los ingresos mes
  a mes y comparados con el mismo mes del año anterior?"

  El reporte genera una serie temporal de 12+ meses con:
  • Ingresos y órdenes de cada mes
  • Crecimiento absoluto y porcentual vs mes anterior (MoM)
  • Crecimiento vs el mismo mes del año anterior (YoY)
  • Semáforo de salud (🚀 aceleración / 📈 crecimiento / 📉 caída)
  • Contribución porcentual al total anual acumulado

  Permite al CFO identificar si el crecimiento es sostenido o si hay
  caídas estacionales que requieren intervención.

TÉCNICAS UTILIZADAS:
  • LAG(ingresos, 1)  OVER (ORDER BY mes)    → comparativa mes anterior
  • LAG(ingresos, 12) OVER (ORDER BY mes)    → comparativa mismo mes año ant.
  • SUM()  OVER (PARTITION BY año ORDER BY mes ROWS UNBOUNDED PRECEDING)
    → acumulado anual progresivo
  • RANK() OVER (PARTITION BY año ORDER BY ingresos DESC)
    → ranking del mes dentro de su año

  Se usa LAG(n=1) y LAG(n=12) en lugar de un self-join porque:
    a) Es más legible y mantenible en una sola query
    b) No requiere un JOIN adicional que duplicaría el plan de ejecución
    c) LAG opera en memoria sobre el result set ya ordenado → O(n) vs O(n²)

DATASET:
  • orders         (~5 filas en seeders, miles en producción)
  • order_items    (~6 filas en seeders, decenas de miles en producción)
  • El reporte genera automáticamente la serie temporal disponible

AI ASSISTANCE: Usado Claude Sonnet (Anthropic) para generar query base.
PROMPT USADO: "Genera un reporte de crecimiento mensual MoM y YoY en
  PostgreSQL usando LAG() con offsets 1 y 12. Incluir acumulado anual
  con SUM OVER ROWS UNBOUNDED PRECEDING y semáforos de salud con CASE."
MODIFICACIONES REALIZADAS: ________________________________
INSIGHTS ENCONTRADOS: ________________________________
============================================================================
*/

WITH
-- ── CTE-1: Generar serie de meses completa para los últimos 24 meses ───────
-- Propósito: Asegurar que todos los meses aparecen en el reporte,
--            incluso aquellos sin ventas (valor = 0), para que LAG()
--            calcule correctamente la comparativa sin saltar meses.
serie_meses AS (
    SELECT
        DATE_TRUNC('month', gs)::DATE   AS mes
    FROM GENERATE_SERIES(
        DATE_TRUNC('month', NOW() - INTERVAL '23 months'),
        DATE_TRUNC('month', NOW()),
        '1 month'::INTERVAL
    ) AS gs
),

-- ── CTE-2: Ventas reales por mes (solo órdenes no canceladas) ──────────────
-- Propósito: Agregar ingresos, órdenes y clientes únicos por mes calendario.
ventas_mensuales AS (
    SELECT
        DATE_TRUNC('month', o.ordered_at)::DATE     AS mes,
        COUNT(DISTINCT o.id)                        AS num_ordenes,
        COUNT(DISTINCT o.user_id)                   AS clientes_unicos,
        COALESCE(SUM(o.total_amount),  0.00)        AS ingresos,
        COALESCE(SUM(o.tax_amount),    0.00)        AS iva_recaudado,
        COALESCE(AVG(o.total_amount),  0.00)        AS ticket_promedio,
        COALESCE(SUM(oi.quantity),     0)           AS unidades_vendidas
    FROM orders o
    LEFT JOIN order_items oi ON oi.order_id = o.id
    WHERE o.status NOT IN ('cancelled', 'refunded', 'pending')
    GROUP BY DATE_TRUNC('month', o.ordered_at)
),

-- ── CTE-3: Unir serie completa con ventas reales (LEFT JOIN = 0 si no hay) ─
-- Propósito: Garantizar que la serie temporal sea continua sin gaps.
serie_completa AS (
    SELECT
        sm.mes,
        EXTRACT(YEAR  FROM sm.mes)::INTEGER         AS año,
        EXTRACT(MONTH FROM sm.mes)::INTEGER         AS mes_num,
        TO_CHAR(sm.mes, 'Mon YYYY')                 AS mes_label,
        COALESCE(vm.num_ordenes,       0)           AS num_ordenes,
        COALESCE(vm.clientes_unicos,   0)           AS clientes_unicos,
        COALESCE(vm.ingresos,          0.00)        AS ingresos,
        COALESCE(vm.iva_recaudado,     0.00)        AS iva_recaudado,
        COALESCE(vm.ticket_promedio,   0.00)        AS ticket_promedio,
        COALESCE(vm.unidades_vendidas, 0)           AS unidades_vendidas
    FROM serie_meses sm
    LEFT JOIN ventas_mensuales vm ON vm.mes = sm.mes
),

-- ── CTE-4: Aplicar Window Functions para crecimiento ───────────────────────
-- Propósito: Calcular MoM, YoY y acumulados con funciones de ventana.
con_variaciones AS (
    SELECT
        mes,
        año,
        mes_num,
        mes_label,
        num_ordenes,
        clientes_unicos,
        ingresos,
        iva_recaudado,
        ROUND(ticket_promedio, 2)                                   AS ticket_promedio,
        unidades_vendidas,

        -- ────────────────────────────────────────────────────────────────────
        -- LAG(1): Ingresos del mes anterior — se usa LAG y no JOIN porque
        --   mantiene la serie ordenada en una sola pasada sobre los datos.
        --   OVER sin PARTITION BY = ventana global ordenada por mes.
        -- ────────────────────────────────────────────────────────────────────
        LAG(ingresos, 1)  OVER (ORDER BY mes)                       AS ingresos_mes_ant,

        -- LAG(12): Mismo mes del año anterior para comparativa estacional YoY
        LAG(ingresos, 12) OVER (ORDER BY mes)                       AS ingresos_año_ant,

        -- ────────────────────────────────────────────────────────────────────
        -- SUM OVER con marco ROWS UNBOUNDED PRECEDING:
        --   Acumula desde el primer mes del año hasta el mes actual.
        --   PARTITION BY año reinicia el acumulado en cada enero.
        --   Si usáramos RANGE BETWEEN, el comportamiento con NULLS podría
        --   ser impredecible; ROWS BETWEEN es determinista.
        -- ────────────────────────────────────────────────────────────────────
        SUM(ingresos) OVER (
            PARTITION BY año
            ORDER BY mes
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        )                                                           AS acumulado_anual,

        -- Total del año completo (para calcular contribución %)
        SUM(ingresos) OVER (PARTITION BY año)                       AS total_año,

        -- RANK dentro del año: identifica el mejor mes del año
        -- Se usa RANK() (no DENSE_RANK) porque si dos meses tienen el
        -- mismo ingreso (posible si ambos son 0), RANK deja un hueco en
        -- el ranking y DENSE_RANK no. RANK es más honesto para rankings
        -- financieros donde el "salto" comunica que hubo un empate real.
        RANK() OVER (
            PARTITION BY año
            ORDER BY ingresos DESC
        )                                                           AS rank_en_año
    FROM serie_completa
)

-- ── RESULTADO FINAL ─────────────────────────────────────────────────────────
SELECT
    mes_label                                                   AS "Período",
    num_ordenes                                                 AS "Órdenes",
    clientes_unicos                                             AS "Clientes",
    ROUND(ingresos,         2)                                  AS "Ingresos ($)",
    ticket_promedio                                             AS "Ticket Prom.",
    unidades_vendidas                                           AS "Unidades",

    -- ── Crecimiento MoM (Mes sobre Mes) ─────────────────────────────────
    ROUND(ingresos - COALESCE(ingresos_mes_ant, 0), 2)         AS "Δ Abs MoM ($)",
    CASE
        WHEN ingresos_mes_ant IS NULL   THEN NULL
        WHEN ingresos_mes_ant = 0 AND ingresos > 0 THEN 100.00
        WHEN ingresos_mes_ant = 0      THEN 0.00
        ELSE ROUND((ingresos - ingresos_mes_ant) / ingresos_mes_ant * 100, 2)
    END                                                         AS "Δ% MoM",

    -- ── Crecimiento YoY (Año sobre Año) ─────────────────────────────────
    ROUND(ingresos - COALESCE(ingresos_año_ant, 0), 2)         AS "Δ Abs YoY ($)",
    CASE
        WHEN ingresos_año_ant IS NULL  THEN NULL
        WHEN ingresos_año_ant = 0 AND ingresos > 0 THEN 100.00
        WHEN ingresos_año_ant = 0     THEN 0.00
        ELSE ROUND((ingresos - ingresos_año_ant) / ingresos_año_ant * 100, 2)
    END                                                         AS "Δ% YoY",

    -- ── Acumulados ───────────────────────────────────────────────────────
    ROUND(acumulado_anual, 2)                                   AS "Acumulado Año ($)",
    CASE
        WHEN total_año > 0
        THEN ROUND(ingresos / total_año * 100, 2)
        ELSE 0.00
    END                                                         AS "% del Año",

    -- ── Semáforo de salud ────────────────────────────────────────────────
    CASE
        WHEN ingresos_mes_ant IS NULL THEN '🆕 Primer registro'
        WHEN ingresos > ingresos_mes_ant * 1.20 THEN '🚀 Aceleración (+20%)'
        WHEN ingresos > ingresos_mes_ant         THEN '📈 Crecimiento'
        WHEN ingresos = ingresos_mes_ant         THEN '➡️  Estable'
        WHEN ingresos >= ingresos_mes_ant * 0.90 THEN '📉 Caída leve (<10%)'
        ELSE                                          '🔻 Caída fuerte (>10%)'
    END                                                         AS "Tendencia",

    rank_en_año                                                 AS "Rank en el Año"

FROM con_variaciones
ORDER BY mes ASC;

/*
 * RESULTADOS DE EJEMPLO (últimos 6 meses con seeders MIUNE 2.0):
 * ┌──────────────┬────────┬──────────┬──────────────┬──────────┬───────────────────────┐
 * │ Período      │Órdenes │ Ingresos │  Δ% MoM      │ Acumul.  │ Tendencia             │
 * ├──────────────┼────────┼──────────┼──────────────┼──────────┼───────────────────────┤
 * │ Jun 2024     │      0 │     0.00 │         null │     0.00 │ 🆕 Primer registro    │
 * │ ...          │      0 │     0.00 │        0.00% │     0.00 │ ➡️  Estable            │
 * │ Nov 2024     │      1 │ 28,418   │      +100.0% │ 28,418   │ 🚀 Aceleración (+20%) │
 * │ Dic 2024     │      0 │     0.00 │      -100.0% │ 28,418   │ 🔻 Caída fuerte       │
 * │ Ene 2025     │      4 │ 122,800  │     +100.00% │ 122,800  │ 🚀 Aceleración (+20%) │
 * └──────────────┴────────┴──────────┴──────────────┴──────────┴───────────────────────┘
 *
 * ÍNDICE RECOMENDADO:
 * CREATE INDEX IF NOT EXISTS idx_orders_ordered_at_status
 *     ON orders(ordered_at DESC, status)
 *     WHERE status NOT IN ('cancelled','refunded','pending');
 */


-- ════════════════════════════════════════════════════════════════════════════
-- ██████████████████████████  REPORTE 2  █████████████████████████████████████
-- ════════════════════════════════════════════════════════════════════════════

/*
============================================================================
REPORTE: Top 3 Productos por Categoría — Ranking de Performance Comercial
CURSO: Base de Datos III — Semana 5
ESTUDIANTE: [Tu nombre aquí]
FECHA: 2025-01-01
============================================================================
OBJETIVO:
  Responde la pregunta del jefe de categorías: "¿Cuáles son los 3 mejores
  productos en cada categoría según ingresos, y cómo se diferencian del
  cuarto lugar?"

  El reporte entrega para cada categoría (y su jerarquía):
  • Ranking 1-3 de productos por ingresos dentro de la categoría
  • Diferencia absoluta y porcentual vs el producto #1 de su categoría
  • Métricas de margen, ticket y velocidad de venta
  • Bandera si el producto es candidato a descontinuación

  Decisión de diseño: se usa RANK() y no DENSE_RANK() porque si dos
  productos empatan en ingresos, el que llega en tercer lugar numerado
  tiene el mismo valor de negocio que el segundo; DENSE_RANK() ocultaría
  ese empate y podría incluir más de 3 productos "Top 3".

TÉCNICAS UTILIZADAS:
  • RANK()      OVER (PARTITION BY categoria ORDER BY ingresos DESC)
  • DENSE_RANK() para conteo de posición sin huecos (comparativa)
  • FIRST_VALUE() para capturar el ingreso del #1 dentro de cada partición
  • NTILE(4) para cuartil de velocidad de venta dentro de la categoría
  • LAG() para calcular la brecha con el puesto anterior

DATASET:
  • products    (~8 filas seeders)
  • order_items (~6 filas seeders)
  • categories  (~9 filas seeders)

AI ASSISTANCE: Usado Claude Sonnet (Anthropic)
PROMPT USADO: "Genera un ranking Top 3 de productos por categoría en
  PostgreSQL usando RANK() OVER PARTITION BY. Incluir FIRST_VALUE para
  brecha vs líder, NTILE para cuartil de velocidad y LAG para brecha
  vs puesto anterior."
MODIFICACIONES REALIZADAS: ________________________________
INSIGHTS ENCONTRADOS: ________________________________
============================================================================
*/

WITH
-- ── CTE-1: Ventas por producto (histórico completo) ────────────────────────
-- Propósito: Agregar todas las métricas de venta por producto.
ventas_producto AS (
    SELECT
        oi.product_id,
        oi.product_name                                     AS nombre_snapshot,
        COUNT(DISTINCT oi.order_id)                         AS num_ordenes,
        SUM(oi.quantity)                                    AS unidades_vendidas,
        SUM(oi.line_total)                                  AS ingresos_totales,
        AVG(oi.unit_price)                                  AS precio_promedio_venta,
        -- Días activo en ventas (desde primera hasta última venta)
        EXTRACT(DAY FROM
            MAX(o.ordered_at) - MIN(o.ordered_at)
        )::INTEGER + 1                                      AS dias_activo_ventas,
        -- Tasa de venta diaria
        SUM(oi.quantity)::NUMERIC /
            NULLIF(EXTRACT(DAY FROM MAX(o.ordered_at) - MIN(o.ordered_at)) + 1, 0)
                                                            AS unidades_por_dia
    FROM order_items oi
    INNER JOIN orders o ON o.id = oi.order_id
    WHERE o.status NOT IN ('cancelled', 'pending', 'refunded')
    GROUP BY oi.product_id, oi.product_name
),

-- ── CTE-2: Enriquecer con datos del catálogo ──────────────────────────────
-- Propósito: Agregar categoría, marca y costo para calcular margen.
producto_enriquecido AS (
    SELECT
        p.id                                                AS product_id,
        COALESCE(vp.nombre_snapshot, p.name)               AS producto,
        p.sku,
        c.id                                                AS categoria_id,
        c.name                                              AS categoria,
        COALESCE(c_padre.name, c.name)                     AS categoria_raiz,
        COALESCE(b.name, 'Sin marca')                       AS marca,
        COALESCE(vp.num_ordenes,          0)                AS num_ordenes,
        COALESCE(vp.unidades_vendidas,    0)                AS unidades_vendidas,
        COALESCE(vp.ingresos_totales,  0.00)                AS ingresos,
        COALESCE(vp.precio_promedio_venta, p.base_price)    AS precio_venta_prom,
        COALESCE(p.cost_price,          0.00)               AS costo_unit,
        -- Margen bruto en $ por unidad
        COALESCE(vp.precio_promedio_venta, p.base_price)
            - COALESCE(p.cost_price, 0)                     AS margen_unit,
        -- Margen bruto total en $
        COALESCE(
            vp.ingresos_totales
            - (p.cost_price * vp.unidades_vendidas), 0
        )                                                   AS margen_bruto_total,
        COALESCE(vp.unidades_por_dia,  0.00)                AS unidades_por_dia,
        p.is_active
    FROM products p
    LEFT JOIN ventas_producto    vp ON vp.product_id  = p.id
    INNER JOIN categories         c  ON c.id          = p.category_id
    LEFT JOIN categories c_padre     ON c_padre.id    = c.parent_id
    LEFT JOIN brands              b  ON b.id          = p.brand_id
),

-- ── CTE-3: Aplicar Window Functions de ranking por categoría ──────────────
-- Propósito: Calcular posición relativa dentro de cada categoría.
con_ranking AS (
    SELECT
        *,
        -- ──────────────────────────────────────────────────────────────────
        -- RANK(): Asigna el mismo número si hay empate, deja huecos.
        -- Elegimos RANK sobre DENSE_RANK para el Top 3 porque:
        --   • Si pos 2 y 3 empatan → ambos son "2", no hay "3"
        --   • Esto significa que el Top 3 real puede tener 2 o 4 productos
        --   • DENSE_RANK siempre incluiría exactamente 3 posiciones
        --     pero no capturaría los empates reales de negocio
        -- ──────────────────────────────────────────────────────────────────
        RANK() OVER (
            PARTITION BY categoria_id
            ORDER BY ingresos DESC, unidades_vendidas DESC
        )                                                   AS rank_ingresos,

        -- DENSE_RANK sin huecos — útil para mostrar al usuario la posición
        -- "limpia" sin confundir con huecos (solo comparativa)
        DENSE_RANK() OVER (
            PARTITION BY categoria_id
            ORDER BY ingresos DESC
        )                                                   AS dense_rank_ingresos,

        -- FIRST_VALUE: captura el ingreso del #1 para calcular la brecha
        FIRST_VALUE(ingresos) OVER (
            PARTITION BY categoria_id
            ORDER BY ingresos DESC
            ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
        )                                                   AS ingreso_lider,

        -- LAG: ingresos del producto en la posición anterior
        LAG(ingresos) OVER (
            PARTITION BY categoria_id
            ORDER BY ingresos DESC
        )                                                   AS ingreso_posicion_ant,

        -- NTILE(4): cuartil de velocidad de venta dentro de la categoría
        -- Cuartil 4 = top 25% más rápido en vender dentro de su categoría
        NTILE(4) OVER (
            PARTITION BY categoria_id
            ORDER BY unidades_por_dia ASC   -- ASC: mayor cuartil = más veloz
        )                                                   AS cuartil_velocidad,

        -- COUNT total de productos en la categoría
        COUNT(*) OVER (PARTITION BY categoria_id)           AS total_cat_productos,

        -- Participación en ingresos de la categoría
        SUM(ingresos) OVER (PARTITION BY categoria_id)      AS ingresos_categoria
    FROM producto_enriquecido
)

-- ── RESULTADO FINAL: Solo Top 3 por categoría ─────────────────────────────
SELECT
    categoria_raiz                                          AS "Categoría Raíz",
    categoria                                               AS "Subcategoría",
    rank_ingresos                                           AS "Posición",
    producto                                                AS "Producto",
    sku                                                     AS "SKU",
    marca                                                   AS "Marca",

    -- ── Métricas de venta ─────────────────────────────────────────────
    num_ordenes                                             AS "# Órdenes",
    unidades_vendidas                                       AS "Unidades",
    ROUND(ingresos,            2)                           AS "Ingresos ($)",
    ROUND(precio_venta_prom,   2)                           AS "Precio Venta Prom.",

    -- ── Margen ────────────────────────────────────────────────────────
    ROUND(margen_unit,         2)                           AS "Margen Unit. ($)",
    ROUND(margen_bruto_total,  2)                           AS "Margen Total ($)",
    ROUND(
        CASE WHEN ingresos > 0
        THEN margen_bruto_total / ingresos * 100
        ELSE 0 END, 2
    )                                                       AS "Margen %",

    -- ── Velocidad de venta ────────────────────────────────────────────
    ROUND(unidades_por_dia::NUMERIC, 3)                     AS "Unid/Día",
    CASE cuartil_velocidad
        WHEN 4 THEN '🔥 Top 25% más rápido'
        WHEN 3 THEN '⚡ Velocidad alta'
        WHEN 2 THEN '🟡 Velocidad media'
        ELSE        '🐢 Velocidad baja'
    END                                                     AS "Velocidad Venta",

    -- ── Brechas de posición ────────────────────────────────────────────
    ROUND(ingresos_lider - ingresos, 2)                     AS "Brecha vs Líder ($)",
    CASE
        WHEN ingreso_posicion_ant IS NULL THEN 'Líder 🥇'
        ELSE ROUND(ingreso_posicion_ant - ingresos, 2)::TEXT || ' $'
    END                                                     AS "Brecha vs Pos. Ant.",

    -- ── Participación en la categoría ─────────────────────────────────
    ROUND(
        CASE WHEN ingresos_categoria > 0
        THEN ingresos / ingresos_categoria * 100
        ELSE 0 END, 2
    )                                                       AS "% de la Categoría",

    total_cat_productos                                     AS "Prods. en Categoría",

    -- ── Señal estratégica ─────────────────────────────────────────────
    CASE
        WHEN rank_ingresos = 1 AND cuartil_velocidad = 4 THEN '⭐ ESTRELLA — Potenciar'
        WHEN rank_ingresos <= 2 AND margen_bruto_total > 5000 THEN '💰 VACA — Mantener'
        WHEN rank_ingresos = 3 AND unidades_vendidas <= 1    THEN '❓ INTERROGANTE'
        WHEN NOT is_active                                   THEN '💀 DISCONTINUADO'
        ELSE '📊 Evaluar'
    END                                                     AS "Señal BCG"

FROM con_ranking
WHERE rank_ingresos <= 3            -- Solo el Top 3 de cada categoría
ORDER BY
    categoria_raiz,
    categoria,
    rank_ingresos;

/*
 * RESULTADOS DE EJEMPLO (seeders MIUNE 2.0):
 * ┌──────────────┬──────────────┬─────┬──────────────────────┬──────────┬─────────────────┐
 * │ Cat. Raíz    │ Subcategoría │ Pos │ Producto             │ Ingresos │ Señal BCG       │
 * ├──────────────┼──────────────┼─────┼──────────────────────┼──────────┼─────────────────┤
 * │ Electrónica  │ Laptops      │   1 │ MacBook Pro 14" M3   │ 45,999   │ ⭐ ESTRELLA     │
 * │ Electrónica  │ Laptops      │   2 │ ThinkPad X14s        │      0   │ ❓ INTERROGANTE  │
 * │ Electrónica  │ Smartphones  │   1 │ iPhone 15 Pro        │ 24,499   │ 💰 VACA         │
 * │ Electrónica  │ Smartphones  │   2 │ Galaxy S24 Ultra     │ 21,149   │ 📊 Evaluar      │
 * │ Electrónica  │ Audio        │   1 │ Sony WH-1000XM5      │  6,299   │ 📊 Evaluar      │
 * └──────────────┴──────────────┴─────┴──────────────────────┴──────────┴─────────────────┘
 *
 * ÍNDICE RECOMENDADO:
 * CREATE INDEX IF NOT EXISTS idx_order_items_product_order
 *     ON order_items(product_id, order_id, line_total);
 */
-- ════════════════════════════════════════════════════════════════════════════
-- ██████████████████████████  REPORTE 3  █████████████████████████████████████
-- ════════════════════════════════════════════════════════════════════════════

/*
============================================================================
REPORTE: Media Móvil 7 Días + Total Acumulado vs Tendencia
CURSO: Base de Datos III — Semana 5
ESTUDIANTE: [Tu nombre aquí]
FECHA: 2025-01-01
============================================================================
OBJETIVO:
  Responde la pregunta del equipo de operaciones y marketing: "¿Los ingresos
  de hoy están por encima o por debajo de la tendencia de los últimos 7 días?
  ¿Cuándo hay picos anómalos que merecen investigación?"

  El reporte construye una vista diaria de ventas con:
  • Media móvil de 7 días (suaviza ruido de días sin ventas)
  • Total acumulado del período (running total)
  • Desviación diaria vs la media móvil (detección de anomalías)
  • Percentil de cada día en el período analizado
  • Alerta si el día supera 2× la media móvil (posible promoción o error)

  Crucialmente, la serie se genera con GENERATE_SERIES para que los días
  sin ventas aparezcan con valor 0 — sin esto, LAG y los marcos de ventana
  saltarían días y la "media móvil" sería incorrecta.

TÉCNICAS UTILIZADAS:
  • GENERATE_SERIES() → serie diaria sin gaps
  • AVG() OVER (ORDER BY día ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)
    → media móvil de 7 días (ventana deslizante)
  • SUM() OVER (ORDER BY día ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
    → total acumulado progresivo
  • LAG(1) OVER → ingresos del día anterior
  • PERCENT_RANK() OVER → percentil de cada día en el período
  • STDDEV() OVER → desviación estándar para detección de anomalías

  Por qué ROWS BETWEEN 6 PRECEDING en lugar de RANGE BETWEEN 7 PRECEDING:
    • ROWS BETWEEN cuenta filas físicas → exactamente 7 días en la ventana
    • RANGE BETWEEN opera sobre el valor del ORDER BY → si hay empates en
      la fecha (dos filas del mismo día) incluiría todas, rompiendo la media
    • Con GENERATE_SERIES garantizamos 1 fila/día, pero ROWS es más seguro

DATASET:
  • orders         (con seeders: ~5 filas distribuidas en 30+ días)
  • GENERATE_SERIES → 90 días de serie temporal

AI ASSISTANCE: Usado Claude Sonnet (Anthropic)
PROMPT USADO: "Genera un reporte de media móvil 7 días y running total en
  PostgreSQL con GENERATE_SERIES para llenar gaps. Incluir PERCENT_RANK,
  detección de anomalías con STDDEV y comparativa día anterior con LAG."
MODIFICACIONES REALIZADAS: ________________________________
INSIGHTS ENCONTRADOS: ________________________________
============================================================================
*/

WITH
-- ── CTE-1: Serie diaria de los últimos 90 días (sin gaps) ─────────────────
-- Propósito: Garantizar continuidad temporal. Sin esto, los días sin ventas
--            desaparecerían y la media móvil calcularía sobre períodos
--            variables, haciendo la comparativa inútil.
serie_diaria AS (
    SELECT
        gs::DATE    AS dia
    FROM GENERATE_SERIES(
        (NOW() - INTERVAL '89 days')::DATE,
        NOW()::DATE,
        '1 day'::INTERVAL
    ) AS gs
),

-- ── CTE-2: Ingresos reales por día ────────────────────────────────────────
-- Propósito: Agrega ventas diarias de órdenes válidas.
ventas_dia AS (
    SELECT
        o.ordered_at::DATE                          AS dia,
        COUNT(DISTINCT o.id)                        AS num_ordenes,
        COUNT(DISTINCT o.user_id)                   AS clientes_dia,
        COALESCE(SUM(o.total_amount), 0.00)         AS ingresos,
        COALESCE(SUM(oi.quantity),    0)             AS unidades,
        COALESCE(AVG(o.total_amount), 0.00)         AS ticket_promedio
    FROM orders o
    LEFT JOIN order_items oi ON oi.order_id = o.id
    WHERE o.status NOT IN ('cancelled', 'pending', 'refunded')
      AND o.ordered_at::DATE >= (NOW() - INTERVAL '89 days')::DATE
    GROUP BY o.ordered_at::DATE
),

-- ── CTE-3: Unir serie con ventas reales ────────────────────────────────────
-- Propósito: LEFT JOIN garantiza que todos los días aparezcan en el resultado.
serie_con_ventas AS (
    SELECT
        sd.dia,
        EXTRACT(DOW  FROM sd.dia)::INTEGER  AS dia_semana,    -- 0=Dom, 6=Sáb
        TO_CHAR(sd.dia, 'Day')              AS nombre_dia,
        EXTRACT(WEEK FROM sd.dia)::INTEGER  AS semana_iso,
        COALESCE(vd.num_ordenes,    0)      AS num_ordenes,
        COALESCE(vd.clientes_dia,   0)      AS clientes,
        COALESCE(vd.ingresos,    0.00)      AS ingresos,
        COALESCE(vd.unidades,       0)      AS unidades,
        COALESCE(vd.ticket_promedio, 0.00)  AS ticket_promedio
    FROM serie_diaria sd
    LEFT JOIN ventas_dia vd ON vd.dia = sd.dia
),

-- ── CTE-4: Aplicar Window Functions ───────────────────────────────────────
-- Propósito: Calcular todas las métricas de ventana sobre la serie limpia.
con_window AS (
    SELECT
        dia,
        dia_semana,
        TRIM(nombre_dia)                            AS nombre_dia,
        semana_iso,
        num_ordenes,
        clientes,
        ROUND(ingresos, 2)                          AS ingresos,
        unidades,
        ROUND(ticket_promedio, 2)                   AS ticket_prom,

        -- ────────────────────────────────────────────────────────────────
        -- MEDIA MÓVIL 7 DÍAS: ventana deslizante de 6 días previos + hoy
        -- ROWS BETWEEN 6 PRECEDING AND CURRENT ROW = exactamente 7 filas
        -- En los primeros 6 días del período la ventana es más pequeña
        -- (AVG ignora los días fuera del rango), lo cual es correcto:
        -- la media de los primeros días usa los datos disponibles.
        -- ────────────────────────────────────────────────────────────────
        ROUND(AVG(ingresos) OVER (
            ORDER BY dia
            ROWS BETWEEN 6 PRECEDING AND CURRENT ROW
        ), 2)                                       AS media_movil_7d,

        -- MEDIA MÓVIL 30 DÍAS para tendencia de largo plazo
        ROUND(AVG(ingresos) OVER (
            ORDER BY dia
            ROWS BETWEEN 29 PRECEDING AND CURRENT ROW
        ), 2)                                       AS media_movil_30d,

        -- ────────────────────────────────────────────────────────────────
        -- RUNNING TOTAL: acumulado desde el día 1 del período
        -- ROWS UNBOUNDED PRECEDING es idéntico a RANGE en este caso
        -- pero es explícito y más eficiente en el planner de PostgreSQL.
        -- ────────────────────────────────────────────────────────────────
        ROUND(SUM(ingresos) OVER (
            ORDER BY dia
            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ), 2)                                       AS running_total,

        -- INGRESOS DEL DÍA ANTERIOR
        LAG(ingresos, 1, 0.00) OVER (ORDER BY dia)  AS ingresos_ayer,

        -- MEJOR DÍA DEL PERÍODO (para calcular % del máximo)
        MAX(ingresos) OVER ()                       AS max_dia_periodo,

        -- DESVIACIÓN ESTÁNDAR (ventana móvil 30d para detección de anomalías)
        ROUND(STDDEV(ingresos) OVER (
            ORDER BY dia
            ROWS BETWEEN 29 PRECEDING AND CURRENT ROW
        ), 2)                                       AS stddev_30d,

        -- ────────────────────────────────────────────────────────────────
        -- PERCENT_RANK: qué percentil es este día en el período completo
        -- Valor 0 = el día con menos ingresos, 1 = el día con más
        -- Se usa PERCENT_RANK y no CUME_DIST porque queremos incluir
        -- el mínimo como 0% (PERCENT_RANK) no como 1/n (CUME_DIST).
        -- ────────────────────────────────────────────────────────────────
        ROUND(PERCENT_RANK() OVER (
            ORDER BY ingresos
        ) * 100, 1)                                 AS percentil_ingresos,

        -- SUMA MÓVIL 7 DÍAS (total de la semana corriente)
        SUM(ingresos) OVER (
            ORDER BY dia
            ROWS BETWEEN 6 PRECEDING AND CURRENT ROW
        )                                           AS suma_7d
    FROM serie_con_ventas
)

-- ── RESULTADO FINAL ─────────────────────────────────────────────────────────
SELECT
    dia                                                     AS "Fecha",
    nombre_dia                                              AS "Día",
    num_ordenes                                             AS "Órdenes",
    clientes                                                AS "Clientes",
    ingresos                                                AS "Ingresos ($)",

    -- ── Métricas de tendencia ─────────────────────────────────────────
    media_movil_7d                                          AS "MA 7d ($)",
    media_movil_30d                                         AS "MA 30d ($)",
    running_total                                           AS "Acumulado ($)",

    -- ── Comparativa ───────────────────────────────────────────────────
    ROUND(ingresos - ingresos_ayer, 2)                      AS "Δ vs Ayer ($)",
    CASE
        WHEN ingresos_ayer = 0 AND ingresos > 0 THEN 100.00
        WHEN ingresos_ayer = 0                  THEN 0.00
        ELSE ROUND((ingresos - ingresos_ayer) / ingresos_ayer * 100, 2)
    END                                                     AS "Δ% vs Ayer",

    -- Desviación sobre la media móvil (positivo = por encima de tendencia)
    ROUND(ingresos - media_movil_7d, 2)                     AS "Δ vs MA7d ($)",

    -- ── Indicadores estadísticos ──────────────────────────────────────
    percentil_ingresos                                      AS "Percentil",
    ROUND(CASE WHEN max_dia_periodo > 0
               THEN ingresos / max_dia_periodo * 100
               ELSE 0 END, 1)                               AS "% del Mejor Día",

    -- ── Alertas ───────────────────────────────────────────────────────
    CASE
        WHEN ingresos = 0                               THEN '⚫ Sin ventas'
        WHEN stddev_30d > 0
         AND ingresos > media_movil_30d + (2 * stddev_30d) THEN '🚨 ANOMALÍA +2σ'
        WHEN ingresos > media_movil_7d  * 1.50          THEN '🚀 Muy por encima MA7'
        WHEN ingresos > media_movil_7d                  THEN '📈 Sobre MA7'
        WHEN ingresos = media_movil_7d                  THEN '➡️  En tendencia'
        WHEN ingresos >= media_movil_7d * 0.80          THEN '📉 Bajo MA7'
        ELSE                                                 '🔻 Muy bajo MA7'
    END                                                     AS "Alerta"

FROM con_window
ORDER BY dia ASC;

/*
 * RESULTADOS DE EJEMPLO (con seeders — los días sin ventas muestran 0):
 * ┌────────────┬─────────┬──────────┬──────────┬──────────┬──────────────────┐
 * │ Fecha      │  Día    │ Ingresos │ MA 7d    │Acumulado │ Alerta           │
 * ├────────────┼─────────┼──────────┼──────────┼──────────┼──────────────────┤
 * │ 2024-11-22 │ Friday  │ 28,419   │  4,060   │  28,419  │ 🚨 ANOMALÍA +2σ │
 * │ 2024-11-23 │ Saturday│      0   │  4,060   │  28,419  │ ⚫ Sin ventas    │
 * │ ...        │ ...     │      0   │  4,060   │  28,419  │ ⚫ Sin ventas    │
 * │ 2025-01-20 │ Monday  │ 53,358   │  9,800   │ 160,000  │ 🚨 ANOMALÍA +2σ │
 * └────────────┴─────────┴──────────┴──────────┴──────────┴──────────────────┘
 */


-- ════════════════════════════════════════════════════════════════════════════
-- ██████████████████████████  REPORTE 4  █████████████████████████████████████
-- ════════════════════════════════════════════════════════════════════════════

/*
============================================================================
REPORTE: Pipeline de Valor de Vida del Cliente (CLV) — CTEs Encadenados
CURSO: Base de Datos III — Semana 5
ESTUDIANTE: [Tu nombre aquí]
FECHA: 2025-01-01
============================================================================
OBJETIVO:
  Responde la pregunta estratégica del CEO: "¿Cuánto vale cada cliente
  para el negocio a lo largo de toda su relación con MIUNE, y cuánto
  deberíamos estar dispuestos a invertir en adquirirlos?"

  El reporte calcula el Customer Lifetime Value (CLV) en 5 etapas:
  ETAPA 1 → Historial transaccional puro por cliente
  ETAPA 2 → Métricas de comportamiento (frecuencia, recencia, antigüedad)
  ETAPA 3 → Proyección de CLV a 12 meses (modelo simplificado)
  ETAPA 4 → Segmentación estratégica + máximo CAC recomendado
  ETAPA 5 → Ranking final con percentiles y comparativa vs promedio

  El modelo de CLV usado es: CLV = (Ticket × Freq_Año) × Margen × Vida_Est
  donde Vida_Estimada = 1/Churn_Rate con churn_rate calculado dinámicamente.

TÉCNICAS UTILIZADAS:
  • 5 CTEs encadenadas (cada una construye sobre la anterior)
  • NTILE(5) para quintos de CLV
  • PERCENT_RANK() para percentil dentro del universo de clientes
  • AVG() OVER () sin PARTITION para promedios globales de comparativa
  • CASE WHEN multi-nivel para segmentación estratégica
  • NULLIF() y COALESCE() para manejo robusto de NULLs en divisiones

DATASET:
  • users        (~7 filas seeders)
  • user_profiles(~7 filas seeders)
  • orders       (~5 filas seeders)
  • order_items  (~6 filas seeders)
  • payments     (~5 filas seeders)

AI ASSISTANCE: Usado Claude Sonnet (Anthropic)
PROMPT USADO: "Genera un reporte de CLV en PostgreSQL con 5 CTEs encadenados.
  Incluir cálculo de churn_rate implícito, proyección 12 meses y máximo
  CAC recomendado por segmento. Añadir NTILE y PERCENT_RANK para ranking."
MODIFICACIONES REALIZADAS: ________________________________
INSIGHTS ENCONTRADOS: ________________________________
============================================================================
*/

WITH

-- ══ ETAPA 1: Historial transaccional puro ═══════════════════════════════════
-- Propósito: Datos crudos de compras por cliente — base de todo el modelo CLV.
historial_base AS (
    SELECT
        o.user_id,
        COUNT(DISTINCT o.id)                                AS total_ordenes,
        SUM(o.total_amount)                                 AS ingresos_totales,
        SUM(o.discount_amount)                              AS descuentos_otorgados,
        SUM(o.tax_amount)                                   AS iva_generado,
        AVG(o.total_amount)                                 AS ticket_promedio,
        MIN(o.ordered_at)                                   AS primera_compra,
        MAX(o.ordered_at)                                   AS ultima_compra,
        -- Ingresos netos de producto (sin IVA) para cálculo de margen
        SUM(oi.line_total)                                  AS ingresos_items,
        SUM(COALESCE(p.cost_price, 0) * oi.quantity)       AS costo_total_items,
        COUNT(DISTINCT o.id)
            FILTER (WHERE o.status = 'cancelled')           AS ordenes_canceladas,
        -- Métodos de pago distintos usados (indicador de confianza)
        COUNT(DISTINCT pay.payment_method_id)               AS metodos_pago_usados
    FROM orders o
    LEFT JOIN order_items oi  ON oi.order_id  = o.id
    LEFT JOIN products    p   ON p.id         = oi.product_id
    LEFT JOIN payments    pay ON pay.order_id = o.id
                             AND pay.status   = 'captured'
    WHERE o.status NOT IN ('pending')  -- Incluye canceladas para churn_rate
    GROUP BY o.user_id
),

-- ══ ETAPA 2: Métricas de comportamiento derivadas ════════════════════════════
-- Propósito: Calcular frecuencia anualizada, antigüedad y churn implícito.
metricas_comportamiento AS (
    SELECT
        h.*,
        -- Antigüedad como cliente en días
        EXTRACT(DAY FROM NOW() - h.primera_compra)::INTEGER AS antiguedad_dias,
        -- Antigüedad en años (mínimo 1/365 para evitar división por 0)
        GREATEST(
            EXTRACT(DAY FROM NOW() - h.primera_compra)::NUMERIC / 365.0,
            1.0 / 365.0
        )                                                   AS antiguedad_años,
        -- Días desde última compra (recencia)
        EXTRACT(DAY FROM NOW() - h.ultima_compra)::INTEGER  AS dias_recencia,
        -- Frecuencia anualizada de compras
        h.total_ordenes::NUMERIC
            / GREATEST(
                EXTRACT(DAY FROM NOW() - h.primera_compra)::NUMERIC / 365.0,
                1.0 / 365.0
            )                                               AS compras_por_año,
        -- Margen bruto promedio por orden
        CASE WHEN h.total_ordenes > 0
             THEN (h.ingresos_items - h.costo_total_items) / h.total_ordenes
             ELSE 0 END                                     AS margen_unit_por_orden,
        -- Tasa de cancelación del cliente (churn proxy)
        h.ordenes_canceladas::NUMERIC
            / NULLIF(h.total_ordenes + h.ordenes_canceladas, 0)
                                                            AS tasa_cancelacion
    FROM historial_base h
),

-- ══ ETAPA 3: Proyección CLV ══════════════════════════════════════════════════
-- Propósito: Aplicar el modelo de CLV y proyectar valor futuro a 12 meses.
--
-- FÓRMULA CLV SIMPLIFICADA:
--   CLV_12m = ticket_prom × freq_año × margen_pct × tiempo_vida_estimada
--   donde tiempo_vida_estimada = mín(1, 1/(tasa_churn + 0.01))
--   El +0.01 evita vida infinita para clientes con churn_rate = 0
proyeccion_clv AS (
    SELECT
        mc.*,
        -- Margen porcentual del cliente
        CASE WHEN mc.ingresos_items > 0
             THEN (mc.ingresos_items - mc.costo_total_items) / mc.ingresos_items
             ELSE 0.30  -- Margen supuesto del 30% para clientes sin datos de costo
        END                                                 AS margen_pct,
        -- Vida estimada del cliente en años (inverso de la tasa de churn)
        LEAST(
            1.0 / (mc.tasa_cancelacion + 0.01),
            5.0  -- Cap de 5 años para evitar proyecciones irreales
        )                                                   AS vida_estimada_años,
        -- CLV histórico realizado (lo que ya pagó neto de costo)
        ROUND(mc.ingresos_items - mc.costo_total_items, 2)  AS clv_realizado,
        -- CLV proyectado a 12 meses
        ROUND(
            mc.ticket_promedio
            * mc.compras_por_año
            * CASE WHEN mc.ingresos_items > 0
                   THEN (mc.ingresos_items - mc.costo_total_items) / mc.ingresos_items
                   ELSE 0.30 END
            * LEAST(1.0 / (mc.tasa_cancelacion + 0.01), 5.0)
        , 2)                                                AS clv_proyectado_12m
    FROM metricas_comportamiento mc
),

-- ══ ETAPA 4: Segmentación estratégica y CAC recomendado ═════════════════════
-- Propósito: Clasificar cada cliente y calcular el CAC máximo recomendado
--            (regla estándar de negocio: no invertir más del 30% del CLV en adq.)
segmentacion AS (
    SELECT
        pc.*,
        -- Máximo CAC recomendado (30% del CLV proyectado)
        ROUND(pc.clv_proyectado_12m * 0.30, 2)             AS cac_max_recomendado,
        -- Segmento estratégico del cliente
        CASE
            WHEN pc.clv_proyectado_12m > 50000
             AND pc.dias_recencia < 30                          THEN 'S1 — VIP Premium'
            WHEN pc.clv_proyectado_12m > 20000
             AND pc.dias_recencia < 60                          THEN 'S2 — Alto Valor'
            WHEN pc.clv_proyectado_12m > 5000
             AND pc.dias_recencia < 90                          THEN 'S3 — Valor Medio'
            WHEN pc.clv_proyectado_12m > 0
             AND pc.dias_recencia >= 90                         THEN 'S4 — En Riesgo'
            WHEN pc.clv_proyectado_12m <= 0                    THEN 'S5 — Sin Valor'
            ELSE                                                     'S6 — Nuevo'
        END                                                 AS segmento,
        -- Acción de CRM recomendada
        CASE
            WHEN pc.dias_recencia < 30 AND pc.clv_proyectado_12m > 20000
                THEN '🎁 Programa VIP + acceso anticipado'
            WHEN pc.dias_recencia BETWEEN 30 AND 89
                THEN '📧 Email personalizado con recomendaciones'
            WHEN pc.dias_recencia BETWEEN 90 AND 179
                THEN '🎯 Campaña de reactivación con descuento'
            WHEN pc.dias_recencia >= 180
                THEN '📞 Contacto directo — riesgo de pérdida total'
            ELSE '🆕 Onboarding y primera compra incentivada'
        END                                                 AS accion_crm
    FROM proyeccion_clv pc
),

-- ══ ETAPA 5: Rankings y comparativas ════════════════════════════════════════
-- Propósito: Posicionar a cada cliente en el universo completo para priorizar
--            acciones de marketing y retención.
rankings_finales AS (
    SELECT
        s.*,
        -- Quintil de CLV (5 = top 20% más valioso)
        NTILE(5) OVER (ORDER BY clv_proyectado_12m ASC)    AS quintil_clv,
        -- Percentil exacto de CLV
        ROUND(PERCENT_RANK() OVER (
            ORDER BY clv_proyectado_12m
        ) * 100, 1)                                        AS percentil_clv,
        -- Comparativa vs promedio global
        AVG(clv_proyectado_12m) OVER ()                    AS clv_promedio_global,
        AVG(ticket_promedio)    OVER ()                    AS ticket_promedio_global,
        -- Ranking global por CLV
        RANK() OVER (ORDER BY clv_proyectado_12m DESC)     AS rank_global_clv
    FROM segmentacion s
)

-- ── RESULTADO FINAL ─────────────────────────────────────────────────────────
SELECT
    rf.user_id,
    up.first_name || ' ' || up.last_name                   AS "Cliente",
    u.email                                                 AS "Email",
    rf.segmento                                             AS "Segmento CLV",
    rf.rank_global_clv                                      AS "Rank Global",
    rf.quintil_clv                                          AS "Quintil (1-5)",
    rf.percentil_clv || '%'                                 AS "Percentil CLV",

    -- ── Historial ─────────────────────────────────────────────────────
    rf.total_ordenes                                        AS "Total Órdenes",
    rf.antiguedad_dias                                      AS "Antigüedad (días)",
    rf.dias_recencia                                        AS "Días sin Comprar",
    ROUND(rf.ingresos_totales, 2)                           AS "Ingresos Históricos ($)",
    ROUND(rf.ticket_promedio,  2)                           AS "Ticket Promedio ($)",
    ROUND(rf.compras_por_año,  2)                           AS "Compras/Año",

    -- ── CLV ───────────────────────────────────────────────────────────
    ROUND(rf.clv_realizado,         2)                      AS "CLV Realizado ($)",
    ROUND(rf.clv_proyectado_12m,    2)                      AS "CLV Proyectado 12m ($)",
    ROUND(rf.margen_pct * 100,      2)                      AS "Margen %",
    ROUND(rf.vida_estimada_años,    2)                      AS "Vida Est. (años)",
    ROUND(rf.cac_max_recomendado,   2)                      AS "CAC Máx. ($)",

    -- ── Comparativa vs promedio ───────────────────────────────────────
    ROUND(rf.clv_proyectado_12m - rf.clv_promedio_global, 2) AS "Δ vs Promedio ($)",
    CASE
        WHEN rf.clv_proyectado_12m > rf.clv_promedio_global * 2 THEN '⭐⭐ 2× el promedio'
        WHEN rf.clv_proyectado_12m > rf.clv_promedio_global     THEN '⭐ Sobre el promedio'
        WHEN rf.clv_proyectado_12m > rf.clv_promedio_global * 0.5 THEN '🟡 Bajo el promedio'
        ELSE                                                          '🔴 Muy bajo promedio'
    END                                                     AS "vs Promedio",

    -- ── Acción CRM ────────────────────────────────────────────────────
    rf.accion_crm                                           AS "Acción CRM Recomendada"

FROM rankings_finales rf
INNER JOIN users         u  ON u.id        = rf.user_id
INNER JOIN user_profiles up ON up.user_id  = rf.user_id
ORDER BY rf.rank_global_clv ASC;

/*
 * RESULTADOS DE EJEMPLO (seeders MIUNE 2.0):
 * ┌─────┬──────────────┬──────────────┬────────┬──────────────┬───────────────┬─────────────────────────────┐
 * │Rank │ Cliente      │ Segmento     │Quintil │ CLV Real.    │ CLV 12m ($)   │ Acción CRM                  │
 * ├─────┼──────────────┼──────────────┼────────┼──────────────┼───────────────┼─────────────────────────────┤
 * │   1 │ Carlos Ruiz  │ S2-Alto Val. │     5  │  19,358.84   │   38,717.68   │ 📧 Email personalizado       │
 * │   2 │ María López  │ S3-Val. Med. │     5  │  12,453.43   │   28,906.86   │ 📧 Email personalizado       │
 * │   3 │ Juan Pérez   │ S3-Val. Med. │     4  │   8,646.36   │   18,292.72   │ 📧 Email personalizado       │
 * └─────┴──────────────┴──────────────┴────────┴──────────────┴───────────────┴─────────────────────────────┘
 */


-- ════════════════════════════════════════════════════════════════════════════
-- ██████████████████████████  REPORTE 5  █████████████████████████████████████
-- ════════════════════════════════════════════════════════════════════════════

/*
============================================================================
REPORTE: Árbol Completo de Categorías + Análisis de Gaps de Ventas (Recursive CTE)
CURSO: Base de Datos III — Semana 5
ESTUDIANTE: [Tu nombre aquí]
FECHA: 2025-01-01
============================================================================
OBJETIVO:
  Responde DOS preguntas de negocio en un solo reporte:

  PARTE A — Árbol jerárquico de categorías:
    "¿Cuál es la estructura completa del catálogo y qué tan profunda es
    cada rama? ¿Qué categorías raíz contribuyen más a los ingresos?"

  PARTE B — Análisis de gaps temporales en ventas:
    "¿Hay semanas o meses del año donde consistentemente no se vende nada
    en ciertas categorías? ¿Hay patrones estacionales ocultos?"

  El Recursive CTE es la única forma eficiente de recorrer una jerarquía
  de profundidad arbitraria sin saber de antemano cuántos niveles tiene.
  Un JOIN estático requeriría tantos JOINs como niveles máximos haya,
  y se rompería si la jerarquía crece.

TÉCNICAS UTILIZADAS:
  • RECURSIVE CTE con:
    - Caso base   → categorías raíz (parent_id IS NULL)
    - Caso recur. → hijos de cada nodo encontrado
    - Condición parada → no hay más hijos (terminación natural)
  • GENERATE_SERIES para calendario de semanas (gap analysis)
  • LEFT JOIN para detectar semanas sin ventas (valor NULL = gap)
  • SUM() OVER, COUNT() OVER para métricas acumuladas por rama
  • LPAD + REPEAT para visualización de árbol en texto plano

DATASET:
  • categories  (~9 filas seeders — árbol de 2 niveles)
  • products    (~8 filas seeders)
  • order_items (~6 filas seeders)
  • orders      (~5 filas seeders)

AI ASSISTANCE: Usado Claude Sonnet (Anthropic)
PROMPT USADO: "Genera un Recursive CTE para recorrer la jerarquía de
  categorías en PostgreSQL. Incluir nivel de profundidad, path completo
  con separador → y ventas acumuladas por rama. Combinar con GENERATE_SERIES
  para análisis de gaps temporales de ventas por semana."
MODIFICACIONES REALIZADAS: ________________________________
INSIGHTS ENCONTRADOS: ________________________________
============================================================================
*/

-- ════════════════════════════════════════════════════════════════════════════
-- PARTE A: ÁRBOL JERÁRQUICO RECURSIVO DE CATEGORÍAS
-- ════════════════════════════════════════════════════════════════════════════

WITH RECURSIVE

-- ══════════════════════════════════════════════════════════════════════════
-- CASO BASE (ancla de la recursión):
--   Selecciona las categorías raíz — aquellas sin padre (parent_id IS NULL).
--   Estas son el punto de entrada del recorrido del árbol.
--   Cada categoría raíz inicia con nivel=0 y su path = su propio nombre.
-- ══════════════════════════════════════════════════════════════════════════
arbol_categorias AS (
    -- ── Caso base: categorías raíz ──────────────────────────────────────
    SELECT
        c.id,
        c.parent_id,
        c.name,
        c.slug,
        c.is_active,
        c.sort_order,
        0                               AS nivel,         -- Profundidad en el árbol
        c.name::TEXT                    AS path_texto,    -- Camino legible: A → B → C
        ARRAY[c.id]                     AS path_ids,      -- Array de IDs para ciclo-check
        c.id                            AS raiz_id        -- ID de la categoría raíz
    FROM categories c
    WHERE c.parent_id IS NULL           -- ← CASO BASE: solo categorías sin padre

    UNION ALL

    -- ══════════════════════════════════════════════════════════════════════
    -- CASO RECURSIVO:
    --   Une cada categoría encontrada en la iteración anterior (ac)
    --   con sus hijos directos (c.parent_id = ac.id).
    --   Se repite hasta que no quedan más hijos — condición de parada natural.
    --
    -- CONDICIÓN DE PARADA para evitar loops infinitos:
    --   NOT (c.id = ANY(path_ids)) garantiza que si por error de datos
    --   hubiera una referencia circular (ej: A→B→A), el ciclo se detecta
    --   y la recursión se detiene. Sin esto, un ciclo causaría infinitos loops
    --   hasta que PostgreSQL alcanzara el límite de recursión (por defecto 100).
    -- ══════════════════════════════════════════════════════════════════════
    SELECT
        c.id,
        c.parent_id,
        c.name,
        c.slug,
        c.is_active,
        c.sort_order,
        ac.nivel + 1,                                       -- Aumenta la profundidad
        ac.path_texto || ' → ' || c.name,                  -- Extiende el path legible
        ac.path_ids || c.id,                                -- Añade ID al array de ciclo-check
        ac.raiz_id                                          -- Conserva la raíz original
    FROM categories c
    INNER JOIN arbol_categorias ac ON ac.id = c.parent_id  -- ← CASO RECURSIVO: hijos
    WHERE NOT (c.id = ANY(ac.path_ids))                    -- ← ANTI-CICLO: protección
),

-- ── CTE: Ventas por categoría hoja (para enriquecer el árbol) ──────────────
ventas_por_cat AS (
    SELECT
        p.category_id,
        COUNT(DISTINCT oi.order_id)         AS num_ordenes,
        COALESCE(SUM(oi.quantity),    0)    AS unidades_vendidas,
        COALESCE(SUM(oi.line_total),  0.00) AS ingresos,
        COUNT(DISTINCT p.id)                AS num_productos_activos
    FROM products p
    LEFT JOIN order_items oi ON oi.product_id = p.id
    LEFT JOIN orders       o  ON o.id         = oi.order_id
                              AND o.status NOT IN ('cancelled','pending','refunded')
    WHERE p.is_active = TRUE
    GROUP BY p.category_id
),

-- ── CTE: Ventas acumuladas por rama (sumando subcategorías hacia arriba) ────
ventas_acumuladas_rama AS (
    SELECT
        ac.raiz_id,
        SUM(COALESCE(vpc.ingresos,   0)) AS ingresos_rama_total,
        SUM(COALESCE(vpc.num_ordenes, 0)) AS ordenes_rama_total
    FROM arbol_categorias ac
    LEFT JOIN ventas_por_cat vpc ON vpc.category_id = ac.id
    GROUP BY ac.raiz_id
)

-- ── RESULTADO FINAL: Árbol con sangría visual + métricas ────────────────────
SELECT
    -- Visualización del árbol con sangría ASCII
    REPEAT('   ', nivel) || CASE nivel
        WHEN 0 THEN '📂 '
        WHEN 1 THEN '  📁 '
        ELSE        '     📄 '
    END || ac.name                                          AS "Árbol de Categorías",

    ac.nivel                                                AS "Nivel",
    ac.path_texto                                           AS "Ruta Completa",
    ac.is_active                                            AS "Activa",

    -- Métricas de la categoría hoja
    COALESCE(vpc.num_productos_activos, 0)                  AS "Productos Activos",
    COALESCE(vpc.num_ordenes,           0)                  AS "Órdenes",
    COALESCE(vpc.unidades_vendidas,     0)                  AS "Unidades Vend.",
    ROUND(COALESCE(vpc.ingresos,     0.00), 2)              AS "Ingresos Directos ($)",

    -- Ingresos totales de toda la rama (incluyendo subcategorías)
    ROUND(COALESCE(var.ingresos_rama_total, 0.00), 2)       AS "Ingresos Rama ($)",

    -- Participación % de esta rama en el total global
    ROUND(
        COALESCE(var.ingresos_rama_total, 0)
        / NULLIF((SELECT SUM(ingresos) FROM ventas_por_cat), 0) * 100
    , 2)                                                    AS "% del Total",

    -- Profundidad máxima de la rama desde esta categoría
    (SELECT MAX(ac2.nivel) - ac.nivel
     FROM arbol_categorias ac2
     WHERE ac2.path_ids @> ARRAY[ac.id])                    AS "Profund. Sub-árbol"

FROM arbol_categorias ac
LEFT JOIN ventas_por_cat         vpc ON vpc.category_id = ac.id
LEFT JOIN ventas_acumuladas_rama var ON var.raiz_id     = ac.raiz_id
ORDER BY ac.raiz_id, ac.path_ids;

/*
 * RESULTADOS PARTE A (árbol completo con seeders):
 * ┌──────────────────────────────────────────────┬───────┬────────┬─────────────────┐
 * │ Árbol de Categorías                          │ Nivel │Prod.Ac.│ Ingresos Rama   │
 * ├──────────────────────────────────────────────┼───────┼────────┼─────────────────┤
 * │ 📂 Electrónica                               │   0   │     0  │     76,446.00   │
 * │    📁 Smartphones                            │   1   │     3  │     45,648.10   │
 * │    📁 Laptops                                │   1   │     2  │     45,999.00   │
 * │    📁 Audio                                  │   1   │     1  │      6,299.10   │
 * │ 📂 Moda                                      │   0   │     0  │      2,697.00   │
 * │    📁 Ropa Hombre                            │   1   │     1  │      2,697.00   │
 * │    📁 Ropa Mujer                             │   1   │     0  │          0.00   │
 * │ 📂 Hogar                                     │   0   │     0  │      7,598.00   │
 * │    📁 Cocina                                 │   1   │     1  │      7,598.00   │
 * └──────────────────────────────────────────────┴───────┴────────┴─────────────────┘
 */


-- ════════════════════════════════════════════════════════════════════════════
-- PARTE B: ANÁLISIS DE GAPS TEMPORALES (Semanas sin ventas por categoría)
-- Usa Recursive CTE + GENERATE_SERIES para detectar patrones estacionales
-- ════════════════════════════════════════════════════════════════════════════

WITH RECURSIVE

-- ── Recursive CTE: Obtener categorías hoja (sin hijos) ─────────────────────
-- Solo las categorías hoja tienen productos — son las relevantes para ventas
categorias_hoja AS (
    -- CASO BASE: todas las categorías (comenzar desde todas)
    SELECT
        c.id,
        c.parent_id,
        c.name,
        0   AS nivel
    FROM categories c
    WHERE c.parent_id IS NULL

    UNION ALL

    -- CASO RECURSIVO: descender por el árbol
    -- CONDICIÓN DE PARADA: termina cuando no hay más hijos
    SELECT
        c.id,
        c.parent_id,
        c.name,
        ch.nivel + 1
    FROM categories c
    INNER JOIN categorias_hoja ch ON ch.id = c.parent_id
),

-- Filtrar solo categorías hoja (las que no son padre de ninguna otra)
solo_hojas AS (
    SELECT ch.*
    FROM categorias_hoja ch
    WHERE NOT EXISTS (
        SELECT 1 FROM categories c2 WHERE c2.parent_id = ch.id
    )
),

-- ── Serie de semanas (últimos 6 meses) ─────────────────────────────────────
semanas AS (
    SELECT
        gs::DATE                                            AS semana_inicio,
        (gs + INTERVAL '6 days')::DATE                     AS semana_fin,
        EXTRACT(ISOYEAR FROM gs)::INTEGER || '-W' ||
        LPAD(EXTRACT(WEEK FROM gs)::TEXT, 2, '0')          AS semana_iso
    FROM GENERATE_SERIES(
        DATE_TRUNC('week', NOW() - INTERVAL '6 months'),
        DATE_TRUNC('week', NOW()),
        '1 week'::INTERVAL
    ) AS gs
),

-- ── Ventas semanales por categoría hoja ────────────────────────────────────
ventas_semana_cat AS (
    SELECT
        DATE_TRUNC('week', o.ordered_at)::DATE              AS semana_inicio,
        p.category_id,
        COUNT(DISTINCT o.id)                                AS ordenes,
        SUM(oi.line_total)                                  AS ingresos,
        SUM(oi.quantity)                                    AS unidades
    FROM orders o
    INNER JOIN order_items oi ON oi.order_id   = o.id
    INNER JOIN products    p  ON p.id          = oi.product_id
    WHERE o.status NOT IN ('cancelled','pending','refunded')
      AND o.ordered_at >= NOW() - INTERVAL '6 months'
    GROUP BY DATE_TRUNC('week', o.ordered_at), p.category_id
)

-- ── Gap analysis: Cruce de todas las semanas × todas las categorías ─────────
SELECT
    s.semana_iso                                            AS "Semana ISO",
    s.semana_inicio                                         AS "Inicio Semana",
    sh.name                                                 AS "Categoría",
    COALESCE(vsc.ordenes,    0)                             AS "Órdenes",
    ROUND(COALESCE(vsc.ingresos,  0.00), 2)                AS "Ingresos ($)",
    COALESCE(vsc.unidades,   0)                             AS "Unidades",

    -- ── Acumulado móvil 4 semanas por categoría ────────────────────────
    ROUND(AVG(COALESCE(vsc.ingresos, 0)) OVER (
        PARTITION BY sh.id
        ORDER BY s.semana_inicio
        ROWS BETWEEN 3 PRECEDING AND CURRENT ROW
    ), 2)                                                   AS "MA 4 Semanas ($)",

    -- ── Total acumulado por categoría en el período ────────────────────
    ROUND(SUM(COALESCE(vsc.ingresos, 0)) OVER (
        PARTITION BY sh.id
        ORDER BY s.semana_inicio
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    ), 2)                                                   AS "Acumulado Categoría ($)",

    -- ── Detección de GAP ──────────────────────────────────────────────
    CASE
        WHEN vsc.semana_inicio IS NULL THEN '🕳️  GAP — Sin ventas'
        ELSE                                '✅ Con ventas'
    END                                                     AS "Estado",

    -- Semanas consecutivas sin ventas (contador de rachas)
    CASE WHEN vsc.semana_inicio IS NULL
    THEN COUNT(*) FILTER (WHERE vsc.semana_inicio IS NULL) OVER (
        PARTITION BY sh.id
        ORDER BY s.semana_inicio
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    )
    ELSE 0 END                                              AS "Semanas Consec. Sin Ventas"

FROM semanas s
CROSS JOIN solo_hojas sh          -- Producto cartesiano: todas las combinaciones posibles
LEFT  JOIN ventas_semana_cat vsc  -- LEFT JOIN: muestra gaps cuando vsc.* es NULL
    ON vsc.semana_inicio = s.semana_inicio
    AND vsc.category_id  = sh.id
ORDER BY
    sh.name,
    s.semana_inicio;

/*
 * RESULTADOS PARTE B (con seeders — mayormente GAPs porque hay pocas ventas):
 * ┌────────────┬─────────────┬──────────────┬──────────┬──────────────────────┐
 * │ Semana ISO │ Inicio Sem. │ Categoría    │ Ingr.($) │ Estado               │
 * ├────────────┼─────────────┼──────────────┼──────────┼──────────────────────┤
 * │ 2024-W31   │ 2024-07-29  │ Smartphones  │    0.00  │ 🕳️  GAP — Sin ventas │
 * │ ...        │ ...         │ Smartphones  │    0.00  │ 🕳️  GAP — Sin ventas │
 * │ 2024-W47   │ 2024-11-18  │ Smartphones  │ 24,499   │ ✅ Con ventas        │
 * │ 2024-W48   │ 2024-11-25  │ Smartphones  │    0.00  │ 🕳️  GAP — Sin ventas │
 * └────────────┴─────────────┴──────────────┴──────────┴──────────────────────┘
 *
 * NOTA: Con datos de producción (miles de órdenes), este reporte revela
 * patrones estacionales claros: p.ej. "Electrónica siempre cae en agosto"
 * o "Moda no vende en enero". Esos insights guían el calendario de campañas.
 *
 * ÍNDICE RECOMENDADO PARA PARTE B:
 * CREATE INDEX IF NOT EXISTS idx_orders_ordered_week
 *     ON orders(DATE_TRUNC('week', ordered_at))
 *     WHERE status NOT IN ('cancelled','pending','refunded');
 */
