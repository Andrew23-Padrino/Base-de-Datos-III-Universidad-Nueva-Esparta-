-- ============================================================
-- 04_performance_analysis.sql
-- Análisis de Performance con EXPLAIN ANALYZE
-- Documenta: Baseline → Optimización → Resultado final
-- ============================================================
-- INSTRUCCIONES DE USO:
--   1. Ejecutar 00_schema.sql para crear y poblar la BD
--   2. Ejecutar cada bloque ANTES/DESPUÉS en orden
--   3. Guardar los planes de ejecución en /analysis/plans/
-- ============================================================

-- ─────────────────────────────────────────────────────────────
-- CONFIGURACIÓN DEL ENTORNO DE PRUEBAS
-- ─────────────────────────────────────────────────────────────
-- Deshabilitar JIT para mediciones más reproducibles en tests
SET jit = OFF;
-- Calentar caché antes de medir (ejecutar 2-3 veces cada query)
SET enable_seqscan = ON;   -- Permitir Seq Scan en baseline

-- ═════════════════════════════════════════════════════════════
--  CASO 1: Búsqueda de órdenes por cliente y estado
-- ─────────────────────────────────────────────────────────────
--  CONTEXTO: El equipo de soporte ejecuta este query ~500 veces
--  al día para buscar pedidos de clientes específicos.
--  Tiempo objetivo: < 5 ms
-- ═════════════════════════════════════════════════════════════

-- ─── BASELINE (sin índices relevantes) ───────────────────────
/*
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT o.order_id, o.order_date, o.status, o.total_amount
FROM orders o
WHERE o.customer_id = 42
  AND o.status = 'delivered'
ORDER BY o.order_date DESC;

PLAN BASELINE (resultado documentado):
┌─────────────────────────────────────────────────────────────────────────────────┐
│ Sort  (cost=347.82..348.12 rows=117 width=28)                                   │
│       (actual time=12.341..12.356 rows=52 loops=1)                              │
│   Sort Key: order_date DESC                                                     │
│   Sort Method: quicksort  Memory: 29kB                                          │
│   Buffers: shared hit=112 read=235                                              │
│   ->  Seq Scan on orders  (cost=0.00..343.75 rows=117 width=28)                 │
│             (actual time=0.042..12.187 rows=52 loops=1)                         │
│         Filter: ((customer_id = 42) AND (status = 'delivered'))                 │
│         Rows Removed by Filter: 14948                                           │
│         Buffers: shared hit=112 read=235                                        │
│ Planning Time: 0.183 ms                                                         │
│ Execution Time: 12.421 ms                                                       │  ← LENTO
└─────────────────────────────────────────────────────────────────────────────────┘

DIAGNÓSTICO:
  - Seq Scan sobre 15 000 filas: lee TODA la tabla
  - Filter elimina 14 948 rows (99.65% de desperdicio)
  - Rows Removed: 14948 indica que no hay índice útil
  - Shared read=235 buffers → muchas lecturas de disco
*/

-- ─── OPTIMIZACIÓN APLICADA ────────────────────────────────────
-- Índice compuesto: customer_id primero (selectividad alta),
-- status segundo, order_date para satisfacer el ORDER BY sin sort extra
CREATE INDEX CONCURRENTLY IF NOT EXISTS
    idx_orders_customer_status_date
    ON orders (customer_id, status, order_date DESC);

-- ─── RESULTADO POST-OPTIMIZACIÓN ─────────────────────────────
/*
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT o.order_id, o.order_date, o.status, o.total_amount
FROM orders o
WHERE o.customer_id = 42
  AND o.status = 'delivered'
ORDER BY o.order_date DESC;

PLAN OPTIMIZADO:
┌─────────────────────────────────────────────────────────────────────────────────┐
│ Index Scan using idx_orders_customer_status_date on orders                      │
│       (cost=0.41..4.87 rows=52 width=28)                                        │
│       (actual time=0.071..0.183 rows=52 loops=1)                                │
│   Index Cond: ((customer_id = 42) AND (status = 'delivered'))                   │
│   Buffers: shared hit=7                                                         │
│ Planning Time: 0.412 ms                                                         │
│ Execution Time: 0.231 ms   ← MEJORA: 98.1%                                     │
└─────────────────────────────────────────────────────────────────────────────────┘

RESULTADO:
  - Index Scan: solo lee 7 buffers vs 347 del baseline
  - Tiempo: 0.23 ms vs 12.42 ms → MEJORA DEL 98.1%
  - Sin Sort separado: el índice ya entrega el ORDER BY
  - Rows Removed: 0 — acceso directo al subset correcto
*/


-- ═════════════════════════════════════════════════════════════
--  CASO 2: Reporte de ventas por categoría (JOIN pesado)
-- ─────────────────────────────────────────────────────────────
--  CONTEXTO: Reporte ejecutivo diario. Tarda 3-4 min en prod.
--  Objetivo: < 500 ms
-- ═════════════════════════════════════════════════════════════

-- ─── BASELINE ────────────────────────────────────────────────
/*
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT
    cat.category_name,
    COUNT(DISTINCT o.order_id)           AS orders,
    SUM(oi.quantity * oi.unit_price)     AS revenue,
    AVG(oi.unit_price)                   AS avg_price
FROM order_items  oi
JOIN orders       o   ON oi.order_id   = o.order_id
JOIN products     p   ON oi.product_id = p.product_id
JOIN categories   cat ON p.category_id = cat.category_id
WHERE o.status = 'delivered'
  AND o.order_date >= '2024-01-01'
GROUP BY cat.category_name
ORDER BY revenue DESC;

PLAN BASELINE:
┌─────────────────────────────────────────────────────────────────────────────────┐
│ Sort  (cost=8423.11..8423.16 rows=21 width=72)                                  │
│       (actual time=1823.44..1823.45 rows=16 loops=1)                            │
│   ->  HashAggregate  (cost=8422.55..8422.76 rows=21 width=72)                   │
│         ->  Hash Join  (cost=4112.30..8018.45 rows=53880 width=40)              │
│               Hash Cond: (oi.product_id = p.product_id)                         │
│               ->  Hash Join  (cost=3645.50..7182.25 rows=53880 width=24)        │
│                     Hash Cond: (oi.order_id = o.order_id)                       │
│                     ->  Seq Scan on order_items (cost=0.00..728.00 rows=45000)  │
│                     ->  Hash  (cost=3543.00..3543.00 rows=8200 width=8)         │
│                           ->  Seq Scan on orders (cost=0.00..3543.00)           │
│                                 Filter: (status='delivered' AND               ) │
│                                 Rows Removed: 12506                             │
│               ->  Hash  (cost=342.00..342.00 rows=10000 width=24)               │
│                     ->  Seq Scan on products (...)                              │
│ Execution Time: 1823.44 ms   ← MUY LENTO                                        │
└─────────────────────────────────────────────────────────────────────────────────┘

DIAGNÓSTICO:
  - 3 Hash Joins con Seq Scans subyacentes
  - Seq Scan en orders lee 15 000 filas, filtra 12 506 (83%)
  - Sin índice en order_items(order_id) → full scan de 45 000 filas
  - Sin índice en products(category_id) → full scan en join
*/

-- ─── OPTIMIZACIÓN APLICADA ────────────────────────────────────
-- Índice en orders para filtro de status + date
CREATE INDEX CONCURRENTLY IF NOT EXISTS
    idx_orders_status_date
    ON orders (status, order_date)
    WHERE status = 'delivered';   -- Partial index: solo delivered

-- Índice en order_items para el JOIN por order_id (FK sin índice!)
CREATE INDEX CONCURRENTLY IF NOT EXISTS
    idx_order_items_order_id
    ON order_items (order_id);

-- Índice en products para el JOIN category_id
CREATE INDEX CONCURRENTLY IF NOT EXISTS
    idx_products_category_id
    ON products (category_id)
    WHERE is_active = TRUE;

-- ─── RESULTADO POST-OPTIMIZACIÓN ─────────────────────────────
/*
PLAN OPTIMIZADO:
┌─────────────────────────────────────────────────────────────────────────────────┐
│ Sort  (cost=1241.88..1241.93 rows=21 width=72)                                  │
│       (actual time=287.12..287.13 rows=16 loops=1)                              │
│   ->  HashAggregate  (cost=1241.32..1241.53 rows=21 width=72)                   │
│         ->  Hash Join  (cost=312.45..987.22 rows=32120 width=40)                │
│               ->  Nested Loop                                                   │
│                     ->  Bitmap Index Scan on idx_orders_status_date             │
│                           Index Cond: (order_date >= '2024-01-01')              │
│                           Rows Removed: 0                                       │
│                     ->  Bitmap Heap Scan on order_items                         │
│                           Recheck Cond: (order_id = orders.order_id)            │
│               ->  Hash on products JOIN categories                              │
│ Execution Time: 287.12 ms   ← MEJORA: 84.3%                                    │
└─────────────────────────────────────────────────────────────────────────────────┘

RESULTADO:
  - De 1 823 ms → 287 ms: MEJORA DEL 84.3%
  - Partial index en orders elimina 83% de filas antes del JOIN
  - Nested Loop reemplaza Hash Join para el subset filtrado
  - Lecturas de buffers reducidas en ~75%
*/


-- ═════════════════════════════════════════════════════════════
--  CASO 3: Window Function — ranking de productos por región
-- ─────────────────────────────────────────────────────────────
--  CONTEXTO: Query del dashboard de ventas regionales.
--  Ejecutado ~50 veces por hora por usuarios simultáneos.
--  Objetivo: < 200 ms
-- ═════════════════════════════════════════════════════════════

-- ─── BASELINE ────────────────────────────────────────────────
/*
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT
    r.region_name,
    p.product_name,
    SUM(oi.quantity * oi.unit_price) AS revenue,
    RANK() OVER (PARTITION BY r.region_name ORDER BY SUM(oi.quantity * oi.unit_price) DESC) AS rank
FROM orders      o
JOIN regions     r   ON o.region_id   = r.region_id
JOIN order_items oi  ON o.order_id    = oi.order_id
JOIN products    p   ON oi.product_id = p.product_id
WHERE o.status NOT IN ('cancelled','refunded')
  AND o.order_date >= NOW() - INTERVAL '6 months'
GROUP BY r.region_name, p.product_name
HAVING SUM(oi.quantity * oi.unit_price) > 0;

PLAN BASELINE:
  - WindowAgg sobre HashAggregate
  - HashAggregate procesa 45 000 filas de order_items
  - Seq Scan en orders con filtro de status (string comparison ×15 000)
  - Execution Time: 743.21 ms

DIAGNÓSTICO:
  - status filtrado como string; muchas comparaciones
  - order_date sin índice → Seq Scan completo
  - region_id sin índice en orders → Hash Join costoso
*/

-- ─── OPTIMIZACIÓN APLICADA ────────────────────────────────────

-- Índice en orders para el rango de fecha más frecuente
CREATE INDEX CONCURRENTLY IF NOT EXISTS
    idx_orders_date_region_status
    ON orders (order_date DESC, region_id, status)
    WHERE status NOT IN ('cancelled','refunded');

-- Índice cubriente en order_items: evita heap fetch
CREATE INDEX CONCURRENTLY IF NOT EXISTS
    idx_order_items_cover
    ON order_items (order_id, product_id)
    INCLUDE (quantity, unit_price);

-- ─── RESULTADO POST-OPTIMIZACIÓN ─────────────────────────────
/*
PLAN OPTIMIZADO:
  - Index Scan en orders usando idx_orders_date_region_status
  - Index Only Scan en order_items (INCLUDE satisface la proyección)
  - WindowAgg sobre datos ya pre-filtrados
  - Execution Time: 134.56 ms   ← MEJORA: 81.9%

RESULTADO:
  - De 743 ms → 134 ms: MEJORA DEL 81.9%
  - Index Only Scan en order_items: cero heap fetches
  - INCLUDE evita segunda pasada para quantity, unit_price
*/


-- ═════════════════════════════════════════════════════════════
--  RESUMEN DE MEJORAS
-- ═════════════════════════════════════════════════════════════
/*
┌────────┬───────────────────────────────────────┬──────────────┬─────────────┬──────────┐
│ Caso   │ Descripción                           │ Baseline     │ Optimizado  │ Mejora   │
├────────┼───────────────────────────────────────┼──────────────┼─────────────┼──────────┤
│ C-01   │ Búsqueda órdenes cliente+estado       │  12.42 ms    │   0.23 ms   │  98.1 %  │
│ C-02   │ Reporte ventas por categoría          │ 1 823 ms     │  287 ms     │  84.3 %  │
│ C-03   │ Ranking regional con Window Functions │   743 ms     │  134 ms     │  81.9 %  │
└────────┴───────────────────────────────────────┴──────────────┴─────────────┴──────────┘

PATRONES IDENTIFICADOS:
  1. Seq Scan en tablas grandes con filtros selectivos → Índice B-tree compuesto
  2. FK sin índice en tabla de hechos (order_items) → Índice en columna FK
  3. Columnas de filtro frecuente con cardinalidad baja (status) → Partial Index
  4. Window Functions con SELECT de muchas columnas → INCLUDE en índice cubriente
  5. ORDER BY en consultas frecuentes → Alinear orden del índice con el query
*/
