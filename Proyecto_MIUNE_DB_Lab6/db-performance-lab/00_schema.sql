-- ============================================================
-- 00_schema.sql
-- Esquema de base de datos: Plataforma E-Commerce "ShopMetrics"
-- Motor: PostgreSQL 15+
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- LIMPIEZA (útil para re-ejecuciones)
-- ─────────────────────────────────────────────────────────────
DROP TABLE IF EXISTS order_items      CASCADE;
DROP TABLE IF EXISTS orders           CASCADE;
DROP TABLE IF EXISTS reviews          CASCADE;
DROP TABLE IF EXISTS products         CASCADE;
DROP TABLE IF EXISTS categories       CASCADE;
DROP TABLE IF EXISTS inventory        CASCADE;
DROP TABLE IF EXISTS suppliers        CASCADE;
DROP TABLE IF EXISTS customers        CASCADE;
DROP TABLE IF EXISTS regions          CASCADE;
DROP TABLE IF EXISTS promotions       CASCADE;
DROP TABLE IF EXISTS promotion_usage  CASCADE;

-- ─────────────────────────────────────────────────────────────
-- TABLAS
-- ─────────────────────────────────────────────────────────────

CREATE TABLE regions (
    region_id   SERIAL PRIMARY KEY,
    region_name VARCHAR(100) NOT NULL,
    country     VARCHAR(100) NOT NULL DEFAULT 'México'
);

CREATE TABLE customers (
    customer_id     SERIAL PRIMARY KEY,
    first_name      VARCHAR(100) NOT NULL,
    last_name       VARCHAR(100) NOT NULL,
    email           VARCHAR(200) UNIQUE NOT NULL,
    phone           VARCHAR(20),
    region_id       INT REFERENCES regions(region_id),
    birth_date      DATE,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    is_active       BOOLEAN     NOT NULL DEFAULT TRUE,
    loyalty_tier    VARCHAR(20) CHECK (loyalty_tier IN ('Bronze','Silver','Gold','Platinum'))
                                DEFAULT 'Bronze'
);

CREATE TABLE suppliers (
    supplier_id   SERIAL PRIMARY KEY,
    supplier_name VARCHAR(200) NOT NULL,
    contact_email VARCHAR(200),
    country       VARCHAR(100),
    rating        NUMERIC(3,2) CHECK (rating BETWEEN 0 AND 5)
);

CREATE TABLE categories (
    category_id   SERIAL PRIMARY KEY,
    category_name VARCHAR(100) NOT NULL,
    parent_id     INT REFERENCES categories(category_id)
);

CREATE TABLE products (
    product_id    SERIAL PRIMARY KEY,
    product_name  VARCHAR(200) NOT NULL,
    category_id   INT REFERENCES categories(category_id),
    supplier_id   INT REFERENCES suppliers(supplier_id),
    unit_price    NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),
    cost_price    NUMERIC(12,2) NOT NULL CHECK (cost_price >= 0),
    is_active     BOOLEAN NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    weight_kg     NUMERIC(8,3),
    sku           VARCHAR(50) UNIQUE
);

CREATE TABLE inventory (
    inventory_id  SERIAL PRIMARY KEY,
    product_id    INT REFERENCES products(product_id) UNIQUE,
    quantity      INT NOT NULL DEFAULT 0 CHECK (quantity >= 0),
    reorder_level INT NOT NULL DEFAULT 10,
    last_updated  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE promotions (
    promo_id      SERIAL PRIMARY KEY,
    promo_name    VARCHAR(200) NOT NULL,
    discount_pct  NUMERIC(5,2) NOT NULL CHECK (discount_pct BETWEEN 0 AND 100),
    start_date    DATE NOT NULL,
    end_date      DATE NOT NULL,
    min_order_amt NUMERIC(12,2) DEFAULT 0
);

CREATE TABLE orders (
    order_id      SERIAL PRIMARY KEY,
    customer_id   INT REFERENCES customers(customer_id),
    order_date    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    status        VARCHAR(30) NOT NULL
                  CHECK (status IN ('pending','confirmed','shipped','delivered','cancelled','refunded')),
    shipping_addr TEXT,
    region_id     INT REFERENCES regions(region_id),
    total_amount  NUMERIC(14,2),
    discount_amt  NUMERIC(12,2) DEFAULT 0,
    shipping_cost NUMERIC(10,2) DEFAULT 0
);

CREATE TABLE order_items (
    item_id       SERIAL PRIMARY KEY,
    order_id      INT REFERENCES orders(order_id) ON DELETE CASCADE,
    product_id    INT REFERENCES products(product_id),
    quantity      INT NOT NULL CHECK (quantity > 0),
    unit_price    NUMERIC(12,2) NOT NULL,
    discount_pct  NUMERIC(5,2) DEFAULT 0
);

CREATE TABLE reviews (
    review_id     SERIAL PRIMARY KEY,
    product_id    INT REFERENCES products(product_id),
    customer_id   INT REFERENCES customers(customer_id),
    rating        INT NOT NULL CHECK (rating BETWEEN 1 AND 5),
    review_text   TEXT,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE(product_id, customer_id)
);

CREATE TABLE promotion_usage (
    usage_id      SERIAL PRIMARY KEY,
    promo_id      INT REFERENCES promotions(promo_id),
    order_id      INT REFERENCES orders(order_id),
    applied_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ─────────────────────────────────────────────────────────────
-- DATOS SEMILLA  (~50 000 registros vía generate_series)
-- ─────────────────────────────────────────────────────────────

-- Regiones
INSERT INTO regions (region_name, country) VALUES
('Ciudad de México','México'),('Jalisco','México'),('Nuevo León','México'),
('Puebla','México'),('Yucatán','México'),('Querétaro','México'),
('Guanajuato','México'),('Veracruz','México');

-- Categorías (jerarquía 2 niveles)
INSERT INTO categories (category_name, parent_id) VALUES
('Electrónica', NULL),('Ropa y Moda', NULL),('Hogar y Jardín', NULL),
('Deportes', NULL),('Libros', NULL);

INSERT INTO categories (category_name, parent_id) VALUES
('Smartphones',1),('Laptops',1),('Audio',1),('Cámaras',1),
('Hombre',2),('Mujer',2),('Calzado',2),
('Muebles',3),('Cocina',3),('Decoración',3),
('Fitness',4),('Ciclismo',4),('Natación',4),
('Ficción',5),('Técnicos',5),('Educativos',5);

-- Proveedores
INSERT INTO suppliers (supplier_name, contact_email, country, rating) VALUES
('TechPro Solutions','contact@techpro.mx','México',4.5),
('ModaGlobal S.A.','ventas@modaglobal.com','Colombia',4.2),
('HomeStyle Imports','info@homestyleimports.com','China',3.8),
('SportMax','sport@sportmax.mx','México',4.7),
('EditorialNorte','libros@editorialnorte.com','Argentina',4.0),
('Samsung MX','mx@samsung.com','Corea del Sur',4.8),
('Apple MX','mx@apple.com','EE.UU.',4.9),
('Zara Proveedora','zara@supply.com','España',4.1),
('IKEA Supply','ikea@supply.com','Suecia',4.3),
('Specialized MX','bikes@specialized.mx','EE.UU.',4.6);

-- Productos (100 productos)
INSERT INTO products (product_name, category_id, supplier_id, unit_price, cost_price, sku, weight_kg)
SELECT
    'Producto ' || s || ' - ' || (ARRAY['Alpha','Beta','Gamma','Delta','Omega'])[1 + (s % 5)],
    (6 + (s % 16)),          -- categorías hoja
    (1 + (s % 10)),
    ROUND((50 + random() * 4950)::numeric, 2),
    ROUND((20 + random() * 1500)::numeric, 2),
    'SKU-' || LPAD(s::text, 5, '0'),
    ROUND((0.1 + random() * 9.9)::numeric, 3)
FROM generate_series(1, 100) AS s;

-- Inventario
INSERT INTO inventory (product_id, quantity, reorder_level)
SELECT product_id, (10 + floor(random() * 500))::int, (5 + floor(random() * 20))::int
FROM products;

-- Clientes (2 000)
INSERT INTO customers (first_name, last_name, email, region_id, birth_date, created_at, loyalty_tier)
SELECT
    (ARRAY['Ana','Luis','María','Carlos','Jorge','Sofía','Pedro','Laura','Diego','Valeria'])[1 + (s % 10)],
    (ARRAY['García','Martínez','López','Hernández','González','Pérez','Sánchez','Ramírez','Torres','Flores'])[1 + (s % 10)],
    'cliente' || s || '@example.com',
    (1 + (s % 8)),
    ('1970-01-01'::date + (floor(random() * 18000))::int),
    NOW() - (floor(random() * 1095) || ' days')::interval,
    (ARRAY['Bronze','Silver','Gold','Platinum'])[1 + (s % 4)]
FROM generate_series(1, 2000) AS s;

-- Promociones
INSERT INTO promotions (promo_name, discount_pct, start_date, end_date, min_order_amt) VALUES
('Buen Fin 2024', 20.00, '2024-11-15', '2024-11-18', 500),
('Hot Sale 2024', 15.00, '2024-05-15', '2024-05-23', 300),
('Navidad 2024',  10.00, '2024-12-01', '2024-12-31', 0),
('Reyes 2025',    25.00, '2025-01-05', '2025-01-06', 1000),
('San Valentín',   5.00, '2025-02-10', '2025-02-14', 200),
('Verano 2025',   12.00, '2025-06-01', '2025-08-31', 0);

-- Órdenes (15 000)
INSERT INTO orders (customer_id, order_date, status, region_id, total_amount, discount_amt, shipping_cost)
SELECT
    (1 + (s % 2000)),
    NOW() - (floor(random() * 730) || ' days')::interval - (floor(random() * 86400) || ' seconds')::interval,
    (ARRAY['pending','confirmed','shipped','delivered','cancelled','refunded'])[1 + (s % 6)],
    (1 + (s % 8)),
    ROUND((100 + random() * 9900)::numeric, 2),
    ROUND((random() * 500)::numeric, 2),
    ROUND((0 + random() * 250)::numeric, 2)
FROM generate_series(1, 15000) AS s;

-- Order items (45 000 aprox)
INSERT INTO order_items (order_id, product_id, quantity, unit_price, discount_pct)
SELECT
    (1 + (s % 15000)),
    (1 + (s % 100)),
    (1 + (s % 5)),
    ROUND((50 + random() * 4950)::numeric, 2),
    ROUND((random() * 20)::numeric, 2)
FROM generate_series(1, 45000) AS s;

-- Reviews (8 000)
INSERT INTO reviews (product_id, customer_id, rating, review_text, created_at)
SELECT DISTINCT ON (prod, cust)
    prod,
    cust,
    (1 + floor(random() * 5))::int,
    'Reseña generada para prueba de rendimiento número ' || s,
    NOW() - (floor(random() * 365) || ' days')::interval
FROM (
    SELECT s,
           (1 + (s % 100))  AS prod,
           (1 + (s % 2000)) AS cust
    FROM generate_series(1, 8000) AS s
) sub;

-- Uso de promociones
INSERT INTO promotion_usage (promo_id, order_id, applied_at)
SELECT (1 + (s % 6)), (1 + (s % 15000)), NOW() - (floor(random() * 730) || ' days')::interval
FROM generate_series(1, 5000) AS s;

-- Actualizar totales de órdenes con datos reales de items
UPDATE orders o
SET total_amount = sub.real_total
FROM (
    SELECT oi.order_id,
           ROUND(SUM(oi.quantity * oi.unit_price * (1 - oi.discount_pct/100)), 2) AS real_total
    FROM order_items oi
    GROUP BY oi.order_id
) sub
WHERE o.order_id = sub.order_id;

-- Estadísticas actualizadas
ANALYZE;
