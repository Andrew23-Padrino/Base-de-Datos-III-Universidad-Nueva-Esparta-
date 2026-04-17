-- ============================================================
-- mysql/init/01_mysql_schema.sql
-- Schema de MySQL: CRM de Clientes
-- Ejecutado automáticamente al iniciar el contenedor MySQL
-- ============================================================

USE crm_db;

-- ─────────────────────────────────────────────────────────────
-- TABLAS CRM
-- ─────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS customers (
    customer_id    INT AUTO_INCREMENT PRIMARY KEY,
    first_name     VARCHAR(100) NOT NULL,
    last_name      VARCHAR(100) NOT NULL,
    email          VARCHAR(200) UNIQUE NOT NULL,
    phone          VARCHAR(20),
    birth_date     DATE,
    gender         ENUM('M','F','NB','NS') DEFAULT 'NS',
    loyalty_tier   ENUM('Bronze','Silver','Gold','Platinum') DEFAULT 'Bronze',
    region         VARCHAR(100),
    acquisition_channel VARCHAR(50),
    is_active      TINYINT(1) NOT NULL DEFAULT 1,
    created_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
                   ON UPDATE CURRENT_TIMESTAMP,
    INDEX idx_email        (email),
    INDEX idx_region_tier  (region, loyalty_tier),
    INDEX idx_updated      (updated_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS campaigns (
    campaign_id    INT AUTO_INCREMENT PRIMARY KEY,
    campaign_name  VARCHAR(200) NOT NULL,
    campaign_type  ENUM('email','sms','push','social') NOT NULL,
    start_date     DATE NOT NULL,
    end_date       DATE,
    budget_mxn     DECIMAL(12,2),
    target_tier    VARCHAR(20),
    created_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_dates (start_date, end_date)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS customer_campaigns (
    id             INT AUTO_INCREMENT PRIMARY KEY,
    customer_id    INT NOT NULL,
    campaign_id    INT NOT NULL,
    sent_at        DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    opened         TINYINT(1) DEFAULT 0,
    clicked        TINYINT(1) DEFAULT 0,
    converted      TINYINT(1) DEFAULT 0,
    FOREIGN KEY (customer_id) REFERENCES customers(customer_id) ON DELETE CASCADE,
    FOREIGN KEY (campaign_id) REFERENCES campaigns(campaign_id) ON DELETE CASCADE,
    INDEX idx_customer  (customer_id),
    INDEX idx_campaign  (campaign_id),
    INDEX idx_converted (converted, sent_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS customer_support_tickets (
    ticket_id      INT AUTO_INCREMENT PRIMARY KEY,
    customer_id    INT NOT NULL,
    subject        VARCHAR(300) NOT NULL,
    priority       ENUM('low','medium','high','critical') DEFAULT 'medium',
    status         ENUM('open','in_progress','resolved','closed') DEFAULT 'open',
    created_at     DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    resolved_at    DATETIME,
    satisfaction   TINYINT CHECK (satisfaction BETWEEN 1 AND 5),
    FOREIGN KEY (customer_id) REFERENCES customers(customer_id) ON DELETE CASCADE,
    INDEX idx_customer_status (customer_id, status),
    INDEX idx_priority        (priority, status)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- ─────────────────────────────────────────────────────────────
-- USUARIO CON PERMISOS MÍNIMOS PARA EL FDW
-- (mysql_fdw en PostgreSQL se conecta con este usuario)
-- ─────────────────────────────────────────────────────────────
CREATE USER IF NOT EXISTS 'fdw_reader'@'%' IDENTIFIED BY 'fdwRead2024!';
GRANT SELECT ON crm_db.customers                TO 'fdw_reader'@'%';
GRANT SELECT ON crm_db.campaigns                TO 'fdw_reader'@'%';
GRANT SELECT ON crm_db.customer_campaigns       TO 'fdw_reader'@'%';
GRANT SELECT ON crm_db.customer_support_tickets TO 'fdw_reader'@'%';
FLUSH PRIVILEGES;

-- ─────────────────────────────────────────────────────────────
-- DATOS DE PRUEBA
-- ─────────────────────────────────────────────────────────────

-- Procedimiento auxiliar para generar clientes masivamente
DELIMITER $$
CREATE PROCEDURE seed_customers()
BEGIN
    DECLARE i INT DEFAULT 1;
    DECLARE names_first VARCHAR(500) DEFAULT 'Ana,Luis,María,Carlos,Jorge,Sofía,Pedro,Laura,Diego,Valeria,Miguel,Isabella,Rodrigo,Camila,Andrés';
    DECLARE names_last  VARCHAR(500) DEFAULT 'García,Martínez,López,Hernández,González,Pérez,Sánchez,Ramírez,Torres,Flores,Cruz,Morales,Reyes,Jiménez,Díaz';
    DECLARE regions     VARCHAR(500) DEFAULT 'CDMX,Jalisco,Nuevo León,Puebla,Yucatán,Querétaro,Guanajuato,Veracruz';
    DECLARE tiers       VARCHAR(100) DEFAULT 'Bronze,Silver,Gold,Platinum';
    DECLARE channels    VARCHAR(100) DEFAULT 'organic,paid_search,social,referral,email';

    WHILE i <= 200 DO
        INSERT IGNORE INTO customers
            (first_name, last_name, email, phone, birth_date, gender,
             loyalty_tier, region, acquisition_channel, created_at)
        VALUES (
            ELT(1 + (i MOD 15), 'Ana','Luis','María','Carlos','Jorge','Sofía','Pedro',
                'Laura','Diego','Valeria','Miguel','Isabella','Rodrigo','Camila','Andrés'),
            ELT(1 + (i MOD 15), 'García','Martínez','López','Hernández','González',
                'Pérez','Sánchez','Ramírez','Torres','Flores','Cruz','Morales','Reyes',
                'Jiménez','Díaz'),
            CONCAT('cliente', i, '@crm.mx'),
            CONCAT('55', LPAD(i * 1234 MOD 100000000, 8, '0')),
            DATE_SUB(CURDATE(), INTERVAL FLOOR(20 + RAND() * 45) YEAR),
            ELT(1 + (i MOD 4), 'M','F','NB','NS'),
            ELT(1 + (i MOD 4), 'Bronze','Silver','Gold','Platinum'),
            ELT(1 + (i MOD 8), 'CDMX','Jalisco','Nuevo León','Puebla',
                'Yucatán','Querétaro','Guanajuato','Veracruz'),
            ELT(1 + (i MOD 5), 'organic','paid_search','social','referral','email'),
            DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 730) DAY)
        );
        SET i = i + 1;
    END WHILE;
END$$
DELIMITER ;

CALL seed_customers();
DROP PROCEDURE IF EXISTS seed_customers;

-- Campañas
INSERT INTO campaigns (campaign_name, campaign_type, start_date, end_date, budget_mxn, target_tier) VALUES
('Buen Fin 2024 - Email',       'email',  '2024-11-15', '2024-11-18', 50000.00, 'Gold'),
('Hot Sale 2024 - Push',        'push',   '2024-05-15', '2024-05-23', 30000.00, 'Silver'),
('Navidad SMS',                 'sms',    '2024-12-01', '2024-12-31', 20000.00, NULL),
('Reactivación Social Q1 2025', 'social', '2025-01-05', '2025-01-31', 75000.00, 'Bronze'),
('VIP Platinum Email',          'email',  '2025-02-01', '2025-02-28', 15000.00, 'Platinum');

-- Interacciones campaña-cliente
INSERT INTO customer_campaigns (customer_id, campaign_id, sent_at, opened, clicked, converted)
SELECT
    (1 + (seq MOD 200)) AS customer_id,
    (1 + (seq MOD 5))   AS campaign_id,
    DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 180) DAY),
    IF(RAND() > 0.4, 1, 0),
    IF(RAND() > 0.6, 1, 0),
    IF(RAND() > 0.8, 1, 0)
FROM (
    SELECT a.N + b.N * 10 + 1 AS seq
    FROM (SELECT 0 AS N UNION SELECT 1 UNION SELECT 2 UNION SELECT 3 UNION SELECT 4
          UNION SELECT 5 UNION SELECT 6 UNION SELECT 7 UNION SELECT 8 UNION SELECT 9) a,
         (SELECT 0 AS N UNION SELECT 1 UNION SELECT 2 UNION SELECT 3 UNION SELECT 4
          UNION SELECT 5 UNION SELECT 6 UNION SELECT 7 UNION SELECT 8 UNION SELECT 9) b
    LIMIT 500
) nums;

-- Tickets de soporte
INSERT INTO customer_support_tickets (customer_id, subject, priority, status, created_at, resolved_at, satisfaction)
SELECT
    (1 + (seq MOD 200)),
    ELT(1 + (seq MOD 5),
        'Problema con entrega','Devolución de producto',
        'Cobro incorrecto','Cuenta bloqueada','Consulta sobre garantía'),
    ELT(1 + (seq MOD 4), 'low','medium','high','critical'),
    ELT(1 + (seq MOD 4), 'open','in_progress','resolved','closed'),
    DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 90) DAY),
    IF(seq MOD 3 = 0, DATE_SUB(NOW(), INTERVAL FLOOR(RAND() * 30) DAY), NULL),
    IF(seq MOD 3 = 0, 1 + FLOOR(RAND() * 5), NULL)
FROM (
    SELECT a.N + b.N * 10 + 1 AS seq
    FROM (SELECT 0 AS N UNION SELECT 1 UNION SELECT 2 UNION SELECT 3 UNION SELECT 4
          UNION SELECT 5 UNION SELECT 6 UNION SELECT 7 UNION SELECT 8 UNION SELECT 9) a,
         (SELECT 0 AS N UNION SELECT 1 UNION SELECT 2 UNION SELECT 3 UNION SELECT 4
          UNION SELECT 5 UNION SELECT 6 UNION SELECT 7 UNION SELECT 8 UNION SELECT 9) b
    LIMIT 300
) nums;
