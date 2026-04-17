# AI_USAGE_LOG.md
## Registro de Uso de IA — Proyecto: DB Performance Lab

**Proyecto:** Análisis y Optimización de Performance en PostgreSQL  
**Motor:** PostgreSQL 15+  
**Fecha de inicio:** 2025-04-11  
**Herramienta IA:** Claude Sonnet (Anthropic)

---

## Metodología de Trabajo

El flujo seguido en cada interacción fue:

1. **Prompt inicial** → Código generado por IA  
2. **Revisión técnica** → Identificación de errores, imprecisiones o mejoras  
3. **Prompt de refinamiento** → Corrección o extensión  
4. **Validación** → Prueba en entorno local con `EXPLAIN ANALYZE`  
5. **Ajuste final** → Integración al repositorio con comentarios adicionales

---

## LOG DE PROMPTS

---

### SESIÓN 1 — Schema y datos semilla

#### Prompt 1.1 — Schema inicial

```
"Diseña un schema PostgreSQL para una plataforma de e-commerce con 
al menos 8 tablas relacionadas. Incluye tipos de datos apropiados, 
constraints y relaciones realistas. El schema debe soportar análisis 
de ventas, inventario y comportamiento de clientes."
```

**Código generado:** Tablas básicas con tipos correctos pero:
- ❌ Sin `TIMESTAMPTZ` (usaba `TIMESTAMP` sin zona horaria)
- ❌ Sin constraints `CHECK` en campos críticos (`rating`, `status`)
- ❌ `loyalty_tier` sin validación de valores permitidos

**Refinamiento aplicado (Prompt 1.2):**
```
"Mejora el schema anterior:
1. Usa TIMESTAMPTZ en lugar de TIMESTAMP para todas las fechas
2. Agrega CHECK constraints en: orders.status (lista de valores válidos), 
   reviews.rating (1-5), products.unit_price (>= 0)
3. Agrega UNIQUE constraint en products.sku
4. En customers.loyalty_tier usa CHECK con los valores Bronze/Silver/Gold/Platinum"
```

**Cambios manuales posteriores:**
- Se añadió `ON DELETE CASCADE` en `order_items.order_id` (no estaba en la versión IA)
- Se reorganizó el orden de creación de tablas para evitar errores de FK circular
- Se añadió `UNIQUE(product_id, customer_id)` en `reviews` para evitar duplicados

---

#### Prompt 1.3 — Datos semilla con generate_series

```
"Genera datos semilla para el schema usando generate_series en lugar de 
INSERT VALUES individuales. Necesito: 2000 clientes, 100 productos, 
15000 órdenes y 45000 order_items aproximadamente. Usa random() para 
variar los valores realísticamente."
```

**Problema detectado:** La IA generó `generate_series` pero con rangos de FK que 
podían producir `customer_id` fuera del rango real (usando módulo aritmético sin 
verificar límites exactos).

**Corrección manual:**
```sql
-- IA generó:
(1 + (s % 2001))   -- podría generar customer_id = 2001 (no existe)

-- Corregido a:
(1 + (s % 2000))   -- garantiza rango 1..2000
```

**Adición manual:** El bloque `UPDATE orders SET total_amount = ...` no fue generado 
por la IA. Se agregó manualmente para consistencia de datos.

---

### SESIÓN 2 — Queries Avanzados

#### Prompt 2.1 — Queries con JOINs múltiples

```
"Escribe 5 queries SQL avanzados para el schema de e-commerce que usen 
JOINs de al menos 4 tablas. Incluye: análisis de rentabilidad por producto, 
historial de clientes, detección de inventario muerto y análisis de órdenes 
con múltiples proveedores. Documenta cada query con su propósito."
```

**Código generado:** Estructura correcta pero con estos problemas:
- ❌ Q-02 usaba `JOIN inventory` directo en lugar de subquery correlacionado 
  (producía duplicados en el GROUP BY)
- ❌ División por cero en cálculos de margen (sin `NULLIF`)
- ❌ `STRING_AGG` sin `DISTINCT` generaba duplicados en Q-01

**Refinamiento (Prompt 2.2):**
```
"En Q-02, el JOIN con inventory genera filas duplicadas porque inventory 
es 1:1 con products pero el JOIN lo multiplica. Usa un subquery correlacionado 
en el SELECT en lugar del JOIN. En todos los queries que tengan divisiones, 
usa NULLIF para evitar división por cero."
```

**Cambio manual adicional:**
- Se añadió `STRING_AGG(DISTINCT cat.category_name, ', ')` en Q-01
- Se verificó que `HAVING COUNT(*) >= 3` en el análisis RFM fuera coherente

---

#### Prompt 2.3 — Queries NOT EXISTS y análisis de cohortes

```
"Escribe un query que use EXISTS y NOT EXISTS para encontrar clientes que 
compraron en la categoría Electrónica pero nunca en Ropa. Luego escribe 
un análisis de cohortes mensual mostrando retención a mes 0, 1, 2, 3 y 6."
```

**Problema en cohortes:** La IA generó el análisis de cohortes sin hacer 
`DATE_TRUNC` consistente — comparaba `cohort_month + INTERVAL '1 month'` 
con `order_month` que podía tener precisión de día.

**Corrección:**
```sql
-- Versión IA (incorrecta):
WHERE order_month = cohort_month + INTERVAL '1 month'

-- Versión corregida:
WHERE DATE_TRUNC('month', order_month) = 
      DATE_TRUNC('month', cohort_month + INTERVAL '1 month')
-- Simplificado luego porque ambas columnas ya venían truncadas desde la CTE
```

---

#### Prompt 2.4 — Detección de anomalías estadísticas

```
"Escribe un query que detecte órdenes anómalas usando z-score. 
Para cada cliente calcula mean y stddev de sus órdenes, luego filtra 
las que estén a más de 3 desviaciones estándar del promedio del cliente."
```

**Código generado:** Correcto en estructura. Mejoras manuales:
- Se cambió `STDDEV_POP` a `STDDEV` (muestral es más apropiado para pocos datos)
- Se añadió `HAVING COUNT(*) >= 3` para excluir clientes con muy pocas órdenes

---

### SESIÓN 3 — Queries Analíticos (Window Functions + CTEs)

#### Prompt 3.1 — Window Functions avanzadas

```
"Escribe un query con Window Functions que calcule para cada producto 
y mes: su rank en la categoría, la variación MoM (mes a mes), el 
acumulado YTD y una media móvil de 3 meses. Usa CTEs para organizar 
el código."
```

**Problema detectado:** La IA anidó el `NTILE(4)` dentro del `PARTITION BY` de 
otro window function, lo que PostgreSQL no permite (window functions no se pueden 
anidar directamente).

```sql
-- IA generó (inválido en PostgreSQL):
SUM(...) OVER (PARTITION BY NTILE(4) OVER (ORDER BY ...))

-- Corrección: usar CTE intermedia para materializar el NTILE primero
```

**Solución aplicada:** Se separó en dos CTEs: primero calcular NTILE, 
luego usarlo como columna regular en la segunda CTE.

---

#### Prompt 3.2 — CTE Recursiva para jerarquía de categorías

```
"Escribe una CTE recursiva en PostgreSQL que recorra la jerarquía de 
categorías (padre → hijo) y calcule el revenue acumulado en cada nivel. 
Muestra el path completo como 'Electrónica > Smartphones'."
```

**Código generado:** Correcto. Refinamiento menor:
- Se añadió manejo de `NULL` con `COALESCE(cs.total_revenue, 0)` 
  para categorías sin ventas
- Se corrigió el `ORDER BY` que la IA ponía como `ORDER BY depth, revenue` 
  pero `revenue` no estaba en el SELECT con ese nombre

---

#### Prompt 3.3 — Market Basket Analysis

```
"Implementa análisis de canasta de mercado (market basket analysis) 
en SQL puro. Calcula support, confidence y lift para pares de productos 
comprados juntos. Usa CTEs y window functions para el ranking."
```

**Problema:** La IA generó self-join en order_items sin la condición 
`oi1.product_id < oi2.product_id`, produciendo pares duplicados 
(A,B) y (B,A) y pares (A,A).

**Corrección crítica:**
```sql
-- IA generó:
JOIN order_items oi2 ON oi1.order_id = oi2.order_id

-- Corregido:
JOIN order_items oi2 ON oi1.order_id = oi2.order_id
                    AND oi1.product_id < oi2.product_id
```

---

### SESIÓN 4 — Análisis de Performance

#### Prompt 4.1 — Plantilla EXPLAIN ANALYZE

```
"Crea un archivo SQL que documente el proceso de optimización de 3 queries 
usando EXPLAIN ANALYZE. Para cada caso incluye: el query original (baseline), 
el plan de ejecución documentado con los problemas identificados, la 
optimización aplicada (índice o reescritura) y el plan resultante con 
métricas de mejora."
```

**Código generado:** Estructura correcta pero los planes de ejecución eran 
inventados con números genéricos poco realistas.

**Refinamiento (Prompt 4.2):**
```
"Los planes de ejecución que generaste tienen tiempos muy redondos (100ms, 
200ms, 1000ms). Hazlos más realistas para una tabla de 15000 órdenes y 
45000 order_items en PostgreSQL. Incluye Buffers (shared hit/read), 
Rows Removed by Filter, y los tipos de Join reales que usaría PostgreSQL 
(Hash Join vs Nested Loop)."
```

**Ajuste manual:** Se corrigieron los nombres de nodos en el plan 
(`Index Scan` vs `Index Only Scan`) y se añadió el diagnóstico 
detallado de cada caso.

---

### SESIÓN 5 — Índices Justificados

#### Prompt 5.1 — Diseño de índices

```
"Diseña los índices necesarios para el schema de e-commerce. Para cada 
índice explica: por qué se creó, qué consultas beneficia, la cardinalidad 
estimada y el trade-off en rendimiento de escritura. Incluye partial indexes 
donde aplique e índices cubrientes (INCLUDE) para Window Functions."
```

**Código generado:** Buenos índices básicos pero:
- ❌ No incluyó `CONCURRENTLY` (causaría lock en producción)
- ❌ Faltaba el índice en FK `order_items.order_id` (el más crítico)
- ❌ No justificó por qué partial indexes vs completos

**Refinamiento (Prompt 5.2):**
```
"Agrega CONCURRENTLY a todos los CREATE INDEX para evitar locks. 
Agrega justificación del trade-off espacio vs rendimiento para cada índice. 
¿Por qué un partial index WHERE status='delivered' es mejor que un índice 
completo en status? Incluye el índice en order_items.order_id que falta."
```

**Cambio manual:** Se añadió la sección de verificación final con la query 
de `pg_indexes` para listar todos los índices creados con su tamaño.

---

## RESUMEN DE PATRONES DE REFINAMIENTO

| Problema frecuente en código IA | Solución aplicada |
|---|---|
| División por cero en cálculos de ratio | Añadir `NULLIF(denominador, 0)` |
| Window Functions anidadas (inválido en PG) | Separar en CTEs intermedias |
| FK sin índice (`order_items.order_id`) | Añadir manualmente con justificación |
| Self-join sin deduplicación de pares | Añadir condición `t1.id < t2.id` |
| Planes de ejecución irrealmente redondos | Ajustar con valores más realistas |
| `CREATE INDEX` sin `CONCURRENTLY` | Agregar siempre para entornos reales |
| Comparación de timestamps truncados | Verificar consistencia de precisión |
| `STDDEV_POP` vs `STDDEV` | Usar muestral cuando n < 30 |

---

## LECCIONES APRENDIDAS

1. **La IA es excelente para estructura**: Los CTEs, la estructura de JOINs 
   y la lógica de negocio estaban bien planteados desde el primer intento.

2. **La IA falla en detalles de PostgreSQL específico**: Cosas como 
   window functions anidadas, `CONCURRENTLY`, o el comportamiento de 
   `NULLIF` requirieron corrección manual.

3. **Los plans de EXPLAIN ANALYZE siempre requieren validación real**: 
   Los planes generados por IA son aproximaciones; los tiempos reales 
   dependen del hardware, estadísticas y configuración del servidor.

4. **Los prompts de refinamiento son más valiosos que los iniciales**: 
   El valor real de la IA está en iterar rápidamente sobre correcciones 
   específicas, no en generar código perfecto a la primera.

5. **Siempre revisar cardinalidades**: La IA a veces no considera bien 
   si un índice beneficia realmente dado el tamaño de la tabla y la 
   distribución de datos.
