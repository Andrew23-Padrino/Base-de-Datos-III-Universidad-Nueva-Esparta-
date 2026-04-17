#!/usr/bin/env bash
# ============================================================
#  bash/backup_manager.sh
#  Gestor de Backups Automatizados — Lab 9 Fase 3
#  Orquesta backups diarios y semanales con logging en DB
#
#  Uso:
#    ./backup_manager.sh daily          # Backup diario
#    ./backup_manager.sh weekly         # Backup semanal
#    ./backup_manager.sh schema_only    # Solo schema (sin datos)
#    ./backup_manager.sh verify <file>  # Verificar integridad
#    ./backup_manager.sh cleanup        # Eliminar expirados
#    ./backup_manager.sh status         # Ver estado reciente
#
#  Prerrequisitos:
#    - pg_dump instalado y en PATH
#    - .env con PG_* variables configuradas
#    - sql/02_backup_log_schema.sql ejecutado en la BD
# ============================================================
set -euo pipefail
IFS=$'\n\t'

# ─────────────────────────────────────────────────────────────
# CARGAR CONFIGURACIÓN
# ─────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

# Cargar .env si existe
ENV_FILE="${ROOT_DIR}/.env"
if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck disable=SC2046
    export $(grep -v '^#' "${ENV_FILE}" | grep -v '^$' | xargs)
fi

# Variables con defaults
PG_HOST="${PG_HOST:-localhost}"
PG_PORT="${PG_PORT:-5432}"
PG_DB="${PG_DB:-shopdb}"
PG_USER="${PG_USER:-pgadmin}"
PGPASSWORD="${PG_PASSWORD:-pgSecret123!}"
export PGPASSWORD

BACKUP_BASE_DIR="${BACKUP_BASE_DIR:-${ROOT_DIR}/backups}"
LOG_DIR="${LOG_DIR:-${ROOT_DIR}/logs}"
SCRIPT_VERSION="1.0.0"
TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
DATE_ONLY=$(date '+%Y-%m-%d')

# Colores para output
RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m';  NC='\033[0m'

# ─────────────────────────────────────────────────────────────
# FUNCIONES DE UTILIDAD
# ─────────────────────────────────────────────────────────────
log()   { echo -e "${GREEN}[$(date '+%H:%M:%S')] $*${NC}"; }
warn()  { echo -e "${YELLOW}[$(date '+%H:%M:%S')] ⚠ $*${NC}" >&2; }
error() { echo -e "${RED}[$(date '+%H:%M:%S')] ❌ $*${NC}" >&2; }
info()  { echo -e "${CYAN}[$(date '+%H:%M:%S')] ℹ $*${NC}"; }

# Ejecutar SQL en PostgreSQL
run_sql() {
    local sql="$1"
    psql -h "${PG_HOST}" -p "${PG_PORT}" -U "${PG_USER}" \
         -d "${PG_DB}" -t -c "${sql}" 2>/dev/null
}

# Registrar inicio en la base de datos
db_begin_backup() {
    local btype="$1" method="$2" out_path="$3" triggered="$4"
    run_sql "SELECT backups.fn_begin_backup(
        '${btype}', '${method}', '${PG_DB}', '${out_path}', '${triggered}'
    );" | tr -d '[:space:]'
}

# Registrar fin en la base de datos
db_end_backup() {
    local backup_id="$1" status="$2" fname="$3"
    local fsize="${4:-0}" md5="${5:-}" sha="${6:-}" errmsg="${7:-}"
    run_sql "CALL backups.sp_end_backup(
        '${backup_id}'::uuid,
        '${status}',
        '${fname}',
        ${fsize},
        NULLIF('${md5}',''),
        NULLIF('${sha}',''),
        NULLIF('${errmsg}','')
    );" > /dev/null 2>&1 || warn "No se pudo actualizar el log de DB"
}

# Calcular checksums (MD5 y SHA-256)
compute_checksums() {
    local file="$1"
    local md5 sha
    if command -v md5sum &>/dev/null; then
        md5=$(md5sum "${file}" | awk '{print $1}')
    elif command -v md5 &>/dev/null; then
        md5=$(md5 -q "${file}")
    else
        md5="unavailable"
    fi

    if command -v sha256sum &>/dev/null; then
        sha=$(sha256sum "${file}" | awk '{print $1}')
    elif command -v shasum &>/dev/null; then
        sha=$(shasum -a 256 "${file}" | awk '{print $1}')
    else
        sha="unavailable"
    fi

    echo "${md5} ${sha}"
}

# Verificar integridad restaurando en modo "check"
verify_backup() {
    local file="$1"
    if [[ ! -f "${file}" ]]; then
        error "Archivo no encontrado: ${file}"
        return 1
    fi

    info "Verificando integridad: ${file}"
    local size
    size=$(stat -c%s "${file}" 2>/dev/null || stat -f%z "${file}")
    info "  Tamaño: $(numfmt --to=iec-i --suffix=B ${size} 2>/dev/null || echo "${size} bytes")"

    if pg_restore --list "${file}" > /dev/null 2>&1; then
        log "  ✅ Archivo válido (pg_restore --list OK)"
        return 0
    else
        # Para archivos gzip (schema_only en SQL plain)
        if gzip -t "${file}" 2>/dev/null; then
            log "  ✅ Compresión gzip válida"
            return 0
        else
            error "  ❌ Archivo corrupto o formato inválido"
            return 1
        fi
    fi
}

# ─────────────────────────────────────────────────────────────
# BACKUP DIARIO — pg_dump formato custom (más compacto)
# Retención: 7 días | Incluye datos
# ─────────────────────────────────────────────────────────────
do_daily_backup() {
    local backup_dir="${BACKUP_BASE_DIR}/daily"
    local fname="${PG_DB}_daily_${TIMESTAMP}.dump"
    local fpath="${backup_dir}/${fname}"
    local log_file="${LOG_DIR}/backup_daily_${TIMESTAMP}.log"

    mkdir -p "${backup_dir}" "${LOG_DIR}"

    echo -e "\n${BLUE}══════════════════════════════════════════${NC}"
    log "BACKUP DIARIO — $(date)"
    log "Base de datos: ${PG_DB}@${PG_HOST}:${PG_PORT}"
    log "Destino: ${fpath}"
    echo -e "${BLUE}══════════════════════════════════════════${NC}"

    # Registrar inicio en DB
    local backup_id
    backup_id=$(db_begin_backup "daily" "pg_dump" "${fpath}" "cron_daily")
    info "Backup ID: ${backup_id}"

    {
        echo "[$(date)] Iniciando backup diario"
        echo "DB: ${PG_DB} | Host: ${PG_HOST} | Timestamp: ${TIMESTAMP}"
    } >> "${log_file}"

    # Ejecutar pg_dump
    local start_ts
    start_ts=$(date +%s)

    if pg_dump \
        -h "${PG_HOST}" \
        -p "${PG_PORT}" \
        -U "${PG_USER}" \
        -d "${PG_DB}" \
        --format=custom \
        --compress=6 \
        --no-password \
        --verbose \
        --exclude-schema=pg_catalog \
        --exclude-schema=information_schema \
        --file="${fpath}" \
        >> "${log_file}" 2>&1; then

        local end_ts duration file_size
        end_ts=$(date +%s)
        duration=$((end_ts - start_ts))
        file_size=$(stat -c%s "${fpath}" 2>/dev/null || stat -f%z "${fpath}")

        # Calcular checksums
        local checksums md5 sha
        checksums=$(compute_checksums "${fpath}")
        md5=$(echo "${checksums}" | awk '{print $1}')
        sha=$(echo "${checksums}" | awk '{print $2}')

        log "✅ Backup diario completado"
        log "   Duración:  ${duration}s"
        log "   Tamaño:    $(numfmt --to=iec-i --suffix=B ${file_size} 2>/dev/null || echo "${file_size}B")"
        log "   MD5:       ${md5}"
        log "   SHA-256:   ${sha:0:16}..."

        {
            echo "[$(date)] ✅ ÉXITO"
            echo "Duración: ${duration}s | Tamaño: ${file_size} | MD5: ${md5}"
        } >> "${log_file}"

        db_end_backup "${backup_id}" "success" "${fname}" \
                      "${file_size}" "${md5}" "${sha}"

        # Limpiar backups diarios expirados (> 7 días)
        find "${backup_dir}" -name "*.dump" -mtime +7 -exec rm -f {} \;
        info "Limpieza de backups > 7 días aplicada"

    else
        local err_msg="pg_dump falló — ver log: ${log_file}"
        error "${err_msg}"
        echo "[$(date)] ❌ ERROR: ${err_msg}" >> "${log_file}"
        db_end_backup "${backup_id}" "error" "" "0" "" "" "${err_msg}"
        return 1
    fi

    echo -e "${BLUE}══════════════════════════════════════════${NC}\n"
}

# ─────────────────────────────────────────────────────────────
# BACKUP SEMANAL — pg_dump split por schema + datos separados
# Retención: 30 días | Mayor compresión
# ─────────────────────────────────────────────────────────────
do_weekly_backup() {
    local backup_dir="${BACKUP_BASE_DIR}/weekly"
    local week_dir="${backup_dir}/${DATE_ONLY}"
    local log_file="${LOG_DIR}/backup_weekly_${TIMESTAMP}.log"

    mkdir -p "${week_dir}" "${LOG_DIR}"

    echo -e "\n${BLUE}══════════════════════════════════════════${NC}"
    log "BACKUP SEMANAL — $(date)"
    log "Directorio: ${week_dir}"
    echo -e "${BLUE}══════════════════════════════════════════${NC}"

    local backup_id
    backup_id=$(db_begin_backup "weekly" "pg_dump" "${week_dir}" "cron_weekly")

    local total_size=0
    local start_ts
    start_ts=$(date +%s)

    {
        echo "[$(date)] Backup semanal iniciado"
        echo "Semana: $(date '+%Y-W%V') | Directorio: ${week_dir}"
    } >> "${log_file}"

    # ── Parte 1: Schema completo (sin datos) ──────────────────
    local schema_file="${week_dir}/${PG_DB}_schema_${TIMESTAMP}.sql.gz"
    info "Exportando schema..."
    if pg_dump \
        -h "${PG_HOST}" -p "${PG_PORT}" -U "${PG_USER}" -d "${PG_DB}" \
        --schema-only --no-password \
        | gzip -9 > "${schema_file}" 2>> "${log_file}"; then
        sz=$(stat -c%s "${schema_file}" 2>/dev/null || stat -f%z "${schema_file}")
        total_size=$((total_size + sz))
        log "  ✓ Schema: $(numfmt --to=iec-i --suffix=B ${sz} 2>/dev/null || echo "${sz}B")"
    else
        warn "  ⚠ Schema export falló — continuando"
    fi

    # ── Parte 2: Datos por tabla (formato directory para paralelismo) ──
    local data_dir="${week_dir}/data"
    mkdir -p "${data_dir}"
    info "Exportando datos (formato directory)..."
    if pg_dump \
        -h "${PG_HOST}" -p "${PG_PORT}" -U "${PG_USER}" -d "${PG_DB}" \
        --format=directory \
        --compress=9 \
        --jobs=2 \
        --no-password \
        --exclude-schema=cdc \
        --exclude-schema=etl \
        --file="${data_dir}" \
        >> "${log_file}" 2>&1; then
        data_sz=$(du -sb "${data_dir}" 2>/dev/null | awk '{print $1}' || echo 0)
        total_size=$((total_size + data_sz))
        log "  ✓ Datos: $(numfmt --to=iec-i --suffix=B ${data_sz} 2>/dev/null || echo "${data_sz}B")"
    else
        warn "  ⚠ Data export falló"
    fi

    # ── Parte 3: Globals (roles, tablespaces) ─────────────────
    local globals_file="${week_dir}/${PG_DB}_globals_${TIMESTAMP}.sql.gz"
    info "Exportando globals..."
    if pg_dumpall \
        -h "${PG_HOST}" -p "${PG_PORT}" -U "${PG_USER}" \
        --globals-only --no-password \
        | gzip -9 > "${globals_file}" 2>> "${log_file}"; then
        log "  ✓ Globals exportados"
    fi

    # Crear manifiesto del backup semanal
    cat > "${week_dir}/MANIFEST.json" << EOF
{
  "backup_type":   "weekly",
  "database":      "${PG_DB}",
  "host":          "${PG_HOST}",
  "timestamp":     "${TIMESTAMP}",
  "date":          "${DATE_ONLY}",
  "week":          "$(date '+%Y-W%V')",
  "files": {
    "schema":  "${schema_file##*/}",
    "data_dir": "data/",
    "globals":  "${globals_file##*/}"
  },
  "total_size_bytes": ${total_size},
  "pg_version": "$(pg_dump --version | head -1)"
}
EOF

    local end_ts duration
    end_ts=$(date +%s)
    duration=$((end_ts - start_ts))

    log "✅ Backup semanal completado"
    log "   Duración: ${duration}s | Tamaño total: $(numfmt --to=iec-i --suffix=B ${total_size} 2>/dev/null || echo "${total_size}B")"

    {
        echo "[$(date)] ✅ ÉXITO | Duración: ${duration}s | Tamaño: ${total_size}"
    } >> "${log_file}"

    db_end_backup "${backup_id}" "success" "${DATE_ONLY}" \
                  "${total_size}" "" ""

    # Limpiar semanales > 30 días
    find "${backup_dir}" -maxdepth 1 -type d -mtime +30 -exec rm -rf {} \;
    info "Limpieza de backups semanales > 30 días aplicada"
}

# ─────────────────────────────────────────────────────────────
# BACKUP SCHEMA ONLY (para control de versiones del DDL)
# ─────────────────────────────────────────────────────────────
do_schema_backup() {
    local backup_dir="${BACKUP_BASE_DIR}/schema"
    local fname="${PG_DB}_schema_${TIMESTAMP}.sql.gz"
    local fpath="${backup_dir}/${fname}"

    mkdir -p "${backup_dir}"

    local backup_id
    backup_id=$(db_begin_backup "schema_only" "pg_dump" "${fpath}" "manual")

    info "Exportando schema DDL → ${fpath}"

    if pg_dump \
        -h "${PG_HOST}" -p "${PG_PORT}" -U "${PG_USER}" -d "${PG_DB}" \
        --schema-only --no-acl --no-owner \
        | gzip -9 > "${fpath}" 2>/dev/null; then

        local sz
        sz=$(stat -c%s "${fpath}" 2>/dev/null || stat -f%z "${fpath}")
        log "✅ Schema backup: ${fname} ($(numfmt --to=iec-i --suffix=B ${sz} 2>/dev/null || echo "${sz}B"))"
        db_end_backup "${backup_id}" "success" "${fname}" "${sz}"
    else
        db_end_backup "${backup_id}" "error" "" "0" "" "" "pg_dump schema failed"
        return 1
    fi
}

# ─────────────────────────────────────────────────────────────
# ESTADO DEL SISTEMA DE BACKUPS
# ─────────────────────────────────────────────────────────────
do_status() {
    echo -e "\n${BLUE}══════ ESTADO DE BACKUPS ══════${NC}"
    run_sql "
        SELECT
            backup_type,
            status,
            TO_CHAR(started_at, 'YYYY-MM-DD HH24:MI') AS started,
            duration_sec || 's' AS duration,
            pg_size_pretty(file_size_bytes) AS size,
            expires_at
        FROM backups.backup_history
        ORDER BY started_at DESC
        LIMIT 10;
    " 2>/dev/null || warn "No se puede conectar a la BD"
    echo ""

    # Espacio en disco
    echo -e "${BLUE}══════ ESPACIO EN DISCO ══════${NC}"
    if [[ -d "${BACKUP_BASE_DIR}" ]]; then
        du -sh "${BACKUP_BASE_DIR}"/*/ 2>/dev/null || info "Directorio vacío"
    fi
}

# ─────────────────────────────────────────────────────────────
# PUNTO DE ENTRADA
# ─────────────────────────────────────────────────────────────
ACTION="${1:-daily}"

case "${ACTION}" in
    daily)
        do_daily_backup
        ;;
    weekly)
        do_weekly_backup
        ;;
    schema_only)
        do_schema_backup
        ;;
    verify)
        if [[ -z "${2:-}" ]]; then
            error "Uso: $0 verify <archivo>"
            exit 1
        fi
        verify_backup "${2}"
        ;;
    cleanup)
        info "Limpiando backups expirados..."
        run_sql "CALL backups.sp_purge_expired(FALSE);"
        find "${BACKUP_BASE_DIR}/daily"  -name "*.dump" -mtime +7  -delete 2>/dev/null || true
        find "${BACKUP_BASE_DIR}/weekly" -maxdepth 1 -type d -mtime +30 -exec rm -rf {} \; 2>/dev/null || true
        log "Limpieza completada"
        ;;
    status)
        do_status
        ;;
    all)
        do_schema_backup
        do_daily_backup
        ;;
    *)
        error "Acción desconocida: ${ACTION}"
        echo "Uso: $0 {daily|weekly|schema_only|verify <file>|cleanup|status|all}"
        exit 1
        ;;
esac
