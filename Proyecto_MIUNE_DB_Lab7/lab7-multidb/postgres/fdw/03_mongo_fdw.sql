-- ============================================================
-- postgres/fdw/03_mongo_fdw.sql
-- Configuración de Foreign Data Wrapper para MongoDB (Analytics)
-- PREREQ: 01_install_fdw.sql y 02_mysql_fdw.sql ejecutados
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- SECCIÓN A: CONFIGURACIÓN REAL CON mongo_fdw
-- (Descomentar en imagen con mongo_fdw compilado)
-- Compilación: https://github.com/EnterpriseDB/mongo_fdw
-- Imagen Docker con mongo_fdw: enterprisedb/mongo_fdw
-- ─────────────────────────────────────────────────────────────

/*
-- A1. Instalar extensión
CREATE EXTENSION IF NOT EXISTS mongo_fdw;

-- A2. Servidor foráneo MongoDB
-- MongoDB replica set o standalone: usar hostname del servicio Docker
CREATE SERVER IF NOT EXISTS mongo_events_server
    FOREIGN DATA WRAPPER mongo_fdw
    OPTIONS (
        address  'mongodb',          -- Nombre servicio en docker-compose
        port     '27017'
    );

COMMENT ON SERVER mongo_events_server IS
    'Servidor FDW apuntando a MongoDB analytics_db (contenedor mongo_events). '
    'IP interna: 172.28.1.30:27017. Colección principal: events.';

-- A3. User mapping
CREATE USER MAPPING IF NOT EXISTS FOR pgadmin
    SERVER mongo_events_server
    OPTIONS (
        username 'fdw_reader',
        password 'mongoFdw2024!'
    );

-- A4. Foreign Table para la colección events
-- NOTA: mongo_fdw mapea _id de BSON a text en PostgreSQL
CREATE FOREIGN TABLE IF NOT EXISTS fdw_mongo.events (
    _id            TEXT,              -- ObjectId de MongoDB como string
    customer_id    INT,
    event_type     TEXT,
    "timestamp"    TIMESTAMPTZ,
    session_id     TEXT,
    product_id     INT,
    search_query   TEXT,
    properties     TEXT               -- JSONB no nativo en mongo_fdw; parsear en app
)
SERVER mongo_events_server
OPTIONS (database 'analytics_db', collection 'events');

-- A5. Foreign Table para sessions
CREATE FOREIGN TABLE IF NOT EXISTS fdw_mongo.sessions (
    _id          TEXT,
    session_id   TEXT,
    customer_id  INT,
    started_at   TIMESTAMPTZ,
    ended_at     TIMESTAMPTZ,
    page_views   INT,
    events_count INT,
    converted    BOOLEAN,
    device       TEXT
)
SERVER mongo_events_server
OPTIONS (database 'analytics_db', collection 'sessions');
*/

-- ─────────────────────────────────────────────────────────────
-- SECCIÓN B: SIMULACIÓN CON TABLAS LOCALES
-- Permite probar todos los queries cross-db en imagen estándar
-- ─────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS fdw_mongo.events (
    _id            TEXT         DEFAULT gen_random_uuid()::text,
    customer_id    INT,
    event_type     TEXT,
    event_timestamp TIMESTAMPTZ,
    session_id     TEXT,
    product_id     INT,
    search_query   TEXT,
    properties     JSONB        DEFAULT '{}'::jsonb
);

COMMENT ON TABLE fdw_mongo.events IS
    'FOREIGN TABLE simulada: en producción mapea a MongoDB analytics_db.events '
    'via mongo_fdw. IP: 172.28.1.30:27017. Colección: events.';

CREATE INDEX IF NOT EXISTS idx_fdw_events_customer
    ON fdw_mongo.events (customer_id, event_timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_fdw_events_type
    ON fdw_mongo.events (event_type, event_timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_fdw_events_product
    ON fdw_mongo.events (product_id);

CREATE TABLE IF NOT EXISTS fdw_mongo.sessions (
    _id          TEXT DEFAULT gen_random_uuid()::text,
    session_id   TEXT,
    customer_id  INT,
    started_at   TIMESTAMPTZ,
    ended_at     TIMESTAMPTZ,
    page_views   INT,
    events_count INT,
    converted    BOOLEAN      DEFAULT FALSE,
    device       TEXT
);

COMMENT ON TABLE fdw_mongo.sessions IS
    'FOREIGN TABLE simulada → MongoDB analytics_db.sessions';

-- ─── Poblar eventos ────────────────────────────────────────────
INSERT INTO fdw_mongo.events
    (_id, customer_id, event_type, event_timestamp, session_id,
     product_id, search_query, properties)
SELECT
    gen_random_uuid()::text,
    (1 + (s % 200)),
    (ARRAY['page_view','add_to_cart','product_view','purchase',
            'search','checkout_start','checkout_abandon','review_submit'])[1+(s%8)],
    NOW() - ((floor(random()*30) || ' days')::interval)
         - ((floor(random()*86400) || ' seconds')::interval),
    'sess-' || LPAD((s % 200)::text, 4, '0'),
    CASE WHEN (s%8) != 4 THEN (1 + (s % 50)) ELSE NULL END,
    CASE WHEN (s%8) = 4 THEN 'búsqueda término ' || (s%30) ELSE NULL END,
    jsonb_build_object(
        'referrer',  (ARRAY['google','direct','email','social'])[1+(s%4)],
        'device',    (ARRAY['mobile','desktop','tablet'])[1+(s%3)],
        'os',        (ARRAY['iOS','Android','Windows','macOS'])[1+(s%4)],
        'browser',   (ARRAY['Chrome','Safari','Firefox','Edge'])[1+(s%4)],
        'price_seen', ROUND((50 + random()*2000)::numeric, 2),
        'revenue',   CASE WHEN s%8 = 3 THEN ROUND((random()*3000)::numeric,2) ELSE NULL END
    )
FROM generate_series(1, 5000) s;

-- ─── Poblar sesiones ───────────────────────────────────────────
INSERT INTO fdw_mongo.sessions
    (_id, session_id, customer_id, started_at, ended_at,
     page_views, events_count, converted, device)
SELECT
    gen_random_uuid()::text,
    'sess-' || LPAD(s::text, 4, '0'),
    (1 + (s % 200)),
    NOW() - ((floor(random()*30) || ' days')::interval),
    NOW() - ((floor(random()*29) || ' days')::interval),
    (1 + floor(random()*15))::int,
    (1 + floor(random()*25))::int,
    random() > 0.75,
    (ARRAY['mobile','desktop','tablet'])[1+(s%3)]
FROM generate_series(1, 200) s;

-- ─────────────────────────────────────────────────────────────
-- VERIFICACIÓN
-- ─────────────────────────────────────────────────────────────
SELECT
    'fdw_mongo.events'   AS table_name,
    COUNT(*)             AS row_count,
    MIN(event_timestamp) AS oldest_event,
    MAX(event_timestamp) AS newest_event
FROM fdw_mongo.events
UNION ALL
SELECT
    'fdw_mongo.sessions',
    COUNT(*),
    MIN(started_at),
    MAX(started_at)
FROM fdw_mongo.sessions;
