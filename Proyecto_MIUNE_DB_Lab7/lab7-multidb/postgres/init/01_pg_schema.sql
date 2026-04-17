-- ============================================================
-- postgres/init/01_pg_schema.sql
-- Schema principal de PostgreSQL (nodo HUB)
-- Ejecutado automáticamente al iniciar el contenedor
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- EXTENSIONES REQUERIDAS
-- ─────────────────────────────────────────────────────────────
CREATE EXTENSION IF NOT EXISTS postgres_fdw;   -- Para FDW a otro PG
CREATE EXTENSION IF NOT EXISTS dblink;          -- Queries ad-hoc entre PG
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- ─────────────────────────────────────────────────────────────
-- SCHEMA LOCAL: VENTAS Y PRODUCTOS (dominio de PostgreSQL)
-- ─────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS products (
    product_id    SERIAL PRIMARY KEY,
    sku           VARCHAR(50)  UNIQUE NOT NULL,
    product_name  VARCHAR(200) NOT NULL,
    category      VARCHAR(100),
    unit_price    NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),
    cost_price    NUMERIC(12,2) NOT NULL CHECK (cost_price >= 0),
    is_active     BOOLEAN NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS orders (
    order_id       SERIAL PRIMARY KEY,
    external_customer_id INT NOT NULL,     -- FK lógica → MySQL crm_db.customers
    order_date     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    status         VARCHAR(30)  NOT NULL
                   CHECK (status IN ('pending','confirmed','shipped',
                                     'delivered','cancelled','refunded')),
    total_amount   NUMERIC(14,2),
    region         VARCHAR(100),
    channel        VARCHAR(50) DEFAULT 'web'
);

CREATE TABLE IF NOT EXISTS order_items (
    item_id      SERIAL PRIMARY KEY,
    order_id     INT REFERENCES orders(order_id) ON DELETE CASCADE,
    product_id   INT REFERENCES products(product_id),
    quantity     INT  NOT NULL CHECK (quantity > 0),
    unit_price   NUMERIC(12,2) NOT NULL,
    discount_pct NUMERIC(5,2)  DEFAULT 0
);

-- ─────────────────────────────────────────────────────────────
-- TABLA DE LOGGING DE SINCRONIZACIÓN (usada por los procedures)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS sync_log (
    log_id        BIGSERIAL PRIMARY KEY,
    sync_job      VARCHAR(100) NOT NULL,
    source_db     VARCHAR(50)  NOT NULL,
    target_db     VARCHAR(50)  NOT NULL,
    started_at    TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    finished_at   TIMESTAMPTZ,
    status        VARCHAR(20)  NOT NULL DEFAULT 'running'
                  CHECK (status IN ('running','success','partial','error')),
    rows_read     INT          DEFAULT 0,
    rows_inserted INT          DEFAULT 0,
    rows_updated  INT          DEFAULT 0,
    rows_skipped  INT          DEFAULT 0,
    error_message TEXT,
    error_detail  TEXT,
    extra_context JSONB        DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_sync_log_job       ON sync_log (sync_job, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_sync_log_status    ON sync_log (status)
    WHERE status IN ('error','partial');
CREATE INDEX IF NOT EXISTS idx_sync_log_source    ON sync_log (source_db, started_at DESC);

-- ─────────────────────────────────────────────────────────────
-- TABLA: cache local de clientes sincronizados desde MySQL
-- Actualizada por el stored procedure de sincronización
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS customers_cache (
    customer_id       INT PRIMARY KEY,      -- Mismo ID que MySQL
    full_name         VARCHAR(200),
    email             VARCHAR(200),
    loyalty_tier      VARCHAR(20),
    region            VARCHAR(100),
    total_mysql_orders INT DEFAULT 0,
    synced_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    mysql_updated_at  TIMESTAMPTZ          -- Timestamp original de MySQL
);

-- ─────────────────────────────────────────────────────────────
-- TABLA: cache local de eventos de MongoDB (últimas 24h)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS events_cache (
    event_id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    mongo_id          VARCHAR(100) UNIQUE,  -- _id de MongoDB como string
    customer_id       INT,
    event_type        VARCHAR(50),          -- 'page_view','add_to_cart','purchase'
    product_id        INT,
    session_id        VARCHAR(100),
    event_timestamp   TIMESTAMPTZ,
    properties        JSONB DEFAULT '{}'::jsonb,
    synced_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_events_cache_customer   ON events_cache (customer_id, event_timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_events_cache_type       ON events_cache (event_type, event_timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_events_cache_product    ON events_cache (product_id);
CREATE INDEX IF NOT EXISTS idx_events_cache_properties ON events_cache USING GIN (properties);

-- ─────────────────────────────────────────────────────────────
-- DATOS DE PRUEBA EN POSTGRESQL
-- ─────────────────────────────────────────────────────────────
INSERT INTO products (sku, product_name, category, unit_price, cost_price)
SELECT
    'SKU-' || LPAD(s::text, 4, '0'),
    'Producto ' || s || ' ' || (ARRAY['Pro','Plus','Max','Lite','Elite'])[1+(s%5)],
    (ARRAY['Electrónica','Ropa','Hogar','Deportes','Libros'])[1+(s%5)],
    ROUND((50 + random() * 2000)::numeric, 2),
    ROUND((20 + random() * 800)::numeric, 2)
FROM generate_series(1, 50) s
ON CONFLICT DO NOTHING;

INSERT INTO orders (external_customer_id, order_date, status, total_amount, region, channel)
SELECT
    (1 + (s % 200)),
    NOW() - (floor(random() * 365) || ' days')::interval,
    (ARRAY['pending','confirmed','shipped','delivered','cancelled'])[1+(s%5)],
    ROUND((100 + random() * 5000)::numeric, 2),
    (ARRAY['CDMX','Jalisco','Nuevo León','Puebla','Yucatán'])[1+(s%5)],
    (ARRAY['web','app','telefono'])[1+(s%3)]
FROM generate_series(1, 3000) s;

INSERT INTO order_items (order_id, product_id, quantity, unit_price, discount_pct)
SELECT
    (1 + (s % 3000)),
    (1 + (s % 50)),
    (1 + (s % 5)),
    ROUND((50 + random() * 2000)::numeric, 2),
    ROUND((random() * 25)::numeric, 2)
FROM generate_series(1, 9000) s;

ANALYZE;
