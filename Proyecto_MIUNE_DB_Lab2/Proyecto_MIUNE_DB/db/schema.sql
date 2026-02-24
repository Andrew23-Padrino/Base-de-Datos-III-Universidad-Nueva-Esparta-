-- =============================================================================
--  PROYECTO MIUNE 2.0 — E-COMMERCE DATABASE SCHEMA
--  Engine : PostgreSQL 15
--  Author : Lead Data Architect — MIUNE Team
--  Version: 1.0.0
--  Date   : 2025-01-01
-- =============================================================================
-- Convenciones:
--   • snake_case en todos los identificadores
--   • Tablas en plural
--   • PKs: BIGINT GENERATED ALWAYS AS IDENTITY
--   • FKs nombradas: fk_<tabla_origen>__<tabla_destino>
--   • Precios: NUMERIC(12,2)
--   • Tiempos: TIMESTAMPTZ
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 0. LIMPIEZA TOTAL (orden respeta dependencias)
-- ---------------------------------------------------------------------------
DROP TABLE IF EXISTS audit_logs              CASCADE;
DROP TABLE IF EXISTS order_status_history    CASCADE;
DROP TABLE IF EXISTS payments                CASCADE;
DROP TABLE IF EXISTS invoices                CASCADE;
DROP TABLE IF EXISTS order_items             CASCADE;
DROP TABLE IF EXISTS orders                  CASCADE;
DROP TABLE IF EXISTS cart_items              CASCADE;
DROP TABLE IF EXISTS carts                   CASCADE;
DROP TABLE IF EXISTS product_stock           CASCADE;
DROP TABLE IF EXISTS products                CASCADE;
DROP TABLE IF EXISTS brands                  CASCADE;
DROP TABLE IF EXISTS categories              CASCADE;
DROP TABLE IF EXISTS addresses               CASCADE;
DROP TABLE IF EXISTS user_profiles           CASCADE;
DROP TABLE IF EXISTS users                   CASCADE;
DROP TABLE IF EXISTS roles                   CASCADE;
DROP TABLE IF EXISTS payment_methods         CASCADE;

DROP TYPE IF EXISTS order_status_enum        CASCADE;
DROP TYPE IF EXISTS payment_status_enum      CASCADE;
DROP TYPE IF EXISTS address_type_enum        CASCADE;
DROP TYPE IF EXISTS audit_action_enum        CASCADE;

-- ---------------------------------------------------------------------------
-- 1. TIPOS ENUM GLOBALES
-- ---------------------------------------------------------------------------

CREATE TYPE order_status_enum AS ENUM (
    'pending',          -- Pendiente de confirmación
    'confirmed',        -- Confirmado y en preparación
    'processing',       -- En proceso de empaque
    'shipped',          -- Enviado al transportista
    'delivered',        -- Entregado al cliente
    'cancelled',        -- Cancelado
    'refunded'          -- Reembolsado
);
COMMENT ON TYPE order_status_enum IS 'Estados posibles del ciclo de vida de una orden.';

CREATE TYPE payment_status_enum AS ENUM (
    'pending',          -- En espera de procesamiento
    'authorized',       -- Autorizado por pasarela
    'captured',         -- Capturado/cobrado
    'failed',           -- Fallido
    'refunded',         -- Reembolsado totalmente
    'partially_refunded'-- Reembolsado parcialmente
);
COMMENT ON TYPE payment_status_enum IS 'Estados del ciclo de vida de un pago.';

CREATE TYPE address_type_enum AS ENUM (
    'billing',          -- Dirección de facturación
    'shipping',         -- Dirección de entrega
    'both'              -- Usada para ambos propósitos
);
COMMENT ON TYPE address_type_enum IS 'Clasificación funcional de una dirección de usuario.';

CREATE TYPE audit_action_enum AS ENUM (
    'INSERT',
    'UPDATE',
    'DELETE'
);
COMMENT ON TYPE audit_action_enum IS 'Tipo de operación DML registrada en el log de auditoría.';

-- =============================================================================
-- MÓDULO DE IDENTIDAD
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 2. TABLA: roles
-- ---------------------------------------------------------------------------
CREATE TABLE roles (
    id          BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        VARCHAR(60)     NOT NULL UNIQUE,
    description TEXT,
    is_active   BOOLEAN         NOT NULL DEFAULT TRUE,
    created_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  roles             IS 'Catálogo de roles del sistema para control de acceso basado en roles (RBAC).';
COMMENT ON COLUMN roles.id          IS 'Identificador interno del rol.';
COMMENT ON COLUMN roles.name        IS 'Nombre único del rol (ej: admin, customer, vendor).';
COMMENT ON COLUMN roles.description IS 'Descripción del conjunto de permisos que agrupa este rol.';
COMMENT ON COLUMN roles.is_active   IS 'Permite desactivar un rol sin eliminarlo.';
COMMENT ON COLUMN roles.created_at  IS 'Marca de tiempo de creación (con zona horaria).';
COMMENT ON COLUMN roles.updated_at  IS 'Marca de tiempo de la última modificación.';

-- ---------------------------------------------------------------------------
-- 3. TABLA: users
-- ---------------------------------------------------------------------------
CREATE TABLE users (
    id                  BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    role_id             BIGINT          NOT NULL,
    email               VARCHAR(255)    NOT NULL UNIQUE,
    password_hash       VARCHAR(255)    NOT NULL,
    is_active           BOOLEAN         NOT NULL DEFAULT TRUE,
    email_verified_at   TIMESTAMPTZ,
    last_login_at       TIMESTAMPTZ,
    created_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_users__roles
        FOREIGN KEY (role_id) REFERENCES roles(id)
        ON DELETE RESTRICT
);

COMMENT ON TABLE  users                   IS 'Tabla maestra de credenciales de acceso al sistema. Separada del perfil para mayor seguridad.';
COMMENT ON COLUMN users.id                IS 'Identificador único del usuario en el sistema.';
COMMENT ON COLUMN users.role_id           IS 'FK al rol RBAC asignado. Un usuario tiene exactamente un rol activo.';
COMMENT ON COLUMN users.email             IS 'Correo electrónico único, usado como nombre de usuario para el login.';
COMMENT ON COLUMN users.password_hash     IS 'Hash bcrypt/argon2 de la contraseña. NUNCA se almacena en texto plano.';
COMMENT ON COLUMN users.is_active         IS 'Soft-delete: FALSE deshabilita el acceso sin borrar el registro.';
COMMENT ON COLUMN users.email_verified_at IS 'Timestamp de cuando el usuario verificó su correo. NULL = no verificado.';
COMMENT ON COLUMN users.last_login_at     IS 'Registro del último inicio de sesión exitoso para auditoría de seguridad.';

-- ---------------------------------------------------------------------------
-- 4. TABLA: user_profiles
-- ---------------------------------------------------------------------------
CREATE TABLE user_profiles (
    id              BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id         BIGINT          NOT NULL UNIQUE,
    first_name      VARCHAR(100)    NOT NULL,
    last_name       VARCHAR(100)    NOT NULL,
    phone           VARCHAR(20),
    avatar_url      TEXT,
    date_of_birth   DATE,
    gender          VARCHAR(20)     CHECK (gender IN ('male', 'female', 'non_binary', 'prefer_not_to_say')),
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_user_profiles__users
        FOREIGN KEY (user_id) REFERENCES users(id)
        ON DELETE CASCADE
);

COMMENT ON TABLE  user_profiles               IS 'Información pública y personal del usuario. Separada de users (1:1) para flexibilidad de consulta y seguridad.';
COMMENT ON COLUMN user_profiles.id            IS 'Identificador del perfil.';
COMMENT ON COLUMN user_profiles.user_id       IS 'FK a users. Relación 1:1 — un usuario tiene exactamente un perfil.';
COMMENT ON COLUMN user_profiles.first_name    IS 'Nombre(s) del usuario.';
COMMENT ON COLUMN user_profiles.last_name     IS 'Apellido(s) del usuario.';
COMMENT ON COLUMN user_profiles.phone         IS 'Número telefónico con código de país (ej: +521234567890).';
COMMENT ON COLUMN user_profiles.avatar_url    IS 'URL de la imagen de perfil almacenada en CDN/storage externo.';
COMMENT ON COLUMN user_profiles.date_of_birth IS 'Fecha de nacimiento para verificación de edad y marketing segmentado.';
COMMENT ON COLUMN user_profiles.gender        IS 'Género con CHECK constraint a valores permitidos.';

-- ---------------------------------------------------------------------------
-- 5. TABLA: addresses
-- ---------------------------------------------------------------------------
CREATE TABLE addresses (
    id              BIGINT              GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id         BIGINT              NOT NULL,
    address_type    address_type_enum   NOT NULL DEFAULT 'both',
    alias           VARCHAR(60),
    recipient_name  VARCHAR(200)        NOT NULL,
    street_line1    VARCHAR(255)        NOT NULL,
    street_line2    VARCHAR(255),
    city            VARCHAR(100)        NOT NULL,
    state_province  VARCHAR(100)        NOT NULL,
    postal_code     VARCHAR(20)         NOT NULL,
    country_code    CHAR(2)             NOT NULL DEFAULT 'MX',
    is_default      BOOLEAN             NOT NULL DEFAULT FALSE,
    created_at      TIMESTAMPTZ         NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ         NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_addresses__users
        FOREIGN KEY (user_id) REFERENCES users(id)
        ON DELETE CASCADE
);

COMMENT ON TABLE  addresses                 IS 'Direcciones múltiples por usuario. Soporta direcciones de facturación, envío o ambas.';
COMMENT ON COLUMN addresses.id              IS 'Identificador de la dirección.';
COMMENT ON COLUMN addresses.user_id         IS 'FK al propietario de la dirección.';
COMMENT ON COLUMN addresses.address_type    IS 'Clasificación funcional: billing, shipping o both.';
COMMENT ON COLUMN addresses.alias          IS 'Etiqueta amigable para el usuario (ej: "Casa", "Oficina").';
COMMENT ON COLUMN addresses.recipient_name  IS 'Nombre completo de quien recibe el paquete en esta dirección.';
COMMENT ON COLUMN addresses.street_line1    IS 'Primera línea de dirección: calle, número exterior.';
COMMENT ON COLUMN addresses.street_line2    IS 'Segunda línea opcional: número interior, colonia, departamento.';
COMMENT ON COLUMN addresses.city            IS 'Ciudad o municipio.';
COMMENT ON COLUMN addresses.state_province  IS 'Estado o provincia.';
COMMENT ON COLUMN addresses.postal_code     IS 'Código postal.';
COMMENT ON COLUMN addresses.country_code    IS 'Código ISO 3166-1 alpha-2 del país (ej: MX, US, ES).';
COMMENT ON COLUMN addresses.is_default      IS 'Indica si esta es la dirección predeterminada del usuario.';

-- =============================================================================
-- MÓDULO DE CATÁLOGO
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 6. TABLA: categories (jerárquica / auto-referencial)
-- ---------------------------------------------------------------------------
CREATE TABLE categories (
    id          BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    parent_id   BIGINT,
    name        VARCHAR(150)    NOT NULL,
    slug        VARCHAR(160)    NOT NULL UNIQUE,
    description TEXT,
    sort_order  SMALLINT        NOT NULL DEFAULT 0,
    is_active   BOOLEAN         NOT NULL DEFAULT TRUE,
    created_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_categories__categories
        FOREIGN KEY (parent_id) REFERENCES categories(id)
        ON DELETE RESTRICT
);

COMMENT ON TABLE  categories             IS 'Árbol de categorías jerárquico auto-referencial. NULL en parent_id indica categoría raíz.';
COMMENT ON COLUMN categories.id          IS 'Identificador de la categoría.';
COMMENT ON COLUMN categories.parent_id   IS 'FK a sí misma. NULL = categoría raíz. Permite jerarquías de N niveles.';
COMMENT ON COLUMN categories.name        IS 'Nombre de la categoría visible al usuario.';
COMMENT ON COLUMN categories.slug        IS 'Slug URL-friendly único para SEO (ej: electronica/smartphones).';
COMMENT ON COLUMN categories.description IS 'Descripción de la categoría para SEO y UX.';
COMMENT ON COLUMN categories.sort_order  IS 'Orden de presentación dentro del mismo nivel jerárquico.';
COMMENT ON COLUMN categories.is_active   IS 'Permite desactivar categorías sin eliminarlas.';

-- ---------------------------------------------------------------------------
-- 7. TABLA: brands
-- ---------------------------------------------------------------------------
CREATE TABLE brands (
    id          BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        VARCHAR(150)    NOT NULL UNIQUE,
    slug        VARCHAR(160)    NOT NULL UNIQUE,
    logo_url    TEXT,
    website_url TEXT,
    is_active   BOOLEAN         NOT NULL DEFAULT TRUE,
    created_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  brands             IS 'Catálogo de marcas o fabricantes de los productos.';
COMMENT ON COLUMN brands.id          IS 'Identificador de la marca.';
COMMENT ON COLUMN brands.name        IS 'Nombre comercial único de la marca.';
COMMENT ON COLUMN brands.slug        IS 'Slug URL-friendly para filtros de catálogo por marca.';
COMMENT ON COLUMN brands.logo_url    IS 'URL del logotipo de la marca en CDN.';
COMMENT ON COLUMN brands.website_url IS 'Sitio web oficial de la marca.';

-- ---------------------------------------------------------------------------
-- 8. TABLA: products
-- ---------------------------------------------------------------------------
CREATE TABLE products (
    id              BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    category_id     BIGINT          NOT NULL,
    brand_id        BIGINT,
    sku             VARCHAR(100)    NOT NULL UNIQUE,
    name            VARCHAR(255)    NOT NULL,
    slug            VARCHAR(270)    NOT NULL UNIQUE,
    description     TEXT,
    short_desc      VARCHAR(500),
    base_price      NUMERIC(12,2)   NOT NULL CHECK (base_price >= 0),
    sale_price      NUMERIC(12,2)   CHECK (sale_price >= 0),
    cost_price      NUMERIC(12,2)   CHECK (cost_price >= 0),
    weight_kg       NUMERIC(8,3),
    is_active       BOOLEAN         NOT NULL DEFAULT TRUE,
    is_featured     BOOLEAN         NOT NULL DEFAULT FALSE,
    meta_title      VARCHAR(255),
    meta_desc       VARCHAR(500),
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_products__categories
        FOREIGN KEY (category_id) REFERENCES categories(id)
        ON DELETE RESTRICT,

    CONSTRAINT fk_products__brands
        FOREIGN KEY (brand_id) REFERENCES brands(id)
        ON DELETE SET NULL,

    CONSTRAINT chk_products_sale_price
        CHECK (sale_price IS NULL OR sale_price <= base_price)
);

COMMENT ON TABLE  products              IS 'Catálogo maestro de productos disponibles en el e-commerce.';
COMMENT ON COLUMN products.id           IS 'Identificador del producto.';
COMMENT ON COLUMN products.category_id  IS 'FK a la categoría hoja asignada al producto.';
COMMENT ON COLUMN products.brand_id     IS 'FK a la marca. SET NULL si la marca es eliminada.';
COMMENT ON COLUMN products.sku          IS 'Stock Keeping Unit: código único interno de referencia del producto.';
COMMENT ON COLUMN products.name         IS 'Nombre comercial completo del producto.';
COMMENT ON COLUMN products.slug         IS 'URL SEO-friendly del producto.';
COMMENT ON COLUMN products.description  IS 'Descripción larga en formato HTML/Markdown.';
COMMENT ON COLUMN products.short_desc   IS 'Descripción corta para listados y tarjetas de producto.';
COMMENT ON COLUMN products.base_price   IS 'Precio de lista sin descuento. NUMERIC(12,2) evita errores de coma flotante.';
COMMENT ON COLUMN products.sale_price   IS 'Precio con descuento activo. CHECK garantiza que sea <= base_price.';
COMMENT ON COLUMN products.cost_price   IS 'Precio de costo interno para cálculo de margen. Información confidencial.';
COMMENT ON COLUMN products.weight_kg    IS 'Peso en kilogramos para cálculo de envío.';
COMMENT ON COLUMN products.is_active    IS 'Soft-delete: FALSE oculta el producto del catálogo.';
COMMENT ON COLUMN products.is_featured  IS 'TRUE expone el producto en secciones destacadas del storefront.';
COMMENT ON COLUMN products.meta_title   IS 'Título SEO para motores de búsqueda.';
COMMENT ON COLUMN products.meta_desc    IS 'Meta descripción SEO.';

-- ---------------------------------------------------------------------------
-- 9. TABLA: product_stock
-- ---------------------------------------------------------------------------
CREATE TABLE product_stock (
    id                  BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id          BIGINT          NOT NULL UNIQUE,
    quantity_available  INT             NOT NULL DEFAULT 0 CHECK (quantity_available >= 0),
    quantity_reserved   INT             NOT NULL DEFAULT 0 CHECK (quantity_reserved >= 0),
    low_stock_threshold INT             NOT NULL DEFAULT 5,
    allow_backorder     BOOLEAN         NOT NULL DEFAULT FALSE,
    updated_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_product_stock__products
        FOREIGN KEY (product_id) REFERENCES products(id)
        ON DELETE CASCADE
);

COMMENT ON TABLE  product_stock                      IS 'Control de inventario dinámico 1:1 con products. Separado para evitar locks en la tabla de catálogo durante ventas.';
COMMENT ON COLUMN product_stock.id                   IS 'Identificador del registro de stock.';
COMMENT ON COLUMN product_stock.product_id           IS 'FK 1:1 al producto. UNIQUE garantiza un único registro por producto.';
COMMENT ON COLUMN product_stock.quantity_available   IS 'Unidades físicamente disponibles para nuevas órdenes.';
COMMENT ON COLUMN product_stock.quantity_reserved    IS 'Unidades reservadas por órdenes en estado pending/confirmed.';
COMMENT ON COLUMN product_stock.low_stock_threshold  IS 'Umbral para disparar alertas de bajo inventario.';
COMMENT ON COLUMN product_stock.allow_backorder      IS 'TRUE permite vender aunque quantity_available sea 0.';

-- =============================================================================
-- MÓDULO TRANSACCIONAL
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 10. TABLA: payment_methods
-- ---------------------------------------------------------------------------
CREATE TABLE payment_methods (
    id          BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        VARCHAR(100)    NOT NULL UNIQUE,
    provider    VARCHAR(100),
    is_active   BOOLEAN         NOT NULL DEFAULT TRUE,
    created_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  payment_methods          IS 'Catálogo de métodos de pago disponibles (tarjeta, OXXO, transferencia, etc.).';
COMMENT ON COLUMN payment_methods.id       IS 'Identificador del método de pago.';
COMMENT ON COLUMN payment_methods.name     IS 'Nombre descriptivo del método (ej: Tarjeta de Crédito/Débito).';
COMMENT ON COLUMN payment_methods.provider IS 'Proveedor o pasarela que procesa este método (ej: Stripe, Conekta, PayPal).';
COMMENT ON COLUMN payment_methods.is_active IS 'Permite deshabilitar métodos sin eliminarlos del historial.';

-- ---------------------------------------------------------------------------
-- 11. TABLA: carts
-- ---------------------------------------------------------------------------
CREATE TABLE carts (
    id          BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id     BIGINT          NOT NULL UNIQUE,
    coupon_code VARCHAR(50),
    notes       TEXT,
    created_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_carts__users
        FOREIGN KEY (user_id) REFERENCES users(id)
        ON DELETE CASCADE
);

COMMENT ON TABLE  carts             IS 'Carrito de compras activo por usuario. Relación 1:1 (un carrito activo por usuario).';
COMMENT ON COLUMN carts.id          IS 'Identificador del carrito.';
COMMENT ON COLUMN carts.user_id     IS 'FK al usuario propietario del carrito. UNIQUE = 1 carrito activo por usuario.';
COMMENT ON COLUMN carts.coupon_code IS 'Código de cupón aplicado al carrito, pendiente de validación.';
COMMENT ON COLUMN carts.notes       IS 'Notas opcionales del cliente para su pedido.';

-- ---------------------------------------------------------------------------
-- 12. TABLA: cart_items
-- ---------------------------------------------------------------------------
CREATE TABLE cart_items (
    id          BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    cart_id     BIGINT          NOT NULL,
    product_id  BIGINT          NOT NULL,
    quantity    INT             NOT NULL DEFAULT 1 CHECK (quantity > 0),
    added_at    TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_cart_items__carts
        FOREIGN KEY (cart_id) REFERENCES carts(id)
        ON DELETE CASCADE,

    CONSTRAINT fk_cart_items__products
        FOREIGN KEY (product_id) REFERENCES products(id)
        ON DELETE CASCADE,

    CONSTRAINT uq_cart_items_cart_product
        UNIQUE (cart_id, product_id)
);

COMMENT ON TABLE  cart_items            IS 'Líneas de producto dentro de un carrito. Un producto aparece una sola vez por carrito.';
COMMENT ON COLUMN cart_items.id         IS 'Identificador de la línea de carrito.';
COMMENT ON COLUMN cart_items.cart_id    IS 'FK al carrito contenedor.';
COMMENT ON COLUMN cart_items.product_id IS 'FK al producto agregado. CASCADE elimina si el producto es removido.';
COMMENT ON COLUMN cart_items.quantity   IS 'Cantidad del producto. CHECK garantiza mínimo 1 unidad.';

-- ---------------------------------------------------------------------------
-- 13. TABLA: orders
-- ---------------------------------------------------------------------------
CREATE TABLE orders (
    id                  BIGINT              GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id             BIGINT              NOT NULL,
    shipping_address_id BIGINT              NOT NULL,
    billing_address_id  BIGINT              NOT NULL,
    status              order_status_enum   NOT NULL DEFAULT 'pending',
    subtotal            NUMERIC(12,2)       NOT NULL CHECK (subtotal >= 0),
    discount_amount     NUMERIC(12,2)       NOT NULL DEFAULT 0.00 CHECK (discount_amount >= 0),
    tax_amount          NUMERIC(12,2)       NOT NULL DEFAULT 0.00 CHECK (tax_amount >= 0),
    shipping_cost       NUMERIC(12,2)       NOT NULL DEFAULT 0.00 CHECK (shipping_cost >= 0),
    total_amount        NUMERIC(12,2)       NOT NULL CHECK (total_amount >= 0),
    coupon_code         VARCHAR(50),
    customer_notes      TEXT,
    internal_notes      TEXT,
    ordered_at          TIMESTAMPTZ         NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ         NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_orders__users
        FOREIGN KEY (user_id) REFERENCES users(id)
        ON DELETE RESTRICT,

    CONSTRAINT fk_orders__addresses_shipping
        FOREIGN KEY (shipping_address_id) REFERENCES addresses(id)
        ON DELETE RESTRICT,

    CONSTRAINT fk_orders__addresses_billing
        FOREIGN KEY (billing_address_id) REFERENCES addresses(id)
        ON DELETE RESTRICT,

    CONSTRAINT chk_orders_total
        CHECK (total_amount = subtotal - discount_amount + tax_amount + shipping_cost)
);

COMMENT ON TABLE  orders                       IS 'Cabecera de la orden de compra. Registra el snapshot financiero al momento de la compra.';
COMMENT ON COLUMN orders.id                    IS 'Identificador de la orden.';
COMMENT ON COLUMN orders.user_id               IS 'FK al cliente que generó la orden. RESTRICT protege historial.';
COMMENT ON COLUMN orders.shipping_address_id   IS 'FK a la dirección de envío snapshot al momento de la orden.';
COMMENT ON COLUMN orders.billing_address_id    IS 'FK a la dirección de facturación snapshot al momento de la orden.';
COMMENT ON COLUMN orders.status                IS 'Estado actual del ciclo de vida de la orden.';
COMMENT ON COLUMN orders.subtotal              IS 'Suma de (precio × cantidad) de todos los ítems sin impuestos ni descuentos.';
COMMENT ON COLUMN orders.discount_amount       IS 'Monto total de descuentos/cupones aplicados.';
COMMENT ON COLUMN orders.tax_amount            IS 'Impuestos calculados (IVA, etc.).';
COMMENT ON COLUMN orders.shipping_cost         IS 'Costo del envío.';
COMMENT ON COLUMN orders.total_amount          IS 'Total final. CHECK garantiza consistencia: subtotal - descuento + impuesto + envío.';
COMMENT ON COLUMN orders.coupon_code           IS 'Cupón aplicado a la orden para trazabilidad.';
COMMENT ON COLUMN orders.customer_notes        IS 'Notas del cliente para el pedido (instrucciones de entrega, etc.).';
COMMENT ON COLUMN orders.internal_notes        IS 'Notas internas del equipo de operaciones. Nunca visible al cliente.';

-- ---------------------------------------------------------------------------
-- 14. TABLA: order_items
-- ---------------------------------------------------------------------------
CREATE TABLE order_items (
    id              BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id        BIGINT          NOT NULL,
    product_id      BIGINT          NOT NULL,
    product_name    VARCHAR(255)    NOT NULL,
    product_sku     VARCHAR(100)    NOT NULL,
    unit_price      NUMERIC(12,2)   NOT NULL CHECK (unit_price >= 0),
    quantity        INT             NOT NULL CHECK (quantity > 0),
    discount_pct    NUMERIC(5,2)    NOT NULL DEFAULT 0.00 CHECK (discount_pct BETWEEN 0 AND 100),
    line_total      NUMERIC(12,2)   NOT NULL CHECK (line_total >= 0),

    CONSTRAINT fk_order_items__orders
        FOREIGN KEY (order_id) REFERENCES orders(id)
        ON DELETE CASCADE,

    CONSTRAINT fk_order_items__products
        FOREIGN KEY (product_id) REFERENCES products(id)
        ON DELETE RESTRICT
);

COMMENT ON TABLE  order_items                IS 'Líneas de detalle de una orden. product_name y sku se desnormalizan como snapshot histórico.';
COMMENT ON COLUMN order_items.id             IS 'Identificador de la línea.';
COMMENT ON COLUMN order_items.order_id       IS 'FK a la orden padre.';
COMMENT ON COLUMN order_items.product_id     IS 'FK al producto. RESTRICT impide borrar productos con historial.';
COMMENT ON COLUMN order_items.product_name   IS 'Nombre del producto al momento de la compra (snapshot). Protege contra cambios futuros.';
COMMENT ON COLUMN order_items.product_sku    IS 'SKU del producto al momento de la compra (snapshot).';
COMMENT ON COLUMN order_items.unit_price     IS 'Precio unitario al momento de la compra (snapshot).';
COMMENT ON COLUMN order_items.quantity       IS 'Cantidad de unidades compradas.';
COMMENT ON COLUMN order_items.discount_pct   IS 'Porcentaje de descuento aplicado a esta línea.';
COMMENT ON COLUMN order_items.line_total     IS 'Total de la línea: unit_price × quantity × (1 - discount_pct/100).';

-- ---------------------------------------------------------------------------
-- 15. TABLA: invoices
-- ---------------------------------------------------------------------------
CREATE TABLE invoices (
    id              BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id        BIGINT          NOT NULL UNIQUE,
    invoice_number  VARCHAR(30)     NOT NULL UNIQUE,
    issued_at       TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    due_date        DATE,
    pdf_url         TEXT,
    tax_id          VARCHAR(20),
    notes           TEXT,
    created_at      TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_invoices__orders
        FOREIGN KEY (order_id) REFERENCES orders(id)
        ON DELETE RESTRICT
);

COMMENT ON TABLE  invoices                  IS 'Facturación asociada a una orden. Relación 1:1 con orders.';
COMMENT ON COLUMN invoices.id               IS 'Identificador de la factura.';
COMMENT ON COLUMN invoices.order_id         IS 'FK 1:1 a la orden facturada. UNIQUE garantiza una sola factura por orden.';
COMMENT ON COLUMN invoices.invoice_number   IS 'Número de factura con formato fiscal (ej: MIUNE-2025-0001).';
COMMENT ON COLUMN invoices.issued_at        IS 'Fecha y hora de emisión de la factura.';
COMMENT ON COLUMN invoices.due_date         IS 'Fecha límite de pago para pagos a plazo.';
COMMENT ON COLUMN invoices.pdf_url          IS 'URL al PDF de la factura generado y almacenado en storage.';
COMMENT ON COLUMN invoices.tax_id           IS 'RFC o ID fiscal del cliente para facturación.';

-- =============================================================================
-- MÓDULO DE LOGÍSTICA / AUDITORÍA
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 16. TABLA: payments
-- ---------------------------------------------------------------------------
CREATE TABLE payments (
    id                  BIGINT                  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id            BIGINT                  NOT NULL,
    payment_method_id   BIGINT                  NOT NULL,
    status              payment_status_enum     NOT NULL DEFAULT 'pending',
    amount              NUMERIC(12,2)           NOT NULL CHECK (amount > 0),
    currency_code       CHAR(3)                 NOT NULL DEFAULT 'MXN',
    gateway_tx_id       VARCHAR(255),
    gateway_response    JSONB,
    paid_at             TIMESTAMPTZ,
    created_at          TIMESTAMPTZ             NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ             NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_payments__orders
        FOREIGN KEY (order_id) REFERENCES orders(id)
        ON DELETE RESTRICT,

    CONSTRAINT fk_payments__payment_methods
        FOREIGN KEY (payment_method_id) REFERENCES payment_methods(id)
        ON DELETE RESTRICT
);

COMMENT ON TABLE  payments                      IS 'Registro de transacciones de pago asociadas a órdenes. Una orden puede tener múltiples intentos.';
COMMENT ON COLUMN payments.id                   IS 'Identificador del pago.';
COMMENT ON COLUMN payments.order_id             IS 'FK a la orden que se está pagando.';
COMMENT ON COLUMN payments.payment_method_id    IS 'FK al método de pago utilizado.';
COMMENT ON COLUMN payments.status               IS 'Estado del pago en la pasarela.';
COMMENT ON COLUMN payments.amount               IS 'Monto cobrado en esta transacción.';
COMMENT ON COLUMN payments.currency_code        IS 'Código ISO 4217 de la moneda (ej: MXN, USD).';
COMMENT ON COLUMN payments.gateway_tx_id        IS 'ID de transacción devuelto por la pasarela de pago (Stripe charge_id, etc.).';
COMMENT ON COLUMN payments.gateway_response     IS 'Respuesta JSON completa de la pasarela para trazabilidad y debug.';
COMMENT ON COLUMN payments.paid_at              IS 'Timestamp exacto de confirmación del pago por la pasarela.';

-- ---------------------------------------------------------------------------
-- 17. TABLA: order_status_history
-- ---------------------------------------------------------------------------
CREATE TABLE order_status_history (
    id              BIGINT              GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id        BIGINT              NOT NULL,
    changed_by      BIGINT,
    previous_status order_status_enum,
    new_status      order_status_enum   NOT NULL,
    notes           TEXT,
    changed_at      TIMESTAMPTZ         NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_order_status_history__orders
        FOREIGN KEY (order_id) REFERENCES orders(id)
        ON DELETE CASCADE,

    CONSTRAINT fk_order_status_history__users
        FOREIGN KEY (changed_by) REFERENCES users(id)
        ON DELETE SET NULL
);

COMMENT ON TABLE  order_status_history                  IS 'Bitácora inmutable del historial de cambios de estado de cada orden.';
COMMENT ON COLUMN order_status_history.id               IS 'Identificador del evento de cambio de estado.';
COMMENT ON COLUMN order_status_history.order_id         IS 'FK a la orden cuyo estado cambió.';
COMMENT ON COLUMN order_status_history.changed_by       IS 'FK al usuario (admin/sistema) que realizó el cambio. NULL si fue automatizado.';
COMMENT ON COLUMN order_status_history.previous_status  IS 'Estado anterior. NULL en el primer registro de la orden.';
COMMENT ON COLUMN order_status_history.new_status       IS 'Nuevo estado asignado.';
COMMENT ON COLUMN order_status_history.notes            IS 'Justificación o comentario del cambio de estado.';
COMMENT ON COLUMN order_status_history.changed_at       IS 'Timestamp exacto del cambio.';

-- ---------------------------------------------------------------------------
-- 18. TABLA: audit_logs
-- ---------------------------------------------------------------------------
CREATE TABLE audit_logs (
    id              BIGINT              GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name      VARCHAR(100)        NOT NULL,
    record_id       BIGINT              NOT NULL,
    action          audit_action_enum   NOT NULL,
    changed_by      BIGINT,
    old_values      JSONB,
    new_values      JSONB,
    ip_address      INET,
    user_agent      TEXT,
    created_at      TIMESTAMPTZ         NOT NULL DEFAULT NOW(),

    CONSTRAINT fk_audit_logs__users
        FOREIGN KEY (changed_by) REFERENCES users(id)
        ON DELETE SET NULL
);

COMMENT ON TABLE  audit_logs              IS 'Log de auditoría genérico para rastrear todos los cambios DML críticos del sistema.';
COMMENT ON COLUMN audit_logs.id           IS 'Identificador del log de auditoría.';
COMMENT ON COLUMN audit_logs.table_name   IS 'Nombre de la tabla afectada (ej: products, orders).';
COMMENT ON COLUMN audit_logs.record_id    IS 'PK del registro afectado en la tabla auditada.';
COMMENT ON COLUMN audit_logs.action       IS 'Tipo de operación: INSERT, UPDATE o DELETE.';
COMMENT ON COLUMN audit_logs.changed_by   IS 'FK al usuario que ejecutó la operación. NULL si fue sistema/trigger.';
COMMENT ON COLUMN audit_logs.old_values   IS 'Valores anteriores del registro en formato JSONB (NULL en INSERT).';
COMMENT ON COLUMN audit_logs.new_values   IS 'Valores nuevos del registro en formato JSONB (NULL en DELETE).';
COMMENT ON COLUMN audit_logs.ip_address   IS 'IP del cliente que originó la operación para trazabilidad de seguridad.';
COMMENT ON COLUMN audit_logs.user_agent   IS 'User-Agent del cliente HTTP para análisis forense.';

-- =============================================================================
-- ÍNDICES DE PERFORMANCE
-- =============================================================================

-- IDX-01: Búsqueda de usuarios por email (login, recuperación de contraseña)
-- Tipo: B-Tree sobre columna UNIQUE (el UNIQUE ya crea un índice, aquí es documentación)
-- Aceleración: Lookup O(log n) en queries: SELECT * FROM users WHERE email = $1
CREATE INDEX IF NOT EXISTS idx_users_email
    ON users(email);
COMMENT ON INDEX idx_users_email IS 'IDX-01: Acelera el lookup de usuario por email en el proceso de autenticación.';

-- IDX-02: Búsqueda de productos por categoría + estado activo (listados de catálogo)
-- Tipo: B-Tree compuesto
-- Aceleración: SELECT * FROM products WHERE category_id = $1 AND is_active = TRUE ORDER BY name
CREATE INDEX IF NOT EXISTS idx_products_category_active
    ON products(category_id, is_active);
COMMENT ON INDEX idx_products_category_active IS 'IDX-02: Optimiza filtrado de productos por categoría. Clave en páginas de catálogo con millones de SKUs.';

-- IDX-03: Búsqueda de órdenes por usuario y estado (panel de cliente y admin)
-- Tipo: B-Tree compuesto
-- Aceleración: SELECT * FROM orders WHERE user_id = $1 AND status = 'pending'
CREATE INDEX IF NOT EXISTS idx_orders_user_status
    ON orders(user_id, status);
COMMENT ON INDEX idx_orders_user_status IS 'IDX-03: Acelera la consulta del historial de órdenes por cliente filtradas por estado. Esencial en el dashboard de usuario.';

-- IDX-04: Búsqueda fulltext de productos por nombre (barra de búsqueda del storefront)
-- Tipo: GIN con tsvector generado
-- Aceleración: SELECT * FROM products WHERE to_tsvector('spanish', name) @@ plainto_tsquery($1)
CREATE INDEX IF NOT EXISTS idx_products_name_fts
    ON products USING GIN (to_tsvector('spanish', name || ' ' || COALESCE(short_desc, '')));
COMMENT ON INDEX idx_products_name_fts IS 'IDX-04: Índice GIN para búsqueda fulltext sobre nombre y descripción corta. Soporta la barra de búsqueda con miles de productos.';

-- IDX-05: Auditoría por tabla y fecha (reportes forenses y de cumplimiento)
-- Tipo: B-Tree compuesto
-- Aceleración: SELECT * FROM audit_logs WHERE table_name = 'orders' AND created_at > NOW() - INTERVAL '7 days'
CREATE INDEX IF NOT EXISTS idx_audit_logs_table_date
    ON audit_logs(table_name, created_at DESC);
COMMENT ON INDEX idx_audit_logs_table_date IS 'IDX-05: Optimiza la extracción de logs de auditoría por entidad en rangos de fecha. Crítico para reportes de cumplimiento.';

-- IDX-06: Stock por producto (consultas frecuentes de disponibilidad)
-- Tipo: B-Tree (complementa la UNIQUE ya existente con un partial index)
-- Aceleración: SELECT * FROM product_stock WHERE product_id = $1 AND quantity_available > 0
CREATE INDEX IF NOT EXISTS idx_product_stock_available
    ON product_stock(product_id)
    WHERE quantity_available > 0;
COMMENT ON INDEX idx_product_stock_available IS 'IDX-06: Partial index para productos con stock. Reduce el conjunto de datos indexados y acelera verificaciones de disponibilidad.';

-- IDX-07: Items de carrito por carrito (render del carrito)
CREATE INDEX IF NOT EXISTS idx_cart_items_cart_id
    ON cart_items(cart_id);
COMMENT ON INDEX idx_cart_items_cart_id IS 'IDX-07: Acelera la recuperación de todos los ítems de un carrito específico.';

-- =============================================================================
-- FUNCIÓN DE AUDITORÍA GENÉRICA (TRIGGER)
-- =============================================================================

CREATE OR REPLACE FUNCTION fn_audit_trigger()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        INSERT INTO audit_logs (table_name, record_id, action, old_values, new_values)
        VALUES (TG_TABLE_NAME, OLD.id, 'DELETE', to_jsonb(OLD), NULL);
        RETURN OLD;
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO audit_logs (table_name, record_id, action, old_values, new_values)
        VALUES (TG_TABLE_NAME, NEW.id, 'UPDATE', to_jsonb(OLD), to_jsonb(NEW));
        RETURN NEW;
    ELSIF TG_OP = 'INSERT' THEN
        INSERT INTO audit_logs (table_name, record_id, action, old_values, new_values)
        VALUES (TG_TABLE_NAME, NEW.id, 'INSERT', NULL, to_jsonb(NEW));
        RETURN NEW;
    END IF;
END;
$$;

COMMENT ON FUNCTION fn_audit_trigger() IS 'Función genérica de trigger para poblar audit_logs automáticamente en cualquier tabla crítica.';

-- Registrar trigger de auditoría en orders (tabla más crítica)
CREATE OR REPLACE TRIGGER trg_orders_audit
    AFTER INSERT OR UPDATE OR DELETE ON orders
    FOR EACH ROW EXECUTE FUNCTION fn_audit_trigger();

COMMENT ON TRIGGER trg_orders_audit ON orders IS 'Trigger que registra automáticamente todos los cambios en la tabla orders hacia audit_logs.';

-- Registrar trigger de auditoría en products
CREATE OR REPLACE TRIGGER trg_products_audit
    AFTER INSERT OR UPDATE OR DELETE ON products
    FOR EACH ROW EXECUTE FUNCTION fn_audit_trigger();

COMMENT ON TRIGGER trg_products_audit ON products IS 'Trigger que registra automáticamente todos los cambios en la tabla products hacia audit_logs.';

-- =============================================================================
-- FUNCIÓN: updated_at automático
-- =============================================================================

CREATE OR REPLACE FUNCTION fn_set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION fn_set_updated_at() IS 'Actualiza automáticamente el campo updated_at al momento de cada UPDATE.';

-- Aplicar updated_at automático a todas las tablas que lo tienen
CREATE OR REPLACE TRIGGER trg_users_updated_at        BEFORE UPDATE ON users        FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_user_profiles_updated_at BEFORE UPDATE ON user_profiles FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_addresses_updated_at    BEFORE UPDATE ON addresses    FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_categories_updated_at   BEFORE UPDATE ON categories   FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_brands_updated_at       BEFORE UPDATE ON brands       FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_products_updated_at     BEFORE UPDATE ON products     FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_carts_updated_at        BEFORE UPDATE ON carts        FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_cart_items_updated_at   BEFORE UPDATE ON cart_items   FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_orders_updated_at       BEFORE UPDATE ON orders       FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE OR REPLACE TRIGGER trg_payments_updated_at     BEFORE UPDATE ON payments     FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

-- =============================================================================
-- FIN DEL ESQUEMA DDL — MIUNE 2.0
-- =============================================================================
