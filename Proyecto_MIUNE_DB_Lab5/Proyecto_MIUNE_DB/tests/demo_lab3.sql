-- ╔═══════════════════════════════════════════════════════════════════════════╗
-- ║     MIUNE 2.0 — DEMO COMPLETO  ·  tests/demo_lab3.sql                   ║
-- ║  PostgreSQL 15  |  Lab 3 – Fase 1                                       ║
-- ╚═══════════════════════════════════════════════════════════════════════════╝
--
--  PRERREQUISITOS
--  ─────────────────────────────────────────────────────────────────────────
--  1. db/schema.sql             (esquema base)
--  2. db/seeders.sql            (datos de prueba)
--  3. db/functions/functions.sql
--  4. db/triggers/audit_system.sql
--  5. db/triggers/triggers.sql
--
--  EJECUCIÓN
--    psql -U postgres -d miune_db -f tests/demo_lab3.sql
-- ═══════════════════════════════════════════════════════════════════════════

\echo ''
\echo '══════════════════════════════════════════════════════════════'
\echo '   MIUNE 2.0 — DEMO LAB 3: Functions & Triggers'
\echo '══════════════════════════════════════════════════════════════'

-- Simular el contexto de la aplicación (usuario app + IP)
SET LOCAL app.current_user_id = '3';   -- Juan Pérez
SET LOCAL app.client_ip        = '192.168.1.42';

-- ═══════════════════════════════════════════════════════════════════════════
-- PARTE 1 — DEMO DE LAS 5 FUNCTIONS
-- ═══════════════════════════════════════════════════════════════════════════

\echo ''
\echo '──────────────────────────────────────────────────────────────'
\echo '  FN-01: fn_calcular_precio_efectivo'
\echo '──────────────────────────────────────────────────────────────'

-- Caso 1: Con sale_price válido → retorna sale_price
SELECT
    'Con sale_price válido'         AS escenario,
    fn_calcular_precio_efectivo(1000.00, 850.00) AS precio_efectivo;
-- Esperado: 850.00

-- Caso 2: Sin sale_price → retorna base_price
SELECT
    'Sin sale_price (NULL)'         AS escenario,
    fn_calcular_precio_efectivo(1000.00, NULL) AS precio_efectivo;
-- Esperado: 1000.00

-- Caso 3: sale_price mayor que base_price → ignora sale_price (protección)
SELECT
    'sale_price > base_price (inválido)' AS escenario,
    fn_calcular_precio_efectivo(1000.00, 1200.00) AS precio_efectivo;
-- Esperado: 1000.00

-- Caso 4: Uso directo en SELECT sobre la tabla products
SELECT
    sku,
    name,
    base_price,
    sale_price,
    fn_calcular_precio_efectivo(base_price, sale_price) AS precio_vigente,
    CASE
        WHEN sale_price IS NOT NULL AND sale_price < base_price
        THEN ROUND((base_price - sale_price) / base_price * 100, 1) || '%'
        ELSE 'Sin descuento'
    END AS descuento_aplicado
FROM products
WHERE is_active = TRUE
ORDER BY precio_vigente DESC;

-- Caso 5: ERROR ESPERADO — base_price negativo
DO $$
BEGIN
    PERFORM fn_calcular_precio_efectivo(-100.00, NULL);
    RAISE NOTICE '  ❌ No debería llegar aquí';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE '  ✅ Error esperado capturado: %', SQLERRM;
END $$;

\echo ''
\echo '──────────────────────────────────────────────────────────────'
\echo '  FN-02: fn_calcular_total_carrito'
\echo '──────────────────────────────────────────────────────────────'

-- Carrito 1 (Juan Pérez): iPhone 15 Pro × 1 + Sony WH × 1
SELECT
    'Carrito de Juan (cart_id=1)' AS carrito,
    subtotal,
    iva_16pct,
    total,
    lineas,
    unidades_total
FROM fn_calcular_total_carrito(1);

-- Carrito 2 (María López): Galaxy S24 Ultra × 1 + Set Tefal × 2
SELECT
    'Carrito de María (cart_id=2)' AS carrito,
    subtotal,
    iva_16pct,
    total,
    lineas,
    unidades_total
FROM fn_calcular_total_carrito(2);

-- Carrito inexistente → fila de ceros (sin error)
SELECT
    'Carrito inexistente (cart_id=9999)' AS carrito,
    subtotal,
    iva_16pct,
    total,
    lineas,
    unidades_total
FROM fn_calcular_total_carrito(9999);

-- NULL como parámetro → fila de ceros (NULL propagation)
SELECT
    'cart_id = NULL'                     AS carrito,
    subtotal,
    iva_16pct,
    total,
    lineas,
    unidades_total
FROM fn_calcular_total_carrito(NULL);

\echo ''
\echo '──────────────────────────────────────────────────────────────'
\echo '  FN-03: fn_validar_formato_email'
\echo '──────────────────────────────────────────────────────────────'

SELECT email_input, fn_validar_formato_email(email_input) AS email_validado
FROM (VALUES
    ('Usuario@EJEMPLO.COM'),          -- válido → normalizado a minúsculas
    ('juan.perez+tag@correo.mx'),     -- válido con + y etiqueta
    ('sin.arroba.com'),               -- inválido → NULL
    ('@sin-local.com'),               -- inválido → NULL
    ('a@b.c'),                        -- muy corto → NULL
    ('email@dominio.toolongtld1234'), -- TLD largo → válido (> 2 chars)
    (NULL)                            -- NULL → NULL (propagation)
) AS t(email_input);

-- Validar emails de usuarios existentes en la BD
SELECT
    email                                   AS email_en_bd,
    fn_validar_formato_email(email)         AS email_valido,
    (fn_validar_formato_email(email) IS NOT NULL) AS formato_correcto
FROM users
ORDER BY id;

\echo ''
\echo '──────────────────────────────────────────────────────────────'
\echo '  FN-04: fn_resumen_ordenes_usuario'
\echo '──────────────────────────────────────────────────────────────'

-- Historial completo de Juan Pérez (user_id=3) — todas las órdenes
\echo '  → Todas las órdenes de Juan Pérez (user_id=3):'
SELECT
    orden_id,
    TO_CHAR(fecha_orden, 'DD/MM/YYYY') AS fecha,
    estado,
    num_productos,
    total_unidades,
    TO_CHAR(total_orden, '$999,999.00') AS total,
    metodo_pago,
    estado_pago,
    tiene_factura,
    dias_desde_orden || ' días' AS antiguedad
FROM fn_resumen_ordenes_usuario(3, FALSE)
ORDER BY fecha_orden DESC;

-- Solo órdenes activas de María López (user_id=4) — excluye canceladas
\echo '  → Solo órdenes activas de María López (user_id=4):'
SELECT
    orden_id,
    estado,
    TO_CHAR(total_orden, '$999,999.00') AS total,
    metodo_pago,
    tiene_factura
FROM fn_resumen_ordenes_usuario(4, TRUE);

-- Usuario sin órdenes → retorna 0 filas sin error
\echo '  → Usuario sin órdenes (user_id=7 - Soporte):'
SELECT COUNT(*) AS total_ordenes
FROM fn_resumen_ordenes_usuario(7, FALSE);
-- Esperado: 0

\echo ''
\echo '──────────────────────────────────────────────────────────────'
\echo '  FN-05: fn_top_productos_vendidos'
\echo '──────────────────────────────────────────────────────────────'

-- Top 5 productos del último año
\echo '  → Top 5 productos más vendidos (último año):'
SELECT
    ranking,
    producto_nombre,
    sku,
    categoria,
    marca,
    unidades_vendidas,
    TO_CHAR(ingreso_total,    '$999,999.00') AS ingreso,
    TO_CHAR(margen_estimado,  '$999,999.00') AS margen,
    pct_del_total || '%'                     AS participacion
FROM fn_top_productos_vendidos(
    NOW() - INTERVAL '1 year',
    NOW(),
    5
);

-- Top 3 del mes actual (puede retornar menos si hay pocos datos)
\echo '  → Top 3 del mes actual:'
SELECT ranking, producto_nombre, unidades_vendidas, ingreso_total
FROM fn_top_productos_vendidos(DEFAULT, DEFAULT, 3);

-- ERROR ESPERADO: rango inválido
DO $$
BEGIN
    PERFORM * FROM fn_top_productos_vendidos(NOW(), NOW() - INTERVAL '1 day', 5);
    RAISE NOTICE '  ❌ No debería llegar aquí';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE '  ✅ Error de rango inválido capturado correctamente: %', SQLERRM;
END $$;


-- ═══════════════════════════════════════════════════════════════════════════
-- PARTE 2 — DEMO DE TRIGGERS DE AUDITORÍA
-- ═══════════════════════════════════════════════════════════════════════════

\echo ''
\echo '══════════════════════════════════════════════════════════════'
\echo '  DEMO TRIGGERS DE AUDITORÍA (trg_audit_*)'
\echo '══════════════════════════════════════════════════════════════'

-- Limpiar el audit log para ver solo los eventos de este demo
-- (en producción NUNCA borrar el audit log)
TRUNCATE miune_audit_log RESTART IDENTITY;

-- ── TRG-A1: Auditoría en products ─────────────────────────────────────────
\echo ''
\echo '  → TRG-A1: Modificar precio del iPhone (dispara audit en products)'

-- Configurar contexto de app (usuario admin modificando precio)
SET LOCAL app.current_user_id = '2';
SET LOCAL app.client_ip        = '10.0.0.5';

-- UPDATE que dispara trg_audit_products
UPDATE products
SET
    sale_price = 23999.00,
    updated_at = NOW()
WHERE sku = 'APPL-IP15P-256-BLK';
-- Esperado: trg_audit_products se dispara → INSERT en miune_audit_log

-- Verificar registro de auditoría
SELECT
    id,
    tabla_nombre,
    accion,
    registro_id,
    usuario_db,
    columnas_mod,
    (valores_antes->>'sale_price')  AS precio_antes,
    (valores_despues->>'sale_price') AS precio_despues,
    creado_en::TIME AS hora
FROM miune_audit_log
WHERE tabla_nombre = 'products'
ORDER BY id DESC LIMIT 1;

-- ── TRG-A2: Auditoría en orders ───────────────────────────────────────────
\echo ''
\echo '  → TRG-A2: Cambiar estado de orden (dispara audit en orders)'

UPDATE orders
SET status = 'processing', updated_at = NOW()
WHERE id = 3 AND status = 'confirmed';

SELECT
    id,
    tabla_nombre,
    accion,
    registro_id,
    columnas_mod,
    (valores_antes->>'status')   AS estado_antes,
    (valores_despues->>'status') AS estado_despues,
    creado_en::TIME              AS hora
FROM miune_audit_log
WHERE tabla_nombre = 'orders'
ORDER BY id DESC LIMIT 1;

-- ── TRG-A3: Auditoría en users ─────────────────────────────────────────────
\echo ''
\echo '  → TRG-A3: Desactivar usuario (dispara audit en users)'

UPDATE users
SET is_active = FALSE, updated_at = NOW()
WHERE id = 7;  -- Soporte se va de vacaciones

SELECT
    tabla_nombre,
    accion,
    registro_id,
    columnas_mod,
    (valores_antes->>'is_active')   AS activo_antes,
    (valores_despues->>'is_active') AS activo_despues
FROM miune_audit_log
WHERE tabla_nombre = 'users'
ORDER BY id DESC LIMIT 1;

-- Restaurar
UPDATE users SET is_active = TRUE WHERE id = 7;

-- ── TRG-A4: Auditoría en product_stock ────────────────────────────────────
\echo ''
\echo '  → TRG-A4: Reposición de stock (dispara audit en product_stock)'

UPDATE product_stock
SET quantity_available = quantity_available + 50, updated_at = NOW()
WHERE product_id = 3;  -- Reposición de Galaxy A54

SELECT
    tabla_nombre,
    accion,
    columnas_mod,
    (valores_antes->>'quantity_available')   AS stock_antes,
    (valores_despues->>'quantity_available') AS stock_despues
FROM miune_audit_log
WHERE tabla_nombre = 'product_stock'
ORDER BY id DESC LIMIT 1;

-- ── TRG-A5: Auditoría en payments ─────────────────────────────────────────
\echo ''
\echo '  → TRG-A5: Confirmar pago (dispara audit en payments)'

UPDATE payments
SET
    status    = 'captured',
    paid_at   = NOW(),
    updated_at = NOW()
WHERE order_id = 3 AND status = 'authorized';

SELECT
    tabla_nombre,
    accion,
    columnas_mod,
    (valores_antes->>'status')   AS pago_antes,
    (valores_despues->>'status') AS pago_despues,
    (valores_despues->>'paid_at') AS pagado_en
FROM miune_audit_log
WHERE tabla_nombre = 'payments'
ORDER BY id DESC LIMIT 1;

-- ── Resumen del audit log ──────────────────────────────────────────────────
\echo ''
\echo '  → RESUMEN: Todos los eventos de auditoría de este demo'
SELECT
    id,
    tabla_nombre,
    accion,
    registro_id,
    usuario_db,
    array_to_string(columnas_mod, ', ')  AS columnas_cambiadas,
    creado_en::TIME                      AS hora
FROM miune_audit_log
ORDER BY id;


-- ═══════════════════════════════════════════════════════════════════════════
-- PARTE 3 — DEMO DE TRIGGERS DE VALIDACIÓN (BEFORE)
-- ═══════════════════════════════════════════════════════════════════════════

\echo ''
\echo '══════════════════════════════════════════════════════════════'
\echo '  DEMO TRIGGERS DE VALIDACIÓN (TRG-V1 y TRG-V2)'
\echo '══════════════════════════════════════════════════════════════'

-- ── TRG-V1: fn_validar_precio_producto ────────────────────────────────────

\echo ''
\echo '  → TRG-V1 CASO 1: ✅ UPDATE de precio válido (dentro del 50%)'
UPDATE products
SET base_price = 26000.00, updated_at = NOW()
WHERE sku = 'APPL-IP15P-256-BLK';
-- Esperado: ✅ Éxito — variación ~6%, dentro del límite

SELECT sku, base_price, sale_price FROM products WHERE sku = 'APPL-IP15P-256-BLK';

-- Restaurar precio
UPDATE products SET base_price = 25999.00 WHERE sku = 'APPL-IP15P-256-BLK';

\echo ''
\echo '  → TRG-V1 CASO 2: ⚠ UPDATE de precio con variación > 50% (WARNING + desactiva is_featured)'
UPDATE products
SET base_price = 45000.00, updated_at = NOW()  -- Sube de $24k a $45k (+87%)
WHERE sku = 'SAMS-GS24U-512-CRM';
-- Esperado: ⚠ WARNING en log de PostgreSQL, is_featured=FALSE auto-asignado

SELECT sku, base_price, is_featured FROM products WHERE sku = 'SAMS-GS24U-512-CRM';
-- Esperado: is_featured = FALSE (automodificado por el trigger)

-- Restaurar
UPDATE products SET base_price = 23499.00, is_featured = TRUE WHERE sku = 'SAMS-GS24U-512-CRM';

\echo ''
\echo '  → TRG-V1 CASO 3: ❌ ERROR — sale_price > base_price (RECHAZADO)'
DO $$
BEGIN
    UPDATE products
    SET sale_price = 99999.00  -- Imposible: sale > base
    WHERE sku = 'APPL-MBPRO-M3-512';
    RAISE NOTICE '  ❌ No debería llegar aquí';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE '  ✅ Error capturado [P-2]: %', SQLERRM;
END $$;

\echo ''
\echo '  → TRG-V1 CASO 4: ❌ ERROR — Vender a pérdida base_price < cost_price (RECHAZADO)'
DO $$
BEGIN
    UPDATE products
    SET base_price = 100.00  -- cost_price del MacBook es 33000
    WHERE sku = 'APPL-MBPRO-M3-512';
    RAISE NOTICE '  ❌ No debería llegar aquí';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE '  ✅ Error capturado [P-1]: %', SQLERRM;
END $$;

\echo ''
\echo '  → TRG-V1 CASO 5: ✅ INSERT de nuevo producto — slug autogenerado'
INSERT INTO products (
    category_id, brand_id, sku, name, slug,
    base_price, cost_price, is_active
)
VALUES (
    4, 2,
    'SAMS-FOLD5-512-BLK',
    'Samsung Galaxy Z Fold5 512GB Negro',
    '',                 -- slug vacío → trigger autogenera
    32999.00, 22000.00, TRUE
);

SELECT sku, name, slug
FROM products WHERE sku = 'SAMS-FOLD5-512-BLK';
-- Esperado: slug = 'samsung-galaxy-z-fold5-512gb-negro'

-- Insertar stock para el nuevo producto
INSERT INTO product_stock (product_id, quantity_available)
SELECT id, 15 FROM products WHERE sku = 'SAMS-FOLD5-512-BLK';

-- ── TRG-V2: fn_validar_stock_operacion ────────────────────────────────────

\echo ''
\echo '  → TRG-V2 CASO 1: ✅ Reducción de stock válida'
UPDATE product_stock
SET quantity_available = quantity_available - 5
WHERE product_id = (SELECT id FROM products WHERE sku = 'SONY-WH1000M5-BLK');
-- Esperado: ✅ Éxito — 60 - 5 = 55 (dentro de rango)

SELECT ps.quantity_available, ps.quantity_reserved, p.name
FROM product_stock ps JOIN products p ON p.id = ps.product_id
WHERE p.sku = 'SONY-WH1000M5-BLK';

\echo ''
\echo '  → TRG-V2 CASO 2: ⚠ Cruce de umbral low_stock_threshold (NOTICE en log)'
-- Galaxy A54: umbral = 20, stock actual ~170 (seeders + reposición del demo)
-- Bajar a 18 cruza el umbral de 20 → NOTICE
UPDATE product_stock
SET quantity_available = 18
WHERE product_id = (SELECT id FROM products WHERE sku = 'SAMS-GA54-128-PRP');
-- Esperado: NOTICE de bajo stock visible en psql

\echo ''
\echo '  → TRG-V2 CASO 3: ❌ ERROR — Intentar stock negativo (RECHAZADO)'
DO $$
BEGIN
    UPDATE product_stock
    SET quantity_available = -1
    WHERE product_id = (SELECT id FROM products WHERE sku = 'SAMS-GS24U-512-CRM');
    RAISE NOTICE '  ❌ No debería llegar aquí';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE '  ✅ Error capturado [S-1]: %', SQLERRM;
END $$;

\echo ''
\echo '  → TRG-V2 CASO 4: ❌ ERROR — reserved > available (RECHAZADO)'
DO $$
BEGIN
    UPDATE product_stock
    SET quantity_reserved = 9999   -- Imposible: reservado > disponible
    WHERE product_id = (SELECT id FROM products WHERE sku = 'APPL-IP15P-256-BLK');
    RAISE NOTICE '  ❌ No debería llegar aquí';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE '  ✅ Error capturado [S-2]: %', SQLERRM;
END $$;

\echo ''
\echo '  → TRG-V2 CASO 5: ⚠ Reducción masiva > 100 unidades (WARNING en log)'
-- Camisa Zara tiene 200 unidades, bajar a 80 = reducción de 120 (> 100)
UPDATE product_stock
SET quantity_available = 80
WHERE product_id = (SELECT id FROM products WHERE sku = 'ZARA-CMSX-BLU-M');
-- Esperado: ⚠ WARNING visible en psql, operación sí se completa

SELECT quantity_available
FROM product_stock
WHERE product_id = (SELECT id FROM products WHERE sku = 'ZARA-CMSX-BLU-M');


-- ═══════════════════════════════════════════════════════════════════════════
-- PARTE 4 — CONSULTAS FORENSES EN miune_audit_log
-- ═══════════════════════════════════════════════════════════════════════════

\echo ''
\echo '══════════════════════════════════════════════════════════════'
\echo '  CONSULTAS FORENSES DE AUDITORÍA'
\echo '══════════════════════════════════════════════════════════════'

-- QRY-F1: ¿Qué columnas cambió un admin en los últimos 30 min?
\echo ''
\echo '  → QRY-F1: Cambios por admin en los últimos 30 minutos'
SELECT
    id,
    tabla_nombre,
    accion,
    registro_id,
    array_to_string(columnas_mod, ', ')  AS columnas_cambiadas,
    creado_en::TIME                      AS hora
FROM miune_audit_log
WHERE usuario_app = 2          -- admin (user_id=2)
  AND creado_en >= NOW() - INTERVAL '30 minutes'
ORDER BY creado_en DESC;

-- QRY-F2: Historial completo de un producto específico
\echo ''
\echo '  → QRY-F2: Historial de cambios del iPhone 15 Pro'
SELECT
    al.id,
    al.accion,
    (al.valores_antes->>'base_price')    AS precio_antes,
    (al.valores_despues->>'base_price')  AS precio_despues,
    (al.valores_antes->>'is_active')     AS activo_antes,
    (al.valores_despues->>'is_active')   AS activo_despues,
    al.columnas_mod,
    al.creado_en::TIME                   AS hora
FROM miune_audit_log al
JOIN products p ON p.id::TEXT = al.registro_id
WHERE al.tabla_nombre = 'products'
  AND p.sku           = 'APPL-IP15P-256-BLK'
ORDER BY al.id;

-- QRY-F3: Resumen de actividad por tabla en el demo
\echo ''
\echo '  → QRY-F3: Resumen de eventos por tabla'
SELECT
    tabla_nombre,
    accion,
    COUNT(*)  AS num_eventos
FROM miune_audit_log
GROUP BY tabla_nombre, accion
ORDER BY tabla_nombre, accion;

-- QRY-F4: Buscar en JSONB — productos cuyo precio cambió
\echo ''
\echo '  → QRY-F4: Búsqueda JSONB — todos los cambios de base_price'
SELECT
    id,
    tabla_nombre,
    registro_id,
    (valores_antes->>'base_price')   AS precio_antes,
    (valores_despues->>'base_price') AS precio_despues,
    creado_en::TIME                  AS hora
FROM miune_audit_log
WHERE tabla_nombre = 'products'
  AND accion       = 'UPDATE'
  AND columnas_mod @> ARRAY['base_price']
ORDER BY id;

-- QRY-F5: ¿Quién tocó la tabla de pagos?
\echo ''
\echo '  → QRY-F5: Actividad en tabla payments'
SELECT
    id,
    accion,
    registro_id,
    usuario_db,
    usuario_app,
    (valores_antes->>'status')   AS estado_antes,
    (valores_despues->>'status') AS estado_despues,
    creado_en::TIME              AS hora
FROM miune_audit_log
WHERE tabla_nombre = 'payments'
ORDER BY id;

-- ───────────────────────────────────────────────────────────────────────────
-- Limpieza del producto de demo (no forma parte del esquema base)
DELETE FROM product_stock WHERE product_id = (SELECT id FROM products WHERE sku = 'SAMS-FOLD5-512-BLK');
DELETE FROM products WHERE sku = 'SAMS-FOLD5-512-BLK';

\echo ''
\echo '══════════════════════════════════════════════════════════════'
\echo '  DEMO LAB 3 COMPLETADO — Revisar mensajes NOTICE/WARNING'
\echo '  en la salida de psql para validar los triggers de validación'
\echo '══════════════════════════════════════════════════════════════'
\echo ''
