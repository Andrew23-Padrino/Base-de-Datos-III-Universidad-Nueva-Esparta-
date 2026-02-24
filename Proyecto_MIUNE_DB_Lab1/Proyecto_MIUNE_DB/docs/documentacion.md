# 📦 MIUNE 2.0 — Documentación de Arquitectura de Base de Datos

**Proyecto:** MIUNE 2.0 — E-Commerce Universitario  
**Motor:** PostgreSQL 15  
**Versión:** 1.0.0  
**Estándar de Normalización:** 3ra Forma Normal (3FN)  
**Fecha:** 2025-01-01  
**Arquitecto:** Lead Data Architect — MIUNE Team

---

## 1. Diccionario de Entidades

| # | Tabla | Módulo | Propósito de Negocio | Nivel NF Aplicado |
|---|-------|--------|----------------------|-------------------|
| 1 | `roles` | Identidad | Catálogo de roles RBAC para control de acceso granular. Define conjuntos de permisos asignables a usuarios. | 3FN ✅ |
| 2 | `users` | Identidad | Almacena exclusivamente credenciales de autenticación. Separada del perfil para adherirse al principio de responsabilidad única y seguridad por capas. | 3FN ✅ |
| 3 | `user_profiles` | Identidad | Información pública y personal del usuario (nombre, teléfono, género). Relación 1:1 con `users` para consultas optimizadas y políticas de privacidad diferenciadas. | 3FN ✅ |
| 4 | `addresses` | Identidad | Múltiples direcciones por usuario (envío/facturación). Desvinculada de `user_profiles` porque un usuario puede tener N direcciones con diferentes propósitos. | 3FN ✅ |
| 5 | `categories` | Catálogo | Árbol jerárquico de categorías auto-referencial (CTE-compatible). Soporte para jerarquías de profundidad arbitraria mediante `parent_id`. | 3FN ✅ |
| 6 | `brands` | Catálogo | Catálogo de marcas/fabricantes. Separado de `products` para centralizar atributos de la marca (logo, web) y evitar redundancia. | 3FN ✅ |
| 7 | `products` | Catálogo | Entidad central del catálogo. Contiene atributos descriptivos, SEO y financieros del producto. El stock se separa en `product_stock` para evitar contención de locks. | 3FN ✅ |
| 8 | `product_stock` | Catálogo | Control de inventario dinámico en tabla separada (1:1 con `products`). Permite actualizaciones de alta frecuencia sin bloquear consultas de catálogo. | 3FN ✅ |
| 9 | `payment_methods` | Transaccional | Catálogo de métodos de pago disponibles. Desvinculado de `payments` para gestionar la habilitación/deshabilitación sin afectar el historial transaccional. | 3FN ✅ |
| 10 | `carts` | Transaccional | Cabecera del carrito activo de un usuario (1:1). Persiste cupones y notas del cliente entre sesiones. | 3FN ✅ |
| 11 | `cart_items` | Transaccional | Ítems dentro de un carrito. Restricción UNIQUE sobre `(cart_id, product_id)` garantiza que un producto aparece una sola vez por carrito. | 3FN ✅ |
| 12 | `orders` | Transaccional | Cabecera de la orden de compra. Incluye snapshot financiero (subtotal, impuesto, envío, total) calculado y validado por CHECK constraint en el momento de la compra. | 3FN ✅ |
| 13 | `order_items` | Transaccional | Líneas de detalle de la orden. Los campos `product_name` y `product_sku` se **desnormalizan intencionalmente** (snapshot histórico) para proteger el registro ante cambios futuros en el catálogo. Justificación documentada. | 2.5FN* |
| 14 | `invoices` | Transaccional | Factura fiscal asociada a una orden (1:1). Almacena número de factura, RFC del cliente y URL al PDF generado. | 3FN ✅ |
| 15 | `payments` | Logística/Auditoría | Transacciones de pago. Una orden puede tener múltiples intentos de pago. La respuesta completa de la pasarela se almacena en `JSONB` para trazabilidad. | 3FN ✅ |
| 16 | `order_status_history` | Logística/Auditoría | Bitácora inmutable de todos los cambios de estado de cada orden. Permite auditar toda la cadena de custodia de un pedido. | 3FN ✅ |
| 17 | `audit_logs` | Logística/Auditoría | Log de auditoría genérico. Captura INSERT/UPDATE/DELETE de tablas críticas mediante triggers PostgreSQL. Almacena valores anteriores y nuevos en `JSONB`. | 3FN ✅ |

> **\*Nota de desnormalización controlada:** `order_items.product_name` y `order_items.product_sku` violan formalmente 3FN (dependen del `product_id`). Esta decisión es **intencional y documentada**: en e-commerce es una práctica estándar de la industria preservar el estado del producto al momento de la compra, ya que el nombre, SKU o precio pueden cambiar en el futuro. Se mantiene la FK para integridad referencial y se añade `ON DELETE RESTRICT` para proteger el historial.

---

## 2. Diagrama ER Textual (Notación Crow's Foot)

```
Leyenda:
  ||——|{   Uno a Muchos (obligatorio)
  ||——o{   Uno a Muchos (opcional)
  ||——||   Uno a Uno (obligatorio)
  |o——o|   Cero o Uno a Cero o Uno
  {——{     Muchos a Muchos (tabla intermedia)

═══════════════════════════════════════════════════════════
MÓDULO DE IDENTIDAD
═══════════════════════════════════════════════════════════

 ┌──────────┐         ┌──────────┐       ┌─────────────────┐
 │  roles   │         │  users   │       │  user_profiles  │
 │──────────│         │──────────│       │─────────────────│
 │ id (PK)  │         │ id (PK)  │       │ id (PK)         │
 │ name     │         │ role_id  │       │ user_id (FK,UQ) │
 │ desc     │         │ email    │       │ first_name      │
 │ is_active│         │ pwd_hash │       │ last_name       │
 └──────────┘         │ is_active│       │ phone           │
       ||             │ verified │       │ gender          │
       ||             └──────────┘       └─────────────────┘
       ||——|{               ||                   ||
     (FK role_id)           ||——||        (CASCADE DELETE)
                      (1 user, 1 profile)
                            ||
                            ||——|{
                            ↓
                      ┌───────────┐
                      │ addresses │
                      │───────────│
                      │ id (PK)   │
                      │ user_id   │
                      │ type      │
                      │ street    │
                      │ city      │
                      │ country   │
                      │ is_default│
                      └───────────┘

═══════════════════════════════════════════════════════════
MÓDULO DE CATÁLOGO
═══════════════════════════════════════════════════════════

 ┌────────────┐           ┌──────────┐
 │ categories │           │  brands  │
 │────────────│           │──────────│
 │ id (PK)    │◄──┐       │ id (PK)  │
 │ parent_id──┘   │       │ name     │
 │ name       │   │       │ slug     │
 │ slug       │(self-ref) │ logo_url │
 │ is_active  │           └──────────┘
 └────────────┘                 ||
       ||                       ||
       ||——|{                   ||——o{
       ↓                        ↓
 ┌──────────────────────────────────────────┐
 │                products                   │
 │──────────────────────────────────────────│
 │ id (PK)                                  │
 │ category_id (FK → categories, RESTRICT)  │
 │ brand_id    (FK → brands, SET NULL)      │
 │ sku (UNIQUE)                             │
 │ name                                     │
 │ base_price NUMERIC(12,2)                 │
 │ sale_price NUMERIC(12,2) ≤ base_price    │
 │ is_active / is_featured                  │
 └──────────────────────────────────────────┘
       ||
       ||——||  (1:1, CASCADE DELETE)
       ↓
 ┌──────────────────┐
 │  product_stock   │
 │──────────────────│
 │ id (PK)          │
 │ product_id (UQ)  │
 │ qty_available ≥0 │
 │ qty_reserved  ≥0 │
 │ allow_backorder  │
 └──────────────────┘

═══════════════════════════════════════════════════════════
MÓDULO TRANSACCIONAL
═══════════════════════════════════════════════════════════

 users ||——||  carts  (1 usuario, máx 1 carrito activo)
              ||——|{
              ↓
         ┌────────────┐     ┌──────────┐
         │ cart_items │────→│ products │
         │────────────│     └──────────┘
         │ cart_id    │
         │ product_id │
         │ quantity>0 │
         │ UQ(cart,   │
         │    product)│
         └────────────┘

 users ||——|{  orders
 addresses ||——|{  orders  (shipping & billing)

 ┌─────────────────────────────────────────────────┐
 │                    orders                         │
 │─────────────────────────────────────────────────│
 │ id (PK)                                         │
 │ user_id             (FK, RESTRICT)              │
 │ shipping_address_id (FK, RESTRICT)              │
 │ billing_address_id  (FK, RESTRICT)              │
 │ status              (ENUM)                      │
 │ subtotal / discount / tax / shipping / total    │
 │ CHECK(total = subtotal-discount+tax+shipping)   │
 └─────────────────────────────────────────────────┘
       ||                    ||                ||
       ||——|{                ||——||            ||——|{
       ↓                     ↓                 ↓
 ┌────────────┐       ┌──────────┐      ┌──────────────────────┐
 │ order_items│       │ invoices │      │ order_status_history  │
 │────────────│       │──────────│      │──────────────────────│
 │ order_id   │       │ order_id │      │ order_id             │
 │ product_id │       │  (UQ)    │      │ prev_status          │
 │ product_   │       │ invoice_ │      │ new_status           │
 │  name*     │       │  number  │      │ changed_by           │
 │ unit_price │       │ pdf_url  │      │ changed_at           │
 │ quantity   │       │ tax_id   │      └──────────────────────┘
 │ line_total │       └──────────┘
 └────────────┘

 orders ||——|{  payments  (múltiples intentos por orden)
              ||——||
              ↓
         ┌──────────────────┐
         │ payment_methods  │
         │──────────────────│
         │ id (PK)          │
         │ name             │
         │ provider         │
         └──────────────────┘

═══════════════════════════════════════════════════════════
MÓDULO DE AUDITORÍA
═══════════════════════════════════════════════════════════

 [TRIGGER] orders, products ──→ audit_logs
                                ┌────────────────┐
                                │  audit_logs    │
                                │────────────────│
                                │ id (PK)        │
                                │ table_name     │
                                │ record_id      │
                                │ action (ENUM)  │
                                │ old_values JSONB│
                                │ new_values JSONB│
                                │ ip_address     │
                                │ changed_by (FK)│
                                └────────────────┘
```

---

## 3. Índices y Estrategia de Performance

| ID | Índice | Tabla | Tipo | Justificación |
|----|--------|-------|------|---------------|
| IDX-01 | `idx_users_email` | `users` | B-Tree | Acelera el lookup de credenciales en autenticación. O(log n). |
| IDX-02 | `idx_products_category_active` | `products` | B-Tree (compuesto) | Optimiza páginas de catálogo: filtro por categoría + estado activo. Clave con millones de SKUs. |
| IDX-03 | `idx_orders_user_status` | `orders` | B-Tree (compuesto) | Dashboard de cliente y admin: órdenes por usuario filtradas por estado. |
| IDX-04 | `idx_products_name_fts` | `products` | **GIN** (tsvector) | Búsqueda fulltext sobre nombre y descripción corta. Soporta la barra de búsqueda con `@@` operator. |
| IDX-05 | `idx_audit_logs_table_date` | `audit_logs` | B-Tree (desc) | Extracción de logs forenses por entidad en rangos de fecha para cumplimiento. |
| IDX-06 | `idx_product_stock_available` | `product_stock` | B-Tree (partial) | Partial index solo sobre productos con stock > 0. Reduce tamaño del índice y acelera verificaciones de disponibilidad. |
| IDX-07 | `idx_cart_items_cart_id` | `cart_items` | B-Tree | Recuperación inmediata de todos los ítems de un carrito para renderizar la UI. |

---

## 4. Reglas de Negocio Garantizadas por el Modelo

Las siguientes 15 reglas de negocio están **enforced a nivel de base de datos** (no solo a nivel de aplicación):

| # | Regla | Mecanismo PostgreSQL |
|---|-------|----------------------|
| RN-01 | Un usuario solo puede tener exactamente **un rol activo** a la vez. | FK `role_id NOT NULL` + RBAC en aplicación. |
| RN-02 | El **email de usuario es único** en todo el sistema. | `UNIQUE` constraint en `users.email`. |
| RN-03 | Cada usuario tiene como máximo **un perfil**. | `UNIQUE` constraint en `user_profiles.user_id`. |
| RN-04 | Cada usuario puede tener **un solo carrito activo**. | `UNIQUE` constraint en `carts.user_id`. |
| RN-05 | Un producto **no puede aparecer duplicado** en el mismo carrito. | `UNIQUE(cart_id, product_id)` en `cart_items`. |
| RN-06 | La cantidad en carrito debe ser **mínimo 1 unidad**. | `CHECK (quantity > 0)` en `cart_items`. |
| RN-07 | El **precio de venta nunca puede superar el precio de lista**. | `CHECK (sale_price IS NULL OR sale_price <= base_price)` en `products`. |
| RN-08 | El **precio base de cualquier producto** debe ser mayor o igual a cero. | `CHECK (base_price >= 0)` en `products`. |
| RN-09 | El **stock disponible no puede ser negativo**. | `CHECK (quantity_available >= 0)` en `product_stock`. |
| RN-10 | El **total de una orden debe ser matemáticamente consistente**: `total = subtotal - descuento + impuesto + envío`. | `CHECK(total_amount = subtotal - discount_amount + tax_amount + shipping_cost)` en `orders`. |
| RN-11 | Una orden **no puede ser eliminada si tiene historial de pagos**. | `ON DELETE RESTRICT` en `fk_payments__orders`. |
| RN-12 | Una **factura no puede existir sin su orden** padre; se genera máximo una factura por orden. | `UNIQUE` en `invoices.order_id` + FK `RESTRICT`. |
| RN-13 | No se puede **eliminar un usuario con órdenes** activas o históricas. | `ON DELETE RESTRICT` en `fk_orders__users`. |
| RN-14 | Un **producto con historial en órdenes no puede ser eliminado**. | `ON DELETE RESTRICT` en `fk_order_items__products`. |
| RN-15 | Todo cambio en las tablas `orders` y `products` queda **registrado automáticamente** en `audit_logs` (acción, valores anteriores/nuevos, timestamp). | Triggers `trg_orders_audit` y `trg_products_audit` ejecutan `fn_audit_trigger()`. |

---

## 5. Diagrama de Estados de una Orden

```
                    ┌─────────┐
                    │ PENDING │  ←── Orden creada al checkout
                    └────┬────┘
                         │ Pago verificado
                    ┌────▼─────┐
                    │CONFIRMED │  ←── Pago aprobado por pasarela
                    └────┬─────┘
                         │ Asignado a bodega
                   ┌─────▼──────┐
                   │ PROCESSING │  ←── En empaque/preparación
                   └─────┬──────┘
                         │ Entregado a transportista
                    ┌────▼─────┐
                    │ SHIPPED  │  ←── En tránsito
                    └────┬─────┘
                         │ Entregado al cliente
                   ┌─────▼──────┐
                   │ DELIVERED  │  ←── Estado final exitoso
                   └────────────┘

  En cualquier estado (previo a DELIVERED):
                         │ Solicitud de cancelación
                   ┌─────▼──────┐
                   │ CANCELLED  │
                   └─────┬──────┘
                         │ Reembolso procesado
                   ┌─────▼──────┐
                   │  REFUNDED  │  ←── Estado final por cancelación
                   └────────────┘
```

---

## 6. Guía de Ejecución

### Prerrequisitos
- PostgreSQL 15+
- Herramienta: `psql` o pgAdmin 4

### Pasos de instalación

```bash
# 1. Crear base de datos
createdb -U postgres miune_db

# 2. Ejecutar esquema DDL
psql -U postgres -d miune_db -f db/schema.sql

# 3. Cargar datos de prueba
psql -U postgres -d miune_db -f db/seeders.sql

# 4. Verificar
psql -U postgres -d miune_db -c "\dt"
```

### Verificación rápida

```sql
-- Ver todas las tablas creadas
\dt

-- Ver índices
\di

-- Ver tipos ENUM
SELECT typname FROM pg_type WHERE typcategory = 'E';

-- Verificar triggers
SELECT trigger_name, event_object_table 
FROM information_schema.triggers 
ORDER BY event_object_table;
```

---

## 7. Decisiones de Diseño

### ¿Por qué `product_stock` es una tabla separada?
En sistemas de alta concurrencia, la tabla `products` es leída miles de veces por segundo para renders del catálogo. Si el stock viviera en la misma tabla, cada venta generaría un `UPDATE` con lock a fila, bloqueando reads del catálogo. Separar el stock en `product_stock` aísla las escrituras frecuentes (transaccionales) de las lecturas frecuentes (catálogo), permitiendo estrategias como row-level locking selectivo.

### ¿Por qué `JSONB` en `payments.gateway_response`?
Las respuestas de pasarelas de pago (Stripe, Conekta, MercadoPago) tienen schemas distintos e inconsistentes. Modelar cada campo como columna individual sería imposible de mantener. `JSONB` indexable en PostgreSQL permite almacenar la respuesta completa para debugging y disputa de cargos, mientras que los campos esenciales (`status`, `amount`, `gateway_tx_id`) se normalizan como columnas tipadas para consultas eficientes.

### ¿Por qué `NUMERIC(12,2)` y no `FLOAT`?
`FLOAT` y `REAL` son representaciones de punto flotante binario que producen errores de redondeo en operaciones monetarias. Por ejemplo, `0.1 + 0.2 = 0.30000000000000004` en IEEE 754. `NUMERIC(12,2)` es un tipo de precisión exacta en PostgreSQL, esencial para finanzas. El rango `NUMERIC(12,2)` soporta valores hasta $9,999,999,999.99, más que suficiente para el volumen de MIUNE.

---

*Documentación generada para el Proyecto Universitario MIUNE 2.0 — Arquitectura de Datos v1.0.0*
