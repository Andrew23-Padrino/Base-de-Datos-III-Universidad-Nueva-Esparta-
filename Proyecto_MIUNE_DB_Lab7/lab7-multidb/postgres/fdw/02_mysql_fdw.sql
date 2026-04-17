-- ============================================================
-- postgres/fdw/02_mysql_fdw.sql
-- Configuración de Foreign Data Wrapper para MySQL (CRM)
-- PREREQ: 01_install_fdw.sql ejecutado
-- NOTA: Requiere mysql_fdw instalado en la imagen PG.
--       Comando de instalación en imagen custom:
--         apt-get install postgresql-15-mysql-fdw
--       O usar imagen: pgxn/mysql_fdw
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- SECCIÓN A: CONFIGURACIÓN REAL CON mysql_fdw
-- (Descomentar cuando la extensión esté disponible)
-- ─────────────────────────────────────────────────────────────

/*
-- A1. Instalar la extensión (requiere superusuario)
CREATE EXTENSION IF NOT EXISTS mysql_fdw;

-- A2. Crear el servidor foráneo apuntando al contenedor MySQL
-- El hostname 'mysql' resuelve por DNS interno de Docker (docker-compose)
CREATE SERVER IF NOT EXISTS mysql_crm_server
    FOREIGN DATA WRAPPER mysql_fdw
    OPTIONS (
        host     'mysql',          -- Nombre del servicio en docker-compose
        port     '3306',
        dbname   'crm_db',
        connect_timeout '10',
        read_timeout    '30'
    );

COMMENT ON SERVER mysql_crm_server IS
    'Servidor FDW apuntando al CRM MySQL (contenedor mysql_crm). '
    'IP interna: 172.28.1.20. Base de datos: crm_db.';

-- A3. Mapeo de usuario: pgadmin en PG → fdw_reader en MySQL
CREATE USER MAPPING IF NOT EXISTS FOR pgadmin
    SERVER mysql_crm_server
    OPTIONS (
        username 'fdw_reader',
        password 'fdwRead2024!'
    );

-- A4. Importar automáticamente todas las tablas del schema CRM
-- (Alternativa manual con IMPORT FOREIGN SCHEMA)
IMPORT FOREIGN SCHEMA crm_db
    FROM SERVER mysql_crm_server
    INTO fdw_mysql
    OPTIONS (import_collate 'false');

-- A5. O definir tablas foráneas individualmente (más control):
CREATE FOREIGN TABLE IF NOT EXISTS fdw_mysql.customers (
    customer_id          INT          NOT NULL,
    first_name           VARCHAR(100),
    last_name            VARCHAR(100),
    email                VARCHAR(200),
    phone                VARCHAR(20),
    birth_date           DATE,
    gender               VARCHAR(10),
    loyalty_tier         VARCHAR(20),
    region               VARCHAR(100),
    acquisition_channel  VARCHAR(50),
    is_active            BOOLEAN,
    created_at           TIMESTAMP,
    updated_at           TIMESTAMP
)
SERVER mysql_crm_server
OPTIONS (dbname 'crm_db', table_name 'customers');

CREATE FOREIGN TABLE IF NOT EXISTS fdw_mysql.campaigns (
    campaign_id    INT          NOT NULL,
    campaign_name  VARCHAR(200),
    campaign_type  VARCHAR(20),
    start_date     DATE,
    end_date       DATE,
    budget_mxn     NUMERIC(12,2),
    target_tier    VARCHAR(20),
    created_at     TIMESTAMP
)
SERVER mysql_crm_server
OPTIONS (dbname 'crm_db', table_name 'campaigns');

CREATE FOREIGN TABLE IF NOT EXISTS fdw_mysql.customer_campaigns (
    id           INT NOT NULL,
    customer_id  INT,
    campaign_id  INT,
    sent_at      TIMESTAMP,
    opened       BOOLEAN,
    clicked      BOOLEAN,
    converted    BOOLEAN
)
SERVER mysql_crm_server
OPTIONS (dbname 'crm_db', table_name 'customer_campaigns');

CREATE FOREIGN TABLE IF NOT EXISTS fdw_mysql.customer_support_tickets (
    ticket_id    INT NOT NULL,
    customer_id  INT,
    subject      VARCHAR(300),
    priority     VARCHAR(20),
    status       VARCHAR(20),
    created_at   TIMESTAMP,
    resolved_at  TIMESTAMP,
    satisfaction SMALLINT
)
SERVER mysql_crm_server
OPTIONS (dbname 'crm_db', table_name 'customer_support_tickets');
*/

-- ─────────────────────────────────────────────────────────────
-- SECCIÓN B: SIMULACIÓN CON TABLAS LOCALES (imagen estándar PG)
-- Permite ejecutar y probar todos los queries cross-db sin
-- necesidad de compilar/instalar mysql_fdw
-- ─────────────────────────────────────────────────────────────

-- Crear tablas en el schema fdw_mysql que simulan las foráneas
-- Con un comentario que indica la fuente real

CREATE TABLE IF NOT EXISTS fdw_mysql.customers (
    customer_id          INT          PRIMARY KEY,
    first_name           VARCHAR(100),
    last_name            VARCHAR(100),
    email                VARCHAR(200),
    phone                VARCHAR(20),
    birth_date           DATE,
    gender               VARCHAR(10),
    loyalty_tier         VARCHAR(20),
    region               VARCHAR(100),
    acquisition_channel  VARCHAR(50),
    is_active            BOOLEAN      DEFAULT TRUE,
    created_at           TIMESTAMPTZ  DEFAULT NOW(),
    updated_at           TIMESTAMPTZ  DEFAULT NOW()
);

COMMENT ON TABLE fdw_mysql.customers IS
    'FOREIGN TABLE simulada: en producción mapea a mysql_crm.crm_db.customers '
    'via mysql_fdw. IP: 172.28.1.20:3306';

CREATE TABLE IF NOT EXISTS fdw_mysql.campaigns (
    campaign_id    INT          PRIMARY KEY,
    campaign_name  VARCHAR(200),
    campaign_type  VARCHAR(20),
    start_date     DATE,
    end_date       DATE,
    budget_mxn     NUMERIC(12,2),
    target_tier    VARCHAR(20),
    created_at     TIMESTAMPTZ  DEFAULT NOW()
);

COMMENT ON TABLE fdw_mysql.campaigns IS
    'FOREIGN TABLE simulada → mysql_crm.crm_db.campaigns';

CREATE TABLE IF NOT EXISTS fdw_mysql.customer_campaigns (
    id           SERIAL PRIMARY KEY,
    customer_id  INT,
    campaign_id  INT,
    sent_at      TIMESTAMPTZ,
    opened       BOOLEAN DEFAULT FALSE,
    clicked      BOOLEAN DEFAULT FALSE,
    converted    BOOLEAN DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS fdw_mysql.customer_support_tickets (
    ticket_id    SERIAL PRIMARY KEY,
    customer_id  INT,
    subject      VARCHAR(300),
    priority     VARCHAR(20),
    status       VARCHAR(20),
    created_at   TIMESTAMPTZ,
    resolved_at  TIMESTAMPTZ,
    satisfaction SMALLINT CHECK (satisfaction BETWEEN 1 AND 5)
);

-- ─── Poblar con datos de prueba que replican MySQL ─────────────
INSERT INTO fdw_mysql.customers
SELECT
    s AS customer_id,
    (ARRAY['Ana','Luis','María','Carlos','Jorge','Sofía','Pedro','Laura',
            'Diego','Valeria','Miguel','Isabella','Rodrigo','Camila','Andrés'])[1+(s%15)],
    (ARRAY['García','Martínez','López','Hernández','González','Pérez',
            'Sánchez','Ramírez','Torres','Flores','Cruz','Morales',
            'Reyes','Jiménez','Díaz'])[1+(s%15)],
    'cliente' || s || '@crm.mx',
    '55' || LPAD(((s * 1234) % 100000000)::text, 8, '0'),
    CURRENT_DATE - (((20 + random() * 45) || ' years')::interval),
    (ARRAY['M','F','NB','NS'])[1+(s%4)],
    (ARRAY['Bronze','Silver','Gold','Platinum'])[1+(s%4)],
    (ARRAY['CDMX','Jalisco','Nuevo León','Puebla','Yucatán',
            'Querétaro','Guanajuato','Veracruz'])[1+(s%8)],
    (ARRAY['organic','paid_search','social','referral','email'])[1+(s%5)],
    TRUE,
    NOW() - ((floor(random()*730) || ' days')::interval),
    NOW() - ((floor(random()*30)  || ' days')::interval)
FROM generate_series(1, 200) s
ON CONFLICT DO NOTHING;

INSERT INTO fdw_mysql.campaigns (campaign_id, campaign_name, campaign_type,
    start_date, end_date, budget_mxn, target_tier)
VALUES
(1,'Buen Fin 2024 - Email','email','2024-11-15','2024-11-18',50000,'Gold'),
(2,'Hot Sale 2024 - Push','push','2024-05-15','2024-05-23',30000,'Silver'),
(3,'Navidad SMS','sms','2024-12-01','2024-12-31',20000,NULL),
(4,'Reactivación Social Q1 2025','social','2025-01-05','2025-01-31',75000,'Bronze'),
(5,'VIP Platinum Email','email','2025-02-01','2025-02-28',15000,'Platinum')
ON CONFLICT DO NOTHING;

INSERT INTO fdw_mysql.customer_campaigns
    (customer_id, campaign_id, sent_at, opened, clicked, converted)
SELECT
    (1 + (s % 200)),
    (1 + (s % 5)),
    NOW() - ((floor(random()*180) || ' days')::interval),
    random() > 0.4,
    random() > 0.6,
    random() > 0.8
FROM generate_series(1, 500) s;

INSERT INTO fdw_mysql.customer_support_tickets
    (customer_id, subject, priority, status, created_at, resolved_at, satisfaction)
SELECT
    (1 + (s % 200)),
    (ARRAY['Problema con entrega','Devolución de producto','Cobro incorrecto',
            'Cuenta bloqueada','Consulta sobre garantía'])[1+(s%5)],
    (ARRAY['low','medium','high','critical'])[1+(s%4)],
    (ARRAY['open','in_progress','resolved','closed'])[1+(s%4)],
    NOW() - ((floor(random()*90) || ' days')::interval),
    CASE WHEN s % 3 = 0 THEN NOW() - ((floor(random()*30) || ' days')::interval) END,
    CASE WHEN s % 3 = 0 THEN (1 + floor(random()*5))::smallint END
FROM generate_series(1, 300) s;

-- ─────────────────────────────────────────────────────────────
-- VERIFICACIÓN
-- ─────────────────────────────────────────────────────────────
SELECT
    'fdw_mysql.customers'                        AS table_name,
    COUNT(*)                                     AS row_count
FROM fdw_mysql.customers
UNION ALL
SELECT 'fdw_mysql.campaigns', COUNT(*) FROM fdw_mysql.campaigns
UNION ALL
SELECT 'fdw_mysql.customer_campaigns', COUNT(*) FROM fdw_mysql.customer_campaigns
UNION ALL
SELECT 'fdw_mysql.customer_support_tickets', COUNT(*) FROM fdw_mysql.customer_support_tickets;
