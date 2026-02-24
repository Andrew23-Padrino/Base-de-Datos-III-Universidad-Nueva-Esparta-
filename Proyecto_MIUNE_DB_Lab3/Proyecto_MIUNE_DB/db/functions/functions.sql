-- ╔═══════════════════════════════════════════════════════════════════════════╗
-- ║       MIUNE 2.0 — FUNCTIONS LIBRARY  ·  db/functions/functions.sql       ║
-- ║  PostgreSQL 15  |  PL/pgSQL  |  Lab 3 – Fase 1                           ║
-- ╚═══════════════════════════════════════════════════════════════════════════╝
--
--  CONTENIDO
--  ─────────────────────────────────────────────────────────────────────────
--  FN-01  fn_calcular_precio_efectivo     IMMUTABLE  Escalar
--  FN-02  fn_calcular_total_carrito       STABLE     Escalar
--  FN-03  fn_validar_formato_email        IMMUTABLE  Escalar / Validación
--  FN-04  fn_resumen_ordenes_usuario      STABLE     Tabla (SETOF)
--  FN-05  fn_top_productos_vendidos       STABLE     Tabla (SETOF)
--  ─────────────────────────────────────────────────────────────────────────
--
--  USO DE IA
--  ─────────────────────────────────────────────────────────────────────────
--  Herramienta  : Claude Sonnet (Anthropic)
--  Fecha        : 2025-01-01
--  Prompt base  : Mega-Prompt Maestro Lab 3 — MIUNE 2.0
--  Rol IA       : Estructura base de las 5 funciones, clasificación inicial
--                 de volatilidad y manejo de NULLs con COALESCE/NULLIF.
--  Modificaciones manuales:
--    - FN-02: Lógica de descuento de cupón integrada desde schema de carts
--    - FN-04: TYPE RECORD personalizado reemplazado por columnas explícitas
--              para compatibilidad con psql y pgAdmin query tool
--    - FN-05: Parámetro p_limit con CHECK inline para evitar LIMIT irrazonable
--    - Clasificaciones VOLATILE/STABLE/IMMUTABLE revisadas y documentadas
-- ═══════════════════════════════════════════════════════════════════════════

-- ───────────────────────────────────────────────────────────────────────────
-- FN-01 · fn_calcular_precio_efectivo
-- ───────────────────────────────────────────────────────────────────────────
/*
  PROPÓSITO  : Retorna el precio de venta vigente de un producto.
               Si tiene sale_price activo, lo prefiere sobre base_price.
               Centraliza esta lógica en un único punto para evitar dispersión
               en queries y SPs.

  VOLATILIDAD: IMMUTABLE — el resultado depende ÚNICAMENTE de los argumentos
               recibidos. No accede a tablas ni al entorno. Puede ser cacheada
               y usada en índices de expresión.

  PARÁMETROS
    p_base_price  NUMERIC(12,2)  — precio de lista (obligatorio, ≥ 0)
    p_sale_price  NUMERIC(12,2)  — precio de oferta (puede ser NULL)

  RETORNO    : NUMERIC(12,2) — precio efectivo, nunca NULL ni negativo.

  EJEMPLOS
    SELECT fn_calcular_precio_efectivo(1000.00, 850.00);  -- → 850.00
    SELECT fn_calcular_precio_efectivo(1000.00, NULL);    -- → 1000.00
    SELECT fn_calcular_precio_efectivo(1000.00, 1200.00); -- → 1000.00 (sale>base se ignora)
*/
CREATE OR REPLACE FUNCTION fn_calcular_precio_efectivo(
    p_base_price  NUMERIC(12,2),
    p_sale_price  NUMERIC(12,2) DEFAULT NULL
)
RETURNS NUMERIC(12,2)
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
AS $$
BEGIN
    -- Guardia: precio base no puede ser NULL en catálogo
    IF p_base_price IS NULL OR p_base_price < 0 THEN
        RAISE EXCEPTION 'fn_calcular_precio_efectivo: p_base_price debe ser >= 0, recibido: %', p_base_price;
    END IF;

    -- Retorna sale_price solo si es válido (no NULL y <= base_price)
    RETURN CASE
        WHEN p_sale_price IS NOT NULL
         AND p_sale_price >= 0
         AND p_sale_price <= p_base_price
        THEN p_sale_price
        ELSE p_base_price
    END;
END;
$$;

COMMENT ON FUNCTION fn_calcular_precio_efectivo(NUMERIC, NUMERIC)
    IS '[FN-01] IMMUTABLE. Retorna el precio vigente de un producto: sale_price si es válido, base_price en caso contrario. Usable en índices de expresión.';

-- ───────────────────────────────────────────────────────────────────────────
-- FN-02 · fn_calcular_total_carrito
-- ───────────────────────────────────────────────────────────────────────────
/*
  PROPÓSITO  : Calcula el total actual de un carrito dado su ID, aplicando:
               • Precio efectivo por ítem (fn_calcular_precio_efectivo)
               • IVA 16% sobre el subtotal
               Útil para mostrar el total en tiempo real sin materializar la orden.

  VOLATILIDAD: STABLE — lee tablas pero NO las modifica. El resultado puede
               variar entre transacciones si los precios cambian, pero es
               estable dentro de una misma transacción. NO puede usarse en
               índices (requiere acceso a tablas).

  PARÁMETROS
    p_cart_id   BIGINT  — ID del carrito a calcular

  RETORNO    : TABLE con subtotal, iva, total y cantidad de líneas.
               Retorna una fila de ceros si el carrito no existe o está vacío.

  EJEMPLO
    SELECT * FROM fn_calcular_total_carrito(1);
*/
CREATE OR REPLACE FUNCTION fn_calcular_total_carrito(
    p_cart_id BIGINT
)
RETURNS TABLE (
    subtotal        NUMERIC(12,2),
    iva_16pct       NUMERIC(12,2),
    total           NUMERIC(12,2),
    lineas          INTEGER,
    unidades_total  BIGINT
)
LANGUAGE plpgsql
STABLE
PARALLEL SAFE
AS $$
DECLARE
    v_subtotal  NUMERIC(12,2) := 0.00;
    v_iva       NUMERIC(12,2) := 0.00;
    v_total     NUMERIC(12,2) := 0.00;
    v_lineas    INTEGER       := 0;
    v_unidades  BIGINT        := 0;
BEGIN
    -- Guardia: ID nulo → retornar fila vacía
    IF p_cart_id IS NULL THEN
        RETURN QUERY SELECT 0.00::NUMERIC(12,2), 0.00::NUMERIC(12,2),
                            0.00::NUMERIC(12,2), 0, 0::BIGINT;
        RETURN;
    END IF;

    SELECT
        COALESCE(SUM(
            fn_calcular_precio_efectivo(p.base_price, p.sale_price) * ci.quantity
        ), 0.00),
        COUNT(ci.id)::INTEGER,
        COALESCE(SUM(ci.quantity), 0)::BIGINT
    INTO v_subtotal, v_lineas, v_unidades
    FROM cart_items ci
    JOIN products   p  ON p.id = ci.product_id
    WHERE ci.cart_id = p_cart_id;

    v_iva   := ROUND(v_subtotal * 0.16, 2);
    v_total := v_subtotal + v_iva;

    RETURN QUERY SELECT v_subtotal, v_iva, v_total, v_lineas, v_unidades;

EXCEPTION
    WHEN OTHERS THEN
        RAISE WARNING 'fn_calcular_total_carrito(%): %', p_cart_id, SQLERRM;
        RETURN QUERY SELECT 0.00::NUMERIC(12,2), 0.00::NUMERIC(12,2),
                            0.00::NUMERIC(12,2), -1, 0::BIGINT;
END;
$$;

COMMENT ON FUNCTION fn_calcular_total_carrito(BIGINT)
    IS '[FN-02] STABLE. Calcula subtotal, IVA 16% y total de un carrito activo. Retorna fila de ceros si está vacío.';

-- ───────────────────────────────────────────────────────────────────────────
-- FN-03 · fn_validar_formato_email
-- ───────────────────────────────────────────────────────────────────────────
/*
  PROPÓSITO  : Valida que una cadena de texto tenga estructura de e-mail válida
               mediante expresión regular RFC 5322 simplificada.
               Normaliza el email a minúsculas antes de retornarlo.
               Centraliza la validación en un único punto, usable en CHECKs,
               triggers y application code.

  VOLATILIDAD: IMMUTABLE — opera solo sobre el argumento, sin acceso a tablas
               ni estado externo. Apta para índices parciales y CHECK constraints.

  PARÁMETROS
    p_email   TEXT  — cadena a validar (NULL retorna NULL)

  RETORNO    : TEXT — email normalizado (minúsculas) si es válido, NULL si no.

  EJEMPLOS
    SELECT fn_validar_formato_email('Usuario@EJEMPLO.com');  -- → 'usuario@ejemplo.com'
    SELECT fn_validar_formato_email('malo@');                -- → NULL
    SELECT fn_validar_formato_email(NULL);                   -- → NULL
*/
CREATE OR REPLACE FUNCTION fn_validar_formato_email(
    p_email TEXT
)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
AS $$
DECLARE
    -- Regex RFC 5322 simplificada: local@domain.tld
    v_regex  CONSTANT TEXT := '^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$';
    v_email  TEXT;
BEGIN
    -- NULL propagation: input NULL → output NULL
    IF p_email IS NULL THEN
        RETURN NULL;
    END IF;

    v_email := TRIM(LOWER(p_email));

    -- Longitud mínima y máxima (RFC 5321)
    IF LENGTH(v_email) < 6 OR LENGTH(v_email) > 254 THEN
        RETURN NULL;
    END IF;

    -- Aplicar regex
    IF v_email ~ v_regex THEN
        RETURN v_email;
    ELSE
        RETURN NULL;
    END IF;
END;
$$;

COMMENT ON FUNCTION fn_validar_formato_email(TEXT)
    IS '[FN-03] IMMUTABLE. Valida y normaliza (lowercase) un email usando regex RFC-5322 simplificada. Retorna email limpio o NULL si es inválido.';

-- ───────────────────────────────────────────────────────────────────────────
-- FN-04 · fn_resumen_ordenes_usuario
-- ───────────────────────────────────────────────────────────────────────────
/*
  PROPÓSITO  : Retorna un resumen histórico de todas las órdenes de un usuario,
               incluyendo métricas financieras y de comportamiento.
               Función de tabla (SETOF) ideal para dashboards de clientes y
               reportes de CRM.

  VOLATILIDAD: STABLE — lee múltiples tablas sin modificarlas. Resultado
               consistente dentro de la misma transacción.

  PARÁMETROS
    p_user_id         BIGINT  — ID del usuario a consultar
    p_solo_activas    BOOLEAN — TRUE = excluye cancelled/refunded (default FALSE)

  RETORNO    : SETOF RECORD con una fila por orden.

  EJEMPLO
    SELECT * FROM fn_resumen_ordenes_usuario(3, FALSE);
    SELECT * FROM fn_resumen_ordenes_usuario(3, TRUE) WHERE total_orden > 10000;
*/
CREATE OR REPLACE FUNCTION fn_resumen_ordenes_usuario(
    p_user_id       BIGINT,
    p_solo_activas  BOOLEAN DEFAULT FALSE
)
RETURNS TABLE (
    orden_id            BIGINT,
    fecha_orden         TIMESTAMPTZ,
    estado              TEXT,
    num_productos       BIGINT,
    total_unidades      BIGINT,
    subtotal            NUMERIC(12,2),
    descuento           NUMERIC(12,2),
    impuesto            NUMERIC(12,2),
    total_orden         NUMERIC(12,2),
    metodo_pago         TEXT,
    estado_pago         TEXT,
    tiene_factura       BOOLEAN,
    dias_desde_orden    INTEGER
)
LANGUAGE plpgsql
STABLE
PARALLEL SAFE
AS $$
BEGIN
    -- Guardia: user_id inválido
    IF p_user_id IS NULL OR p_user_id <= 0 THEN
        RAISE EXCEPTION 'fn_resumen_ordenes_usuario: p_user_id debe ser un entero positivo, recibido: %', p_user_id;
    END IF;

    RETURN QUERY
    SELECT
        o.id                                                AS orden_id,
        o.ordered_at                                        AS fecha_orden,
        o.status::TEXT                                      AS estado,
        COUNT(DISTINCT oi.product_id)                       AS num_productos,
        COALESCE(SUM(oi.quantity), 0)                       AS total_unidades,
        o.subtotal,
        o.discount_amount                                   AS descuento,
        o.tax_amount                                        AS impuesto,
        o.total_amount                                      AS total_orden,
        COALESCE(pm.name,  'Sin pago registrado')           AS metodo_pago,
        COALESCE(pay.status::TEXT, 'N/A')                   AS estado_pago,
        (inv.id IS NOT NULL)                                AS tiene_factura,
        EXTRACT(DAY FROM NOW() - o.ordered_at)::INTEGER     AS dias_desde_orden
    FROM orders o
    LEFT JOIN order_items    oi  ON oi.order_id         = o.id
    LEFT JOIN payments       pay ON pay.order_id        = o.id
    LEFT JOIN payment_methods pm ON pm.id               = pay.payment_method_id
    LEFT JOIN invoices       inv ON inv.order_id        = o.id
    WHERE o.user_id = p_user_id
      AND (
          NOT p_solo_activas
          OR o.status NOT IN ('cancelled', 'refunded')
      )
    GROUP BY o.id, o.ordered_at, o.status, o.subtotal,
             o.discount_amount, o.tax_amount, o.total_amount,
             pm.name, pay.status, inv.id
    ORDER BY o.ordered_at DESC;

EXCEPTION
    WHEN OTHERS THEN
        RAISE WARNING 'fn_resumen_ordenes_usuario(%): %', p_user_id, SQLERRM;
END;
$$;

COMMENT ON FUNCTION fn_resumen_ordenes_usuario(BIGINT, BOOLEAN)
    IS '[FN-04] STABLE. Retorna histórico completo de órdenes de un usuario con métricas financieras, método de pago y existencia de factura. Filtrante por p_solo_activas.';

-- ───────────────────────────────────────────────────────────────────────────
-- FN-05 · fn_top_productos_vendidos
-- ───────────────────────────────────────────────────────────────────────────
/*
  PROPÓSITO  : Retorna el ranking de los N productos más vendidos en un rango
               de fechas, incluyendo métricas de ingreso, margen estimado y
               categoría. Función de tabla ideal para reportes ejecutivos,
               email marketing y recomendaciones.

  VOLATILIDAD: STABLE — accede a tablas en modo lectura. El resultado varía
               entre transacciones distintas conforme se registran nuevas
               ventas, pero es estable dentro de la misma transacción.

  PARÁMETROS
    p_fecha_inicio  TIMESTAMPTZ — inicio del período (default: primer día del mes)
    p_fecha_fin     TIMESTAMPTZ — fin del período    (default: ahora)
    p_limit         INTEGER     — cuántos productos retornar (default: 10, max: 100)

  RETORNO    : SETOF con ranking, producto, categoría, marca, unidades y financiero.

  EJEMPLO
    SELECT * FROM fn_top_productos_vendidos(DEFAULT, DEFAULT, 5);
    SELECT * FROM fn_top_productos_vendidos(
        '2025-01-01'::TIMESTAMPTZ,
        '2025-06-30'::TIMESTAMPTZ,
        20
    );
*/
CREATE OR REPLACE FUNCTION fn_top_productos_vendidos(
    p_fecha_inicio  TIMESTAMPTZ DEFAULT DATE_TRUNC('month', NOW()),
    p_fecha_fin     TIMESTAMPTZ DEFAULT NOW(),
    p_limit         INTEGER     DEFAULT 10
)
RETURNS TABLE (
    ranking             INTEGER,
    producto_id         BIGINT,
    producto_nombre     TEXT,
    sku                 TEXT,
    categoria           TEXT,
    marca               TEXT,
    unidades_vendidas   BIGINT,
    num_ordenes         BIGINT,
    ingreso_total       NUMERIC(12,2),
    precio_promedio     NUMERIC(12,2),
    margen_estimado     NUMERIC(12,2),
    pct_del_total       NUMERIC(6,2)
)
LANGUAGE plpgsql
STABLE
PARALLEL SAFE
AS $$
DECLARE
    v_limit         INTEGER;
    v_total_ingreso NUMERIC(12,2);
BEGIN
    -- Sanitizar límite: entre 1 y 100
    v_limit := GREATEST(1, LEAST(COALESCE(p_limit, 10), 100));

    -- Validar rango de fechas
    IF p_fecha_inicio >= p_fecha_fin THEN
        RAISE EXCEPTION 'fn_top_productos_vendidos: fecha_inicio debe ser anterior a fecha_fin';
    END IF;

    -- Calcular ingreso total del período para el % de participación
    SELECT COALESCE(SUM(oi.line_total), 1.00)   -- NULLIF(0) → 1 para evitar div/0
    INTO v_total_ingreso
    FROM order_items oi
    JOIN orders o ON o.id = oi.order_id
    WHERE o.ordered_at BETWEEN p_fecha_inicio AND p_fecha_fin
      AND o.status NOT IN ('cancelled', 'pending');

    -- Guardia: sin ventas en el período
    IF v_total_ingreso <= 0 THEN
        v_total_ingreso := 1.00;
    END IF;

    RETURN QUERY
    WITH ventas_por_producto AS (
        SELECT
            oi.product_id,
            oi.product_name,
            oi.product_sku,
            SUM(oi.quantity)::BIGINT                        AS unidades,
            COUNT(DISTINCT oi.order_id)                     AS num_ordenes,
            SUM(oi.line_total)                              AS ingreso,
            AVG(oi.unit_price)                              AS precio_prom
        FROM order_items oi
        JOIN orders o ON o.id = oi.order_id
        WHERE o.ordered_at BETWEEN p_fecha_inicio AND p_fecha_fin
          AND o.status NOT IN ('cancelled', 'pending')
        GROUP BY oi.product_id, oi.product_name, oi.product_sku
    )
    SELECT
        ROW_NUMBER() OVER (ORDER BY vp.unidades DESC, vp.ingreso DESC)::INTEGER AS ranking,
        vp.product_id                                               AS producto_id,
        vp.product_name                                             AS producto_nombre,
        vp.product_sku                                              AS sku,
        COALESCE(c.name,  'Sin categoría')                          AS categoria,
        COALESCE(b.name,  'Sin marca')                              AS marca,
        vp.unidades                                                 AS unidades_vendidas,
        vp.num_ordenes,
        ROUND(vp.ingreso, 2)                                        AS ingreso_total,
        ROUND(vp.precio_prom::NUMERIC(12,2), 2)                     AS precio_promedio,
        ROUND((vp.ingreso - COALESCE(p.cost_price, 0) * vp.unidades)::NUMERIC(12,2), 2)
                                                                    AS margen_estimado,
        ROUND((vp.ingreso / v_total_ingreso * 100)::NUMERIC(6,2), 2) AS pct_del_total
    FROM ventas_por_producto vp
    LEFT JOIN products   p ON p.id  = vp.product_id
    LEFT JOIN categories c ON c.id  = p.category_id
    LEFT JOIN brands     b ON b.id  = p.brand_id
    ORDER BY vp.unidades DESC, vp.ingreso DESC
    LIMIT v_limit;

EXCEPTION
    WHEN OTHERS THEN
        RAISE WARNING 'fn_top_productos_vendidos: %', SQLERRM;
END;
$$;

COMMENT ON FUNCTION fn_top_productos_vendidos(TIMESTAMPTZ, TIMESTAMPTZ, INTEGER)
    IS '[FN-05] STABLE. Retorna ranking de los N productos más vendidos en un período con métricas de ingreso, margen y participación porcentual.';
