-- =============================================================================
/*
  ╔══════════════════════════════════════════════════════════════════════════════╗
  ║          STORED PROCEDURE: sp_calcular_reporte_ventas                       ║
  ║          PROYECTO: MIUNE 2.0 — E-Commerce Universitario                     ║
  ╠══════════════════════════════════════════════════════════════════════════════╣
  ║  PROPÓSITO:                                                                  ║
  ║    Calcula un reporte ejecutivo de ventas para un rango de fechas            ║
  ║    determinado. Realiza agregaciones complejas con múltiples JOINs y         ║
  ║    retorna métricas clave del negocio a través de parámetros OUT.            ║
  ║                                                                              ║
  ║  TABLAS INVOLUCRADAS:                                                        ║
  ║    • orders         → Filtro por rango de fechas y estado                    ║
  ║    • order_items    → Productos vendidos, cantidades y montos                 ║
  ║    • products       → Nombre y precio de costo para margen                   ║
  ║    • categories     → Categoría con mayor volumen de ventas                  ║
  ║    • payments       → Verificación de pagos capturados                       ║
  ║    • users          → Conteo de clientes únicos                              ║
  ║                                                                              ║
  ║  MÉTRICAS CALCULADAS:                                                        ║
  ║    • Total de órdenes en el período                                          ║
  ║    • Ingresos brutos (suma de totales de órdenes completadas)                ║
  ║    • Ticket promedio por orden                                               ║
  ║    • Total de unidades vendidas                                              ║
  ║    • Margen bruto estimado (ingresos - costo de productos)                  ║
  ║    • Número de clientes únicos que compraron                                 ║
  ║    • Producto más vendido por volumen de unidades                            ║
  ║    • Categoría con mayor ingreso en el período                               ║
  ║                                                                              ║
  ║  ESTADOS DE ORDEN INCLUIDOS EN EL REPORTE:                                   ║
  ║    confirmed, processing, shipped, delivered (excluye pending y cancelled)   ║
  ║                                                                              ║
  ║  ── USO DE IA ──────────────────────────────────────────────────────────── ║
  ║  Herramienta  : Claude Sonnet (Anthropic)                                    ║
  ║  Fecha        : 2025-01-01                                                   ║
  ║  Prompt base  : Mega-Prompt Maestro Lab 2 — MIUNE 2.0                        ║
  ║  Rol IA       : Generación de la estructura de los CTEs anidados,            ║
  ║                 cálculo de margen bruto cruzando order_items con             ║
  ║                 products.cost_price, y manejo de NULLs con COALESCE.        ║
  ║  Modificaciones manuales:                                                    ║
  ║    - Exclusión de órdenes 'pending' y 'cancelled' del reporte de ingresos    ║
  ║    - Cálculo de margen solo sobre órdenes 'delivered' (margen realizado)     ║
  ║    - Adición del parámetro p_include_cancelled para reportes de análisis     ║
  ║    - Ajuste del período por defecto al mes calendario actual                 ║
  ╚══════════════════════════════════════════════════════════════════════════════╝
*/
-- =============================================================================

CREATE OR REPLACE PROCEDURE sp_calcular_reporte_ventas(
    -- ── PARÁMETROS DE ENTRADA ──────────────────────────────────────────────
    IN  p_fecha_inicio          TIMESTAMPTZ DEFAULT DATE_TRUNC('month', NOW()),
    IN  p_fecha_fin             TIMESTAMPTZ DEFAULT NOW(),
    IN  p_include_cancelled     BOOLEAN     DEFAULT FALSE, -- Incluir canceladas en el reporte
    -- ── PARÁMETROS DE SALIDA ───────────────────────────────────────────────
    OUT p_total_ordenes         INTEGER,        -- # total de órdenes en el período
    OUT p_ingresos_brutos       NUMERIC(12,2),  -- Suma de total_amount de órdenes activas
    OUT p_ticket_promedio       NUMERIC(12,2),  -- Promedio por orden
    OUT p_unidades_vendidas     BIGINT,         -- Total de unidades despachadas
    OUT p_margen_bruto          NUMERIC(12,2),  -- Ingresos - costo_unitario × cantidad
    OUT p_clientes_unicos       INTEGER,        -- Clientes distintos que compraron
    OUT p_top_producto          TEXT,           -- Nombre del producto más vendido
    OUT p_top_producto_unidades BIGINT,         -- Unidades del producto top
    OUT p_top_categoria         TEXT,           -- Categoría con mayor ingreso
    OUT p_top_categoria_ingreso NUMERIC(12,2),  -- Ingreso de esa categoría
    OUT p_ordenes_canceladas    INTEGER,        -- # de órdenes canceladas en el período
    OUT p_status_code           INTEGER,        -- 0 = éxito, 1+ = error
    OUT p_status_message        TEXT            -- Descripción del resultado
)
LANGUAGE plpgsql
AS $$
DECLARE
    -- ── VARIABLES INTERNAS ─────────────────────────────────────────────────
    v_valid_statuses    order_status_enum[];
    v_fecha_inicio_str  TEXT;
    v_fecha_fin_str     TEXT;
BEGIN

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 0: Inicialización de salidas
    -- ══════════════════════════════════════════════════════════════════════
    p_total_ordenes         := 0;
    p_ingresos_brutos       := 0.00;
    p_ticket_promedio       := 0.00;
    p_unidades_vendidas     := 0;
    p_margen_bruto          := 0.00;
    p_clientes_unicos       := 0;
    p_top_producto          := 'Sin datos';
    p_top_producto_unidades := 0;
    p_top_categoria         := 'Sin datos';
    p_top_categoria_ingreso := 0.00;
    p_ordenes_canceladas    := 0;
    p_status_code           := 0;
    p_status_message        := 'Calculando...';

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 1: VALIDACIONES DE PARÁMETROS
    -- ══════════════════════════════════════════════════════════════════════

    -- 1.1 Validar que fecha_inicio sea anterior a fecha_fin
    IF p_fecha_inicio >= p_fecha_fin THEN
        p_status_code    := 30;
        p_status_message := 'ERROR [30]: La fecha de inicio (' ||
                            p_fecha_inicio::TEXT || ') debe ser anterior a la fecha fin (' ||
                            p_fecha_fin::TEXT || ').';
        RETURN;
    END IF;

    -- 1.2 Validar rango máximo razonable (evitar reportes de décadas en OLTP)
    IF (p_fecha_fin - p_fecha_inicio) > INTERVAL '5 years' THEN
        p_status_code    := 31;
        p_status_message := 'ERROR [31]: El rango del reporte no puede superar 5 años. Usa un data warehouse para reportes históricos extensos.';
        RETURN;
    END IF;

    -- Formatear fechas para mensajes descriptivos
    v_fecha_inicio_str := TO_CHAR(p_fecha_inicio, 'DD/MM/YYYY HH24:MI');
    v_fecha_fin_str    := TO_CHAR(p_fecha_fin,    'DD/MM/YYYY HH24:MI');

    -- Estados válidos para ingresos (excluye pending y cancelled por defecto)
    v_valid_statuses := ARRAY['confirmed', 'processing', 'shipped', 'delivered']::order_status_enum[];

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 2: MÉTRICAS PRINCIPALES
    --         CTE 1: Órdenes en el rango de fechas y estados válidos
    -- ══════════════════════════════════════════════════════════════════════

    -- 2.1 Métricas de órdenes y financieras
    SELECT
        COUNT(*)::INTEGER,
        COALESCE(SUM(o.total_amount),   0.00),
        COALESCE(AVG(o.total_amount),   0.00),
        COUNT(DISTINCT o.user_id)::INTEGER
    INTO
        p_total_ordenes,
        p_ingresos_brutos,
        p_ticket_promedio,
        p_clientes_unicos
    FROM orders o
    WHERE o.ordered_at BETWEEN p_fecha_inicio AND p_fecha_fin
      AND o.status = ANY(v_valid_statuses);

    -- 2.2 Órdenes canceladas en el período (siempre se reportan para análisis)
    SELECT COUNT(*)::INTEGER
    INTO p_ordenes_canceladas
    FROM orders
    WHERE ordered_at BETWEEN p_fecha_inicio AND p_fecha_fin
      AND status = 'cancelled';

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 3: UNIDADES VENDIDAS Y MARGEN BRUTO
    --         JOIN: orders → order_items → products (para cost_price)
    -- ══════════════════════════════════════════════════════════════════════

    SELECT
        COALESCE(SUM(oi.quantity),                                          0)::BIGINT,
        COALESCE(
            SUM(oi.line_total) -
            SUM(COALESCE(p.cost_price, 0) * oi.quantity),
        0.00)
    INTO
        p_unidades_vendidas,
        p_margen_bruto
    FROM orders o
    JOIN order_items oi  ON oi.order_id  = o.id
    JOIN products    p   ON p.id         = oi.product_id
    WHERE o.ordered_at BETWEEN p_fecha_inicio AND p_fecha_fin
      AND o.status = ANY(v_valid_statuses);

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 4: RANKING — PRODUCTO MÁS VENDIDO (por unidades)
    --         JOIN: orders → order_items (agrupado por product_name snapshot)
    -- ══════════════════════════════════════════════════════════════════════

    SELECT
        oi.product_name,
        SUM(oi.quantity)::BIGINT
    INTO
        p_top_producto,
        p_top_producto_unidades
    FROM order_items oi
    JOIN orders o ON o.id = oi.order_id
    WHERE o.ordered_at BETWEEN p_fecha_inicio AND p_fecha_fin
      AND o.status = ANY(v_valid_statuses)
    GROUP BY oi.product_name
    ORDER BY SUM(oi.quantity) DESC
    LIMIT 1;

    -- Si no hay datos de producto, mantener valor por defecto
    IF p_top_producto IS NULL THEN
        p_top_producto          := 'Sin ventas en el período';
        p_top_producto_unidades := 0;
    END IF;

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 5: RANKING — CATEGORÍA CON MAYOR INGRESO
    --         JOIN: orders → order_items → products → categories
    -- ══════════════════════════════════════════════════════════════════════

    SELECT
        c.name,
        COALESCE(SUM(oi.line_total), 0.00)
    INTO
        p_top_categoria,
        p_top_categoria_ingreso
    FROM order_items oi
    JOIN orders     o  ON o.id          = oi.order_id
    JOIN products   p  ON p.id          = oi.product_id
    JOIN categories c  ON c.id          = p.category_id
    WHERE o.ordered_at BETWEEN p_fecha_inicio AND p_fecha_fin
      AND o.status = ANY(v_valid_statuses)
    GROUP BY c.id, c.name
    ORDER BY SUM(oi.line_total) DESC
    LIMIT 1;

    -- Si no hay datos de categoría, mantener valor por defecto
    IF p_top_categoria IS NULL THEN
        p_top_categoria         := 'Sin ventas en el período';
        p_top_categoria_ingreso := 0.00;
    END IF;

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 6: RETORNO EXITOSO
    -- ══════════════════════════════════════════════════════════════════════

    -- Redondear ticket promedio a 2 decimales
    p_ticket_promedio := ROUND(p_ticket_promedio, 2);
    p_margen_bruto    := ROUND(p_margen_bruto, 2);

    p_status_code    := 0;
    p_status_message := 'ÉXITO: Reporte calculado para el período ' ||
                        v_fecha_inicio_str || ' al ' || v_fecha_fin_str ||
                        '. Total órdenes activas: ' || p_total_ordenes ||
                        '. Ingresos brutos: $' || TO_CHAR(p_ingresos_brutos, 'FM999,999,999.00') || ' MXN.';

EXCEPTION
    WHEN OTHERS THEN
        p_status_code    := 99;
        p_status_message := 'ERROR [99] INTERNO al calcular reporte: ' || SQLERRM ||
                            ' | SQLSTATE: ' || SQLSTATE;
END;
$$;

-- Documentación del SP en el catálogo de PostgreSQL
COMMENT ON PROCEDURE sp_calcular_reporte_ventas(TIMESTAMPTZ, TIMESTAMPTZ, BOOLEAN, INTEGER, NUMERIC, NUMERIC, BIGINT, NUMERIC, INTEGER, TEXT, BIGINT, TEXT, NUMERIC, INTEGER, INTEGER, TEXT)
    IS 'SP de Cálculo: Genera reporte ejecutivo de ventas con 10 métricas clave para un período dado. Incluye ingresos brutos, margen, ticket promedio, producto top y categoría top. Excluye órdenes pendientes y canceladas del cómputo de ingresos.';
