-- ============================================================
-- sql/03_encryption_and_antisqli.sql
-- Encriptación con pgcrypto + Stored Procedures anti-SQLi
-- ============================================================
-- ESTRATEGIA:
--   1. pgcrypto: cifrar columnas PII en reposo (AES-256)
--   2. Funciones de acceso: NUNCA concatenar SQL dinámico con input
--   3. Todos los SPs usan parámetros tipados ($1, $2, ...)
--   4. Validación de inputs antes de cualquier operación
--   5. SECURITY DEFINER + search_path fijo
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- PRERREQUISITO: pgcrypto debe estar instalado
-- ─────────────────────────────────────────────────────────────
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ─────────────────────────────────────────────────────────────
-- TABLA DE GESTIÓN DE CLAVES DE CIFRADO
-- La clave maestra NUNCA se almacena en BD; viene de env/vault
-- ─────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS security.encryption_config (
    key_id          SERIAL        PRIMARY KEY,
    key_name        VARCHAR(100)  UNIQUE NOT NULL,
    algorithm       VARCHAR(50)   NOT NULL DEFAULT 'aes256',
    key_version     INT           NOT NULL DEFAULT 1,
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    rotated_at      TIMESTAMPTZ,
    is_active       BOOLEAN       NOT NULL DEFAULT TRUE,
    description     TEXT
);

INSERT INTO security.encryption_config (key_name, algorithm, description) VALUES
    ('pii_key',      'aes256', 'Clave para cifrar email, RFC y teléfono de clientes'),
    ('payment_key',  'aes256', 'Clave para cifrar datos de pago (cuando aplique'),
    ('session_key',  'aes256', 'Clave para tokens de sesión')
ON CONFLICT (key_name) DO NOTHING;

-- ─────────────────────────────────────────────────────────────
-- TABLA DE CLIENTES CON COLUMNAS CIFRADAS
-- Patrón: columna original → columna _encrypted (BYTEA)
-- ─────────────────────────────────────────────────────────────

-- Agregar columnas de datos cifrados a clientes_maestros
ALTER TABLE public.clientes_maestros
    ADD COLUMN IF NOT EXISTS email_encrypted   BYTEA,
    ADD COLUMN IF NOT EXISTS rfc_encrypted     BYTEA,
    ADD COLUMN IF NOT EXISTS telefono_encrypted BYTEA;

COMMENT ON COLUMN public.clientes_maestros.email_encrypted IS
'Email cifrado con AES-256 via pgcrypto. La clave viene de $PII_KEY env var.
El campo email en texto plano se mantiene para compatibilidad legacy.
En producción: eliminar columna email y usar SOLO email_encrypted.';

-- ─────────────────────────────────────────────────────────────
-- FUNCIONES DE CIFRADO/DESCIFRADO (clave por parámetro)
-- La clave NUNCA se hardcodea; viene como parámetro
-- ─────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION security.encrypt_pii(
    p_plaintext TEXT,
    p_key       TEXT   -- Clave AES-256 como hex (32 bytes = 64 chars hex)
)
RETURNS BYTEA
LANGUAGE sql
STRICT
SECURITY DEFINER
SET search_path = security, public AS $$
    SELECT CASE
        WHEN p_plaintext IS NULL OR p_plaintext = '' THEN NULL
        ELSE pgp_sym_encrypt(
            p_plaintext,
            p_key,
            'cipher-algo=aes256,compress-algo=0'
        )
    END;
$$;

CREATE OR REPLACE FUNCTION security.decrypt_pii(
    p_ciphertext BYTEA,
    p_key        TEXT
)
RETURNS TEXT
LANGUAGE sql
STRICT
SECURITY DEFINER
SET search_path = security, public AS $$
    SELECT CASE
        WHEN p_ciphertext IS NULL THEN NULL
        ELSE pgp_sym_decrypt(p_ciphertext, p_key)
    END;
$$;

-- Función de hashing para búsqueda sin descifrar (HMAC)
CREATE OR REPLACE FUNCTION security.hash_for_search(
    p_plaintext TEXT,
    p_key       TEXT
)
RETURNS TEXT
LANGUAGE sql
STRICT
SECURITY DEFINER AS $$
    SELECT encode(hmac(lower(p_plaintext), p_key, 'sha256'), 'hex');
$$;

-- Agregar columna de hash para búsqueda de email sin descifrar
ALTER TABLE public.clientes_maestros
    ADD COLUMN IF NOT EXISTS email_hash TEXT;

CREATE INDEX IF NOT EXISTS idx_clientes_email_hash
    ON public.clientes_maestros (email_hash);

COMMENT ON COLUMN public.clientes_maestros.email_hash IS
'HMAC-SHA256 del email (en minúsculas). Permite buscar por email
sin necesidad de descifrar. No reversible.';

-- REVOKE acceso directo a funciones de cifrado
REVOKE ALL ON FUNCTION security.encrypt_pii FROM PUBLIC;
REVOKE ALL ON FUNCTION security.decrypt_pii FROM PUBLIC;
GRANT EXECUTE ON FUNCTION security.encrypt_pii TO api_backend, etl_worker, admin_db;
GRANT EXECUTE ON FUNCTION security.decrypt_pii TO api_backend, admin_db;   -- manager_bi NO puede descifrar
GRANT EXECUTE ON FUNCTION security.hash_for_search TO api_backend, etl_worker, admin_db;

-- ─────────────────────────────────────────────────────────────
-- STORED PROCEDURES SEGUROS (anti SQL injection)
-- ─────────────────────────────────────────────────────────────

-- ── SP 1: Buscar cliente por email (sin SQLi, con cifrado) ───
CREATE OR REPLACE FUNCTION security.fn_buscar_cliente_por_email(
    p_email     TEXT,
    p_pii_key   TEXT
)
RETURNS TABLE (
    cliente_id      INT,
    nombre_completo TEXT,
    segmento        TEXT,
    region          TEXT,
    activo          BOOLEAN
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = security, public AS $$
DECLARE
    v_email_hash TEXT;
BEGIN
    -- Validación de input: no puede ser NULL ni vacío
    IF p_email IS NULL OR trim(p_email) = '' THEN
        RAISE EXCEPTION 'email no puede ser nulo o vacío'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Validación de formato email básico
    IF p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
        RAISE EXCEPTION 'Formato de email inválido'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Buscar por hash (NUNCA por concatenación de string)
    v_email_hash := security.hash_for_search(lower(trim(p_email)), p_pii_key);

    RETURN QUERY
    SELECT
        c.cliente_id,
        c.nombre_completo,
        c.segmento,
        c.region,
        c.activo
    FROM public.clientes_maestros c
    WHERE c.email_hash = v_email_hash     -- Parámetro seguro, no concatenado
      AND c.activo = TRUE
      AND security.user_can_access_region(c.region);  -- RLS adicional
    -- NO USAR: WHERE 'email = ''' || p_email || ''''  ← SQLi vulnerable
END;
$$;

-- ── SP 2: Actualizar datos PII de un cliente ─────────────────
CREATE OR REPLACE PROCEDURE security.sp_actualizar_cliente_pii(
    p_cliente_id    INT,
    p_email         TEXT   DEFAULT NULL,
    p_telefono      TEXT   DEFAULT NULL,
    p_rfc           TEXT   DEFAULT NULL,
    p_pii_key       TEXT   DEFAULT NULL
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = security, public AS $$
DECLARE
    v_email_hash    TEXT;
    v_rows_affected INT;
BEGIN
    -- Validar que el cliente_id es un entero válido (ya garantizado por tipo)
    IF p_cliente_id IS NULL OR p_cliente_id <= 0 THEN
        RAISE EXCEPTION 'cliente_id inválido: %', p_cliente_id
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Validar email si se proporciona
    IF p_email IS NOT NULL THEN
        IF trim(p_email) = '' OR p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
            RAISE EXCEPTION 'Formato de email inválido: %', LEFT(p_email, 20)
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        v_email_hash := security.hash_for_search(lower(trim(p_email)), p_pii_key);
    END IF;

    -- Validar RFC (formato mexicano: 3-4 letras + 6 dígitos + 3 alfanum)
    IF p_rfc IS NOT NULL AND p_rfc !~ '^[A-Z&Ñ]{3,4}[0-9]{6}[A-Z0-9]{3}$' THEN
        RAISE EXCEPTION 'Formato de RFC inválido'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- UPDATE con parámetros tipados (NUNCA concatenación de SQL)
    UPDATE public.clientes_maestros SET
        email              = COALESCE(p_email,    email),
        telefono           = COALESCE(p_telefono, telefono),
        rfc                = COALESCE(p_rfc,      rfc),
        -- Actualizar versiones cifradas
        email_encrypted    = CASE WHEN p_email    IS NOT NULL AND p_pii_key IS NOT NULL
                                  THEN security.encrypt_pii(p_email, p_pii_key)
                                  ELSE email_encrypted END,
        telefono_encrypted = CASE WHEN p_telefono IS NOT NULL AND p_pii_key IS NOT NULL
                                  THEN security.encrypt_pii(p_telefono, p_pii_key)
                                  ELSE telefono_encrypted END,
        rfc_encrypted      = CASE WHEN p_rfc      IS NOT NULL AND p_pii_key IS NOT NULL
                                  THEN security.encrypt_pii(p_rfc, p_pii_key)
                                  ELSE rfc_encrypted END,
        email_hash         = COALESCE(v_email_hash, email_hash)
    WHERE cliente_id = p_cliente_id    -- Parámetro tipado INT, no concatenado
      AND security.user_can_access_region(region);  -- RLS en el SP

    GET DIAGNOSTICS v_rows_affected = ROW_COUNT;

    IF v_rows_affected = 0 THEN
        RAISE EXCEPTION 'Cliente % no encontrado o sin permisos de acceso', p_cliente_id
            USING ERRCODE = 'no_data_found';
    END IF;

    RAISE NOTICE 'Cliente % actualizado correctamente', p_cliente_id;
END;
$$;

-- ── SP 3: Buscar productos con filtros seguros ───────────────
CREATE OR REPLACE FUNCTION security.fn_buscar_productos(
    p_categoria     TEXT    DEFAULT NULL,
    p_precio_min    NUMERIC DEFAULT NULL,
    p_precio_max    NUMERIC DEFAULT NULL,
    p_activo        BOOLEAN DEFAULT TRUE,
    p_limit         INT     DEFAULT 50,
    p_offset        INT     DEFAULT 0
)
RETURNS TABLE (
    producto_id   INT,
    sku           TEXT,
    nombre        TEXT,
    categoria     TEXT,
    precio_lista  NUMERIC,
    activo        BOOLEAN
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = security, public AS $$
BEGIN
    -- Validar rangos de precios
    IF p_precio_min IS NOT NULL AND p_precio_min < 0 THEN
        RAISE EXCEPTION 'precio_min no puede ser negativo'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_precio_max IS NOT NULL AND p_precio_min IS NOT NULL
       AND p_precio_max < p_precio_min THEN
        RAISE EXCEPTION 'precio_max debe ser >= precio_min'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Limitar paginación para evitar ataques de extracción masiva
    p_limit  := LEAST(COALESCE(p_limit,  50), 200);  -- Máx 200 por página
    p_offset := GREATEST(COALESCE(p_offset, 0), 0);

    -- Query con parámetros ($1, $2...) — NO concatenación de SQL
    -- La categoría se pasa como parámetro, no interpolada en el SQL
    RETURN QUERY
    SELECT
        pm.producto_id,
        pm.sku,
        pm.nombre,
        pm.categoria,
        pm.precio_lista,
        pm.activo
    FROM public.productos_maestros pm
    WHERE (p_categoria  IS NULL OR pm.categoria = p_categoria)  -- = no LIKE para evitar wildcards
      AND (p_precio_min IS NULL OR pm.precio_lista >= p_precio_min)
      AND (p_precio_max IS NULL OR pm.precio_lista <= p_precio_max)
      AND (p_activo     IS NULL OR pm.activo = p_activo)
    ORDER BY pm.producto_id
    LIMIT p_limit OFFSET p_offset;
END;
$$;

-- ── SP 4: Registrar orden de forma segura ────────────────────
CREATE OR REPLACE FUNCTION security.fn_crear_orden(
    p_customer_id   INT,
    p_region        TEXT,
    p_channel       TEXT,
    p_status        TEXT DEFAULT 'pending'
)
RETURNS INT   -- Retorna el order_id creado
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = security, public AS $$
DECLARE
    v_order_id INT;
    v_valid_statuses TEXT[] := ARRAY['pending','confirmed','shipped','delivered','cancelled'];
    v_valid_channels TEXT[] := ARRAY['web','app','telefono','sucursal','marketplace'];
BEGIN
    -- Validar parámetros con listas blancas (whitelist) — no blacklist
    IF p_status  IS NOT NULL AND NOT (p_status  = ANY(v_valid_statuses)) THEN
        RAISE EXCEPTION 'status inválido: %. Valores permitidos: %',
            p_status, array_to_string(v_valid_statuses, ', ')
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF p_channel IS NOT NULL AND NOT (p_channel = ANY(v_valid_channels)) THEN
        RAISE EXCEPTION 'channel inválido: %. Valores permitidos: %',
            p_channel, array_to_string(v_valid_channels, ', ')
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF p_customer_id IS NULL OR p_customer_id <= 0 THEN
        RAISE EXCEPTION 'customer_id inválido: %', p_customer_id
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Verificar que el cliente existe y el usuario puede acceder a él (RLS)
    IF NOT security.user_can_access_customer(p_customer_id) THEN
        RAISE EXCEPTION 'Acceso denegado al cliente %', p_customer_id
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    -- INSERT con parámetros tipados — NUNCA concatenación
    INSERT INTO public.orders (
        external_customer_id,
        order_date,
        status,
        region,
        channel
    ) VALUES (
        p_customer_id,
        NOW(),
        COALESCE(p_status,  'pending'),
        p_region,
        COALESCE(p_channel, 'web')
    )
    RETURNING order_id INTO v_order_id;

    RETURN v_order_id;
END;
$$;

-- ── SP 5: Reporte de ventas por región (parámetros seguros) ──
CREATE OR REPLACE FUNCTION security.fn_reporte_ventas_region(
    p_region        TEXT    DEFAULT NULL,
    p_anio          INT     DEFAULT NULL,
    p_mes           INT     DEFAULT NULL
)
RETURNS TABLE (
    region          TEXT,
    periodo_anio    SMALLINT,
    periodo_mes     SMALLINT,
    total_ventas    BIGINT,
    importe_total   NUMERIC,
    ticket_promedio NUMERIC
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = security, public AS $$
BEGIN
    -- Validar año y mes con rangos explícitos
    IF p_anio IS NOT NULL AND p_anio NOT BETWEEN 2000 AND 2100 THEN
        RAISE EXCEPTION 'Año fuera de rango: %', p_anio
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_mes IS NOT NULL AND p_mes NOT BETWEEN 1 AND 12 THEN
        RAISE EXCEPTION 'Mes fuera de rango (1-12): %', p_mes
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    -- La región se pasa como parámetro tipado, RLS aplica sobre la tabla
    RETURN QUERY
    SELECT
        vh.region,
        vh.periodo_anio,
        vh.periodo_mes,
        COUNT(*)::BIGINT              AS total_ventas,
        ROUND(SUM(vh.importe_neto)::numeric, 2) AS importe_total,
        ROUND(AVG(vh.importe_neto)::numeric, 2) AS ticket_promedio
    FROM public.ventas_historicas vh
    WHERE (p_region IS NULL OR vh.region = p_region)  -- parámetro tipado
      AND (p_anio   IS NULL OR vh.periodo_anio = p_anio::SMALLINT)
      AND (p_mes    IS NULL OR vh.periodo_mes  = p_mes::SMALLINT)
      -- RLS aplica automáticamente (solo ve filas de su región)
    GROUP BY vh.region, vh.periodo_anio, vh.periodo_mes
    ORDER BY vh.periodo_anio DESC, vh.periodo_mes DESC, importe_total DESC;
END;
$$;

-- ─────────────────────────────────────────────────────────────
-- PERMISOS EN FUNCIONES SEGURAS
-- ─────────────────────────────────────────────────────────────
GRANT EXECUTE ON FUNCTION  security.fn_buscar_cliente_por_email TO api_backend, admin_db;
GRANT EXECUTE ON PROCEDURE security.sp_actualizar_cliente_pii   TO api_backend, admin_db;
GRANT EXECUTE ON FUNCTION  security.fn_buscar_productos         TO api_backend, manager_bi, readonly_public;
GRANT EXECUTE ON FUNCTION  security.fn_crear_orden              TO api_backend;
GRANT EXECUTE ON FUNCTION  security.fn_reporte_ventas_region    TO api_backend, manager_bi, admin_db;

-- ─────────────────────────────────────────────────────────────
-- MIGRACIÓN: cifrar datos existentes en clientes_maestros
-- IMPORTANTE: pasar la clave como parámetro, no hardcodeada
-- ─────────────────────────────────────────────────────────────
CREATE OR REPLACE PROCEDURE security.sp_encrypt_existing_pii(
    p_pii_key TEXT   -- Clave AES-256: 64 chars hexadecimales
)
LANGUAGE plpgsql
SECURITY DEFINER AS $$
DECLARE
    v_count INT := 0;
BEGIN
    -- Validar longitud de clave (debe ser al menos 32 chars para AES-256)
    IF length(p_pii_key) < 32 THEN
        RAISE EXCEPTION 'La clave PII debe tener al menos 32 caracteres'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Cifrar registros sin cifrado previo
    UPDATE public.clientes_maestros SET
        email_encrypted    = CASE WHEN email     IS NOT NULL
                                  THEN security.encrypt_pii(email, p_pii_key)
                                  ELSE NULL END,
        telefono_encrypted = CASE WHEN telefono  IS NOT NULL
                                  THEN security.encrypt_pii(telefono, p_pii_key)
                                  ELSE NULL END,
        rfc_encrypted      = CASE WHEN rfc       IS NOT NULL
                                  THEN security.encrypt_pii(rfc, p_pii_key)
                                  ELSE NULL END,
        email_hash         = CASE WHEN email     IS NOT NULL
                                  THEN security.hash_for_search(lower(email), p_pii_key)
                                  ELSE NULL END
    WHERE email_encrypted IS NULL   -- Solo los no cifrados
       OR email_hash      IS NULL;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RAISE NOTICE 'PII cifrado para % clientes', v_count;
END;
$$;

GRANT EXECUTE ON PROCEDURE security.sp_encrypt_existing_pii TO admin_db;

-- ─────────────────────────────────────────────────────────────
-- DEMOSTRACIÓN DE USO SEGURO vs INSEGURO
-- ─────────────────────────────────────────────────────────────
COMMENT ON FUNCTION security.fn_buscar_productos IS
$$FUNCIÓN ANTI-SQLI — Comparación:

INSEGURO (vulnerable a SQLi):
  EXECUTE ''SELECT * FROM productos WHERE categoria = '''''' || p_categoria || '''''';
  → Un atacante puede inyectar: '' OR 1=1 --

SEGURO (este SP):
  WHERE pm.categoria = p_categoria   ← parámetro tipado, escapado por PG
  → El driver de PG serializa p_categoria como literal, nunca como código SQL

VALIDACIONES ADICIONALES:
  - Lista blanca (whitelist) para status y channel
  - Límites máximos en LIMIT/OFFSET (anti data harvesting)
  - RLS activo: cada usuario solo ve sus regiones
  - SECURITY DEFINER + search_path fijo (anti schema hijacking)
$$;
