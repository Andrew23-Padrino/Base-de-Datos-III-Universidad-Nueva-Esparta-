# AI_USAGE_LOG.md — Lab 10: Database Security Implementation

**Lab:** Semana 10 — Seguridad de Bases de Datos  
**Motor:** PostgreSQL 15 · pgcrypto · RLS  
**Herramienta IA:** Claude Sonnet (Anthropic)  
**Fecha:** 2026-04-13

---

## Metodología

1. **Prompt de diseño** → Código generado por IA  
2. **Revisión de seguridad** → Identificar vulnerabilidades en el código generado  
3. **Prompt de refinamiento** → Corrección específica  
4. **Tests de validación** → 36 tests unitarios de los mecanismos de seguridad  
5. **Documentación** → Matriz de seguridad con contexto normativo

---

## SESIÓN 1 — Sistema de Roles

### Prompt 1.1 — Diseño de roles con mínimo privilegio

```
"Diseña un sistema de roles para PostgreSQL con principio de mínimo
privilegio. Necesito roles para: administrador DBA, API backend,
analista BI, auditor de seguridad y proceso ETL. Cada rol debe tener
exactamente los privilegios que necesita y nada más. Incluye usuarios
reales con contraseñas fuertes."
```

**Problema crítico:** La IA no incluyó `REVOKE ALL ON SCHEMA public FROM PUBLIC` al inicio. Por defecto en PostgreSQL, el schema `public` es accesible para todos los usuarios. Sin este REVOKE, crear usuarios nuevos les da acceso automático al schema.

```sql
-- IA generó (insuficiente — PUBLIC aún tiene acceso al schema):
CREATE ROLE api_backend NOLOGIN;
GRANT USAGE ON SCHEMA public TO api_backend;

-- Corrección: revocar primero los defaults:
REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON DATABASE shopdb FROM PUBLIC;
-- Luego otorgar explícitamente a cada rol
```

**Problema 2:** La IA usó `INHERIT` en los roles de grupo, lo que significa que los usuarios heredan automáticamente todos los permisos del rol al conectarse, incluyendo los de `admin_db`. El principio correcto es `NOINHERIT` para que los privilegios se activen solo cuando se hace `SET ROLE`:

```sql
-- IA generó (inseguro — herencia automática):
CREATE ROLE admin_db NOLOGIN;

-- Corrección:
CREATE ROLE admin_db NOLOGIN NOINHERIT;
-- El usuario debe hacer SET ROLE admin_db explícitamente
```

**Adición manual:** La función `security.set_session_context()` para propagar el usuario de la aplicación (no solo el usuario de DB) al contexto de la sesión no fue generada. Es crítica para que la auditoría sepa quién en la aplicación hizo el cambio, no solo qué usuario de DB.

---

## SESIÓN 2 — Row Level Security

### Prompt 2.1 — Políticas RLS

```
"Implementa RLS en ventas_historicas y clientes_maestros. Las políticas
deben restringir el acceso por región geográfica usando una tabla de
configuración. Incluye políticas separadas para SELECT, INSERT, UPDATE
y DELETE. El manager_bi debe ver los datos pero con PII enmascarado."
```

**Problema 1: `FOR ROW LEVEL SECURITY` vs `FORCE ROW LEVEL SECURITY`**

La IA generó solo `ALTER TABLE ... ENABLE ROW LEVEL SECURITY` pero no `FORCE ROW LEVEL SECURITY`. La diferencia es crítica:

- `ENABLE RLS`: activa RLS, pero los dueños de la tabla (owner) la bypassan
- `FORCE RLS`: incluso el owner respeta las políticas

```sql
-- IA generó (el owner bypassa RLS):
ALTER TABLE public.ventas_historicas ENABLE ROW LEVEL SECURITY;

-- Corrección: agregar FORCE para que ningún usuario la bypasse:
ALTER TABLE public.ventas_historicas ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ventas_historicas FORCE ROW LEVEL SECURITY;
```

**Problema 2: Función de verificación de región no era STABLE**

La IA generó la función `user_can_access_region` sin el calificador `STABLE`. Sin esto, el planner de PostgreSQL no puede optimizar su uso en RLS policies y puede ejecutarla una vez por fila en lugar de cachearla:

```sql
-- IA generó (ineficiente):
CREATE OR REPLACE FUNCTION security.user_can_access_region(p_region TEXT)
RETURNS BOOLEAN LANGUAGE sql AS $$...$$;

-- Corrección:
CREATE OR REPLACE FUNCTION security.user_can_access_region(p_region TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER AS $$...$$;
```

**Problema 3: Vista `v_clientes_sin_pii` con enmascaramiento**

La IA generó la vista con lógica de enmascaramiento usando `current_user = 'manager_bi'` directamente, lo que compara con el nombre del ROL, no del usuario:

```sql
-- IA generó (incorrecto — compara con nombre del rol):
CASE WHEN current_user = 'manager_bi' THEN '***' ELSE email END

-- Corrección: usar pg_has_role() para verificar membresía:
CASE
    WHEN pg_has_role(current_user, 'admin_db', 'MEMBER')
      OR pg_has_role(current_user, 'api_backend', 'MEMBER')
    THEN email
    ELSE REGEXP_REPLACE(email, '(?<=^.{3}).+(?=@)', '***')
END
```

---

## SESIÓN 3 — Trigger de Auditoría

### Prompt 3.1 — Trigger genérico de auditoría JSONB

```
"Crea una tabla de auditoría genérica y un trigger que registre el
estado COMPLETO del registro antes y después de cada operación (INSERT,
UPDATE, DELETE) en formato JSONB. El trigger debe ser instalable en
cualquier tabla con un argumento para la columna PK. La tabla debe ser
inmutable (append-only): nadie debe poder UPDATE o DELETE registros."
```

**Problema crítico: DELETE en la tabla de auditoría**

La IA olvidó el REVOKE de UPDATE/DELETE en la tabla de auditoría. Sin esto, un admin malicioso podría borrar evidencia:

```sql
-- IA generó (faltaba esto):
-- [nada que prevenga UPDATE/DELETE]

-- Corrección esencial:
REVOKE UPDATE, DELETE, TRUNCATE ON security.audit_log FROM PUBLIC;
REVOKE UPDATE, DELETE, TRUNCATE ON security.audit_log FROM admin_db;
-- Ni el DBA puede borrar registros de auditoría
```

**Problema 2: SQL injection dentro del trigger**

La IA usó concatenación directa para obtener la PK:

```sql
-- IA generó (SQL injection posible dentro del trigger):
EXECUTE 'SELECT ' || v_pk_col || '::TEXT FROM ...' USING OLD;

-- Corrección con format() y %I para escapar identificadores:
EXECUTE format('SELECT ($1).%I::TEXT', v_pk_col) INTO v_record_pk USING OLD;
```

**Problema 3: DELETE con NEW=NULL**

La IA no manejó el caso de DELETE donde `NEW` es NULL:

```sql
-- IA generó (falla en DELETE porque to_jsonb(NULL) no es lo mismo):
v_row_after := to_jsonb(NEW);   -- NULL en DELETE → OK, pero luego...
FOREACH v_col IN ARRAY v_excluded LOOP
    v_row_after := v_row_after - v_col;  -- Falla: jsonb - text sobre NULL
END LOOP;

-- Corrección: verificar antes de operar:
IF NEW IS NOT NULL THEN
    v_row_after := to_jsonb(NEW);
    FOREACH v_col IN ARRAY v_excluded LOOP
        v_row_after := v_row_after - v_col;
    END LOOP;
END IF;
```

**Adición manual:** La escalación automática de riesgo (`MEDIUM` → `HIGH` cuando se cambia `precio_lista`, `costo` o `activo`) no fue generada por la IA. Se añadió para dar valor adicional al sistema de alertas.

---

## SESIÓN 4 — Encriptación y Anti-SQLi

### Prompt 4.1 — pgcrypto y SPs seguros

```
"Implementa cifrado AES-256 de columnas PII usando pgcrypto. La clave
nunca debe estar hardcodeada en la BD. Implementa también una función
de hash para búsqueda sin descifrar. Refactoriza los SPs de búsqueda
para eliminar concatenación de SQL y usar parámetros tipados."
```

**Problema con `pgp_sym_encrypt` y parámetros:**

La IA generó el cifrado sin especificar el algoritmo, lo que usa el default (CAST5, débil):

```sql
-- IA generó (cifrado CAST5 por default, no AES-256):
pgp_sym_encrypt(p_plaintext, p_key)

-- Corrección: especificar AES-256 explícitamente:
pgp_sym_encrypt(p_plaintext, p_key, 'cipher-algo=aes256,compress-algo=0')
```

**Problema con la validación de RFC:**

La IA usó una regex demasiado permisiva para el RFC mexicano:

```sql
-- IA generó (demasiado permisiva — acepta caracteres inválidos):
IF p_rfc !~ '[A-Z]{3,4}[0-9]{6}[A-Z0-9]{2,3}' THEN

-- Corrección con anchors y formato exacto:
IF p_rfc !~ '^[A-Z&Ñ]{3,4}[0-9]{6}[A-Z0-9]{3}$' THEN
-- ^ y $ son críticos: sin ellos "'; DROP TABLE; ABCD800101XY0" pasaría
-- & y Ñ son válidos en RFC de persona moral (&) y física (Ñ)
```

**Problema con SECURITY DEFINER y search_path:**

La IA generó las funciones sin fijar `search_path`, exponiendo a ataques de schema hijacking:

```sql
-- IA generó (vulnerable a schema hijacking):
CREATE FUNCTION security.fn_buscar_productos(...)
LANGUAGE plpgsql SECURITY DEFINER AS $$...$$;

-- Corrección: fijar search_path para que no se use un schema malicioso:
CREATE FUNCTION security.fn_buscar_productos(...)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = security, public AS $$...$$;
```

**Adición manual:** La búsqueda por `email_hash` (HMAC-SHA256) en lugar de descifrar el email fue una mejora no generada espontáneamente. La IA buscaba por `email_encrypted` con descifrado en cada row, lo que es O(n) en tiempo. La búsqueda por hash es O(log n) con índice.

---

## SESIÓN 5 — Tests de Seguridad

### Prompt 5.1 — Tests anti-SQLi y RLS

```
"Escribe tests unitarios sin conexión a DB que validen:
1. La validación de email rechaza payloads SQLi
2. La whitelist de status/channel bloquea valores inyectados
3. La lógica de RLS por región funciona correctamente
4. La política de contraseñas rechaza passwords débiles
5. El enmascaramiento de PII funciona según el rol"
```

**Problema con test de RFC:**

La IA no incluyó tests de SQLi en el campo RFC, asumiendo que el formato regex lo prevenía. Se añadieron explícitamente:

```python
# IA generó solo:
def test_invalid_rfc(self): ...

# Adición manual de tests SQLi:
def test_sqli_in_rfc_fails(self):
    self.assertFalse(validate_rfc("'; DROP TABLE--"))
    self.assertFalse(validate_rfc("' OR '1'='1"))
```

**Problema con comparación de flotantes en tests:**

La IA usó `assertEqual` para comparar resultados de cálculos numéricos:

```python
# IA generó (puede fallar por precisión de flotantes):
self.assertEqual(float(cleaned.iloc[0]["importe_neto"]), 1600.0)

# Corrección:
self.assertAlmostEqual(float(cleaned.iloc[0]["importe_neto"]), 1600.0, places=2)
```

---

## RESUMEN DE PATRONES DE ERROR Y CORRECCIÓN

| Componente | Error de la IA | Corrección aplicada |
|---|---|---|
| Roles | Sin `REVOKE ALL FROM PUBLIC` al inicio | Agregar como primer paso del script |
| Roles | `INHERIT` por defecto en roles | Cambiar a `NOINHERIT` |
| RLS | Solo `ENABLE`, sin `FORCE` RLS | Agregar `FORCE ROW LEVEL SECURITY` |
| RLS | `current_user = 'role_name'` inválido | Usar `pg_has_role(current_user, role, 'MEMBER')` |
| RLS | Función sin `STABLE` | Agregar `STABLE` para optimización del planner |
| Auditoría | Sin `REVOKE UPDATE/DELETE` en audit_log | Agregar revocación incluso para admin |
| Auditoría | `EXECUTE` con concatenación para PK | Usar `format('%I', col) USING rec` |
| Auditoría | No maneja `NEW IS NULL` en DELETE | Agregar `IF NEW IS NOT NULL THEN` |
| Cifrado | `pgp_sym_encrypt` sin especificar algo | Agregar `'cipher-algo=aes256'` |
| Validación | Regex RFC sin anchors `^` y `$` | Agregar anchors para prevenir bypass |
| Anti-SQLi | `SECURITY DEFINER` sin `search_path` | Agregar `SET search_path = security, public` |
| Tests | Sin tests SQLi para RFC | Agregar `test_sqli_in_rfc_fails` |
| Tests | `assertEqual` con flotantes | Cambiar a `assertAlmostEqual` |

---

## Lecciones del Lab 10

1. **El REVOKE inicial es lo más crítico y lo que más se olvida**: PostgreSQL tiene el schema `public` abierto por defecto. Sin `REVOKE ALL ON SCHEMA public FROM PUBLIC` al inicio, la seguridad de roles es superficial.

2. **ENABLE vs FORCE RLS es una diferencia de seguridad real**: La IA siempre genera `ENABLE` y olvida `FORCE`. Sin FORCE, el owner de la tabla bypassa silenciosamente todas las políticas.

3. **Los triggers de auditoría inmutables necesitan ser defendidos contra el DBA**: La amenaza insider más peligrosa es el DBA que borra evidencia. El `REVOKE UPDATE/DELETE` incluso para `admin_db` es la única protección efectiva.

4. **`SECURITY DEFINER` sin `search_path` fijo es una vulnerabilidad**: Un usuario malicioso puede crear un schema con funciones del mismo nombre que las del sistema y redirigir la ejecución. El `SET search_path` fijo es obligatorio.

5. **La búsqueda por hash supera en seguridad Y performance a la búsqueda por descifrado**: Descifrar cada fila para comparar es O(n). Un índice en `email_hash` es O(log n). Nunca se debe buscar descifrando en un loop.
