-- =============================================================================
--  PROYECTO MIUNE 2.0 — SEEDERS DE PRUEBA (DML)
--  Propósito : Datos coherentes para validar relaciones y lógica de negocio
--  Ejecutar  : psql -d miune_db -f seeders.sql
--  Orden     : Respeta dependencias FK (bottom-up)
-- =============================================================================

BEGIN;

-- ---------------------------------------------------------------------------
-- 1. ROLES
-- ---------------------------------------------------------------------------
INSERT INTO roles (name, description, is_active) VALUES
    ('super_admin',  'Acceso total al sistema, incluyendo configuración y seguridad.', TRUE),
    ('admin',        'Gestión de catálogo, órdenes y usuarios. Sin acceso a configuración crítica.', TRUE),
    ('customer',     'Usuario final del storefront. Puede comprar y gestionar su perfil.', TRUE),
    ('vendor',       'Proveedor que gestiona sus propios productos y ve sus ventas.', TRUE),
    ('support',      'Agente de atención al cliente. Puede ver órdenes y gestionar devoluciones.', TRUE);

-- ---------------------------------------------------------------------------
-- 2. USERS
-- ---------------------------------------------------------------------------
-- Contraseñas hasheadas con bcrypt $2b$12$ (en producción usar argon2id)
INSERT INTO users (role_id, email, password_hash, is_active, email_verified_at) VALUES
    (1, 'superadmin@miune.mx',  '$2b$12$hashed_superadmin_pw', TRUE, NOW() - INTERVAL '365 days'),
    (2, 'admin@miune.mx',       '$2b$12$hashed_admin_pw',      TRUE, NOW() - INTERVAL '180 days'),
    (3, 'juan.perez@email.com', '$2b$12$hashed_juan_pw',       TRUE, NOW() - INTERVAL '30 days'),
    (3, 'maria.lopez@email.com','$2b$12$hashed_maria_pw',      TRUE, NOW() - INTERVAL '15 days'),
    (3, 'carlos.ruiz@email.com','$2b$12$hashed_carlos_pw',     TRUE, NOW() - INTERVAL '5 days'),
    (4, 'vendor@techshop.mx',   '$2b$12$hashed_vendor_pw',     TRUE, NOW() - INTERVAL '90 days'),
    (5, 'soporte@miune.mx',     '$2b$12$hashed_support_pw',    TRUE, NOW() - INTERVAL '60 days');

-- ---------------------------------------------------------------------------
-- 3. USER_PROFILES
-- ---------------------------------------------------------------------------
INSERT INTO user_profiles (user_id, first_name, last_name, phone, date_of_birth, gender) VALUES
    (1, 'Sistema',   'Admin',    '+525500000001', '1985-01-01', 'prefer_not_to_say'),
    (2, 'Roberto',   'Herrera',  '+525512345678', '1990-03-15', 'male'),
    (3, 'Juan',      'Pérez',    '+525598765432', '1995-07-22', 'male'),
    (4, 'María',     'López',    '+525511112222', '1992-11-08', 'female'),
    (5, 'Carlos',    'Ruiz',     '+525533334444', '1988-04-17', 'male'),
    (6, 'TechShop',  'Vendor',   '+525555550000', '1980-06-01', 'prefer_not_to_say'),
    (7, 'Laura',     'Soporte',  '+525566667777', '1993-09-25', 'female');

-- ---------------------------------------------------------------------------
-- 4. ADDRESSES
-- ---------------------------------------------------------------------------
INSERT INTO addresses (user_id, address_type, alias, recipient_name, street_line1, street_line2, city, state_province, postal_code, country_code, is_default) VALUES
    (3, 'both',     'Casa',     'Juan Pérez',    'Av. Insurgentes Sur 1234', 'Depto 5B',   'Ciudad de México', 'CDMX',         '03100', 'MX', TRUE),
    (3, 'shipping', 'Trabajo',  'Juan Pérez',    'Calle Reforma 456',        'Piso 3',     'Ciudad de México', 'CDMX',         '06600', 'MX', FALSE),
    (4, 'both',     'Casa',     'María López',   'Blvd. Adolfo López 789',  'Col. Centro','Guadalajara',      'Jalisco',      '44100', 'MX', TRUE),
    (5, 'both',     'Casa',     'Carlos Ruiz',   'Calle Morelos 321',        NULL,         'Monterrey',        'Nuevo León',   '64000', 'MX', TRUE),
    (5, 'billing',  'Oficina',  'Carlos Ruiz',   'Av. Eugenio Garza 888',   'Local 12',   'San Pedro Garza',  'Nuevo León',   '66220', 'MX', FALSE);

-- ---------------------------------------------------------------------------
-- 5. CATEGORIES (Jerárquicas)
-- ---------------------------------------------------------------------------
-- Nivel 0: Raíces
INSERT INTO categories (parent_id, name, slug, description, sort_order) VALUES
    (NULL, 'Electrónica',    'electronica',    'Dispositivos y accesorios electrónicos de consumo.', 1),
    (NULL, 'Moda',           'moda',           'Ropa, calzado y accesorios de moda.',                2),
    (NULL, 'Hogar',          'hogar',          'Artículos para el hogar, cocina y decoración.',      3);

-- Nivel 1: Subcategorías
INSERT INTO categories (parent_id, name, slug, description, sort_order) VALUES
    (1, 'Smartphones',   'electronica/smartphones',  'Teléfonos inteligentes de todas las marcas.',     1),
    (1, 'Laptops',       'electronica/laptops',      'Computadoras portátiles para trabajo y gaming.',   2),
    (1, 'Audio',         'electronica/audio',        'Audífonos, bocinas y equipos de sonido.',          3),
    (2, 'Ropa Hombre',   'moda/ropa-hombre',         'Colección masculina: camisas, pantalones, etc.',  1),
    (2, 'Ropa Mujer',    'moda/ropa-mujer',          'Colección femenina: vestidos, blusas, etc.',       2),
    (3, 'Cocina',        'hogar/cocina',             'Utensilios y electrodomésticos de cocina.',        1);

-- ---------------------------------------------------------------------------
-- 6. BRANDS
-- ---------------------------------------------------------------------------
INSERT INTO brands (name, slug, logo_url, website_url, is_active) VALUES
    ('Apple',      'apple',      'https://cdn.miune.mx/brands/apple.png',      'https://apple.com',      TRUE),
    ('Samsung',    'samsung',    'https://cdn.miune.mx/brands/samsung.png',    'https://samsung.com',    TRUE),
    ('Sony',       'sony',       'https://cdn.miune.mx/brands/sony.png',       'https://sony.com',       TRUE),
    ('Lenovo',     'lenovo',     'https://cdn.miune.mx/brands/lenovo.png',     'https://lenovo.com',     TRUE),
    ('Zara',       'zara',       'https://cdn.miune.mx/brands/zara.png',       'https://zara.com',       TRUE),
    ('Tefal',      'tefal',      'https://cdn.miune.mx/brands/tefal.png',      'https://tefal.com',      TRUE);

-- ---------------------------------------------------------------------------
-- 7. PRODUCTS
-- ---------------------------------------------------------------------------
INSERT INTO products (category_id, brand_id, sku, name, slug, short_desc, base_price, sale_price, cost_price, weight_kg, is_active, is_featured) VALUES
    -- Smartphones
    (4, 1, 'APPL-IP15P-256-BLK', 'iPhone 15 Pro 256GB Negro Titanio',
     'apple-iphone-15-pro-256gb-negro-titanio',
     'El iPhone más avanzado con chip A17 Pro y sistema de cámara profesional.',
     25999.00, 24499.00, 18500.00, 0.187, TRUE, TRUE),

    (4, 2, 'SAMS-GS24U-512-CRM', 'Samsung Galaxy S24 Ultra 512GB Crema',
     'samsung-galaxy-s24-ultra-512gb-crema',
     'El smartphone más poderoso de Samsung con S Pen integrado.',
     23499.00, NULL, 16800.00, 0.232, TRUE, TRUE),

    (4, 2, 'SAMS-GA54-128-PRP', 'Samsung Galaxy A54 128GB Violeta',
     'samsung-galaxy-a54-128gb-violeta',
     'El equilibrio perfecto entre desempeño y precio en la familia Galaxy.',
     8499.00, 7999.00, 5200.00, 0.202, TRUE, FALSE),

    -- Laptops
    (5, 1, 'APPL-MBPRO-M3-512', 'MacBook Pro 14" M3 Pro 512GB',
     'apple-macbook-pro-14-m3-pro-512gb',
     'Potencia profesional con el chip M3 Pro y pantalla Liquid Retina XDR.',
     45999.00, NULL, 33000.00, 1.610, TRUE, TRUE),

    (5, 4, 'LNVO-TP14S-I7-16', 'Lenovo ThinkPad X14s Intel Core i7 16GB',
     'lenovo-thinkpad-x14s-i7-16gb',
     'Laptop empresarial ultradelgada con seguridad de nivel militar.',
     28500.00, 26999.00, 20000.00, 1.120, TRUE, FALSE),

    -- Audio
    (6, 3, 'SONY-WH1000M5-BLK', 'Sony WH-1000XM5 Audífonos Noise Cancelling',
     'sony-wh1000xm5-negro',
     'La cancelación de ruido más avanzada de la industria con 30h de batería.',
     7999.00, 6999.00, 4500.00, 0.250, TRUE, TRUE),

    -- Ropa
    (7, 5, 'ZARA-CMSX-BLU-M', 'Camisa Oxford Slim Fit Azul Talla M',
     'zara-camisa-oxford-slim-fit-azul-m',
     'Camisa elegante en tela Oxford 100% algodón.',
     899.00, NULL, 320.00, 0.300, TRUE, FALSE),

    -- Cocina
    (9, 6, 'TEFL-SET10P-BNDR', 'Set 10 Piezas Tefal Ingenio Unlimited',
     'tefal-ingenio-unlimited-set-10-piezas',
     'Juego de ollas y sartenes con recubrimiento antiadherente duradero.',
     4299.00, 3799.00, 2100.00, 3.500, TRUE, FALSE);

-- ---------------------------------------------------------------------------
-- 8. PRODUCT_STOCK
-- ---------------------------------------------------------------------------
INSERT INTO product_stock (product_id, quantity_available, quantity_reserved, low_stock_threshold, allow_backorder) VALUES
    (1, 45,  5,  10, FALSE),   -- iPhone 15 Pro
    (2, 22,  3,   5, FALSE),   -- Galaxy S24 Ultra
    (3, 120, 8,  20, FALSE),   -- Galaxy A54
    (4, 10,  2,   5, FALSE),   -- MacBook Pro
    (5, 35,  0,  10, FALSE),   -- ThinkPad X14s
    (6, 60,  5,  15, FALSE),   -- Sony WH-1000XM5
    (7, 200, 12, 30, TRUE),    -- Camisa Zara
    (8, 30,  2,  10, FALSE);   -- Set Tefal

-- ---------------------------------------------------------------------------
-- 9. PAYMENT_METHODS
-- ---------------------------------------------------------------------------
INSERT INTO payment_methods (name, provider, is_active) VALUES
    ('Tarjeta de Crédito / Débito', 'Stripe',    TRUE),
    ('PayPal',                       'PayPal',    TRUE),
    ('OXXO Pay',                     'Conekta',   TRUE),
    ('Transferencia SPEI',           'Banxico',   TRUE),
    ('Mercado Pago',                 'MercadoPago', TRUE);

-- ---------------------------------------------------------------------------
-- 10. CARTS
-- ---------------------------------------------------------------------------
INSERT INTO carts (user_id, coupon_code) VALUES
    (3, NULL),       -- Juan tiene un carrito vacío
    (4, 'MIUNE10'),  -- María tiene cupón aplicado
    (5, NULL);       -- Carlos con carrito

-- ---------------------------------------------------------------------------
-- 11. CART_ITEMS
-- ---------------------------------------------------------------------------
INSERT INTO cart_items (cart_id, product_id, quantity) VALUES
    -- Carrito de Juan (cart_id = 1)
    (1, 1, 1),   -- iPhone 15 Pro × 1
    (1, 6, 1),   -- Sony WH × 1
    -- Carrito de María (cart_id = 2)
    (2, 2, 1),   -- Galaxy S24 Ultra × 1
    (2, 8, 2),   -- Set Tefal × 2
    -- Carrito de Carlos (cart_id = 3)
    (3, 4, 1),   -- MacBook Pro × 1
    (3, 7, 3);   -- Camisa Zara × 3

-- ---------------------------------------------------------------------------
-- 12. ORDERS (con snapshot de precios)
-- ---------------------------------------------------------------------------
INSERT INTO orders (user_id, shipping_address_id, billing_address_id, status,
                    subtotal, discount_amount, tax_amount, shipping_cost, total_amount,
                    coupon_code, ordered_at) VALUES
    -- Orden 1: Juan compró iPhone
    (3, 1, 1, 'delivered',
     24499.00, 0.00, 3919.84, 0.00, 28418.84,
     NULL, NOW() - INTERVAL '30 days'),

    -- Orden 2: María compró Galaxy + auriculares con descuento
    (4, 3, 3, 'shipped',
     30498.00, 3049.80, 4391.55, 150.00, 31989.75,
     'MIUNE10', NOW() - INTERVAL '5 days'),

    -- Orden 3: Carlos compró MacBook
    (5, 4, 5, 'confirmed',
     45999.00, 0.00, 7359.84, 0.00, 53358.84,
     NULL, NOW() - INTERVAL '2 days'),

    -- Orden 4: Juan compró camisas
    (3, 1, 1, 'pending',
     2697.00, 0.00, 431.52, 99.00, 3227.52,
     NULL, NOW() - INTERVAL '1 hour'),

    -- Orden 5: María compró set cocina
    (4, 3, 3, 'cancelled',
     7598.00, 0.00, 1215.68, 150.00, 8963.68,
     NULL, NOW() - INTERVAL '20 days');

-- ---------------------------------------------------------------------------
-- 13. ORDER_ITEMS (snapshots históricos de precio y nombre)
-- ---------------------------------------------------------------------------
INSERT INTO order_items (order_id, product_id, product_name, product_sku, unit_price, quantity, discount_pct, line_total) VALUES
    -- Orden 1 (iPhone)
    (1, 1, 'iPhone 15 Pro 256GB Negro Titanio',    'APPL-IP15P-256-BLK', 24499.00, 1, 0.00, 24499.00),

    -- Orden 2 (Galaxy + Sony con 10% off)
    (2, 2, 'Samsung Galaxy S24 Ultra 512GB Crema', 'SAMS-GS24U-512-CRM', 23499.00, 1, 10.00, 21149.10),
    (2, 6, 'Sony WH-1000XM5 Audífonos',            'SONY-WH1000M5-BLK',  6999.00,  1, 10.00, 6299.10),

    -- Orden 3 (MacBook)
    (3, 4, 'MacBook Pro 14" M3 Pro 512GB',         'APPL-MBPRO-M3-512',  45999.00, 1, 0.00, 45999.00),

    -- Orden 4 (Camisas × 3)
    (4, 7, 'Camisa Oxford Slim Fit Azul Talla M',  'ZARA-CMSX-BLU-M',    899.00,   3, 0.00, 2697.00),

    -- Orden 5 (Set Tefal × 2 — cancelada)
    (5, 8, 'Set 10 Piezas Tefal Ingenio Unlimited','TEFL-SET10P-BNDR',   3799.00,  2, 0.00, 7598.00);

-- ---------------------------------------------------------------------------
-- 14. INVOICES
-- ---------------------------------------------------------------------------
INSERT INTO invoices (order_id, invoice_number, issued_at, tax_id, pdf_url) VALUES
    (1, 'MIUNE-2025-00001', NOW() - INTERVAL '30 days', 'PERJ950722AB1', 'https://cdn.miune.mx/invoices/MIUNE-2025-00001.pdf'),
    (2, 'MIUNE-2025-00002', NOW() - INTERVAL '5 days',  'LOMA921108CD2', 'https://cdn.miune.mx/invoices/MIUNE-2025-00002.pdf'),
    (3, 'MIUNE-2025-00003', NOW() - INTERVAL '2 days',  'RUCA880417EF3', 'https://cdn.miune.mx/invoices/MIUNE-2025-00003.pdf');

-- ---------------------------------------------------------------------------
-- 15. PAYMENTS
-- ---------------------------------------------------------------------------
INSERT INTO payments (order_id, payment_method_id, status, amount, currency_code, gateway_tx_id, paid_at) VALUES
    -- Pago orden 1 (capturado)
    (1, 1, 'captured', 28418.84, 'MXN', 'ch_stripe_001_abc123', NOW() - INTERVAL '30 days'),

    -- Pago orden 2 (capturado — MercadoPago)
    (2, 5, 'captured', 31989.75, 'MXN', 'mp_pay_002_xyz789',    NOW() - INTERVAL '5 days'),

    -- Pago orden 3 (autorizado — pendiente captura)
    (3, 1, 'authorized', 53358.84, 'MXN', 'ch_stripe_003_def456', NOW() - INTERVAL '2 days'),

    -- Pago orden 4 (pendiente — OXXO)
    (4, 3, 'pending', 3227.52, 'MXN', 'oxxo_ref_004_ghi012', NULL),

    -- Pago orden 5 (reembolsado)
    (5, 1, 'refunded', 8963.68, 'MXN', 'ch_stripe_005_jkl345', NOW() - INTERVAL '18 days');

-- ---------------------------------------------------------------------------
-- 16. ORDER_STATUS_HISTORY
-- ---------------------------------------------------------------------------
INSERT INTO order_status_history (order_id, changed_by, previous_status, new_status, notes) VALUES
    -- Historia orden 1
    (1, NULL, NULL,          'pending',    'Orden creada automáticamente al checkout.'),
    (1, 2,    'pending',     'confirmed',  'Pago verificado por pasarela Stripe.'),
    (1, 2,    'confirmed',   'processing', 'Orden asignada a bodega para empaque.'),
    (1, 2,    'processing',  'shipped',    'Número de guía: FEDEX-MX-9988776655.'),
    (1, 2,    'shipped',     'delivered',  'Confirmado entrega por firma digital.'),

    -- Historia orden 2
    (2, NULL, NULL,          'pending',    'Orden creada al checkout.'),
    (2, 2,    'pending',     'confirmed',  'Pago MercadoPago confirmado.'),
    (2, 2,    'confirmed',   'processing', 'En empaque.'),
    (2, 2,    'processing',  'shipped',    'Enviado con DHL. Guía: DHL-MX-1234567890.'),

    -- Historia orden 3
    (3, NULL, NULL,          'pending',    'Orden creada al checkout.'),
    (3, 2,    'pending',     'confirmed',  'Pago Stripe autorizado, pendiente captura.'),

    -- Historia orden 4
    (4, NULL, NULL,          'pending',    'Orden creada. Esperando pago en OXXO.'),

    -- Historia orden 5
    (5, NULL, NULL,          'pending',    'Orden creada al checkout.'),
    (5, 2,    'pending',     'confirmed',  'Pago confirmado.'),
    (5, 2,    'confirmed',   'cancelled',  'Cancelada por solicitud del cliente. Reembolso procesado.');

-- ---------------------------------------------------------------------------
-- Verificación de integridad
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    r RECORD;
BEGIN
    RAISE NOTICE '=== VERIFICACIÓN DE SEEDERS MIUNE 2.0 ===';
    RAISE NOTICE 'Roles           : %', (SELECT COUNT(*) FROM roles);
    RAISE NOTICE 'Users           : %', (SELECT COUNT(*) FROM users);
    RAISE NOTICE 'Profiles        : %', (SELECT COUNT(*) FROM user_profiles);
    RAISE NOTICE 'Addresses       : %', (SELECT COUNT(*) FROM addresses);
    RAISE NOTICE 'Categories      : %', (SELECT COUNT(*) FROM categories);
    RAISE NOTICE 'Brands          : %', (SELECT COUNT(*) FROM brands);
    RAISE NOTICE 'Products        : %', (SELECT COUNT(*) FROM products);
    RAISE NOTICE 'Product Stock   : %', (SELECT COUNT(*) FROM product_stock);
    RAISE NOTICE 'Payment Methods : %', (SELECT COUNT(*) FROM payment_methods);
    RAISE NOTICE 'Carts           : %', (SELECT COUNT(*) FROM carts);
    RAISE NOTICE 'Cart Items      : %', (SELECT COUNT(*) FROM cart_items);
    RAISE NOTICE 'Orders          : %', (SELECT COUNT(*) FROM orders);
    RAISE NOTICE 'Order Items     : %', (SELECT COUNT(*) FROM order_items);
    RAISE NOTICE 'Invoices        : %', (SELECT COUNT(*) FROM invoices);
    RAISE NOTICE 'Payments        : %', (SELECT COUNT(*) FROM payments);
    RAISE NOTICE 'Status History  : %', (SELECT COUNT(*) FROM order_status_history);
    RAISE NOTICE '=== SEEDERS COMPLETADOS EXITOSAMENTE ===';
END $$;

COMMIT;

-- =============================================================================
-- CONSULTAS DE VALIDACIÓN (ejecutar manualmente en pgAdmin/psql)
-- =============================================================================

-- QRY-01: Catálogo activo con precio efectivo y stock
-- SELECT p.sku, p.name, b.name AS brand, c.name AS category,
--        COALESCE(p.sale_price, p.base_price) AS effective_price,
--        ps.quantity_available AS stock
-- FROM products p
-- JOIN brands b       ON b.id = p.brand_id
-- JOIN categories c   ON c.id = p.category_id
-- JOIN product_stock ps ON ps.product_id = p.id
-- WHERE p.is_active = TRUE AND ps.quantity_available > 0
-- ORDER BY p.is_featured DESC, p.name;

-- QRY-02: Resumen de órdenes por cliente con total
-- SELECT u.email, up.first_name || ' ' || up.last_name AS customer,
--        COUNT(o.id) AS total_orders,
--        SUM(o.total_amount) AS lifetime_value,
--        MAX(o.ordered_at) AS last_order
-- FROM orders o
-- JOIN users u ON u.id = o.user_id
-- JOIN user_profiles up ON up.user_id = u.id
-- GROUP BY u.id, u.email, up.first_name, up.last_name
-- ORDER BY lifetime_value DESC;

-- QRY-03: Detalle completo de una orden con ítems
-- SELECT o.id AS order_id, o.status, o.total_amount,
--        oi.product_name, oi.product_sku, oi.unit_price, oi.quantity, oi.line_total,
--        pm.name AS payment_method, pay.status AS payment_status
-- FROM orders o
-- JOIN order_items oi ON oi.order_id = o.id
-- LEFT JOIN payments pay ON pay.order_id = o.id
-- LEFT JOIN payment_methods pm ON pm.id = pay.payment_method_id
-- WHERE o.id = 1;
