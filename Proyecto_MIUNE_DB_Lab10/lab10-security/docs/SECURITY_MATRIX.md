# SECURITY_MATRIX.md — Lab 10: Database Security Implementation

**Base de datos:** ShopDB · PostgreSQL 15  
**Fecha:** 2026-04-13  
**Versión:** 1.0  
**Clasificación:** CONFIDENCIAL — Solo personal TI autorizado

---

## 1. Matriz de Roles y Privilegios

### 1.1 Definición de Roles

| Rol | Tipo | Descripción | Principio aplicado |
|---|---|---|---|
| `admin_db` | NOLOGIN (grupo) | Administrador completo de BD | Solo DBA, jamás en apps |
| `api_backend` | NOLOGIN (grupo) | Backend de la aplicación web | DML limitado + RLS |
| `manager_bi` | NOLOGIN (grupo) | Analistas de negocio | Solo SELECT + PII enmascarado |
| `auditor` | NOLOGIN (grupo) | Revisión de logs y compliance | Solo logs, sin datos de negocio |
| `etl_worker` | NOLOGIN (grupo) | Proceso ETL automatizado | INSERT/UPDATE, sin DELETE |
| `readonly_public` | NOLOGIN (grupo) | API pública catálogo | Solo vistas públicas |

### 1.2 Usuarios con LOGIN

| Usuario | Rol asignado | Departamento | Conexiones máx | Vencimiento |
|---|---|---|---|---|
| `dba_admin` | admin_db | TI | 5 | 2027-01-01 |
| `app_api` | api_backend | TI (Sistema) | 50 | Sin límite |
| `ana_cdmx` | manager_bi | Ventas | 10 | Sin límite |
| `ana_jalisco` | manager_bi | Ventas | 10 | Sin límite |
| `sec_auditor` | auditor | Legal/Seguridad | 3 | Sin límite |
| `etl_process` | etl_worker | TI (Sistema) | 20 | Sin límite |
| `public_api` | readonly_public | TI (Sistema) | 100 | Sin límite |

### 1.3 Matriz de Privilegios por Tabla

| Tabla / Schema | admin_db | api_backend | manager_bi | auditor | etl_worker | readonly_public |
|---|:---:|:---:|:---:|:---:|:---:|:---:|
| `public.productos_maestros` | ALL | S/I/U | S | ✗ | S/I/U | S |
| `public.clientes_maestros` | ALL | S/I/U* | S* | ✗ | S/I/U | ✗ |
| `public.ventas_historicas` | ALL | S/I/U | S | ✗ | S/I/U | ✗ |
| `public.tipos_cambio` | ALL | S/I/U | S | ✗ | S/I/U | S |
| `public.orders` | ALL | S/I/U | ✗ | ✗ | ✗ | ✗ |
| `staging.transacciones_raw` | ALL | ✗ | ✗ | ✗ | ALL | ✗ |
| `etl.etl_runs` | ALL | ✗ | ✗ | S | ALL | ✗ |
| `cdc.change_log` | ALL | ✗ | ✗ | S | ✗ | ✗ |
| `security.audit_log` | S† | ✗ | ✗ | S | ✗ | ✗ |
| `security.access_log` | ALL | I | ✗ | S | I | ✗ |
| `backups.backup_history` | ALL | ✗ | ✗ | S | ✗ | ✗ |

**Leyenda:** S=SELECT, I=INSERT, U=UPDATE, D=DELETE, ALL=todos, ✗=sin acceso  
`*` = RLS activo: solo ve filas de su región autorizada  
`†` = audit_log es append-only: ni admin_db puede UPDATE/DELETE

---

## 2. Row Level Security (RLS)

### 2.1 Tabla: `public.ventas_historicas`

| Política | Operación | Rol | Condición | Efecto |
|---|---|---|---|---|
| `rls_ventas_select` | SELECT | api_backend, manager_bi | `security.user_can_access_region(region)` | Solo ve su región |
| `rls_ventas_insert` | INSERT | etl_worker | `TRUE` | Puede insertar en todas |
| `rls_ventas_update` | UPDATE | api_backend, etl_worker | Región en USING y WITH CHECK | Solo modifica su región |
| `rls_ventas_delete` | DELETE | api_backend | `FALSE` | Eliminación siempre denegada |

**Ejemplo del comportamiento:**
```
ana_cdmx  → SELECT DISTINCT region FROM ventas_historicas
Resultado: CDMX, Jalisco   (las otras regiones son invisibles)

ana_jalisco → SELECT DISTINCT region FROM ventas_historicas  
Resultado: Jalisco, Nuevo León, Puebla
```

### 2.2 Tabla: `public.clientes_maestros`

| Política | Operación | Rol | Condición | Efecto |
|---|---|---|---|---|
| `rls_clientes_select_api` | SELECT | api_backend | Región + `activo=TRUE` | Solo ve clientes activos de su región |
| `rls_clientes_select_mgr` | SELECT | manager_bi | Región + `activo=TRUE` + PII enmascarado | Email/RFC/tel ocultos |
| `rls_clientes_insert` | INSERT | etl_worker | `TRUE` | Puede insertar clientes en cualquier región |
| `rls_clientes_update` | UPDATE | api_backend | Región en USING y WITH CHECK | Solo modifica su región |
| `rls_clientes_delete` | DELETE | api_backend | `FALSE` | Usar `activo=FALSE` para soft-delete |

### 2.3 Tabla de acceso por región (`security.region_access`)

| Usuario | Regiones autorizadas |
|---|---|
| `ana_cdmx` | CDMX, Jalisco |
| `ana_jalisco` | Jalisco, Nuevo León, Puebla |
| `app_api` | Todas (8 regiones) |
| `etl_process` | Todas (escritura) |

---

## 3. Auditoría con Triggers

### 3.1 Tablas auditadas

| Tabla | Trigger | Operaciones | Nivel de riesgo base | Escalación automática |
|---|---|---|---|---|
| `public.productos_maestros` | `trg_audit_productos` | I/U/D | MEDIUM | HIGH si cambia precio_lista, costo o activo |
| `public.clientes_maestros` | `trg_audit_clientes` | I/U/D | HIGH | CRITICAL si cambia email o RFC |
| `public.orders` | `trg_audit_orders` | I/U/D | HIGH | CRITICAL si cancela una orden con monto > 5 000 |

### 3.2 Estructura del registro de auditoría

Cada evento en `security.audit_log` contiene:

```json
{
  "audit_uuid":     "uuid-v4",
  "table_name":     "clientes_maestros",
  "operation":      "UPDATE",
  "record_pk":      "42",
  "db_user":        "app_api",
  "app_user":       "usuario@empresa.mx",
  "client_ip":      "10.0.0.15",
  "event_time":     "2026-04-13T10:23:45Z",
  "transaction_id": 12345678,
  "row_before":     { /* registro completo ANTES */ },
  "row_after":      { /* registro completo DESPUÉS */ },
  "changed_fields": ["email", "telefono"],
  "risk_level":     "HIGH"
}
```

### 3.3 Diferencia con CDC del Lab 9

| Característica | CDC Lab 9 (`cdc.change_log`) | Auditoría Lab 10 (`security.audit_log`) |
|---|---|---|
| Propósito | Detectar qué cambió (diff técnico) | No repudio legal y compliance |
| Qué guarda | Solo columnas que cambiaron | Registro COMPLETO antes y después |
| Nivel de riesgo | No aplica | LOW/MEDIUM/HIGH/CRITICAL |
| Quién audita | Cualquier tabla con trigger | Solo 3 tablas críticas |
| Inmutabilidad | No forzada | REVOKE UPDATE/DELETE incluso para admin |
| App user | No captura | Sí, via `set_config` |

---

## 4. Encriptación

### 4.1 Datos en reposo (at-rest)

| Campo | Tabla | Método | Algoritmo | Nota |
|---|---|---|---|---|
| `email` | clientes_maestros | pgp_sym_encrypt | AES-256 | Columna `email_encrypted` (BYTEA) |
| `telefono` | clientes_maestros | pgp_sym_encrypt | AES-256 | Columna `telefono_encrypted` (BYTEA) |
| `rfc` | clientes_maestros | pgp_sym_encrypt | AES-256 | Columna `rfc_encrypted` (BYTEA) |
| `email_hash` | clientes_maestros | HMAC-SHA256 | SHA-256 | Para búsqueda sin descifrar |

**Gestión de claves:**
- La clave AES-256 (`PII_KEY`) nunca se almacena en la BD
- Proviene de variables de entorno o sistema vault (HashiCorp Vault / AWS Secrets Manager)
- La rotación de clave requiere re-cifrar todos los campos (procedimiento `sp_encrypt_existing_pii`)

### 4.2 Datos en tránsito (in-transit)

| Conexión | Cifrado | Configuración |
|---|---|---|
| App → PostgreSQL | TLS 1.2+ | `ssl=on` en postgresql.conf |
| Métricas/logs | TLS | Configuración en el agente de monitoreo |
| Backups | AES (pg_dump --compress) | Nivel 6-9 de compresión/cifrado |

---

## 5. Stored Procedures Anti-SQLi

### 5.1 Patrones seguros implementados

| Patrón | Descripción | SPs donde aplica |
|---|---|---|
| Parámetros tipados | `WHERE email = p_email` en lugar de concatenación | Todos los SPs |
| Whitelist de valores | Lista explícita de valores permitidos para status/channel | `fn_crear_orden` |
| Validación de formato | Regex para email, RFC; rangos para fechas | `sp_actualizar_cliente_pii` |
| SECURITY DEFINER | El SP ejecuta con permisos del owner, no del caller | Todos los SPs |
| search_path fijo | `SET search_path = security, public` | Todos los SPs |
| Paginación limitada | `LEAST(limit, 200)` evita extracción masiva | `fn_buscar_productos` |
| Búsqueda por hash | HMAC-SHA256 para email en lugar de texto plano | `fn_buscar_cliente_por_email` |

### 5.2 Ejemplo de vulnerabilidad vs implementación segura

```sql
-- ❌ VULNERABLE (concatenación de SQL):
EXECUTE 'SELECT * FROM clientes WHERE email = ''' || p_email || '''';
-- Ataque: p_email = "' OR 1=1 --"
-- Resultado: SELECT * FROM clientes WHERE email = '' OR 1=1 --'
-- → Devuelve TODOS los clientes

-- ✅ SEGURO (parámetro tipado):
WHERE c.email_hash = security.hash_for_search(lower(trim(p_email)), p_pii_key)
-- p_email es serializado como literal por el driver, nunca como SQL
-- Incluso " ' OR 1=1 --" se busca como texto, no se interpreta
```

---

## 6. Configuración de Seguridad de PostgreSQL

### 6.1 Parámetros críticos (postgresql.conf)

| Parámetro | Valor recomendado | Riesgo si no configurado |
|---|---|---|
| `ssl` | `on` | CRÍTICO: tráfico en texto plano |
| `password_encryption` | `scram-sha-256` | ALTO: MD5 es vulnerable |
| `log_connections` | `on` | MEDIO: sin auditoría de logins |
| `log_statement` | `ddl` | ALTO: cambios de schema sin log |
| `statement_timeout` | `30000` (30s) | MEDIO: DoS por queries largos |
| `idle_in_transaction_session_timeout` | `300000` (5min) | ALTO: sesiones zombi |
| `row_security` | `on` | CRÍTICO: RLS deshabilitado |

### 6.2 Autenticación (pg_hba.conf recomendado)

```
# Solo SCRAM-SHA-256, sin MD5, sin trust
# TYPE   DATABASE  USER         ADDRESS        METHOD
local    all       postgres                    peer
host     shopdb    all          127.0.0.1/32   scram-sha-256
host     shopdb    all          ::1/128        scram-sha-256
hostssl  shopdb    all          0.0.0.0/0      scram-sha-256
```

---

## 7. Tests de Seguridad

### 7.1 Resumen de cobertura

**36/36 tests pasados** en `tests/test_security.py`:

| Grupo | Tests | Cobertura |
|---|---|---|
| Validación de email | 5 | Formato válido, vacío, sin @, SQLi, múltiples @ |
| Validación de RFC | 4 | Persona física, moral, inválido, SQLi |
| Política de contraseñas | 7 | Longitud, mayúsculas, minúsculas, dígitos, especiales, username, SQLi |
| Whitelist de órdenes | 4 | Valores válidos, status inválido, SQLi en status, SQLi en channel |
| Paginación segura | 4 | Normal, límite excesivo, offset negativo, valores nulos |
| Lógica RLS | 7 | Acceso correcto por región, denegación, acceso completo, usuario desconocido |
| Enmascarado PII | 4 | Admin ve completo, manager ve enmascarado (email y nombre) |

---

## 8. Checklist de Seguridad

| Requisito | Estado | Implementación |
|---|---|---|
| Sistema de roles con mínimo privilegio | ✅ | 6 roles + 7 usuarios reales |
| RLS en al menos 2 tablas | ✅ | ventas_historicas + clientes_maestros (4 políticas c/u) |
| Trigger de auditoría genérico | ✅ | `security.fn_audit_trigger()` |
| Auditoría en 3 tablas críticas | ✅ | productos, clientes, orders |
| Registro en formato JSONB | ✅ | `row_before` + `row_after` completos |
| pgcrypto para datos sensibles | ✅ | AES-256 para email/RFC/teléfono |
| Búsqueda por hash (sin descifrar) | ✅ | HMAC-SHA256 en `email_hash` |
| SPs con parámetros tipados | ✅ | 5 SPs refactorizados |
| Whitelist de valores en SPs | ✅ | status y channel validados |
| SECURITY DEFINER + search_path | ✅ | Todos los SPs |
| Tabla audit_log inmutable | ✅ | REVOKE UPDATE/DELETE a todos |
| Vista de health check | ✅ | `fn_security_health_check()` |
| Dashboard de actividad sospechosa | ✅ | `v_suspicious_activity` |
| Política de contraseñas documentada | ✅ | `fn_validate_password()` |
| Tests unitarios | ✅ | 36/36 pasados |
| SECURITY_MATRIX.md | ✅ | Este documento |

---

## 9. Marco Normativo de Referencia

| Normativa | Controles implementados |
|---|---|
| **GDPR / Ley Federal de Protección de Datos** | Cifrado de PII (email, RFC, tel), acceso restringido, audit trail, derecho al olvido (soft-delete) |
| **ISO/IEC 27001** | Control de acceso, gestión de privilegios, registro de auditoría, política de contraseñas |
| **SOC 2 Type II** | Separación de ambientes, logs inmutables, monitoreo continuo, RLS |
| **PCI-DSS** (referencial) | Cifrado en reposo, TLS en tránsito, registro de acceso, principio de mínimo privilegio |

---

## 10. Plan de Respuesta a Incidentes

### Alertas automáticas configuradas

| Condición | Vista/Función | Acción recomendada |
|---|---|---|
| > 100 ops en 1 hora por usuario | `v_suspicious_activity` | Revocar acceso y notificar |
| > 10 DELETE en 24h por usuario | `v_suspicious_activity` | Investigar y suspender |
| Evento CRITICAL en audit_log | `v_high_risk_events` | Escalar a CISO inmediatamente |
| Config mismatch HIGH/CRITICAL | `pg_config_recommendations` | Aplicar cambio en ventana de mantenimiento |
| Fallo de health check | `fn_security_health_check()` | Ticket urgente al equipo de seguridad |

### Consultas de respuesta rápida

```sql
-- ¿Quién accedió a un registro específico?
SELECT db_user, app_user, operation, event_time, client_ip
FROM security.audit_log
WHERE table_name = 'clientes_maestros' AND record_pk = '42'
ORDER BY event_time DESC;

-- ¿Qué hizo un usuario en las últimas 2 horas?
SELECT table_name, operation, record_pk, event_time, risk_level
FROM security.audit_log
WHERE db_user = 'app_api'
  AND event_time >= NOW() - INTERVAL '2 hours'
ORDER BY event_time DESC;

-- Estado de seguridad completo
SELECT * FROM security.fn_security_health_check();
SELECT * FROM security.v_security_dashboard;
SELECT * FROM security.v_suspicious_activity;
```
