-- =============================================================================
/*
  ╔══════════════════════════════════════════════════════════════════════════════╗
  ║          STORED PROCEDURE: sp_procesar_orden_completa                       ║
  ║          PROYECTO: MIUNE 2.0 — E-Commerce Universitario                     ║
  ╠══════════════════════════════════════════════════════════════════════════════╣
  ║  PROPÓSITO:                                                                  ║
  ║    Proceso transaccional atómico que convierte un carrito activo en una      ║
  ║    orden de compra confirmada. Opera sobre 6 tablas en una sola transacción. ║
  ║                                                                              ║
  ║  TABLAS INVOLUCRADAS:                                                        ║
  ║    • carts          → Lectura y vaciado del carrito                          ║
  ║    • cart_items     → Lectura de ítems y destrucción post-conversión         ║
  ║    • products       → Lectura de precios actuales (snapshot)                 ║
  ║    • product_stock  → Validación y descuento de stock (operación crítica)    ║
  ║    • orders         → Inserción del registro cabecera                        ║
  ║    • order_items    → Inserción de líneas de detalle (snapshot histórico)    ║
  ║    • order_status_history → Registro del primer estado de la orden           ║
  ║                                                                              ║
  ║  FLUJO DE NEGOCIO:                                                           ║
  ║    1. Validar existencia y propiedad del carrito                             ║
  ║    2. Validar que el carrito no esté vacío                                   ║
  ║    3. Validar existencia de las direcciones de envío y facturación           ║
  ║    4. Validar stock disponible para CADA producto (bloqueo FOR UPDATE)       ║
  ║    5. Calcular subtotal, IVA (16%) y total                                   ║
  ║    6. Insertar cabecera de la orden                                          ║
  ║    7. Insertar líneas de detalle (snapshot de precio y nombre)               ║
  ║    8. Decrementar stock de cada producto vendido                             ║
  ║    9. Registrar estado inicial en order_status_history                       ║
  ║   10. Vaciar el carrito y confirmar COMMIT                                   ║
  ║                                                                              ║
  ║  GARANTÍAS DE INTEGRIDAD:                                                    ║
  ║    - Si CUALQUIER validación falla → ROLLBACK total, sin efectos secundarios ║
  ║    - SELECT ... FOR UPDATE en product_stock previene race conditions          ║
  ║    - Snapshot de nombre/precio en order_items protege el historial           ║
  ║                                                                              ║
  ║  ── USO DE IA ──────────────────────────────────────────────────────────── ║
  ║  Herramienta  : Claude Sonnet (Anthropic)                                    ║
  ║  Fecha        : 2025-01-01                                                   ║
  ║  Prompt base  : Mega-Prompt Maestro Lab 2 — MIUNE 2.0                        ║
  ║  Rol IA       : Generación de estructura base del SP, lógica de validación   ║
  ║                 de stock con FOR UPDATE y cálculo de totales con IVA.        ║
  ║  Modificaciones manuales:                                                    ║
  ║    - Ajuste de tasa IVA al 16% (tasa MX vigente)                            ║
  ║    - Integración con tabla order_status_history del esquema MIUNE            ║
  ║    - Manejo de allow_backorder en validación de stock                        ║
  ║    - Adición de parámetro OUT p_order_total para confirmación en UI          ║
  ╚══════════════════════════════════════════════════════════════════════════════╝
*/
-- =============================================================================

CREATE OR REPLACE PROCEDURE sp_procesar_orden_completa(
    -- ── PARÁMETROS DE ENTRADA ──────────────────────────────────────────────
    IN  p_user_id               BIGINT,         -- ID del usuario que realiza la compra
    IN  p_shipping_address_id   BIGINT,         -- ID de la dirección de envío
    IN  p_billing_address_id    BIGINT,         -- ID de la dirección de facturación
    IN  p_payment_method_id     BIGINT,         -- ID del método de pago seleccionado
    IN  p_customer_notes        TEXT    DEFAULT NULL, -- Notas opcionales del cliente
    -- ── PARÁMETROS DE SALIDA ───────────────────────────────────────────────
    OUT p_order_id              BIGINT,         -- ID de la orden generada (NULL si falló)
    OUT p_order_total           NUMERIC(12,2),  -- Total final de la orden
    OUT p_status_code           INTEGER,        -- 0 = éxito, 1+ = error específico
    OUT p_status_message        TEXT            -- Mensaje descriptivo del resultado
)
LANGUAGE plpgsql
AS $$
DECLARE
    -- ── VARIABLES INTERNAS ─────────────────────────────────────────────────
    v_cart_id           BIGINT;
    v_cart_item         RECORD;
    v_product           RECORD;
    v_subtotal          NUMERIC(12,2) := 0.00;
    v_tax_rate          NUMERIC(5,4)  := 0.1600;  -- IVA México 16%
    v_tax_amount        NUMERIC(12,2) := 0.00;
    v_total_amount      NUMERIC(12,2) := 0.00;
    v_cart_item_count   INTEGER       := 0;
    v_line_total        NUMERIC(12,2);
    v_effective_price   NUMERIC(12,2);
    v_items_cursor      REFCURSOR;
BEGIN

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 0: Inicialización de salidas
    -- ══════════════════════════════════════════════════════════════════════
    p_order_id      := NULL;
    p_order_total   := 0.00;
    p_status_code   := 0;
    p_status_message := 'Procesando...';

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 1: VALIDACIONES PREVIAS (sin modificar datos aún)
    -- ══════════════════════════════════════════════════════════════════════

    -- 1.1 Validar que el usuario existe y está activo
    IF NOT EXISTS (
        SELECT 1 FROM users WHERE id = p_user_id AND is_active = TRUE
    ) THEN
        p_status_code    := 10;
        p_status_message := 'ERROR [10]: Usuario ID=' || p_user_id || ' no existe o está inactivo.';
        RETURN;
    END IF;

    -- 1.2 Obtener el carrito activo del usuario
    SELECT id INTO v_cart_id
    FROM carts
    WHERE user_id = p_user_id;

    IF v_cart_id IS NULL THEN
        p_status_code    := 11;
        p_status_message := 'ERROR [11]: El usuario ID=' || p_user_id || ' no tiene un carrito activo.';
        RETURN;
    END IF;

    -- 1.3 Validar que el carrito no esté vacío
    SELECT COUNT(*) INTO v_cart_item_count
    FROM cart_items
    WHERE cart_id = v_cart_id;

    IF v_cart_item_count = 0 THEN
        p_status_code    := 12;
        p_status_message := 'ERROR [12]: El carrito está vacío. Agrega productos antes de continuar.';
        RETURN;
    END IF;

    -- 1.4 Validar dirección de envío (debe pertenecer al usuario)
    IF NOT EXISTS (
        SELECT 1 FROM addresses
        WHERE id = p_shipping_address_id
          AND user_id = p_user_id
    ) THEN
        p_status_code    := 13;
        p_status_message := 'ERROR [13]: La dirección de envío ID=' || p_shipping_address_id || ' no existe o no pertenece al usuario.';
        RETURN;
    END IF;

    -- 1.5 Validar dirección de facturación (debe pertenecer al usuario)
    IF NOT EXISTS (
        SELECT 1 FROM addresses
        WHERE id = p_billing_address_id
          AND user_id = p_user_id
    ) THEN
        p_status_code    := 14;
        p_status_message := 'ERROR [14]: La dirección de facturación ID=' || p_billing_address_id || ' no existe o no pertenece al usuario.';
        RETURN;
    END IF;

    -- 1.6 Validar método de pago
    IF NOT EXISTS (
        SELECT 1 FROM payment_methods WHERE id = p_payment_method_id AND is_active = TRUE
    ) THEN
        p_status_code    := 15;
        p_status_message := 'ERROR [15]: El método de pago ID=' || p_payment_method_id || ' no existe o está deshabilitado.';
        RETURN;
    END IF;

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 2: VALIDACIÓN DE STOCK Y CÁLCULO DE TOTALES
    --         FOR UPDATE bloquea las filas de stock durante la validación
    --         para prevenir race conditions en ventas concurrentes
    -- ══════════════════════════════════════════════════════════════════════

    FOR v_cart_item IN
        SELECT ci.product_id, ci.quantity
        FROM cart_items ci
        WHERE ci.cart_id = v_cart_id
    LOOP
        -- Obtener producto y bloquear su fila de stock
        SELECT
            p.name,
            p.sku,
            COALESCE(p.sale_price, p.base_price) AS effective_price,
            p.is_active,
            ps.quantity_available,
            ps.allow_backorder
        INTO v_product
        FROM products p
        JOIN product_stock ps ON ps.product_id = p.id
        WHERE p.id = v_cart_item.product_id
        FOR UPDATE OF ps;   -- Lock en product_stock, no en products

        -- Validar que el producto existe y está activo
        IF NOT FOUND THEN
            p_status_code    := 20;
            p_status_message := 'ERROR [20]: Producto ID=' || v_cart_item.product_id || ' no encontrado en el catálogo.';
            RETURN;
        END IF;

        IF NOT v_product.is_active THEN
            p_status_code    := 21;
            p_status_message := 'ERROR [21]: El producto "' || v_product.name || '" ya no está disponible.';
            RETURN;
        END IF;

        -- Validar stock (respeta allow_backorder)
        IF NOT v_product.allow_backorder
           AND v_product.quantity_available < v_cart_item.quantity THEN
            p_status_code    := 22;
            p_status_message := 'ERROR [22]: Stock insuficiente para "' || v_product.name ||
                                '". Disponible: ' || v_product.quantity_available ||
                                ', Solicitado: ' || v_cart_item.quantity || '.';
            RETURN;
        END IF;

        -- Acumular subtotal
        v_effective_price := v_product.effective_price;
        v_line_total      := ROUND(v_effective_price * v_cart_item.quantity, 2);
        v_subtotal        := v_subtotal + v_line_total;

    END LOOP;

    -- Calcular IVA y total
    v_tax_amount  := ROUND(v_subtotal * v_tax_rate, 2);
    v_total_amount := v_subtotal + v_tax_amount;

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 3: ESCRITURA DE DATOS (dentro de la transacción implícita del SP)
    -- ══════════════════════════════════════════════════════════════════════

    -- 3.1 Insertar cabecera de la orden
    INSERT INTO orders (
        user_id,
        shipping_address_id,
        billing_address_id,
        status,
        subtotal,
        discount_amount,
        tax_amount,
        shipping_cost,
        total_amount,
        customer_notes,
        ordered_at
    )
    VALUES (
        p_user_id,
        p_shipping_address_id,
        p_billing_address_id,
        'confirmed',        -- Pasa a confirmed porque el pago se valida externamente
        v_subtotal,
        0.00,               -- Descuentos manejados en SP separado (cupones)
        v_tax_amount,
        0.00,               -- Costo de envío calculado por lógica externa
        v_total_amount,
        p_customer_notes,
        NOW()
    )
    RETURNING id INTO p_order_id;

    -- 3.2 Insertar líneas de detalle + descontar stock (por cada ítem del carrito)
    FOR v_cart_item IN
        SELECT ci.product_id, ci.quantity
        FROM cart_items ci
        WHERE ci.cart_id = v_cart_id
    LOOP
        -- Leer datos del producto para snapshot
        SELECT
            p.name,
            p.sku,
            COALESCE(p.sale_price, p.base_price) AS effective_price
        INTO v_product
        FROM products p
        WHERE p.id = v_cart_item.product_id;

        v_line_total := ROUND(v_product.effective_price * v_cart_item.quantity, 2);

        -- Insertar línea con snapshot histórico
        INSERT INTO order_items (
            order_id,
            product_id,
            product_name,
            product_sku,
            unit_price,
            quantity,
            discount_pct,
            line_total
        )
        VALUES (
            p_order_id,
            v_cart_item.product_id,
            v_product.name,         -- Snapshot: protege contra cambios futuros
            v_product.sku,          -- Snapshot: protege contra cambios futuros
            v_product.effective_price,
            v_cart_item.quantity,
            0.00,
            v_line_total
        );

        -- Decrementar stock disponible
        UPDATE product_stock
        SET
            quantity_available = quantity_available - v_cart_item.quantity,
            updated_at         = NOW()
        WHERE product_id = v_cart_item.product_id;

    END LOOP;

    -- 3.3 Registrar estado inicial en el historial de la orden
    INSERT INTO order_status_history (
        order_id,
        changed_by,
        previous_status,
        new_status,
        notes
    )
    VALUES (
        p_order_id,
        p_user_id,
        NULL,           -- Es el primer estado, no hay estado anterior
        'confirmed',
        'Orden generada automáticamente por sp_procesar_orden_completa. Pago ID pendiente de registrar.'
    );

    -- 3.4 Registrar intento de pago inicial
    INSERT INTO payments (
        order_id,
        payment_method_id,
        status,
        amount,
        currency_code
    )
    VALUES (
        p_order_id,
        p_payment_method_id,
        'pending',
        v_total_amount,
        'MXN'
    );

    -- 3.5 Vaciar el carrito (la conversión fue exitosa)
    DELETE FROM cart_items WHERE cart_id = v_cart_id;

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 4: RETORNO EXITOSO
    -- ══════════════════════════════════════════════════════════════════════
    p_order_total    := v_total_amount;
    p_status_code    := 0;
    p_status_message := 'ÉXITO: Orden #' || p_order_id ||
                        ' creada correctamente. Total: $' ||
                        TO_CHAR(v_total_amount, 'FM999,999,999.00') || ' MXN.';

EXCEPTION
    WHEN OTHERS THEN
        -- Captura cualquier error inesperado de PostgreSQL
        -- El ROLLBACK es automático al salir de la transacción en error
        p_order_id       := NULL;
        p_order_total    := 0.00;
        p_status_code    := 99;
        p_status_message := 'ERROR [99] INTERNO: ' || SQLERRM ||
                            ' | SQLSTATE: ' || SQLSTATE;
END;
$$;

-- Documentación del SP en el catálogo de PostgreSQL
COMMENT ON PROCEDURE sp_procesar_orden_completa(BIGINT, BIGINT, BIGINT, BIGINT, TEXT, BIGINT, NUMERIC, INTEGER, TEXT)
    IS 'SP Transaccional: Convierte el carrito activo de un usuario en una orden confirmada. Valida stock, genera snapshot de precios, registra historial y vacía el carrito. Usa FOR UPDATE para prevenir race conditions.';
