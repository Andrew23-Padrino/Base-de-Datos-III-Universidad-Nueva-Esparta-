-- ============================================================
-- 02_indexes.sql
-- Creación de Índices Justificados
-- Cada índice incluye: propósito, consultas beneficiadas,
-- cardinalidad estimada y trade-off de escritura.
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- LIMPIEZA (para re-ejecución segura)
-- ─────────────────────────────────────────────────────────────
DROP INDEX IF EXISTS idx_orders_customer_status_date;
DROP INDEX IF EXISTS idx_orders_status_date;
DROP INDEX IF EXISTS idx_orders_date_region_status;
DROP INDEX IF EXISTS idx_order_items_order_id;
DROP INDEX IF EXISTS idx_order_items_product_id;
DROP INDEX IF EXISTS idx_order_items_cover;
DROP INDEX IF EXISTS idx_products_category_id;
DROP INDEX IF EXISTS idx_products_supplier_active;
DROP INDEX IF EXISTS idx_customers_region_tier;
DROP INDEX IF EXISTS idx_customers_email;
DROP INDEX IF EXISTS idx_reviews_product_rating;
DROP INDEX IF EXISTS idx_inventory_product;
DROP INDEX IF EXISTS idx_promotion_usage_order;


-- ╔══════════════════════════════════════════════════════════╗
-- ║  GRUPO 1: TABLA orders                                   ║
-- ╚══════════════════════════════════════════════════════════╝

-- ─────────────────────────────────────────────────────────────
-- IDX-01: Búsqueda de órdenes de un cliente específico
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   La columna customer_id tiene alta selectividad (2 000 clientes
--   → 7.5 órdenes promedio por cliente). Sin este índice, toda
--   consulta del tipo "ver mis pedidos" ejecuta un Seq Scan de
--   15 000 filas. Se incluye status y order_date para:
--     a) eliminar un sort separado en consultas con ORDER BY date
--     b) permitir Index Only Scan cuando status también se filtra
--
-- CONSULTAS BENEFICIADAS:
--   - Q-01 (historial de compras), Q-08 (cohortes)
--   - Caso 1 del análisis de performance (98.1% de mejora)
--   - Cualquier UI de "mis pedidos" del frontend
--
-- CARDINALIDAD: customer_id → ~7.5 filas promedio por valor
-- TRADE-OFF: +512 KB de espacio; INSERT/UPDATE en orders ~1.2× más lento
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_orders_customer_status_date
    ON orders (customer_id, status, order_date DESC);

COMMENT ON INDEX idx_orders_customer_status_date IS
'Soporta búsquedas de pedidos por cliente con filtro de estado y '
'ordenamiento por fecha. Evita Seq Scan de 15k filas.';


-- ─────────────────────────────────────────────────────────────
-- IDX-02: Índice parcial para órdenes DELIVERED
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   'delivered' representa ~17% de las órdenes pero es el estado
--   más consultado en reportes financieros. Un índice parcial
--   (WHERE status = 'delivered') es más pequeño que un índice
--   completo (~2 500 filas vs 15 000) y el planner lo prefiere
--   automáticamente cuando la condición coincide exactamente.
--
-- CONSULTAS BENEFICIADAS:
--   - Q-02 (productos rentables), Q-07 (proveedores)
--   - Reporte 1 (Dashboard Ejecutivo), Reporte 2 (inventario)
--   - Caso 2 del análisis de performance (84.3% de mejora)
--
-- CARDINALIDAD: ~2 500 filas (17% de 15 000)
-- TRADE-OFF: Muy pequeño (+90 KB). Solo útil cuando WHERE incluye status='delivered'
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_orders_status_date
    ON orders (order_date DESC, region_id)
    WHERE status = 'delivered';

COMMENT ON INDEX idx_orders_status_date IS
'Índice parcial para órdenes entregadas. Reduce el espacio al 17% '
'de un índice completo. Optimiza reportes financieros que filtran delivered.';


-- ─────────────────────────────────────────────────────────────
-- IDX-03: Rango de fechas + región + exclusión de canceladas
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   Los reportes regionales filtran siempre por rango de fecha
--   y excluyen cancelled/refunded. Un partial index con la
--   condición de exclusión reduce el tamaño del índice en ~22%
--   y el orden DESC en order_date coincide con los ORDER BY
--   más frecuentes (mostrar lo más reciente primero).
--
-- CONSULTAS BENEFICIADAS:
--   - Q-10 (cancelaciones por región), A-01 (ventas mensuales)
--   - Reporte 3 (campañas promocionales)
--   - Caso 3 del análisis de performance (81.9% de mejora)
--
-- CARDINALIDAD: ~11 700 filas activas (78% de 15 000)
-- TRADE-OFF: +640 KB; marginalmente más lento en INSERT
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_orders_date_region_status
    ON orders (order_date DESC, region_id, status)
    WHERE status NOT IN ('cancelled','refunded');

COMMENT ON INDEX idx_orders_date_region_status IS
'Optimiza reportes regionales por rango de fecha. Excluye cancelled/refunded '
'(22% del total) para mantener el índice pequeño y enfocado.';


-- ╔══════════════════════════════════════════════════════════╗
-- ║  GRUPO 2: TABLA order_items                              ║
-- ╚══════════════════════════════════════════════════════════╝

-- ─────────────────────────────────────────────────────────────
-- IDX-04: FK order_id (sin índice por defecto en PostgreSQL)
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   PostgreSQL NO crea automáticamente índices en FKs. La tabla
--   order_items tiene 45 000 filas y es la más JOINeda del schema.
--   Sin este índice, cada JOIN orders→order_items es un Seq Scan
--   de 45 000 filas. Con Nested Loop (para queries selectivos) o
--   Bitmap Index Scan (para rangos), el índice es esencial.
--
-- CONSULTAS BENEFICIADAS:
--   - TODOS los queries que hacen JOIN orders ↔ order_items
--   - Q-01 a Q-10, A-01 a A-05, todos los reportes
--
-- CARDINALIDAD: ~3 filas por order_id (45 000 / 15 000)
-- TRADE-OFF: +1.2 MB (tabla más grande del schema). CRÍTICO para rendimiento.
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_order_items_order_id
    ON order_items (order_id);

COMMENT ON INDEX idx_order_items_order_id IS
'FK sin índice automático en PostgreSQL. Crítico para todos los JOINs '
'orders→order_items. Sin este índice, cada JOIN escanea 45k filas.';


-- ─────────────────────────────────────────────────────────────
-- IDX-05: FK product_id en order_items
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   El JOIN inverso (product → order_items) es frecuente en
--   reportes de producto. Permite al planner hacer Nested Loop
--   cuando se buscan ventas de un producto específico.
--
-- CONSULTAS BENEFICIADAS:
--   - Q-02, Q-05 (inventario muerto), A-04 (reseñas vs ventas)
--   - A-05 (análisis de canasta de mercado)
--
-- CARDINALIDAD: ~450 filas por product_id (45 000 / 100)
-- TRADE-OFF: +800 KB; útil especialmente en reportes por producto
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_order_items_product_id
    ON order_items (product_id);

COMMENT ON INDEX idx_order_items_product_id IS
'Soporta búsquedas de ventas por producto específico y el análisis '
'de canasta (market basket). ~450 filas por product_id.';


-- ─────────────────────────────────────────────────────────────
-- IDX-06: Índice cubriente (INCLUDE) para Window Functions
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   Las Window Functions sobre order_items necesitan (order_id,
--   product_id, quantity, unit_price). Un Index Scan normal
--   requiere una segunda lectura al heap para quantity y unit_price.
--   Con INCLUDE, el Index Only Scan satisface todo el SELECT sin
--   tocar el heap → 0 heap fetches.
--
-- CONSULTAS BENEFICIADAS:
--   - A-01 (media móvil, acumulados anuales)
--   - A-03 (árbol de ventas por categoría)
--   - Reporte 2 (velocidad de ventas)
--
-- CARDINALIDAD: Igual que IDX-04; el INCLUDE no afecta selectividad
-- TRADE-OFF: +400 KB adicional sobre IDX-04 por las columnas incluidas
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_order_items_cover
    ON order_items (order_id, product_id)
    INCLUDE (quantity, unit_price, discount_pct);

COMMENT ON INDEX idx_order_items_cover IS
'Índice cubriente para Window Functions. INCLUDE evita heap fetches '
'para quantity/unit_price/discount_pct. Habilita Index Only Scan.';


-- ╔══════════════════════════════════════════════════════════╗
-- ║  GRUPO 3: TABLA products                                 ║
-- ╚══════════════════════════════════════════════════════════╝

-- ─────────────────────────────────────────────────────────────
-- IDX-07: Filtro por categoría (JOIN frecuente)
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   category_id aparece en el JOIN de casi todos los reportes.
--   El partial index WHERE is_active = TRUE excluye productos
--   descatalogados, reduciendo el tamaño del índice y enfocándolo
--   en el 95% de consultas que solo ven productos activos.
--
-- CONSULTAS BENEFICIADAS:
--   - Q-01, Q-02, Q-04, Q-05, A-03, Reporte 2
--
-- CARDINALIDAD: ~6 productos por categoría (100 / 16 categorías hoja)
-- TRADE-OFF: Muy pequeño (+20 KB). Alta relación beneficio/costo.
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_products_category_id
    ON products (category_id)
    WHERE is_active = TRUE;

COMMENT ON INDEX idx_products_category_id IS
'Partial index para JOIN products→categories excluyendo inactivos. '
'Reduce el tamaño vs índice completo al filtrar ~5% de productos descatalogados.';


-- ─────────────────────────────────────────────────────────────
-- IDX-08: Proveedor + estado activo (reportes de supply chain)
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   Q-07 (análisis de proveedores) y el Reporte 2 filtran
--   supplier_id + is_active frecuentemente. El índice compuesto
--   soporta ambos filtros en un solo acceso.
--
-- CONSULTAS BENEFICIADAS:
--   - Q-07 (rendimiento de proveedores), Reporte 2 (inventario)
--
-- CARDINALIDAD: ~10 productos por supplier_id
-- TRADE-OFF: +15 KB. Mínimo impacto en escritura.
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_products_supplier_active
    ON products (supplier_id, is_active);

COMMENT ON INDEX idx_products_supplier_active IS
'Soporta análisis de rendimiento por proveedor. Compuesto con is_active '
'para evitar un filtro adicional post-index.';


-- ╔══════════════════════════════════════════════════════════╗
-- ║  GRUPO 4: TABLA customers                                ║
-- ╚══════════════════════════════════════════════════════════╝

-- ─────────────────────────────────────────────────────────────
-- IDX-09: Región + tier de lealtad (segmentación)
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   Q-03 (RFM), Q-06 (cross-sell), Reporte 1 agrupan clientes
--   por región y tier. Sin índice, el JOIN customers→regions
--   + filtro por tier es un Seq Scan de 2 000 filas. Con índice,
--   el planner puede usar Bitmap Index Scan para subsets regionales.
--
-- CONSULTAS BENEFICIADAS:
--   - Q-03, Q-06, Q-10, A-02 (percentiles de LTV)
--
-- CARDINALIDAD: ~250 clientes por región, ~500 por tier
-- TRADE-OFF: +50 KB. Costo mínimo dado que customers crece lento.
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_customers_region_tier
    ON customers (region_id, loyalty_tier)
    WHERE is_active = TRUE;

COMMENT ON INDEX idx_customers_region_tier IS
'Soporta segmentación de clientes por región y nivel de lealtad. '
'Partial index sobre activos (is_active=TRUE) para excluir churned users.';


-- ─────────────────────────────────────────────────────────────
-- IDX-10: Email (búsqueda de usuario único — login/soporte)
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   Aunque ya existe una constraint UNIQUE en email (que crea un
--   índice implícito), se documenta aquí por completitud.
--   Si la constraint se elimina, este índice la reemplaza.
--   Es el índice de mayor selectividad: 1 fila por valor.
--
-- CONSULTAS BENEFICIADAS:
--   - Autenticación / búsqueda de soporte por email
--
-- CARDINALIDAD: 1 fila por email (única)
-- TRADE-OFF: Ya creado implícitamente por UNIQUE constraint.
-- ─────────────────────────────────────────────────────────────
-- Nota: La UNIQUE constraint ya crea este índice automáticamente.
-- Se incluye el COMMENT para documentación:
COMMENT ON INDEX customers_email_key IS
'Índice implícito de la UNIQUE constraint. Selectividad máxima: '
'1 fila por valor. Crítico para lookup de usuario por email.';


-- ╔══════════════════════════════════════════════════════════╗
-- ║  GRUPO 5: TABLAS AUXILIARES                              ║
-- ╚══════════════════════════════════════════════════════════╝

-- ─────────────────────────────────────────────────────────────
-- IDX-11: reviews — producto + rating
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   A-04 calcula AVG(rating) y cuenta positivos/negativos por
--   producto. Sin índice, Seq Scan en reviews (8 000 filas).
--   El índice compuesto satisface ambas operaciones con
--   Index Scan + Group By eficiente.
--
-- CONSULTAS BENEFICIADAS: A-04 (análisis de reseñas), Q-07
-- CARDINALIDAD: ~80 reseñas por producto (8 000 / 100)
-- TRADE-OFF: +200 KB. Tabla de escritura poco frecuente → costo mínimo.
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_reviews_product_rating
    ON reviews (product_id, rating);

COMMENT ON INDEX idx_reviews_product_rating IS
'Soporta cálculo de AVG(rating) y conteos de reseñas positivas/negativas '
'por producto. Evita Seq Scan de 8k filas en análisis de calidad.';


-- ─────────────────────────────────────────────────────────────
-- IDX-12: inventory — product_id (FK + lookup frecuente)
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   El Reporte 2 (inventario) y Q-02 hacen subquery correlacionado
--   sobre inventory por product_id. Aunque la tabla es pequeña
--   (100 filas), el índice asegura Index Scan cuando se usa en
--   subqueries correlacionados (ejecutados N veces en un loop).
--
-- CONSULTAS BENEFICIADAS: Q-02, Q-05, Reporte 2
-- CARDINALIDAD: 1 fila por product_id (UNIQUE en la tabla)
-- TRADE-OFF: Mínimo. La tabla tiene solo 100 filas.
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_inventory_product
    ON inventory (product_id);

COMMENT ON INDEX idx_inventory_product IS
'FK sin índice automático. Permite Index Scan en subqueries correlacionados '
'sobre inventory. Crítico cuando el subquery se ejecuta en bucle por producto.';


-- ─────────────────────────────────────────────────────────────
-- IDX-13: promotion_usage — order_id (JOIN LEFT en reportes)
-- ─────────────────────────────────────────────────────────────
-- JUSTIFICACIÓN:
--   Q-04 y el Reporte 3 hacen LEFT JOIN con promotion_usage.
--   Sin índice en order_id, el hash build es costoso para
--   5 000 filas aunque no sea el cuello de botella principal.
--
-- CONSULTAS BENEFICIADAS: Q-04, Reporte 3
-- CARDINALIDAD: ~0.33 filas por order (5 000 usos / 15 000 órdenes)
-- TRADE-OFF: +60 KB. Escritura poco frecuente.
-- ─────────────────────────────────────────────────────────────
CREATE INDEX CONCURRENTLY idx_promotion_usage_order
    ON promotion_usage (order_id, promo_id);

COMMENT ON INDEX idx_promotion_usage_order IS
'Soporta LEFT JOIN en análisis de efectividad de campañas. '
'Compuesto con promo_id para cubrir también agrupaciones por promo.';


-- ─────────────────────────────────────────────────────────────
-- VERIFICACIÓN: listar todos los índices creados
-- ─────────────────────────────────────────────────────────────
SELECT
    schemaname,
    tablename,
    indexname,
    indexdef,
    pg_size_pretty(pg_relation_size(indexname::text)) AS index_size
FROM pg_indexes
WHERE schemaname = 'public'
  AND tablename IN ('orders','order_items','products','customers',
                    'reviews','inventory','promotion_usage')
ORDER BY tablename, indexname;
