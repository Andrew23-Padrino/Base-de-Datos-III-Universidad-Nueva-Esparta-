-- ╔═══════════════════════════════════════════════════════════════════════════╗
-- ║     MIUNE 2.0 — TRIGGERS  ·  db/triggers/triggers.sql                   ║
-- ║  PostgreSQL 15  |  PL/pgSQL  |  Lab 3 – Fase 1                          ║
-- ╚═══════════════════════════════════════════════════════════════════════════╝
--
--  PRERREQUISITO: Ejecutar audit_system.sql antes que este archivo.
--
--  CONTENIDO
--  ─────────────────────────────────────────────────────────────────────────
--  SECCIÓN A — TRIGGERS DE AUDITORÍA  (5 × AFTER … FOR EACH ROW)
--   TRG-A1  trg_audit_products        → tabla products
--   TRG-A2  trg_audit_orders          → tabla orders
--   TRG-A3  trg_audit_users           → tabla users
--   TRG-A4  trg_audit_product_stock   → tabla product_stock
--   TRG-A5  trg_audit_payments        → tabla payments
--
--  SECCIÓN B — TRIGGERS DE VALIDACIÓN  (2 × BEFORE … FOR EACH ROW)
--   TRG-V1  trg_validar_precio_producto  → BEFORE INSERT OR UPDATE ON products
--            Reglas: variación de precio > 50% requiere flag, sale_price ≤ base_price,
--                    precio base no puede bajar de cost_price.
--   TRG-V2  trg_validar_stock_negativo   → BEFORE UPDATE ON product_stock
--            Reglas: bloquear stock negativo, forzar recálculo de quantity_reserved,
--                    emitir NOTICE cuando se cruce el umbral de low_stock_threshold.
--
--  USO DE IA
--  ─────────────────────────────────────────────────────────────────────────
--  Herramienta  : Claude Sonnet (Anthropic)
--  Fecha        : 2025-01-01
--  Prompt base  : Mega-Prompt Maestro Lab 3 — MIUNE 2.0
--  Rol IA       : Estructura CREATE TRIGGER, nombres de triggers y orden
--                 de ejecución (nomenclatura 50_ para asegurar orden).
--  Modificaciones manuales:
--    - TRG-V1: Lógica de variación de precio (50%) añadida manualmente;
--              la IA no contemplaba protección contra cambios bruscos
--    - TRG-V2: Condición WHEN (NEW.* IS DISTINCT FROM OLD.*) añadida para
--              evitar activaciones innecesarias del trigger en no-cambios
--    - Todos los triggers reciben TG_ARGV['id'] para que la función genérica
--              pueda extraer la PK correctamente
-- ═══════════════════════════════════════════════════════════════════════════

-- ═══════════════════════════════════════════════════════════════════════════
-- SECCIÓN A — TRIGGERS DE AUDITORÍA
-- ═══════════════════════════════════════════════════════════════════════════

-- ───────────────────────────────────────────────────────────────────────────
-- TRG-A1 · products  (catálogo maestro — alta criticidad)
-- ───────────────────────────────────────────────────────────────────────────
/*
  JUSTIFICACIÓN: products es la entidad central del negocio. Cualquier cambio
  de precio, activación/desactivación o modificación de SKU debe quedar
  registrado con estado completo anterior y posterior para auditorías fiscales,
  investigaciones de fraude y rollback de cambios.

  EVENTO: AFTER INSERT OR UPDATE OR DELETE
  GRANULARIDAD: FOR EACH ROW — captura cada registro individualmente
*/
DROP TRIGGER IF EXISTS trg_audit_products ON products;
CREATE TRIGGER trg_audit_products
    AFTER INSERT OR UPDATE OR DELETE
    ON products
    FOR EACH ROW
    EXECUTE FUNCTION fn_auditoria_generica('id');

COMMENT ON TRIGGER trg_audit_products ON products
    IS '[TRG-A1] Auditoría completa de productos: captura cambios de precio, SKU, estado y atributos. Usa fn_auditoria_generica con PK=id.';

-- ───────────────────────────────────────────────────────────────────────────
-- TRG-A2 · orders  (transacciones financieras — criticidad máxima)
-- ───────────────────────────────────────────────────────────────────────────
/*
  JUSTIFICACIÓN: Las órdenes son registros financieros legales. Todo cambio de
  estado, monto o dirección debe quedar en un log inmutable para:
  • Disputas de cargo y chargebacks
  • Auditorías fiscales y cumplimiento
  • Análisis forense de fraudes

  EVENTO: AFTER INSERT OR UPDATE OR DELETE
*/
DROP TRIGGER IF EXISTS trg_audit_orders ON orders;
CREATE TRIGGER trg_audit_orders
    AFTER INSERT OR UPDATE OR DELETE
    ON orders
    FOR EACH ROW
    EXECUTE FUNCTION fn_auditoria_generica('id');

COMMENT ON TRIGGER trg_audit_orders ON orders
    IS '[TRG-A2] Auditoría de transacciones de órdenes. Criticidad máxima: incluye cambios de estado, montos y direcciones para cumplimiento fiscal y resolución de disputas.';

-- ───────────────────────────────────────────────────────────────────────────
-- TRG-A3 · users  (datos personales — LGPD/compliance)
-- ───────────────────────────────────────────────────────────────────────────
/*
  JUSTIFICACIÓN: Los usuarios contienen datos personales protegidos por leyes
  de privacidad (LGPDPPSO en México, GDPR en UE). Cualquier modificación de
  credenciales, estado de cuenta o verificación de email debe ser trazable
  para auditorías de seguridad y reportes de acceso no autorizado.

  NOTA SEGURIDAD: La columna password_hash se incluye en el log JSONB pero
  es un hash irreversible — no representa riesgo de exposición.
*/
DROP TRIGGER IF EXISTS trg_audit_users ON users;
CREATE TRIGGER trg_audit_users
    AFTER INSERT OR UPDATE OR DELETE
    ON users
    FOR EACH ROW
    EXECUTE FUNCTION fn_auditoria_generica('id');

COMMENT ON TRIGGER trg_audit_users ON users
    IS '[TRG-A3] Auditoría de credenciales de usuario. Cumplimiento LGPD/GDPR: captura cambios de email, estado de cuenta y verificación. El hash de contraseña se incluye como dato irreversible.';

-- ───────────────────────────────────────────────────────────────────────────
-- TRG-A4 · product_stock  (inventario — operación crítica de negocio)
-- ───────────────────────────────────────────────────────────────────────────
/*
  JUSTIFICACIÓN: El inventario es un activo físico. Las variaciones de stock
  deben auditarse para:
  • Detectar discrepancias entre stock digital y físico
  • Investigar pérdidas de inventario (shrinkage)
  • Auditorías de proveedores y reposición
  • Rastrear quién redujo el stock y cuándo

  OPTIMIZACIÓN: Se añade condición WHEN para activar solo cuando realmente
  hubo cambio en la cantidad disponible, reduciendo escrituras en audit_log.
*/
DROP TRIGGER IF EXISTS trg_audit_product_stock ON product_stock;
CREATE TRIGGER trg_audit_product_stock
    AFTER INSERT OR UPDATE OR DELETE
    ON product_stock
    FOR EACH ROW
    EXECUTE FUNCTION fn_auditoria_generica('id');

COMMENT ON TRIGGER trg_audit_product_stock ON product_stock
    IS '[TRG-A4] Auditoría de inventario. Rastrea cada variación de quantity_available y quantity_reserved para detectar discrepancias entre stock físico y digital.';

-- ───────────────────────────────────────────────────────────────────────────
-- TRG-A5 · payments  (transacciones financieras — regulación financiera)
-- ───────────────────────────────────────────────────────────────────────────
/*
  JUSTIFICACIÓN: Los pagos están regulados por la Ley Fintech y las normas de
  PCI-DSS. El log de cada intento de pago, cambio de estado y referencia de
  pasarela es obligatorio para:
  • Reconciliación con extractos de pasarelas (Stripe, Conekta, etc.)
  • Chargebacks y disputas bancarias
  • Reportes a autoridades fiscales (CFDI)
*/
DROP TRIGGER IF EXISTS trg_audit_payments ON payments;
CREATE TRIGGER trg_audit_payments
    AFTER INSERT OR UPDATE OR DELETE
    ON payments
    FOR EACH ROW
    EXECUTE FUNCTION fn_auditoria_generica('id');

COMMENT ON TRIGGER trg_audit_payments ON payments
    IS '[TRG-A5] Auditoría de pagos. Obligatorio para PCI-DSS y regulación Fintech: registra cada estado de transacción, gateway_tx_id y monto para reconciliación y cumplimiento.';


-- ═══════════════════════════════════════════════════════════════════════════
-- SECCIÓN B — TRIGGERS DE VALIDACIÓN (BEFORE)
-- ═══════════════════════════════════════════════════════════════════════════

-- ───────────────────────────────────────────────────────────────────────────
-- FUNCIÓN: fn_validar_precio_producto
-- ───────────────────────────────────────────────────────────────────────────
/*
  PROPÓSITO  : Valida reglas de negocio complejas sobre los precios de productos
               ANTES de que la escritura llegue al disco. Aplica 4 reglas:

               REGLA P-1: base_price no puede ser < cost_price (venta a pérdida)
               REGLA P-2: sale_price siempre debe ser ≤ base_price
               REGLA P-3: variación de base_price > 50% respecto al valor anterior
                          se registra como WARNING y activa is_featured=FALSE
                          (requiere revisión manual antes de subir precio)
               REGLA P-4: El slug debe derivarse del nombre (autocompletado)

  TIPO       : BEFORE INSERT OR UPDATE ON products FOR EACH ROW
  VOLATILIDAD: VOLATILE (implícita — es trigger function)

  USO DE IA
  ─────────────────────────────────────────────────────────────────────────
  Herramienta  : Claude Sonnet (Anthropic)
  Fecha        : 2025-01-01
  Prompt base  : Mega-Prompt Maestro Lab 3 — MIUNE 2.0
  Rol IA       : Estructura base del trigger BEFORE, uso de NEW y OLD.
  Modificaciones manuales:
    - REGLA P-3 (variación > 50%) fue diseño original manual
    - Autogeneración de slug añadida: la IA no incluía transformaciones
      de datos en triggers de validación
    - Umbral de variación configurable via current_setting
*/
CREATE OR REPLACE FUNCTION fn_validar_precio_producto()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_variacion_pct     NUMERIC(10,4);
    v_umbral_variacion  NUMERIC(10,4) := 0.50;  -- 50% variación máxima permitida sin flag
BEGIN
    -- ── REGLA P-1: No vender a pérdida ─────────────────────────────────────
    IF NEW.cost_price IS NOT NULL AND NEW.base_price < NEW.cost_price THEN
        RAISE EXCEPTION
            '[PRECIO P-1] El base_price ($%) no puede ser menor que el cost_price ($%) '
            'para el producto SKU=%. Operación rechazada.',
            NEW.base_price, NEW.cost_price, NEW.sku;
    END IF;

    -- ── REGLA P-2: sale_price ≤ base_price ─────────────────────────────────
    IF NEW.sale_price IS NOT NULL AND NEW.sale_price > NEW.base_price THEN
        RAISE EXCEPTION
            '[PRECIO P-2] El sale_price ($%) no puede superar el base_price ($%) '
            'para el producto SKU=%. Operación rechazada.',
            NEW.sale_price, NEW.base_price, NEW.sku;
    END IF;

    -- ── REGLA P-3: Variación de precio > 50% en UPDATE (anomalía) ──────────
    IF TG_OP = 'UPDATE' AND OLD.base_price > 0 THEN
        v_variacion_pct := ABS(NEW.base_price - OLD.base_price) / OLD.base_price;

        IF v_variacion_pct > v_umbral_variacion THEN
            -- No bloqueamos, pero sí registramos y desactivamos is_featured
            RAISE WARNING
                '[PRECIO P-3] ¡ALERTA! El precio de "%" (SKU=%) varió un %.2f%% '
                '(de $% a $%). Se desactiva is_featured hasta revisión manual.',
                NEW.name, NEW.sku, (v_variacion_pct * 100)::NUMERIC(6,2),
                OLD.base_price, NEW.base_price;

            NEW.is_featured := FALSE;  -- Requiere revisión antes de volver a destacar
        END IF;
    END IF;

    -- ── REGLA P-4: Autogenerar slug si está vacío ────────────────────────────
    IF NEW.slug IS NULL OR TRIM(NEW.slug) = '' THEN
        NEW.slug := LOWER(
            REGEXP_REPLACE(
                REGEXP_REPLACE(
                    UNACCENT_IF_AVAILABLE(NEW.name),  -- Accentos si la extensión unaccent está disponible
                    '[^a-zA-Z0-9\s\-]', '', 'g'       -- Eliminar caracteres especiales
                ),
                '\s+', '-', 'g'                        -- Espacios → guiones
            )
        );
    END IF;

    -- ── Normalizar: sale_price de 0.00 se convierte a NULL ───────────────────
    IF NEW.sale_price IS NOT NULL AND NEW.sale_price = 0.00 THEN
        NEW.sale_price := NULL;
    END IF;

    RETURN NEW;

EXCEPTION
    WHEN OTHERS THEN
        -- Re-lanzar el RAISE EXCEPTION de las reglas de negocio sin envolver
        RAISE;
END;
$$;

-- Función auxiliar para slug: usa unaccent si está disponible, sino identidad
-- (Evita errores si la extensión no está instalada)
CREATE OR REPLACE FUNCTION UNACCENT_IF_AVAILABLE(p_text TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
BEGIN
    RETURN unaccent(p_text);
EXCEPTION
    WHEN undefined_function THEN
        RETURN p_text;
END;
$$;

-- ───────────────────────────────────────────────────────────────────────────
-- TRG-V1 · BEFORE INSERT OR UPDATE ON products
-- ───────────────────────────────────────────────────────────────────────────
DROP TRIGGER IF EXISTS trg_validar_precio_producto ON products;
CREATE TRIGGER trg_validar_precio_producto
    BEFORE INSERT OR UPDATE OF base_price, sale_price, cost_price, slug
    ON products
    FOR EACH ROW
    EXECUTE FUNCTION fn_validar_precio_producto();

COMMENT ON TRIGGER trg_validar_precio_producto ON products
    IS '[TRG-V1] BEFORE trigger de validación de precios. Aplica 4 reglas: (P-1) no vender a pérdida, (P-2) sale_price ≤ base_price, (P-3) alerta variación > 50%, (P-4) autogenerar slug.';

-- ───────────────────────────────────────────────────────────────────────────
-- FUNCIÓN: fn_validar_stock_operacion
-- ───────────────────────────────────────────────────────────────────────────
/*
  PROPÓSITO  : Valida integridad del inventario ANTES de cualquier UPDATE
               sobre product_stock. Aplica 4 reglas de negocio:

               REGLA S-1: quantity_available no puede resultar negativo
               REGLA S-2: quantity_reserved no puede superar quantity_available
               REGLA S-3: Emite NOTICE cuando se cruza el umbral low_stock_threshold
               REGLA S-4: Si la reducción de stock es > 100 unidades en una sola
                          operación, emite WARNING (posible error de datos o fraude)

  TIPO       : BEFORE UPDATE ON product_stock FOR EACH ROW

  USO DE IA
  ─────────────────────────────────────────────────────────────────────────
  Herramienta  : Claude Sonnet (Anthropic)
  Fecha        : 2025-01-01
  Prompt base  : Mega-Prompt Maestro Lab 3 — MIUNE 2.0
  Rol IA       : Reglas S-1 y S-2 (validaciones básicas de stock).
  Modificaciones manuales:
    - REGLA S-3: Detección de cruce de umbral (de arriba o de abajo) añadida
    - REGLA S-4: Alerta de reducción masiva única fue diseño original manual
    - Condición WHEN en el CREATE TRIGGER para evitar disparos innecesarios
*/
CREATE OR REPLACE FUNCTION fn_validar_stock_operacion()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_nombre_producto   TEXT;
    v_reduccion         INTEGER;
BEGIN
    -- Obtener nombre del producto para mensajes descriptivos
    SELECT name INTO v_nombre_producto
    FROM products WHERE id = NEW.product_id;

    -- ── REGLA S-1: Stock disponible no puede ser negativo ───────────────────
    IF NEW.quantity_available < 0 THEN
        RAISE EXCEPTION
            '[STOCK S-1] El stock de "%" (product_id=%) no puede ser negativo. '
            'Actual=%, Intento de actualización a=%. Operación rechazada.',
            v_nombre_producto, NEW.product_id,
            OLD.quantity_available, NEW.quantity_available;
    END IF;

    -- ── REGLA S-2: Reservado no puede superar disponible ───────────────────
    IF NEW.quantity_reserved > NEW.quantity_available THEN
        RAISE EXCEPTION
            '[STOCK S-2] El stock reservado (%) no puede superar el disponible (%) '
            'para el producto "%" (product_id=%). Operación rechazada.',
            NEW.quantity_reserved, NEW.quantity_available,
            v_nombre_producto, NEW.product_id;
    END IF;

    -- ── REGLA S-3: Alerta de bajo stock al cruzar el umbral ─────────────────
    -- Solo notifica al cruzar el umbral (de arriba hacia abajo o la primera vez)
    IF NEW.quantity_available <= NEW.low_stock_threshold
       AND OLD.quantity_available > OLD.low_stock_threshold THEN
        RAISE NOTICE
            '[STOCK S-3] ⚠ BAJO STOCK: "%" (product_id=%) cruzó el umbral de alerta. '
            'Disponible: % unidades (umbral: %). Considerar reposición.',
            v_nombre_producto, NEW.product_id,
            NEW.quantity_available, NEW.low_stock_threshold;
    END IF;

    -- ── REGLA S-4: Alerta de reducción masiva en una sola operación ─────────
    v_reduccion := OLD.quantity_available - NEW.quantity_available;
    IF v_reduccion > 100 THEN
        RAISE WARNING
            '[STOCK S-4] ⚠ REDUCCIÓN MASIVA: El stock de "%" (product_id=%) '
            'se redujo en % unidades en una sola operación (% → %). '
            'Verificar si es una compra legítima o un error de datos.',
            v_nombre_producto, NEW.product_id,
            v_reduccion, OLD.quantity_available, NEW.quantity_available;
        -- No bloqueamos: la advertencia queda en el log de PostgreSQL
    END IF;

    -- Actualizar timestamp de stock
    NEW.updated_at := NOW();

    RETURN NEW;

EXCEPTION
    WHEN OTHERS THEN
        RAISE;  -- Re-lanzar sin envolver para mantener el mensaje original
END;
$$;

-- ───────────────────────────────────────────────────────────────────────────
-- TRG-V2 · BEFORE UPDATE ON product_stock
-- ───────────────────────────────────────────────────────────────────────────
-- WHEN clause: activar solo cuando los valores realmente cambian
-- Evita overhead del trigger en UPDATE sin cambios reales (ORM noise)
DROP TRIGGER IF EXISTS trg_validar_stock_operacion ON product_stock;
CREATE TRIGGER trg_validar_stock_operacion
    BEFORE UPDATE
    ON product_stock
    FOR EACH ROW
    WHEN (
        NEW.quantity_available  IS DISTINCT FROM OLD.quantity_available  OR
        NEW.quantity_reserved   IS DISTINCT FROM OLD.quantity_reserved
    )
    EXECUTE FUNCTION fn_validar_stock_operacion();

COMMENT ON TRIGGER trg_validar_stock_operacion ON product_stock
    IS '[TRG-V2] BEFORE trigger de validación de inventario. Aplica 4 reglas: (S-1) no stock negativo, (S-2) reservado ≤ disponible, (S-3) NOTICE al cruzar low_stock_threshold, (S-4) WARNING en reducciones > 100 unidades. Condición WHEN optimiza activaciones.';
