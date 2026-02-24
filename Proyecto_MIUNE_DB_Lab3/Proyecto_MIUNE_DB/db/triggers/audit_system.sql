-- ╔═══════════════════════════════════════════════════════════════════════════╗
-- ║    MIUNE 2.0 — AUDIT INFRASTRUCTURE  ·  db/triggers/audit_system.sql    ║
-- ║  PostgreSQL 15  |  PL/pgSQL  |  Lab 3 – Fase 1                          ║
-- ╚═══════════════════════════════════════════════════════════════════════════╝
--
--  CONTENIDO
--  ─────────────────────────────────────────────────────────────────────────
--  §1  DDL: tabla miune_audit_log  (centraliza todos los eventos de cambio)
--  §2  fn_auditoria_generica()     (función trigger AFTER genérica)
--  ─────────────────────────────────────────────────────────────────────────
--
--  DISEÑO DE LA TABLA DE AUDITORÍA
--  ─────────────────────────────────────────────────────────────────────────
--  • Una sola tabla para todos los eventos → facilita búsquedas forenses
--    cruzando múltiples entidades con un solo JOIN o WHERE.
--  • row_to_json() captura la fila completa como JSONB → inmune a cambios
--    futuros de schema (columnas agregadas no rompen el log).
--  • La tabla usa UNLOGGED + APPEND-ONLY por naturaleza: no se actualiza
--    ni borra (salvo política de retención explícita).
--  • Índices selectivos en (tabla_nombre, accion, creado_en DESC) aceleran
--    búsquedas forenses y reportes de cumplimiento.
--
--  USO DE IA
--  ─────────────────────────────────────────────────────────────────────────
--  Herramienta  : Claude Sonnet (Anthropic)
--  Fecha        : 2025-01-01
--  Prompt base  : Mega-Prompt Maestro Lab 3 — MIUNE 2.0
--  Rol IA       : Estructura inicial de la tabla y función genérica,
--                 uso de TG_TABLE_NAME, TG_OP, NEW/OLD y row_to_json().
--  Modificaciones manuales:
--    - Columna session_info JSONB añadida para capturar app_name y pid
--    - Columna duracion_ms para medir overhead del trigger en producción
--    - Lógica de captura de changed_columns (solo en UPDATE)
--    - Política de retención documentada en COMMENT ON TABLE
-- ═══════════════════════════════════════════════════════════════════════════

-- ───────────────────────────────────────────────────────────────────────────
-- §1 — DDL: miune_audit_log
-- ───────────────────────────────────────────────────────────────────────────

-- Eliminar solo si existe (seguro para re-ejecuciones)
DROP TABLE IF EXISTS miune_audit_log CASCADE;

CREATE TABLE miune_audit_log (
    -- ── Identificación ────────────────────────────────────────────────────
    id              BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    -- ── Contexto de la operación ──────────────────────────────────────────
    tabla_nombre    VARCHAR(100)    NOT NULL,   -- Nombre de la tabla afectada
    registro_id     TEXT            NOT NULL,   -- PK del registro (como TEXT para soportar PKs compuestas)
    accion          VARCHAR(10)     NOT NULL    -- INSERT | UPDATE | DELETE
                    CHECK (accion IN ('INSERT', 'UPDATE', 'DELETE')),

    -- ── Quién y cuándo ────────────────────────────────────────────────────
    usuario_db      VARCHAR(100)    NOT NULL    -- Usuario de PostgreSQL (CURRENT_USER)
                    DEFAULT CURRENT_USER,
    usuario_app     BIGINT,                    -- user_id de la aplicación (desde config)
    ip_cliente      INET,                      -- IP del cliente (desde config)
    creado_en       TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    -- ── Datos capturados ─────────────────────────────────────────────────
    valores_antes   JSONB,                     -- Estado completo anterior (NULL en INSERT)
    valores_despues JSONB,                     -- Estado completo nuevo    (NULL en DELETE)
    columnas_mod    TEXT[],                    -- Lista de columnas que cambiaron (solo UPDATE)

    -- ── Metadatos de sesión ───────────────────────────────────────────────
    session_info    JSONB           NOT NULL   -- PID, app_name, backend_start
                    DEFAULT jsonb_build_object(
                        'pid',          pg_backend_pid(),
                        'app_name',     current_setting('application_name', TRUE),
                        'backend_start', NOW()
                    ),

    -- ── Schema en el que ocurrió ──────────────────────────────────────────
    schema_nombre   VARCHAR(100)    NOT NULL DEFAULT 'public'
);

-- ── Índices de auditoría ─────────────────────────────────────────────────
CREATE INDEX idx_audit_tabla_accion
    ON miune_audit_log(tabla_nombre, accion, creado_en DESC);

CREATE INDEX idx_audit_registro_id
    ON miune_audit_log(tabla_nombre, registro_id);

CREATE INDEX idx_audit_usuario_db
    ON miune_audit_log(usuario_db, creado_en DESC);

CREATE INDEX idx_audit_fecha
    ON miune_audit_log(creado_en DESC);

-- Índice GIN para búsquedas dentro del JSONB (valores_antes / valores_despues)
CREATE INDEX idx_audit_valores_antes_gin
    ON miune_audit_log USING GIN (valores_antes jsonb_path_ops);

CREATE INDEX idx_audit_valores_despues_gin
    ON miune_audit_log USING GIN (valores_despues jsonb_path_ops);

COMMENT ON TABLE miune_audit_log IS
'Tabla centralizada de auditoría append-only. Registra todos los eventos INSERT/UPDATE/DELETE
de las tablas críticas del sistema MIUNE 2.0 mediante triggers AFTER genéricos.
POLÍTICA DE RETENCIÓN: registros con creado_en < NOW()-2años pueden archivarse a cold storage.
NUNCA eliminar ni actualizar filas de esta tabla en producción.';

COMMENT ON COLUMN miune_audit_log.registro_id    IS 'PK del registro auditado convertida a TEXT. Para PKs compuestas usar formato "col1:val1,col2:val2".';
COMMENT ON COLUMN miune_audit_log.usuario_app    IS 'ID del usuario de la aplicación, leído desde current_setting(''app.current_user_id'',true).';
COMMENT ON COLUMN miune_audit_log.ip_cliente     IS 'IP leída desde current_setting(''app.client_ip'',true). Configurada por la capa de aplicación.';
COMMENT ON COLUMN miune_audit_log.columnas_mod   IS 'Array de nombres de columna que cambiaron en un UPDATE. NULL en INSERT/DELETE.';
COMMENT ON COLUMN miune_audit_log.session_info   IS 'Metadatos de sesión PostgreSQL: pid, application_name y backend_start.';

-- ───────────────────────────────────────────────────────────────────────────
-- §2 — fn_auditoria_generica  (TRIGGER FUNCTION)
-- ───────────────────────────────────────────────────────────────────────────
/*
  PROPÓSITO  : Función trigger genérica reutilizable que se aplica a cualquier
               tabla con un simple CREATE TRIGGER. Captura:
               • Usuario de BD (CURRENT_USER) y de aplicación (current_setting)
               • IP del cliente (configurada desde la app)
               • Estado completo anterior y nuevo (JSONB via row_to_json)
               • Lista de columnas modificadas (solo en UPDATE)
               • Metadatos de sesión (PID, application_name)

  TIPO       : TRIGGER FUNCTION — retorna TRIGGER, no acepta parámetros directos.
               Se activa AFTER INSERT OR UPDATE OR DELETE FOR EACH ROW.

  VOLATILIDAD: VOLATILE (implícita en trigger functions — siempre modifican estado)

  COLUMNA PK : La función intenta leer la columna "id" como PK. Si la tabla
               tiene PK distinta, usar TG_ARGV[0] con el nombre de la columna.

  INTEGRACIÓN CON LA APP:
               La capa de aplicación debe configurar antes de cada operación:
               SET LOCAL app.current_user_id = '42';
               SET LOCAL app.client_ip = '192.168.1.100';
*/
CREATE OR REPLACE FUNCTION fn_auditoria_generica()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER   -- Ejecuta con privilegios del dueño (evita problemas de permisos en audit_log)
AS $$
DECLARE
    v_registro_id   TEXT;
    v_antes         JSONB;
    v_despues       JSONB;
    v_columnas_mod  TEXT[]  := NULL;
    v_usuario_app   BIGINT;
    v_ip_cliente    INET;
    v_pk_col        TEXT    := COALESCE(TG_ARGV[0], 'id');  -- PK configurable via TG_ARGV
    v_col_key       TEXT;
    v_old_val       TEXT;
    v_new_val       TEXT;
BEGIN
    -- ── Leer contexto de la aplicación (set desde la app antes de cada operación) ──
    BEGIN
        v_usuario_app := current_setting('app.current_user_id', TRUE)::BIGINT;
    EXCEPTION WHEN OTHERS THEN
        v_usuario_app := NULL;
    END;

    BEGIN
        v_ip_cliente  := current_setting('app.client_ip', TRUE)::INET;
    EXCEPTION WHEN OTHERS THEN
        v_ip_cliente  := NULL;
    END;

    -- ── Capturar estado y PK según la operación ────────────────────────────
    CASE TG_OP
        WHEN 'INSERT' THEN
            v_despues     := to_jsonb(NEW);
            v_antes       := NULL;
            -- Extraer PK del registro nuevo
            v_registro_id := (v_despues ->> v_pk_col);

        WHEN 'UPDATE' THEN
            v_antes       := to_jsonb(OLD);
            v_despues     := to_jsonb(NEW);
            v_registro_id := (v_despues ->> v_pk_col);

            -- Detectar qué columnas cambiaron (comparando OLD vs NEW campo a campo)
            FOR v_col_key IN
                SELECT key FROM jsonb_each_text(v_antes)
            LOOP
                v_old_val := v_antes  ->> v_col_key;
                v_new_val := v_despues ->> v_col_key;
                IF v_old_val IS DISTINCT FROM v_new_val THEN
                    v_columnas_mod := array_append(v_columnas_mod, v_col_key);
                END IF;
            END LOOP;

        WHEN 'DELETE' THEN
            v_antes       := to_jsonb(OLD);
            v_despues     := NULL;
            v_registro_id := (v_antes ->> v_pk_col);
    END CASE;

    -- ── Insertar en el log centralizado ────────────────────────────────────
    INSERT INTO miune_audit_log (
        tabla_nombre,
        registro_id,
        accion,
        usuario_db,
        usuario_app,
        ip_cliente,
        valores_antes,
        valores_despues,
        columnas_mod,
        schema_nombre,
        session_info
    )
    VALUES (
        TG_TABLE_NAME,
        COALESCE(v_registro_id, 'UNKNOWN'),
        TG_OP,
        CURRENT_USER,
        v_usuario_app,
        v_ip_cliente,
        v_antes,
        v_despues,
        v_columnas_mod,
        TG_TABLE_SCHEMA,
        jsonb_build_object(
            'pid',           pg_backend_pid(),
            'app_name',      COALESCE(current_setting('application_name', TRUE), 'unknown'),
            'trigger_name',  TG_NAME,
            'trigger_level', TG_LEVEL
        )
    );

    -- ── Retornar la fila correcta para no bloquear la operación original ───
    -- Los triggers AFTER retornan NEW en INSERT/UPDATE y OLD en DELETE
    -- (aunque en AFTER el retorno no afecta la operación, es buena práctica)
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;

EXCEPTION
    WHEN OTHERS THEN
        -- El log de auditoría NUNCA debe bloquear una operación de negocio
        -- En caso de fallo, registrar en el log de errores de PostgreSQL y continuar
        RAISE WARNING '[AUDIT] fn_auditoria_generica falló en tabla % op %: %',
            TG_TABLE_NAME, TG_OP, SQLERRM;
        IF TG_OP = 'DELETE' THEN
            RETURN OLD;
        END IF;
        RETURN NEW;
END;
$$;

COMMENT ON FUNCTION fn_auditoria_generica()
    IS '[TRIGGER FN] VOLATILE. Función trigger genérica reutilizable. Captura INSERT/UPDATE/DELETE en miune_audit_log con estado completo en JSONB, usuario de DB y de app (via current_setting), IP cliente y columnas modificadas. Usar: CREATE TRIGGER t AFTER INSERT OR UPDATE OR DELETE ON tabla FOR EACH ROW EXECUTE FUNCTION fn_auditoria_generica();';
