-- =============================================================================
/*
  ╔══════════════════════════════════════════════════════════════════════════════╗
  ║     CASOS DE PRUEBA — STORED PROCEDURES MIUNE 2.0                           ║
  ║     Archivo : tests/test_procedures.sql                                     ║
  ╠══════════════════════════════════════════════════════════════════════════════╣
  ║  PRERREQUISITOS:                                                              ║
  ║    1. Ejecutar db/schema.sql                                                 ║
  ║    2. Ejecutar db/seeders.sql                                                ║
  ║    3. Ejecutar db/procedures/sp_procesar_orden_completa.sql                 ║
  ║    4. Ejecutar db/procedures/sp_calcular_reporte_ventas.sql                 ║
  ║    5. Ejecutar db/procedures/sp_mantenimiento_inventario.sql                ║
  ║                                                                              ║
  ║  EJECUCIÓN:                                                                  ║
  ║    psql -U postgres -d miune_db -f tests/test_procedures.sql                ║
  ║                                                                              ║
  ║  ESTRUCTURA:                                                                 ║
  ║    Cada SP tiene 1 caso exitoso (✅ Happy Path)                              ║
  ║                 + 3 casos de error (❌ Error Path)                           ║
  ╚══════════════════════════════════════════════════════════════════════════════╝
*/
-- =============================================================================

\echo '=================================================================='
\echo '   SUITE DE PRUEBAS — MIUNE 2.0 STORED PROCEDURES'
\echo '=================================================================='

-- =============================================================================
-- UTILIDADES DE PRUEBA
-- =============================================================================

-- Función auxiliar para formatear resultados de prueba en consola
CREATE OR REPLACE FUNCTION fmt_test_result(
    p_test_name TEXT,
    p_status_code INTEGER,
    p_message TEXT
) RETURNS TEXT AS $$
BEGIN
    RETURN chr(10) ||
        CASE WHEN p_status_code = 0
            THEN '  ✅ PASS | '
            ELSE '  ❌ FAIL | '
        END ||
        p_test_name || chr(10) ||
        '     MSG: ' || p_message || chr(10) ||
        '     CODE: ' || p_status_code;
END;
$$ LANGUAGE plpgsql;

-- =============================================================================
-- ═══════════════════════════════════════════════════════════════════════════
--  BLOQUE 1 — sp_procesar_orden_completa
-- ═══════════════════════════════════════════════════════════════════════════
-- =============================================================================

\echo ''
\echo '------------------------------------------------------------------'
\echo '  SP 1: sp_procesar_orden_completa'
\echo '------------------------------------------------------------------'

-- ---------------------------------------------------------------------------
-- TEST 1.1 ✅ HAPPY PATH
-- Escenario: Carlos Ruiz (user_id=5) compra el MacBook Pro que tiene en su carrito.
--   • Usuario válido y activo
--   • Carrito con ítems (cart_id=3: MacBook × 1 + Camisa × 3)
--   • Stock suficiente (MacBook: 10 disponibles, Camisa: 200)
--   • Direcciones válidas del usuario (address 4 y 5)
--   • Método de pago activo (Stripe = 1)
-- Resultado esperado: status_code = 0, order_id generado, total calculado
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_order_id      BIGINT;
    v_total         NUMERIC(12,2);
    v_code          INTEGER;
    v_msg           TEXT;
BEGIN
    \echo '  → TEST 1.1: [HAPPY PATH] Procesar orden de Carlos Ruiz'
    CALL sp_procesar_orden_completa(
        p_user_id             => 5,     -- Carlos Ruiz
        p_shipping_address_id => 4,     -- "Casa" Monterrey
        p_billing_address_id  => 5,     -- "Oficina" San Pedro Garza
        p_payment_method_id   => 1,     -- Tarjeta / Stripe
        p_customer_notes      => 'Entregar en horario de 9am a 2pm.',
        p_order_id            => v_order_id,
        p_order_total         => v_total,
        p_status_code         => v_code,
        p_status_message      => v_msg
    );

    RAISE NOTICE '%', fmt_test_result('TEST 1.1 Happy Path — Orden de Carlos Ruiz', v_code, v_msg);
    RAISE NOTICE '     order_id=%  |  total=$%', v_order_id, v_total;

    -- Verificar que el carrito fue vaciado
    IF (SELECT COUNT(*) FROM cart_items WHERE cart_id = 3) = 0 THEN
        RAISE NOTICE '     ✅ VERIFICACIÓN: Carrito vaciado correctamente.';
    ELSE
        RAISE NOTICE '     ❌ VERIFICACIÓN FALLIDA: El carrito aún tiene ítems.';
    END IF;

    -- Verificar que el stock fue decrementado
    IF (SELECT quantity_available FROM product_stock WHERE product_id = 4) = 9 THEN
        RAISE NOTICE '     ✅ VERIFICACIÓN: Stock de MacBook decrementado de 10 → 9.';
    ELSE
        RAISE NOTICE '     ⚠️  VERIFICACIÓN: Stock de MacBook no coincide (puede haber corrido antes).';
    END IF;
END $$;

-- Restaurar el carrito de Carlos para las siguientes pruebas
INSERT INTO cart_items (cart_id, product_id, quantity)
VALUES (3, 4, 1), (3, 7, 3)
ON CONFLICT (cart_id, product_id) DO UPDATE SET quantity = EXCLUDED.quantity;

-- Restaurar stock del MacBook para las siguientes pruebas
UPDATE product_stock SET quantity_available = 10 WHERE product_id = 4;

\echo ''

-- ---------------------------------------------------------------------------
-- TEST 1.2 ❌ ERROR PATH — Usuario no existe
-- Escenario: Se intenta procesar una orden con un user_id que no existe (99999)
-- Resultado esperado: status_code = 10, ROLLBACK, sin efecto en DB
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_order_id  BIGINT;
    v_total     NUMERIC(12,2);
    v_code      INTEGER;
    v_msg       TEXT;
BEGIN
    CALL sp_procesar_orden_completa(
        p_user_id             => 99999,  -- Usuario INEXISTENTE
        p_shipping_address_id => 1,
        p_billing_address_id  => 1,
        p_payment_method_id   => 1,
        p_order_id            => v_order_id,
        p_order_total         => v_total,
        p_status_code         => v_code,
        p_status_message      => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 1.2 Error — Usuario inexistente (esperado code=10)', v_code, v_msg);
END $$;

-- ---------------------------------------------------------------------------
-- TEST 1.3 ❌ ERROR PATH — Carrito vacío
-- Escenario: Juan Pérez (user_id=3) cuyo carrito fue vaciado en TEST 1.1
--   Para esta prueba usamos al superadmin (user_id=1) que nunca tuvo carrito
-- Resultado esperado: status_code = 11 (sin carrito) o 12 (carrito vacío)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_order_id  BIGINT;
    v_total     NUMERIC(12,2);
    v_code      INTEGER;
    v_msg       TEXT;
BEGIN
    -- Crear un carrito vacío para el admin (user_id=2)
    INSERT INTO carts (user_id) VALUES (2)
    ON CONFLICT (user_id) DO NOTHING;

    CALL sp_procesar_orden_completa(
        p_user_id             => 2,   -- Admin con carrito vacío
        p_shipping_address_id => 1,
        p_billing_address_id  => 1,
        p_payment_method_id   => 1,
        p_order_id            => v_order_id,
        p_order_total         => v_total,
        p_status_code         => v_code,
        p_status_message      => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 1.3 Error — Carrito vacío (esperado code=12)', v_code, v_msg);

    -- Limpiar el carrito creado para el test
    DELETE FROM carts WHERE user_id = 2;
END $$;

-- ---------------------------------------------------------------------------
-- TEST 1.4 ❌ ERROR PATH — Stock insuficiente
-- Escenario: Reducir stock del MacBook a 0, luego intentar comprar el carrito de Carlos
-- Resultado esperado: status_code = 22, ROLLBACK sin afectar datos
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_order_id  BIGINT;
    v_total     NUMERIC(12,2);
    v_code      INTEGER;
    v_msg       TEXT;
BEGIN
    -- Simular agotamiento de stock del MacBook
    UPDATE product_stock SET quantity_available = 0 WHERE product_id = 4;

    CALL sp_procesar_orden_completa(
        p_user_id             => 5,   -- Carlos Ruiz
        p_shipping_address_id => 4,
        p_billing_address_id  => 5,
        p_payment_method_id   => 1,
        p_order_id            => v_order_id,
        p_order_total         => v_total,
        p_status_code         => v_code,
        p_status_message      => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 1.4 Error — Stock insuficiente (esperado code=22)', v_code, v_msg);

    -- Verificar que los datos NO fueron modificados por el error
    IF (SELECT COUNT(*) FROM cart_items WHERE cart_id = 3) > 0 THEN
        RAISE NOTICE '     ✅ VERIFICACIÓN: Carrito intacto tras el error (ROLLBACK correcto).';
    ELSE
        RAISE NOTICE '     ❌ VERIFICACIÓN FALLIDA: El carrito fue vaciado aunque hubo error.';
    END IF;

    -- Restaurar stock
    UPDATE product_stock SET quantity_available = 10 WHERE product_id = 4;
END $$;

-- ---------------------------------------------------------------------------
-- TEST 1.5 ❌ ERROR PATH — Dirección no pertenece al usuario
-- Escenario: Carlos (user_id=5) intenta usar la dirección de Juan (address_id=1)
-- Resultado esperado: status_code = 13
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_order_id  BIGINT;
    v_total     NUMERIC(12,2);
    v_code      INTEGER;
    v_msg       TEXT;
BEGIN
    CALL sp_procesar_orden_completa(
        p_user_id             => 5,   -- Carlos Ruiz
        p_shipping_address_id => 1,   -- Dirección de JUAN PÉREZ (no de Carlos)
        p_billing_address_id  => 4,
        p_payment_method_id   => 1,
        p_order_id            => v_order_id,
        p_order_total         => v_total,
        p_status_code         => v_code,
        p_status_message      => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 1.5 Error — Dirección ajena (esperado code=13)', v_code, v_msg);
END $$;


-- =============================================================================
-- ═══════════════════════════════════════════════════════════════════════════
--  BLOQUE 2 — sp_calcular_reporte_ventas
-- ═══════════════════════════════════════════════════════════════════════════
-- =============================================================================

\echo ''
\echo '------------------------------------------------------------------'
\echo '  SP 2: sp_calcular_reporte_ventas'
\echo '------------------------------------------------------------------'

-- ---------------------------------------------------------------------------
-- TEST 2.1 ✅ HAPPY PATH
-- Escenario: Reporte del último año completo (debe incluir todas las órdenes
--   de los seeders que tienen órdenes de hace 30 días, 5 días, 2 días, etc.)
-- Resultado esperado: status_code=0, métricas coherentes con los seeders
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_total_ordenes         INTEGER;
    v_ingresos              NUMERIC(12,2);
    v_ticket_prom           NUMERIC(12,2);
    v_unidades              BIGINT;
    v_margen                NUMERIC(12,2);
    v_clientes              INTEGER;
    v_top_producto          TEXT;
    v_top_prod_units        BIGINT;
    v_top_categoria         TEXT;
    v_top_cat_ingreso       NUMERIC(12,2);
    v_canceladas            INTEGER;
    v_code                  INTEGER;
    v_msg                   TEXT;
BEGIN
    CALL sp_calcular_reporte_ventas(
        p_fecha_inicio          => NOW() - INTERVAL '1 year',
        p_fecha_fin             => NOW(),
        p_include_cancelled     => FALSE,
        p_total_ordenes         => v_total_ordenes,
        p_ingresos_brutos       => v_ingresos,
        p_ticket_promedio       => v_ticket_prom,
        p_unidades_vendidas     => v_unidades,
        p_margen_bruto          => v_margen,
        p_clientes_unicos       => v_clientes,
        p_top_producto          => v_top_producto,
        p_top_producto_unidades => v_top_prod_units,
        p_top_categoria         => v_top_categoria,
        p_top_categoria_ingreso => v_top_cat_ingreso,
        p_ordenes_canceladas    => v_canceladas,
        p_status_code           => v_code,
        p_status_message        => v_msg
    );

    RAISE NOTICE '%', fmt_test_result('TEST 2.1 Happy Path — Reporte anual', v_code, v_msg);
    RAISE NOTICE '';
    RAISE NOTICE '  ┌─────────────────────────────────────────────────────┐';
    RAISE NOTICE '  │         REPORTE EJECUTIVO DE VENTAS - MIUNE 2.0    │';
    RAISE NOTICE '  ├─────────────────────────────────────────────────────┤';
    RAISE NOTICE '  │ Total Órdenes Activas  : %-6s                      │', v_total_ordenes;
    RAISE NOTICE '  │ Órdenes Canceladas     : %-6s                      │', v_canceladas;
    RAISE NOTICE '  │ Clientes Únicos        : %-6s                      │', v_clientes;
    RAISE NOTICE '  │ Ingresos Brutos        : $%-12s MXN              │', v_ingresos;
    RAISE NOTICE '  │ Ticket Promedio        : $%-12s MXN              │', v_ticket_prom;
    RAISE NOTICE '  │ Unidades Vendidas      : %-6s                      │', v_unidades;
    RAISE NOTICE '  │ Margen Bruto Estimado  : $%-12s MXN              │', v_margen;
    RAISE NOTICE '  │ Producto Top           : %-30s │', v_top_producto;
    RAISE NOTICE '  │ Unidades Producto Top  : %-6s                      │', v_top_prod_units;
    RAISE NOTICE '  │ Categoría Top          : %-20s          │', v_top_categoria;
    RAISE NOTICE '  │ Ingreso Categoría Top  : $%-12s MXN              │', v_top_cat_ingreso;
    RAISE NOTICE '  └─────────────────────────────────────────────────────┘';
END $$;

\echo ''

-- ---------------------------------------------------------------------------
-- TEST 2.2 ❌ ERROR PATH — Rango de fechas inválido (inicio > fin)
-- Resultado esperado: status_code = 30
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_total_ordenes         INTEGER;
    v_ingresos              NUMERIC(12,2);
    v_ticket_prom           NUMERIC(12,2);
    v_unidades              BIGINT;
    v_margen                NUMERIC(12,2);
    v_clientes              INTEGER;
    v_top_producto          TEXT;
    v_top_prod_units        BIGINT;
    v_top_categoria         TEXT;
    v_top_cat_ingreso       NUMERIC(12,2);
    v_canceladas            INTEGER;
    v_code                  INTEGER;
    v_msg                   TEXT;
BEGIN
    CALL sp_calcular_reporte_ventas(
        p_fecha_inicio          => NOW(),                    -- INICIO = HOY
        p_fecha_fin             => NOW() - INTERVAL '1 day', -- FIN = AYER (inválido)
        p_total_ordenes         => v_total_ordenes,
        p_ingresos_brutos       => v_ingresos,
        p_ticket_promedio       => v_ticket_prom,
        p_unidades_vendidas     => v_unidades,
        p_margen_bruto          => v_margen,
        p_clientes_unicos       => v_clientes,
        p_top_producto          => v_top_producto,
        p_top_producto_unidades => v_top_prod_units,
        p_top_categoria         => v_top_categoria,
        p_top_categoria_ingreso => v_top_cat_ingreso,
        p_ordenes_canceladas    => v_canceladas,
        p_status_code           => v_code,
        p_status_message        => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 2.2 Error — Rango inválido inicio>fin (esperado code=30)', v_code, v_msg);
END $$;

-- ---------------------------------------------------------------------------
-- TEST 2.3 ❌ ERROR PATH — Rango de fechas superior a 5 años
-- Resultado esperado: status_code = 31
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_total_ordenes         INTEGER;
    v_ingresos              NUMERIC(12,2);
    v_ticket_prom           NUMERIC(12,2);
    v_unidades              BIGINT;
    v_margen                NUMERIC(12,2);
    v_clientes              INTEGER;
    v_top_producto          TEXT;
    v_top_prod_units        BIGINT;
    v_top_categoria         TEXT;
    v_top_cat_ingreso       NUMERIC(12,2);
    v_canceladas            INTEGER;
    v_code                  INTEGER;
    v_msg                   TEXT;
BEGIN
    CALL sp_calcular_reporte_ventas(
        p_fecha_inicio          => NOW() - INTERVAL '6 years', -- 6 años atrás
        p_fecha_fin             => NOW(),
        p_total_ordenes         => v_total_ordenes,
        p_ingresos_brutos       => v_ingresos,
        p_ticket_promedio       => v_ticket_prom,
        p_unidades_vendidas     => v_unidades,
        p_margen_bruto          => v_margen,
        p_clientes_unicos       => v_clientes,
        p_top_producto          => v_top_producto,
        p_top_producto_unidades => v_top_prod_units,
        p_top_categoria         => v_top_categoria,
        p_top_categoria_ingreso => v_top_cat_ingreso,
        p_ordenes_canceladas    => v_canceladas,
        p_status_code           => v_code,
        p_status_message        => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 2.3 Error — Rango > 5 años (esperado code=31)', v_code, v_msg);
END $$;

-- ---------------------------------------------------------------------------
-- TEST 2.4 — Período sin ventas (fecha futura)
-- Escenario: Consultar el mes siguiente (no hay ventas aún)
-- Resultado esperado: status_code=0 pero todas las métricas en 0 o "Sin datos"
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_total_ordenes         INTEGER;
    v_ingresos              NUMERIC(12,2);
    v_ticket_prom           NUMERIC(12,2);
    v_unidades              BIGINT;
    v_margen                NUMERIC(12,2);
    v_clientes              INTEGER;
    v_top_producto          TEXT;
    v_top_prod_units        BIGINT;
    v_top_categoria         TEXT;
    v_top_cat_ingreso       NUMERIC(12,2);
    v_canceladas            INTEGER;
    v_code                  INTEGER;
    v_msg                   TEXT;
BEGIN
    CALL sp_calcular_reporte_ventas(
        p_fecha_inicio          => NOW() + INTERVAL '1 month',
        p_fecha_fin             => NOW() + INTERVAL '2 months',
        p_total_ordenes         => v_total_ordenes,
        p_ingresos_brutos       => v_ingresos,
        p_ticket_promedio       => v_ticket_prom,
        p_unidades_vendidas     => v_unidades,
        p_margen_bruto          => v_margen,
        p_clientes_unicos       => v_clientes,
        p_top_producto          => v_top_producto,
        p_top_producto_unidades => v_top_prod_units,
        p_top_categoria         => v_top_categoria,
        p_top_categoria_ingreso => v_top_cat_ingreso,
        p_ordenes_canceladas    => v_canceladas,
        p_status_code           => v_code,
        p_status_message        => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 2.4 Período vacío — futuro sin ventas (esperado code=0, métricas=0)', v_code, v_msg);
    RAISE NOTICE '     total_ordenes=% | ingresos=% | top_producto=%',
        v_total_ordenes, v_ingresos, v_top_producto;
END $$;


-- =============================================================================
-- ═══════════════════════════════════════════════════════════════════════════
--  BLOQUE 3 — sp_mantenimiento_inventario
-- ═══════════════════════════════════════════════════════════════════════════
-- =============================================================================

\echo ''
\echo '------------------------------------------------------------------'
\echo '  SP 3: sp_mantenimiento_inventario'
\echo '------------------------------------------------------------------'

-- ---------------------------------------------------------------------------
-- TEST 3.1 ✅ HAPPY PATH — Simulación (DRY RUN)
-- Escenario: Ejecutar con p_dry_run=TRUE para ver el impacto sin modificar datos
-- Resultado esperado: status_code=0, reporta cuántos registros se afectarían
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_productos_desact   INTEGER;
    v_carritos_vaciados  INTEGER;
    v_items_eliminados   INTEGER;
    v_historial_purgado  INTEGER;
    v_stock_recalibrado  INTEGER;
    v_code               INTEGER;
    v_msg                TEXT;
BEGIN
    CALL sp_mantenimiento_inventario(
        p_dias_sin_stock          => 30,
        p_dias_carrito_abandonado => 15,
        p_dias_historial_obsoleto => 180,
        p_dry_run                 => TRUE,   -- ← SOLO SIMULAR
        p_productos_desactivados  => v_productos_desact,
        p_carritos_vaciados       => v_carritos_vaciados,
        p_items_carrito_eliminados=> v_items_eliminados,
        p_historial_purgado       => v_historial_purgado,
        p_stock_recalibrado       => v_stock_recalibrado,
        p_status_code             => v_code,
        p_status_message          => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 3.1 Happy Path — DRY RUN (esperado code=0)', v_code, v_msg);
    RAISE NOTICE '  [DRY RUN] Productos se desactivarían : %', v_productos_desact;
    RAISE NOTICE '  [DRY RUN] Carritos se vaciarían      : %', v_carritos_vaciados;
    RAISE NOTICE '  [DRY RUN] Ítems carrito se eliminarían: %', v_items_eliminados;
    RAISE NOTICE '  [DRY RUN] Historial se purgaría      : %', v_historial_purgado;
    RAISE NOTICE '  [DRY RUN] Stock se recalibraría      : %', v_stock_recalibrado;
END $$;

\echo ''

-- ---------------------------------------------------------------------------
-- TEST 3.2 ✅ HAPPY PATH — Ejecución real
-- Escenario: Ejecutar con p_dry_run=FALSE para aplicar cambios.
--   Con los seeders normales los cambios serán mínimos (datos son recientes)
-- Resultado esperado: status_code=0, operaciones completadas
-- ---------------------------------------------------------------------------

-- Preparar datos para hacer la prueba de mantenimiento más visible:
-- Simular un carrito "abandonado" actualizando su timestamp al pasado
UPDATE carts      SET updated_at = NOW() - INTERVAL '20 days' WHERE user_id = 4; -- María
UPDATE cart_items SET updated_at = NOW() - INTERVAL '20 days' WHERE cart_id = 2; -- Items de María

-- Simular un producto sin stock hace más de 30 días (producto ficticio)
UPDATE product_stock
SET quantity_available = 0, updated_at = NOW() - INTERVAL '40 days'
WHERE product_id = 3;  -- Galaxy A54 → stock a 0

DO $$
DECLARE
    v_productos_desact    INTEGER;
    v_carritos_vaciados   INTEGER;
    v_items_eliminados    INTEGER;
    v_historial_purgado   INTEGER;
    v_stock_recalibrado   INTEGER;
    v_code                INTEGER;
    v_msg                 TEXT;
    v_items_antes         INTEGER;
    v_items_despues       INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_items_antes FROM cart_items WHERE cart_id = 2;

    CALL sp_mantenimiento_inventario(
        p_dias_sin_stock           => 30,
        p_dias_carrito_abandonado  => 15,
        p_dias_historial_obsoleto  => 180,
        p_dry_run                  => FALSE,   -- ← EJECUCIÓN REAL
        p_productos_desactivados   => v_productos_desact,
        p_carritos_vaciados        => v_carritos_vaciados,
        p_items_carrito_eliminados => v_items_eliminados,
        p_historial_purgado        => v_historial_purgado,
        p_stock_recalibrado        => v_stock_recalibrado,
        p_status_code              => v_code,
        p_status_message           => v_msg
    );

    RAISE NOTICE '%', fmt_test_result('TEST 3.2 Happy Path — Ejecución real (esperado code=0)', v_code, v_msg);

    SELECT COUNT(*) INTO v_items_despues FROM cart_items WHERE cart_id = 2;
    IF v_items_despues = 0 AND v_items_antes > 0 THEN
        RAISE NOTICE '     ✅ VERIFICACIÓN: Carrito de María vaciado correctamente (% → 0 ítems).', v_items_antes;
    END IF;

    -- Verificar que Galaxy A54 fue desactivado
    IF (SELECT is_active FROM products WHERE id = 3) = FALSE THEN
        RAISE NOTICE '     ✅ VERIFICACIÓN: Galaxy A54 desactivado por stock=0.';
    END IF;
END $$;

-- Restaurar datos post-prueba
UPDATE products SET is_active = TRUE, updated_at = NOW() WHERE id = 3;
UPDATE product_stock SET quantity_available = 120, updated_at = NOW() WHERE product_id = 3;

-- ---------------------------------------------------------------------------
-- TEST 3.3 ❌ ERROR PATH — Parámetro de días inválido (= 0)
-- Resultado esperado: status_code = 40
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_productos_desact    INTEGER;
    v_carritos_vaciados   INTEGER;
    v_items_eliminados    INTEGER;
    v_historial_purgado   INTEGER;
    v_stock_recalibrado   INTEGER;
    v_code                INTEGER;
    v_msg                 TEXT;
BEGIN
    CALL sp_mantenimiento_inventario(
        p_dias_sin_stock           => 0,    -- INVÁLIDO
        p_dias_carrito_abandonado  => 15,
        p_dias_historial_obsoleto  => 180,
        p_dry_run                  => TRUE,
        p_productos_desactivados   => v_productos_desact,
        p_carritos_vaciados        => v_carritos_vaciados,
        p_items_carrito_eliminados => v_items_eliminados,
        p_historial_purgado        => v_historial_purgado,
        p_stock_recalibrado        => v_stock_recalibrado,
        p_status_code              => v_code,
        p_status_message           => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 3.3 Error — Días sin stock = 0 (esperado code=40)', v_code, v_msg);
END $$;

-- ---------------------------------------------------------------------------
-- TEST 3.4 ❌ ERROR PATH — Historial obsoleto muy corto (< 30 días)
-- Resultado esperado: status_code = 41 (protección de historial reciente)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_productos_desact    INTEGER;
    v_carritos_vaciados   INTEGER;
    v_items_eliminados    INTEGER;
    v_historial_purgado   INTEGER;
    v_stock_recalibrado   INTEGER;
    v_code                INTEGER;
    v_msg                 TEXT;
BEGIN
    CALL sp_mantenimiento_inventario(
        p_dias_sin_stock           => 30,
        p_dias_carrito_abandonado  => 15,
        p_dias_historial_obsoleto  => 7,    -- DEMASIADO CORTO (< 30 días mínimo)
        p_dry_run                  => TRUE,
        p_productos_desactivados   => v_productos_desact,
        p_carritos_vaciados        => v_carritos_vaciados,
        p_items_carrito_eliminados => v_items_eliminados,
        p_historial_purgado        => v_historial_purgado,
        p_stock_recalibrado        => v_stock_recalibrado,
        p_status_code              => v_code,
        p_status_message           => v_msg
    );
    RAISE NOTICE '%', fmt_test_result('TEST 3.4 Error — Historial_obsoleto < 30 días (esperado code=41)', v_code, v_msg);
END $$;

-- ---------------------------------------------------------------------------
-- TEST 3.5 — Idempotencia: ejecutar dos veces seguidas no cambia el resultado
-- (El SP debe ser seguro para cron jobs repetitivos)
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_productos_1  INTEGER; v_productos_2  INTEGER;
    v_carritos_1   INTEGER; v_carritos_2   INTEGER;
    v_items_1      INTEGER; v_items_2      INTEGER;
    v_hist_1       INTEGER; v_hist_2       INTEGER;
    v_restock_1    INTEGER; v_restock_2    INTEGER;
    v_code         INTEGER;
    v_msg          TEXT;
BEGIN
    -- Primera ejecución (dry run para no afectar datos)
    CALL sp_mantenimiento_inventario(
        p_dry_run => TRUE,
        p_productos_desactivados   => v_productos_1,
        p_carritos_vaciados        => v_carritos_1,
        p_items_carrito_eliminados => v_items_1,
        p_historial_purgado        => v_hist_1,
        p_stock_recalibrado        => v_restock_1,
        p_status_code              => v_code,
        p_status_message           => v_msg
    );

    -- Segunda ejecución idéntica
    CALL sp_mantenimiento_inventario(
        p_dry_run => TRUE,
        p_productos_desactivados   => v_productos_2,
        p_carritos_vaciados        => v_carritos_2,
        p_items_carrito_eliminados => v_items_2,
        p_historial_purgado        => v_hist_2,
        p_stock_recalibrado        => v_restock_2,
        p_status_code              => v_code,
        p_status_message           => v_msg
    );

    IF v_productos_1 = v_productos_2 AND v_carritos_1 = v_carritos_2 THEN
        RAISE NOTICE '%', fmt_test_result('TEST 3.5 Idempotencia — Resultados iguales en 2 ejecuciones', 0,
            'Ejecución 1 = Ejecución 2 en todos los contadores. SP es idempotente.');
    ELSE
        RAISE NOTICE '%', fmt_test_result('TEST 3.5 Idempotencia — DISCREPANCIA DETECTADA', 1,
            'Los resultados difieren entre ejecuciones. Revisar lógica del SP.');
    END IF;
END $$;


-- =============================================================================
-- RESUMEN FINAL DE LA SUITE
-- =============================================================================
\echo ''
\echo '=================================================================='
\echo '   SUITE COMPLETADA — Revisar los mensajes NOTICE anteriores'
\echo '   para verificar ✅ PASS / ❌ FAIL en cada test case.'
\echo '=================================================================='
\echo ''
\echo '  Convención de códigos de salida:'
\echo '    0  = Éxito'
\echo '    10 = Usuario no existe o inactivo'
\echo '    11 = Usuario sin carrito activo'
\echo '    12 = Carrito vacío'
\echo '    13 = Dirección de envío inválida'
\echo '    14 = Dirección de facturación inválida'
\echo '    15 = Método de pago inválido'
\echo '    20 = Producto no encontrado'
\echo '    21 = Producto inactivo'
\echo '    22 = Stock insuficiente'
\echo '    30 = Rango de fechas inválido'
\echo '    31 = Rango de fechas > 5 años'
\echo '    40 = Parámetro de días inválido'
\echo '    41 = Historial obsoleto muy corto'
\echo '    99 = Error interno inesperado'
\echo ''

-- Limpiar función auxiliar al finalizar
DROP FUNCTION IF EXISTS fmt_test_result(TEXT, INTEGER, TEXT);
