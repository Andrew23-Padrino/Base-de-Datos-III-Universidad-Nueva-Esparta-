-- ============================================================
-- sql/00_etl_schema.sql
-- Schema de tablas de staging, logging y control del ETL
-- Ejecutar ANTES de cualquier pipeline
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- EXTENSIONES
-- ─────────────────────────────────────────────────────────────
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- ─────────────────────────────────────────────────────────────
-- SCHEMA ETL (aislado del schema de negocio)
-- ─────────────────────────────────────────────────────────────
CREATE SCHEMA IF NOT EXISTS etl;
CREATE SCHEMA IF NOT EXISTS staging;

-- ─────────────────────────────────────────────────────────────
-- TABLA MAESTRA DE EJECUCIONES ETL
-- Registra cada corrida completa del orquestador
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS etl.etl_runs (
    run_id          UUID         PRIMARY KEY DEFAULT uuid_generate_v4(),
    run_name        VARCHAR(200) NOT NULL,
    triggered_by    VARCHAR(100) DEFAULT 'manual',
    started_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    finished_at     TIMESTAMPTZ,
    status          VARCHAR(20)  NOT NULL DEFAULT 'running'
                    CHECK (status IN ('running','success','partial','error')),
    scenarios_total INT          DEFAULT 0,
    scenarios_ok    INT          DEFAULT 0,
    scenarios_err   INT          DEFAULT 0,
    total_rows_in   BIGINT       DEFAULT 0,
    total_rows_out  BIGINT       DEFAULT 0,
    error_summary   TEXT,
    metadata        JSONB        DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_etl_runs_status  ON etl.etl_runs (status, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_etl_runs_started ON etl.etl_runs (started_at DESC);

-- ─────────────────────────────────────────────────────────────
-- LOG DETALLADO POR ESCENARIO
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS etl.etl_step_log (
    step_id         BIGSERIAL    PRIMARY KEY,
    run_id          UUID         REFERENCES etl.etl_runs(run_id) ON DELETE CASCADE,
    scenario        VARCHAR(50)  NOT NULL,  -- 'csv','json','excel','api'
    step_name       VARCHAR(200) NOT NULL,
    started_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    finished_at     TIMESTAMPTZ,
    duration_ms     INT GENERATED ALWAYS AS (
                        EXTRACT(MILLISECONDS FROM (finished_at - started_at))::int
                    ) STORED,
    status          VARCHAR(20)  NOT NULL DEFAULT 'running'
                    CHECK (status IN ('running','success','warning','error','skipped')),
    rows_extracted  BIGINT       DEFAULT 0,
    rows_transformed BIGINT      DEFAULT 0,
    rows_loaded     BIGINT       DEFAULT 0,
    rows_rejected   BIGINT       DEFAULT 0,
    error_message   TEXT,
    error_traceback TEXT,
    extra           JSONB        DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_step_log_run      ON etl.etl_step_log (run_id, scenario);
CREATE INDEX IF NOT EXISTS idx_step_log_scenario ON etl.etl_step_log (scenario, started_at DESC);
CREATE INDEX IF NOT EXISTS idx_step_log_errors   ON etl.etl_step_log (status)
    WHERE status IN ('error','warning');

-- ─────────────────────────────────────────────────────────────
-- REGISTRO DE FILAS RECHAZADAS (para auditoría)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS etl.rejected_rows (
    reject_id       BIGSERIAL    PRIMARY KEY,
    step_id         BIGINT       REFERENCES etl.etl_step_log(step_id),
    run_id          UUID,
    scenario        VARCHAR(50),
    source_file     VARCHAR(500),
    row_number      BIGINT,
    raw_data        JSONB,
    rejection_reason TEXT        NOT NULL,
    rejected_at     TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_rejected_run      ON etl.rejected_rows (run_id);
CREATE INDEX IF NOT EXISTS idx_rejected_scenario ON etl.rejected_rows (scenario, rejected_at DESC);

-- ─────────────────────────────────────────────────────────────
-- STAGING: Datos Transaccionales JSON (Escenario 2)
-- Recibe JSON crudo antes de normalizar
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS staging.transacciones_raw (
    id              BIGSERIAL    PRIMARY KEY,
    run_id          UUID,
    raw_json        JSONB        NOT NULL,
    source_file     VARCHAR(500),
    loaded_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    processed       BOOLEAN      NOT NULL DEFAULT FALSE,
    processed_at    TIMESTAMPTZ,
    processing_error TEXT
);

CREATE INDEX IF NOT EXISTS idx_staging_tx_processed ON staging.transacciones_raw (processed, loaded_at);
CREATE INDEX IF NOT EXISTS idx_staging_tx_json       ON staging.transacciones_raw USING GIN (raw_json);

-- ─────────────────────────────────────────────────────────────
-- TABLA DESTINO: Productos maestros (Escenario 1 CSV)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.productos_maestros (
    producto_id     SERIAL       PRIMARY KEY,
    sku             VARCHAR(50)  UNIQUE NOT NULL,
    nombre          VARCHAR(200) NOT NULL,
    categoria       VARCHAR(100),
    subcategoria    VARCHAR(100),
    precio_lista    NUMERIC(14,2) CHECK (precio_lista >= 0),
    costo           NUMERIC(14,2) CHECK (costo >= 0),
    unidad_medida   VARCHAR(20)  DEFAULT 'PZA',
    proveedor       VARCHAR(200),
    pais_origen     VARCHAR(100),
    activo          BOOLEAN      NOT NULL DEFAULT TRUE,
    peso_kg         NUMERIC(10,3),
    -- Control de carga
    etl_run_id      UUID,
    etl_loaded_at   TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    etl_updated_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    etl_source      VARCHAR(200) DEFAULT 'csv_maestros'
);

CREATE INDEX IF NOT EXISTS idx_prod_maestros_sku      ON public.productos_maestros (sku);
CREATE INDEX IF NOT EXISTS idx_prod_maestros_cat      ON public.productos_maestros (categoria, activo);
CREATE INDEX IF NOT EXISTS idx_prod_maestros_etl_run  ON public.productos_maestros (etl_run_id);

-- ─────────────────────────────────────────────────────────────
-- TABLA DESTINO: Clientes maestros (Escenario 1 CSV - 2do archivo)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.clientes_maestros (
    cliente_id      INT          PRIMARY KEY,  -- ID externo del sistema fuente
    nombre_completo VARCHAR(200),
    email           VARCHAR(200) UNIQUE,
    telefono        VARCHAR(30),
    rfc             VARCHAR(20),
    tipo_persona    VARCHAR(20)  CHECK (tipo_persona IN ('Física','Moral')),
    segmento        VARCHAR(50),
    region          VARCHAR(100),
    ciudad          VARCHAR(100),
    estado          VARCHAR(100),
    fecha_alta      DATE,
    activo          BOOLEAN      NOT NULL DEFAULT TRUE,
    -- Control de carga
    etl_run_id      UUID,
    etl_loaded_at   TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    etl_updated_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    etl_source      VARCHAR(200) DEFAULT 'csv_maestros'
);

CREATE INDEX IF NOT EXISTS idx_clientes_email   ON public.clientes_maestros (email);
CREATE INDEX IF NOT EXISTS idx_clientes_region  ON public.clientes_maestros (region, segmento);

-- ─────────────────────────────────────────────────────────────
-- TABLA DESTINO: Ventas históricas (Escenario 3 Excel)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.ventas_historicas (
    venta_id        BIGSERIAL    PRIMARY KEY,
    periodo_anio    SMALLINT     NOT NULL CHECK (periodo_anio BETWEEN 2015 AND 2030),
    periodo_mes     SMALLINT     NOT NULL CHECK (periodo_mes BETWEEN 1 AND 12),
    fecha_venta     DATE,
    region          VARCHAR(100),
    canal_venta     VARCHAR(50),
    sku             VARCHAR(50),
    producto        VARCHAR(200),
    categoria       VARCHAR(100),
    cliente_id      INT,
    cantidad        NUMERIC(14,4),
    precio_unitario NUMERIC(14,4),
    descuento_pct   NUMERIC(6,3)  DEFAULT 0,
    importe_bruto   NUMERIC(16,4),
    importe_neto    NUMERIC(16,4),
    moneda          VARCHAR(5)    DEFAULT 'MXN',
    hoja_origen     VARCHAR(100),  -- Nombre de la hoja Excel
    -- Control de carga
    etl_run_id      UUID,
    etl_loaded_at   TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    etl_source      VARCHAR(200)  DEFAULT 'excel_historico',
    UNIQUE (periodo_anio, periodo_mes, region, canal_venta, sku, cliente_id)
);

CREATE INDEX IF NOT EXISTS idx_ventas_hist_periodo ON public.ventas_historicas (periodo_anio, periodo_mes);
CREATE INDEX IF NOT EXISTS idx_ventas_hist_sku     ON public.ventas_historicas (sku);
CREATE INDEX IF NOT EXISTS idx_ventas_hist_region  ON public.ventas_historicas (region, canal_venta);

-- ─────────────────────────────────────────────────────────────
-- TABLA DESTINO: Tipos de cambio API (Escenario 4)
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.tipos_cambio (
    tc_id           BIGSERIAL    PRIMARY KEY,
    fecha           DATE         NOT NULL,
    base_currency   VARCHAR(5)   NOT NULL DEFAULT 'USD',
    target_currency VARCHAR(5)   NOT NULL,
    tasa            NUMERIC(20,8) NOT NULL CHECK (tasa > 0),
    fuente_api      VARCHAR(200),
    -- Control
    etl_run_id      UUID,
    etl_loaded_at   TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    UNIQUE (fecha, base_currency, target_currency)
);

CREATE INDEX IF NOT EXISTS idx_tc_fecha    ON public.tipos_cambio (fecha DESC);
CREATE INDEX IF NOT EXISTS idx_tc_pair     ON public.tipos_cambio (base_currency, target_currency, fecha DESC);

-- ─────────────────────────────────────────────────────────────
-- VISTA DE MONITOREO ETL
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW etl.v_etl_dashboard AS
SELECT
    r.run_id,
    r.run_name,
    r.triggered_by,
    r.started_at,
    r.finished_at,
    ROUND(EXTRACT(EPOCH FROM (r.finished_at - r.started_at))::numeric, 2) AS duration_sec,
    r.status,
    r.scenarios_ok,
    r.scenarios_err,
    r.total_rows_in,
    r.total_rows_out,
    (SELECT COUNT(*) FROM etl.etl_step_log s WHERE s.run_id = r.run_id)   AS total_steps,
    (SELECT COUNT(*) FROM etl.etl_step_log s
     WHERE s.run_id = r.run_id AND s.status = 'error')                    AS error_steps,
    (SELECT COUNT(*) FROM etl.rejected_rows rr WHERE rr.run_id = r.run_id) AS rejected_rows
FROM etl.etl_runs r
ORDER BY r.started_at DESC;

COMMENT ON VIEW etl.v_etl_dashboard IS
'Dashboard de ejecuciones ETL. Muestra métricas de cada run con conteos de pasos y filas rechazadas.';

ANALYZE;
