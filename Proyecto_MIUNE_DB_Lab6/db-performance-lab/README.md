# DB Performance Lab 🗄️⚡
### Análisis y Optimización de Performance en PostgreSQL

---

## 📁 Estructura del Repositorio

```
db-performance-lab/
├── 00_schema.sql                        # Schema completo + datos semilla (~70k filas)
├── AI_USAGE_LOG.md                      # Registro de uso de IA y refinamientos
│
├── queries/
│   ├── 01_advanced_queries.sql          # 10 queries avanzados (JOINs, subqueries)
│   └── 02_analytical_queries.sql        # 5 queries analíticos (Window Functions + CTEs)
│
├── reports/
│   └── 03_business_reports.sql          # 3 reportes de negocio documentados
│
├── analysis/
│   └── 04_performance_analysis.sql      # EXPLAIN ANALYZE: baseline → optimización
│
└── indexes/
    └── 02_indexes.sql                   # 13 índices justificados con métricas
```

---

## 🗃️ Base de Datos

**Motor:** PostgreSQL 15+  
**Schema:** Plataforma E-Commerce "ShopMetrics"

| Tabla              | Filas aprox. | Descripción                          |
|--------------------|-------------|--------------------------------------|
| `regions`          | 8           | Regiones geográficas de México       |
| `customers`        | 2 000       | Clientes con tier de lealtad         |
| `categories`       | 21          | Jerarquía de 2 niveles               |
| `suppliers`        | 10          | Proveedores con rating               |
| `products`         | 100         | Catálogo con precios y costo         |
| `inventory`        | 100         | Stock y nivel de reorden             |
| `promotions`       | 6           | Campañas con % descuento             |
| `orders`           | 15 000      | Órdenes con 6 estados posibles       |
| `order_items`      | 45 000      | Líneas de detalle de órdenes         |
| `reviews`          | 8 000       | Reseñas (rating 1-5)                 |
| `promotion_usage`  | 5 000       | Aplicación de promos a órdenes       |

---

## 🚀 Instalación y Ejecución

```bash
# 1. Crear la base de datos
createdb shopmetrics

# 2. Ejecutar el schema y datos semilla
psql -d shopmetrics -f 00_schema.sql

# 3. Crear los índices optimizados
psql -d shopmetrics -f indexes/02_indexes.sql

# 4. Ejecutar los queries avanzados
psql -d shopmetrics -f queries/01_advanced_queries.sql

# 5. Ejecutar queries analíticos
psql -d shopmetrics -f queries/02_analytical_queries.sql

# 6. Ejecutar reportes de negocio
psql -d shopmetrics -f reports/03_business_reports.sql

# 7. Ver el análisis de performance (comentarios incluyen los planes)
psql -d shopmetrics -f analysis/04_performance_analysis.sql
```

---

## 📊 Inventario de Queries

### Queries Avanzados (`01_advanced_queries.sql`)

| ID   | Descripción                                       | Técnicas usadas                        |
|------|---------------------------------------------------|----------------------------------------|
| Q-01 | Historial completo de compras por cliente         | 6-table JOIN, STRING_AGG, HAVING       |
| Q-02 | Productos más rentables con margen y stock        | Subquery correlacionado, LEFT JOIN     |
| Q-03 | Segmentación RFM manual                           | CTE, CASE WHEN multinivel              |
| Q-04 | Órdenes con múltiples proveedores + descuento     | 6-table JOIN, LEFT JOIN, window        |
| Q-05 | Inventario muerto (sin ventas 90 días)            | LEFT JOIN + subquery, IS NULL          |
| Q-06 | Cross-sell: compraron A pero no B                 | EXISTS / NOT EXISTS anidados           |
| Q-07 | Top proveedores por ingresos y calidad            | JOIN + subquery agregado               |
| Q-08 | Análisis de cohortes de adquisición               | CTE doble, CASE WHEN para pivote       |
| Q-09 | Detección de órdenes anómalas (z-score > 3σ)      | CTE estadística, fórmula z-score       |
| Q-10 | Cancelaciones con % del total por región          | Window OVER PARTITION, múltiples JOIN  |

### Queries Analíticos (`02_analytical_queries.sql`)

| ID   | Descripción                                       | Window Functions usadas                |
|------|---------------------------------------------------|----------------------------------------|
| A-01 | Ranking mensual + MoM + YTD + Media móvil        | RANK, LAG, SUM, AVG (ROWS PRECEDING)   |
| A-02 | Percentiles de LTV con NTILE y PERCENT_RANK       | NTILE, PERCENT_RANK, CUME_DIST         |
| A-03 | CTE recursiva: árbol de categorías con ventas     | RECURSIVE CTE, SUM OVER PARTITION      |
| A-04 | Análisis de sesgo rating vs ventas (LEAD/LAG)     | RANK, LAG, LEAD, comparación de ranks  |
| A-05 | Market Basket Analysis (support/confidence/lift)  | Self-join, CROSS JOIN, RANK OVER       |

### Reportes de Negocio (`03_business_reports.sql`)

| ID   | Nombre                                  | Audiencia        | Frecuencia   |
|------|-----------------------------------------|------------------|--------------|
| R-01 | Dashboard Ejecutivo Mensual             | Dirección        | Mensual      |
| R-02 | Inventario y Alertas de Reabastecimiento| Operaciones      | Diario       |
| R-03 | Rendimiento de Campañas Promocionales   | Marketing / CMO  | Post-campaña |

---

## ⚡ Resumen de Optimizaciones

| Caso | Query                              | Antes     | Después  | Mejora  |
|------|------------------------------------|-----------|----------|---------|
| C-01 | Búsqueda órdenes por cliente       | 12.42 ms  | 0.23 ms  | **98%** |
| C-02 | Reporte ventas por categoría       | 1 823 ms  | 287 ms   | **84%** |
| C-03 | Ranking regional con Windows       | 743 ms    | 134 ms   | **82%** |

### Índices Creados (13 total)

| Índice                          | Tabla          | Tipo              | Beneficio principal          |
|---------------------------------|----------------|-------------------|------------------------------|
| `idx_orders_customer_status_date` | orders       | B-tree compuesto  | Búsqueda por cliente (Q-01)  |
| `idx_orders_status_date`          | orders       | Partial (delivered)| Reportes financieros (R-01) |
| `idx_orders_date_region_status`   | orders       | Partial (activas) | Reportes regionales (Q-10)   |
| `idx_order_items_order_id`        | order_items  | B-tree FK         | Todos los JOINs              |
| `idx_order_items_product_id`      | order_items  | B-tree FK         | Análisis por producto        |
| `idx_order_items_cover`           | order_items  | INCLUDE cubriente | Window Functions (A-01)      |
| `idx_products_category_id`        | products     | Partial (activos) | JOINs con categorías         |
| `idx_products_supplier_active`    | products     | B-tree compuesto  | Supply chain reports (Q-07)  |
| `idx_customers_region_tier`       | customers    | Partial (activos) | Segmentación RFM (Q-03)      |
| `customers_email_key`             | customers    | UNIQUE implícito  | Login / soporte              |
| `idx_reviews_product_rating`      | reviews      | B-tree compuesto  | Análisis de calidad (A-04)   |
| `idx_inventory_product`           | inventory    | B-tree FK         | Subqueries correlacionados   |
| `idx_promotion_usage_order`       | promotion_usage | B-tree compuesto | Reportes de campañas (R-03) |

---

## 📝 Patrones de Optimización Identificados

1. **Seq Scan en tabla grande con filtro selectivo** → Índice B-tree compuesto
2. **FK sin índice automático** → Siempre índice en columna FK en tabla hijo
3. **Filtro frecuente en valor específico** → Partial Index
4. **ORDER BY en queries frecuentes** → Alinear orden del índice con el query
5. **Window Functions + muchas columnas** → INCLUDE para Index Only Scan
6. **String comparison en status** → Partial Index elimina comparaciones

---

## 🔧 Requisitos Técnicos

- PostgreSQL 15+ (por soporte de `MERGE`, mejoras en planificador)
- RAM recomendada: 4 GB+ para `work_mem = 256MB` en queries analíticos
- Configuración sugerida en `postgresql.conf`:

```ini
shared_buffers = 256MB
work_mem = 64MB
effective_cache_size = 1GB
random_page_cost = 1.1        # Para SSD
enable_partitionwise_join = on
jit = on                      # Para queries analíticos complejos
```
