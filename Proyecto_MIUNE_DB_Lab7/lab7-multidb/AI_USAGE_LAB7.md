# AI_USAGE_LAB7.md
## Registro de Uso de IA — Lab 7: Multi-Database Integration

**Lab:** Semana 7 — Multi-Database Architecture  
**Stack:** PostgreSQL 15 + MySQL 8 + MongoDB 7 + Docker  
**Fecha:** 2025-04-11  
**Herramienta:** Claude Sonnet (Anthropic)

---

## Metodología

El proceso siguió un flujo iterativo en 5 etapas:

1. **Diseño de arquitectura** → Prompt de alto nivel → Diagrama conceptual
2. **Código generado** → Revisión técnica crítica
3. **Identificación de problemas** → Prompts de refinamiento específicos
4. **Validación local** → Prueba en entorno Docker
5. **Documentación** → Anotaciones de decisiones de diseño

---

## SESIÓN 1 — docker-compose.yml

### Prompt 1.1 — Diseño inicial

```
"Diseña un docker-compose.yml que levante PostgreSQL 15, MySQL 8 y MongoDB 7
en una red interna de Docker. PostgreSQL actuará como hub central que consume
datos de los otros dos via FDW. Incluye healthchecks, volúmenes persistentes,
y usuarios con permisos mínimos para cada base de datos."
```

**Código generado:** Estructura correcta con los 3 servicios pero con estos problemas:
- ❌ Red sin subred fija → IPs dinámicas dificultan el FDW
- ❌ Healthchecks simplificados que no esperaban a que MySQL inicializara completamente
- ❌ Sin gestión de `depends_on` con condición `service_healthy`
- ❌ pgAdmin y mongo-express siempre iniciaban (sin profiles)

**Prompt 1.2 — Refinamiento de red y healthchecks**

```
"Problemas con la versión anterior:
1. Necesito IPs estáticas en la red interna para que el FDW pueda
   referenciar hosts fijos. Agrega subnet fija con ipv4_address por servicio.
2. MySQL tarda ~30 segundos en arrancar. El healthcheck necesita reintentos
   y el servicio PostgreSQL debe esperar con depends_on condition: service_healthy
3. Los UIs de administración (pgAdmin, mongo-express) deben ser opcionales,
   activables con docker compose --profile tools up"
```

**Cambios manuales adicionales:**
- Se añadió `--binlog-format=ROW` a MySQL para posible replicación futura
- Se documentaron los comandos de uso rápido como comentarios al final del archivo
- Se ajustó `POSTGRES_HOST_AUTH_METHOD: scram-sha-256` (la IA usaba `md5` obsoleto)

---

## SESIÓN 2 — Scripts de Inicialización

### Prompt 2.1 — Schema MySQL CRM

```
"Crea el schema MySQL para un CRM de clientes con tablas: customers, campaigns,
customer_campaigns, customer_support_tickets. Incluye ENUMs para campos categóricos,
índices compuestos en columnas de filtro frecuente, y un usuario fdw_reader con
permisos SELECT mínimos. Agrega datos de prueba con 200 clientes y 500 interacciones
de campaña usando procedimientos almacenados para generación masiva."
```

**Problema detectado:** La IA generó el procedimiento `seed_customers` pero olvidó
el `DELIMITER $$` antes del `CREATE PROCEDURE`, lo que causa error de sintaxis en MySQL.

```sql
-- IA generó (inválido sin DELIMITER):
CREATE PROCEDURE seed_customers()
BEGIN
    ...
END;

-- Corrección:
DELIMITER $$
CREATE PROCEDURE seed_customers()
BEGIN
    ...
END$$
DELIMITER ;
```

**Segundo problema:** La query de generación de secuencias en MySQL usaba subconsultas
anidadas que generaban el error `ERROR 1235: This version of MySQL doesn't support
'LIMIT & IN/ALL/ANY/SOME subquery'`. 

**Solución manual:** Se reemplazó la subconsulta con un `CROSS JOIN` de tablas auxiliares
para generar secuencias (técnica estándar en MySQL sin `generate_series`).

---

### Prompt 2.2 — Script de inicialización MongoDB

```
"Crea un script JavaScript para inicializar MongoDB con:
- Colección 'events' con validación jsonSchema que restrinja event_type a valores específicos
- TTL index de 90 días en timestamp
- 5000 eventos de prueba generados con variación realista
- Usuario fdw_reader con permisos READ ONLY
- Colección 'sessions' con resumen de sesiones
- Precálculo de vistas por hora en 'product_views_hourly'"
```

**Problema:** La IA usó `new ISODate()` que es sintaxis del shell de Mongo antiguo.
En MongoDB 7 con `mongosh` el constructor correcto es `new Date()`.

```javascript
// IA generó:
timestamp: new ISODate("2024-01-01")

// Correcto para mongosh (MongoDB 7):
timestamp: new Date("2024-01-01")
```

**Segundo problema:** El `db.createUser()` estaba ANTES de `db.createCollection()`,
pero el usuario necesita que la colección exista para que `GRANT read` tenga efecto.
Se reordenó: crear colección → crear índices → crear usuario → insertar datos.

---

## SESIÓN 3 — Configuración FDW

### Prompt 3.1 — Script FDW para MySQL

```
"Crea un script SQL para configurar mysql_fdw en PostgreSQL. El script debe:
1. Documentar el proceso REAL con mysql_fdw (extensión, server, user mapping, foreign tables)
2. Incluir una SECCIÓN B de simulación con tablas locales para cuando la imagen
   estándar de PG no tiene mysql_fdw compilado
3. Las tablas simuladas deben ser intercambiables con las foreign tables reales
   (mismos nombres, mismos tipos de datos, mismos schemas)"
```

**Observación clave durante revisión:** La IA no consideró el tipo `TINYINT(1)` de MySQL,
que se mapea a `BOOLEAN` en postgresql-fdw. En la SECCIÓN A (real) era correcto, pero
en la SECCIÓN B (simulación) había inconsistencia con `INT` en algunas columnas.

**Corrección manual:** Unificar `BOOLEAN` en ambas secciones para que los queries
funcionen igual en modo real y simulado.

**Adición manual:** La IA no incluyó `ON CONFLICT DO NOTHING` en los INSERT de datos 
de prueba. Sin esto, ejecutar el script dos veces causa error de PK duplicada.

---

### Prompt 3.2 — Script FDW para MongoDB

```
"Diseña el script de mongo_fdw para PostgreSQL. El mapeo de tipos es complejo:
MongoDB usa BSON, PostgreSQL usa tipos SQL. Documenta:
- Cómo _id (ObjectId) se mapea a TEXT
- Cómo el campo 'properties' (objeto BSON anidado) se maneja como TEXT o JSONB
- Índices en la tabla simulada para que los queries tengan performance similar
  al entorno de producción"
```

**Problema de tipos:** La IA propuso mapear `properties` como `JSONB` directamente.
En `mongo_fdw` real, los objetos BSON anidados se reciben como `TEXT` y requieren
parseo manual. Se actualizó la documentación para reflejar esto correctamente.

**Adición manual:** Se añadió índice GIN en `properties` de la tabla simulada:
```sql
CREATE INDEX IF NOT EXISTS idx_events_cache_properties 
    ON events_cache USING GIN (properties);
```
Esto no estaba en la versión IA pero es crítico para queries como `properties->>'device'`.

---

## SESIÓN 4 — Queries Cross-Database

### Prompt 4.1 — Query Vista 360° del cliente

```
"Escribe un query SQL federado que una datos de las 3 bases de datos para crear
una vista 360° de cada cliente. El query debe:
- Extraer historial de compras de PostgreSQL
- Obtener perfil CRM de MySQL (loyalty tier, región, tickets de soporte)
- Recuperar comportamiento digital de MongoDB (eventos, sesiones, dispositivo)
- Calcular un engagement_score compuesto con datos de las 3 fuentes
- Incluir flags de riesgo (churning, en riesgo, oportunidad de venta)"
```

**Problema de NULL:** La IA generó el `engagement_score` sin `COALESCE`, produciendo
NULL cuando el cliente no tiene eventos en MongoDB (resultado: NULL * 0.3 = NULL).

```sql
-- IA generó:
mb.total_events * 0.3 + ...

-- Corrección con COALESCE:
COALESCE(mb.total_events, 0) * 0.3 + ...
```

**Mejora de performance:** La IA usó subconsulta correlacionada para el conteo de
órdenes por cliente dentro del CTE `mysql_profile`. Se reestructuró moviendo el
conteo a `pg_orders` para evitar N subconsultas correlacionadas.

---

### Prompt 4.2 — Query de Conversión de Campañas

```
"Crea un query que trace el funnel completo de una campaña de marketing:
- MySQL: quién recibió la campaña y si abrió/hizo clic
- MongoDB: qué eventos digitales tuvieron esos clientes durante la campaña
- PostgreSQL: cuántas órdenes reales se generaron
Calcula ROI real comparando presupuesto de MySQL con revenue de PostgreSQL."
```

**Problema de granularidad:** La IA hizo el JOIN campaña-eventos sin filtrar
por fecha de campaña, atribuyendo eventos de cualquier momento a la campaña.

**Corrección:**
```sql
-- Añadir filtro temporal para attribution window correcta
WHERE e.event_timestamp BETWEEN ca.start_date AND ca.end_date + INTERVAL '7 days'
```

**Problema de GROUP BY:** La IA incluyó `ca.budget_mxn` en el SELECT pero
en el GROUP BY usaba `camp.budget_mxn` (alias diferente). Error de columna ambigua.

---

### Prompt 4.3 — Query Hot Products

```
"Diseña el query más complejo del lab: un ranking de productos que combine
señal de demanda digital de MongoDB, ventas reales de PostgreSQL, y perfil
del comprador de MySQL. Incluye Window Functions para rank por categoría
y un sistema de flags para detectar oportunidades."
```

**Problema con `MODE() WITHIN GROUP`:** La IA lo usó directamente en un JOIN
de 3 tablas con GROUP BY, pero PostgreSQL requiere que todas las columnas no
agregadas estén en el GROUP BY o sean funciones de grupo.

**Solución:** Mover el `MODE()` a un CTE separado (`mysql_buyer_profile`) donde
el GROUP BY sea solo por `product_id`.

---

## SESIÓN 5 — Stored Procedures de Sincronización

### Prompt 5.1 — Sistema de Sync con logging

```
"Crea stored procedures en PostgreSQL para sincronizar datos desde MySQL y MongoDB.
Requisitos de robustez:
1. Logging detallado en tabla sync_log con status (running/success/partial/error)
2. Manejo específico de diferentes tipos de error: FDW offline, errores de datos,
   violaciones de constraint
3. Modo incremental (solo cambios desde última sync) vs full resync
4. Deduplicación en la ingestión de eventos MongoDB
5. Validaciones post-sync: detectar registros huérfanos, eventos sin cliente válido
6. Orquestador que llame a los 2 procedures y continúe aunque uno falle"
```

**Problema crítico de sintaxis:** La IA declaró variables DENTRO del bloque `BEGIN`
de la excepción, lo que no es válido en PL/pgSQL (las variables deben estar en el
bloque `DECLARE`):

```sql
-- IA generó (inválido):
EXCEPTION
    WHEN fdw_error THEN
        DECLARE v_msg TEXT;   -- ❌ No permitido aquí
        GET STACKED DIAGNOSTICS...

-- Corrección: usar DECLARE al nivel del bloque externo
DECLARE
    v_err_msg    TEXT;    -- ✅ Declarado al inicio del procedure
    v_err_detail TEXT;
```

**Problema de transacciones:** Los procedures de PL/pgSQL sin `COMMIT` explícito
son una sola transacción. Si el UPDATE de sync_log falla DESPUÉS de los INSERTs
de clientes, todo se hace rollback. 

**Solución:** Usar `PROCEDURE` (no `FUNCTION`) que sí permiten `COMMIT` parciales
en PostgreSQL 11+. Se reestructuró para usar `CALL` desde el orquestador en lugar
de invocaciones de función.

**Mejora manual:** La IA no incluyó la validación de integridad post-sync 
(detectar registros huérfanos). Se añadió como sub-bloque `DECLARE` anidado
dentro del bloque principal de cada procedure.

---

## RESUMEN DE PATRONES DE REFINAMIENTO

| Problema | Frecuencia | Solución aplicada |
|---|---|---|
| NULL en operaciones aritméticas | Alta | Añadir `COALESCE(expr, 0)` |
| Variables declaradas en EXCEPTION | Media | Mover a DECLARE del bloque externo |
| `DELIMITER` faltante en MySQL | Alta | Añadir antes de cada PROCEDURE |
| `ISODate()` obsoleto en mongosh | Media | Reemplazar con `new Date()` |
| Attribution temporal sin filtro de fechas | Media | Añadir WHERE con ventana temporal |
| GROUP BY incompleto con agregados | Alta | Mover agregados a CTEs separadas |
| `ON CONFLICT DO NOTHING` faltante | Alta | Añadir en todos los INSERT de seed |
| Mapeo de tipos BSON → SQL incorrecto | Baja | Documentar y corregir tipo TEXT |
| IPs dinámicas en Docker network | Media | Añadir subnet + ipv4_address fijos |
| Healthcheck MySQL insuficiente | Media | Aumentar retries y agregar `depends_on` |

---

## DECISIONES DE DISEÑO (justificadas por limitaciones de la IA)

### 1. Sección A/B en scripts FDW
La IA inicialmente generaba solo la versión con `mysql_fdw` instalado. Se solicitó
explícitamente la versión de simulación para que el lab sea ejecutable sin compilar
extensiones nativas. Decisión: doble sección comentada/activa.

### 2. Funciones auxiliares de logging separadas
La IA propuso inline el logging dentro de cada procedure. Se separó en funciones
`begin_job`, `end_job`, `log_error` siguiendo el principio DRY. Esto también
permite testear el sistema de logging independientemente.

### 3. Schema `sync` separado
La IA usó el schema `public` para todo. Se creó el schema `sync` para las funciones
y vistas de monitoreo, siguiendo el principio de separación de responsabilidades.

### 4. `MODE() WITHIN GROUP` en CTE separada
Patrón recurrente: los ordered-set aggregates de PostgreSQL (`MODE`, `PERCENTILE_CONT`)
deben estar en CTEs separadas cuando se combinan con window functions en el mismo SELECT.
La IA los mezclaba en el query final, generando errores de planificación.

---

## LECCIONES APRENDIDAS DEL LAB 7

1. **La IA conoce los patrones pero no las versiones**: Usó `ISODate()` de MongoDB
   shell antiguo y `DELIMITER` inconsistente. Siempre verificar la versión exacta
   del motor antes de ejecutar.

2. **El manejo de errores es el área más débil de la IA**: El primer intento de
   los procedures no manejaba correctamente `fdw_error` como un SQLSTATE específico.
   Se tuvo que investigar y añadir manualmente.

3. **Docker networking requiere conocimiento específico**: La IA generó configuraciones
   de red funcionales pero sin optimizaciones para entornos de producción (subredes
   fijas, profiles para servicios opcionales).

4. **Los queries cross-database son donde la IA brilla**: La lógica de negocio
   cross-db (engagement score, funnel de conversión, hot products) fue generada
   correctamente en el primer intento y solo requirió ajustes de NULL handling.

5. **Siempre pedir doble documentación**: Para cada feature de producción (FDW real)
   pedir también la versión de fallback/simulación. La IA tiende a generar solo
   el caso feliz.
