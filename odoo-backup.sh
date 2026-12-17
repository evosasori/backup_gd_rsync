#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/backup.env"
DB_ONLY=false
DRY_RUN=false
CLI_MODE=""
STAGING_DIR=""

usage() {
    cat <<'EOF'
Penggunaan: odoo-backup.sh [OPSI]

Backup database PostgreSQL & filestore Odoo (Docker Compose) ke Google Drive via rclone.

Opsi:
  --now             Jalankan backup penuh sesuai BACKUP_MODE di config (default)
  --db-only         Backup database PostgreSQL saja (tanpa filestore)
  --mode <MODE>     Override BACKUP_MODE dari config:
                      A / full_zip             : 1 file .zip (db.dump + filestore)
                      B / full_folder          : 1 folder/tanggal (db.dump + filestore.tar.gz)
                      C / sql_latest_filestore : SQL harian + 1 folder filestore append-only
                      D / sql_inc_archive      : SQL harian + filestore incremental .tar.gz
                      E / restic               : Enkripsi AES-256 + incremental via restic
  --dry-run         Simulasi upload/hapus ke Google Drive tanpa mengubah data remote
  --config <file>   Gunakan file konfigurasi env tertentu (default: ./backup.env)
  -h, --help        Tampilkan bantuan ini

Contoh:
  ./odoo-backup.sh --now
  ./odoo-backup.sh --now --mode D --config backup.local.env
  ./odoo-backup.sh --db-only
  ./odoo-backup.sh --dry-run --config /etc/odoo/backup.env
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --now)
            shift
            ;;
        --db-only)
            DB_ONLY=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --mode)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Error: --mode membutuhkan nilai (A/B/C/D/E atau nama mode)." >&2
                exit 1
            fi
            CLI_MODE="$2"
            shift 2
            ;;
        --config)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Error: --config membutuhkan path file." >&2
                exit 1
            fi
            CONFIG_FILE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Opsi tidak dikenal: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "Error: File konfigurasi tidak ditemukan: $CONFIG_FILE" >&2
    echo "Salin example.env ke backup.env lalu sesuaikan isinya." >&2
    exit 1
fi

# shellcheck source=/dev/null
source "$CONFIG_FILE"

DB_CONTAINER="${DB_CONTAINER:-db}"
DB_USER="${DB_USER:-odoo}"
DB_NAME="${DB_NAME:?DB_NAME wajib diisi di $CONFIG_FILE}"
ODOO_CONTAINER="${ODOO_CONTAINER:-odoo18-simrs}"
FILESTORE_MODE="${FILESTORE_MODE:-host_path}"
FILESTORE_PATH="${FILESTORE_PATH:-}"
BACKUP_MODE="${CLI_MODE:-${BACKUP_MODE:-A}}"
INC_BASE_CYCLE_DAYS="${INC_BASE_CYCLE_DAYS:-7}"
RESTIC_PASSWORD="${RESTIC_PASSWORD:-}"
RCLONE_REMOTE="${RCLONE_REMOTE:?RCLONE_REMOTE wajib diisi di $CONFIG_FILE}"
RETENTION_DAYS="${RETENTION_DAYS:-5}"
DRIVE_PERMANENT_DELETE="${DRIVE_PERMANENT_DELETE:-true}"
LOCAL_RETENTION_DAYS="${LOCAL_RETENTION_DAYS:-2}"

if [[ "${DRIVE_PERMANENT_DELETE,,}" == "true" ]]; then
    export RCLONE_DRIVE_USE_TRASH=false
    DELETE_MODE_LABEL="permanen"
else
    export RCLONE_DRIVE_USE_TRASH=true
    DELETE_MODE_LABEL="via Trash"
fi
LOCAL_BACKUP_DIR="${LOCAL_BACKUP_DIR:-/var/backups/odoo}"
LOG_FILE="${LOG_FILE:-/var/log/odoo-backup.log}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"

normalize_mode() {
    local raw="${1,,}"
    case "$raw" in
        a|full_zip)             echo "full_zip" ;;
        b|full_folder)          echo "full_folder" ;;
        c|sql_latest_filestore) echo "sql_latest_filestore" ;;
        d|sql_inc_archive)      echo "sql_inc_archive" ;;
        e|restic)               echo "restic" ;;
        *)
            echo "Error: BACKUP_MODE tidak valid: '$1'. Gunakan A/B/C/D/E." >&2
            exit 1
            ;;
    esac
}

MODE="$(normalize_mode "$BACKUP_MODE")"

mkdir -p "$LOCAL_BACKUP_DIR" "$(dirname "$LOG_FILE")"

log() {
    local level="$1"
    shift
    local msg
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*"
    echo "$msg" | tee -a "$LOG_FILE"
}

send_telegram() {
    local text="$1"
    if [[ -n "$TELEGRAM_BOT_TOKEN" && -n "$TELEGRAM_CHAT_ID" ]]; then
        curl -fsS -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
            -d "chat_id=${TELEGRAM_CHAT_ID}" \
            --data-urlencode "text=${text}" >/dev/null 2>&1 || true
    fi
}

cleanup_on_exit() {
    if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
        rm -rf "$STAGING_DIR"
    fi
}

cleanup_partial() {
    local line_no="${1:-unknown}"
    local exit_code="${2:-1}"
    log "ERROR" "Backup gagal pada baris ${line_no} (exit code: ${exit_code})."
    send_telegram "❌ Backup Odoo [${DB_NAME}] mode '${MODE}' GAGAL pada $(uname -n) (baris ${line_no}, exit ${exit_code}). Cek log: ${LOG_FILE}"
}

trap cleanup_on_exit EXIT
trap 'cleanup_partial "${LINENO}" "$?"' ERR

LOCK_FILE="/tmp/odoo-backup-${DB_NAME}.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log "WARN" "Proses backup lain untuk ${DB_NAME} masih berjalan (${LOCK_FILE}). Keluar."
    exit 1
fi

TIMESTAMP="$(date '+%Y-%m-%d_%H-%M-%S')"
DUMP_FILE="${LOCAL_BACKUP_DIR}/db_${DB_NAME}_${TIMESTAMP}.dump"
RCLONE_FLAGS=(--transfers 2 --retries 3)
if [[ "$DRY_RUN" == true ]]; then
    RCLONE_FLAGS+=(--dry-run)
    log "INFO" "Mode DRY-RUN aktif: tidak ada file yang akan di-upload atau dihapus di Google Drive."
fi

# --- Pre-flight Checks ---
for cmd in docker rclone; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log "ERROR" "Perintah '$cmd' tidak ditemukan."
        exit 1
    fi
done

if [[ "$(docker inspect -f '{{.State.Running}}' "$DB_CONTAINER" 2>/dev/null || echo false)" != "true" ]]; then
    log "ERROR" "Container database '${DB_CONTAINER}' tidak berjalan."
    exit 1
fi

REMOTE_NAME="${RCLONE_REMOTE%%:*}:"
if ! rclone listremotes | grep -qxF "$REMOTE_NAME"; then
    log "ERROR" "Remote rclone '${REMOTE_NAME}' belum dikonfigurasi. Jalankan 'rclone config'."
    exit 1
fi

validate_filestore_source() {
    if [[ -z "$FILESTORE_PATH" ]]; then
        log "ERROR" "FILESTORE_PATH wajib diisi di $CONFIG_FILE."
        exit 1
    fi
    if [[ "$FILESTORE_MODE" == "host_path" ]]; then
        if [[ ! -d "${FILESTORE_PATH%/}/${DB_NAME}" ]]; then
            log "ERROR" "Direktori filestore tidak ditemukan di host: ${FILESTORE_PATH%/}/${DB_NAME}"
            exit 1
        fi
    elif [[ "$FILESTORE_MODE" == "docker_exec" ]]; then
        if [[ "$(docker inspect -f '{{.State.Running}}' "$ODOO_CONTAINER" 2>/dev/null || echo false)" != "true" ]]; then
            log "ERROR" "Container Odoo '${ODOO_CONTAINER}' tidak berjalan."
            exit 1
        fi
    else
        log "ERROR" "FILESTORE_MODE tidak valid: ${FILESTORE_MODE} (gunakan 'host_path' atau 'docker_exec')."
        exit 1
    fi
}

require_host_path_mode() {
    if [[ "$FILESTORE_MODE" != "host_path" ]]; then
        log "ERROR" "Mode '${MODE}' membutuhkan FILESTORE_MODE='host_path'. Gunakan mode A atau B jika memakai docker_exec."
        exit 1
    fi
}

create_filestore_targz() {
    local target_archive="$1"
    if [[ "$FILESTORE_MODE" == "host_path" ]]; then
        log "INFO" "Mengarsipkan filestore host ke '${target_archive}'..."
        tar -czf "$target_archive" -C "${FILESTORE_PATH%/}" "$DB_NAME"
    else
        log "INFO" "Mengarsipkan filestore dari container '${ODOO_CONTAINER}' ke '${target_archive}'..."
        docker exec "$ODOO_CONTAINER" tar -czf - -C "${FILESTORE_PATH%/}" "$DB_NAME" > "$target_archive"
    fi
    if [[ ! -s "$target_archive" ]]; then
        log "ERROR" "Arsip filestore kosong: ${target_archive}"
        exit 1
    fi
}

create_full_zip() {
    local zip_path="$1"
    local src_fs=""
    STAGING_DIR="$(mktemp -d "${LOCAL_BACKUP_DIR}/.staging_${DB_NAME}_XXXXXX")"

    if [[ "$FILESTORE_MODE" == "host_path" ]]; then
        src_fs="${FILESTORE_PATH%/}/${DB_NAME}"
    else
        mkdir -p "${STAGING_DIR}/filestore"
        log "INFO" "Menyalin filestore dari container '${ODOO_CONTAINER}' ke staging..."
        docker exec "$ODOO_CONTAINER" tar -cf - -C "${FILESTORE_PATH%/}" "$DB_NAME" | tar -xf - -C "${STAGING_DIR}/filestore"
        src_fs="${STAGING_DIR}/filestore/${DB_NAME}"
    fi

    if command -v zip >/dev/null 2>&1; then
        ln -sf "$DUMP_FILE" "${STAGING_DIR}/$(basename "$DUMP_FILE")"
        if [[ "$FILESTORE_MODE" == "host_path" ]]; then
            mkdir -p "${STAGING_DIR}/filestore"
            ln -s "$src_fs" "${STAGING_DIR}/filestore/${DB_NAME}"
        fi
        (cd "$STAGING_DIR" && zip -q -r -1 "$zip_path" .)
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$zip_path" "$DUMP_FILE" "$src_fs" "$DB_NAME" <<'PYEOF'
import os
import sys
import zipfile

zip_path, dump_file, src_fs, db_name = sys.argv[1:5]
with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1, allowZip64=True) as zf:
    zf.write(dump_file, arcname=os.path.basename(dump_file))
    for root, dirs, files in os.walk(src_fs):
        rel_root = os.path.relpath(root, src_fs)
        for fname in files:
            fpath = os.path.join(root, fname)
            rel_path = fname if rel_root == "." else os.path.join(rel_root, fname)
            zf.write(fpath, arcname=os.path.join("filestore", db_name, rel_path))
PYEOF
    else
        log "ERROR" "Perintah 'zip' maupun 'python3' tidak tersedia untuk membuat arsip ZIP."
        exit 1
    fi

    if [[ ! -s "$zip_path" ]]; then
        log "ERROR" "File ZIP kosong: ${zip_path}"
        exit 1
    fi
}

apply_rclone_retention() {
    local remote_subpath="$1"
    local age_days="$2"
    if [[ "$DRY_RUN" == true ]]; then
        log "INFO" "[DRY-RUN] Simulasi retensi Google Drive (${DELETE_MODE_LABEL}) di '${remote_subpath}' (>${age_days}d)..."
        rclone delete "$remote_subpath" --min-age "${age_days}d" --dry-run || true
    else
        log "INFO" "Menerapkan retensi Google Drive (${age_days} hari, ${DELETE_MODE_LABEL}) di '${remote_subpath}'..."
        rclone delete "$remote_subpath" --min-age "${age_days}d"
        rclone rmdirs "$remote_subpath" --leave-root >/dev/null 2>&1 || true
    fi
}

upload_db_dump_with_retention() {
    log "INFO" "Mengupload dump DB ke ${RCLONE_REMOTE}/db/..."
    rclone copy "$DUMP_FILE" "${RCLONE_REMOTE}/db/" "${RCLONE_FLAGS[@]}"
    apply_rclone_retention "${RCLONE_REMOTE}/db/" "$RETENTION_DAYS"
}

if [[ "$DB_ONLY" == false ]]; then
    validate_filestore_source
fi

log "INFO" "Memulai backup Odoo DB '${DB_NAME}' (mode: $( [[ "$DB_ONLY" == true ]] && echo 'db-only' || echo "$MODE" ))..."

# --- 1. Dump PostgreSQL ---
log "INFO" "Menjalankan pg_dump dari container '${DB_CONTAINER}' ke '${DUMP_FILE}'..."
docker exec "$DB_CONTAINER" pg_dump -U "$DB_USER" -Fc --no-owner "$DB_NAME" > "$DUMP_FILE"

if [[ ! -s "$DUMP_FILE" ]]; then
    log "ERROR" "File dump kosong: ${DUMP_FILE}"
    exit 1
fi

log "INFO" "Memverifikasi integritas header dump via pg_restore --list..."
docker exec -i "$DB_CONTAINER" pg_restore --list < "$DUMP_FILE" >/dev/null

DUMP_SIZE="$(du -h "$DUMP_FILE" | cut -f1)"
log "INFO" "Dump database valid (${DUMP_SIZE})."

# --- 2. Jalankan Backup Sesuai Mode ---
if [[ "$DB_ONLY" == true ]]; then
    upload_db_dump_with_retention
else
    case "$MODE" in
        full_zip)
            ZIP_FILE="${LOCAL_BACKUP_DIR}/odoo_${DB_NAME}_${TIMESTAMP}.zip"
            log "INFO" "Membuat paket full backup ZIP ke '${ZIP_FILE}'..."
            create_full_zip "$ZIP_FILE"
            ZIP_SIZE="$(du -h "$ZIP_FILE" | cut -f1)"
            log "INFO" "Arsip ZIP selesai (${ZIP_SIZE}). Mengupload ke ${RCLONE_REMOTE}/full-zip/..."
            rclone copy "$ZIP_FILE" "${RCLONE_REMOTE}/full-zip/" "${RCLONE_FLAGS[@]}"
            apply_rclone_retention "${RCLONE_REMOTE}/full-zip/" "$RETENTION_DAYS"
            ;;

        full_folder)
            ARCHIVE_FILE="${LOCAL_BACKUP_DIR}/filestore_${DB_NAME}_${TIMESTAMP}.tar.gz"
            create_filestore_targz "$ARCHIVE_FILE"
            ARCHIVE_SIZE="$(du -h "$ARCHIVE_FILE" | cut -f1)"
            TARGET_SNAP="${RCLONE_REMOTE}/snapshots/${TIMESTAMP}"
            log "INFO" "Mengupload DB (${DUMP_SIZE}) + filestore (${ARCHIVE_SIZE}) ke '${TARGET_SNAP}/'..."
            rclone copy "$DUMP_FILE" "${TARGET_SNAP}/" "${RCLONE_FLAGS[@]}"
            rclone copy "$ARCHIVE_FILE" "${TARGET_SNAP}/" "${RCLONE_FLAGS[@]}"
            apply_rclone_retention "${RCLONE_REMOTE}/snapshots/" "$RETENTION_DAYS"
            ;;

        sql_latest_filestore)
            require_host_path_mode
            upload_db_dump_with_retention
            SRC_FILESTORE="${FILESTORE_PATH%/}/${DB_NAME}"
            log "INFO" "Menyalin file filestore baru/berubah (append-only) '${SRC_FILESTORE}' -> '${RCLONE_REMOTE}/filestore-latest/${DB_NAME}'..."
            rclone copy "$SRC_FILESTORE" "${RCLONE_REMOTE}/filestore-latest/${DB_NAME}" "${RCLONE_FLAGS[@]}"
            ;;

        sql_inc_archive)
            require_host_path_mode
            upload_db_dump_with_retention
            STATE_DIR="${LOCAL_BACKUP_DIR}/state"
            mkdir -p "$STATE_DIR"
            SNAR_FILE="${STATE_DIR}/${DB_NAME}.snar"
            CYCLE_FILE="${STATE_DIR}/cycle_${DB_NAME}.id"

            NEED_NEW_BASE=false
            MIN_AGE_CHECK=$(( INC_BASE_CYCLE_DAYS > 0 ? INC_BASE_CYCLE_DAYS - 1 : 0 ))
            if [[ ! -f "$SNAR_FILE" || ! -f "$CYCLE_FILE" ]]; then
                NEED_NEW_BASE=true
            elif [[ -n "$(find "$CYCLE_FILE" -mtime +"$MIN_AGE_CHECK" 2>/dev/null || true)" ]]; then
                NEED_NEW_BASE=true
            fi

            WORK_SNAR="$SNAR_FILE"
            if [[ "$DRY_RUN" == true ]]; then
                STAGING_DIR="$(mktemp -d "${LOCAL_BACKUP_DIR}/.staging_inc_${DB_NAME}_XXXXXX")"
                WORK_SNAR="${STAGING_DIR}/${DB_NAME}.snar"
                if [[ -f "$SNAR_FILE" && "$NEED_NEW_BASE" == false ]]; then
                    cp -f "$SNAR_FILE" "$WORK_SNAR"
                fi
            fi

            if [[ "$NEED_NEW_BASE" == true ]]; then
                CYCLE_ID="$TIMESTAMP"
                if [[ "$DRY_RUN" == false ]]; then
                    rm -f "$SNAR_FILE"
                    printf '%s\n' "$CYCLE_ID" > "$CYCLE_FILE"
                fi
                ARCHIVE_FILE="${LOCAL_BACKUP_DIR}/filestore_${DB_NAME}_base_${TIMESTAMP}.tar.gz"
                log "INFO" "Membuat BASE incremental archive siklus '${CYCLE_ID}' ke '${ARCHIVE_FILE}'..."
            else
                CYCLE_ID="$(cat "$CYCLE_FILE")"
                ARCHIVE_FILE="${LOCAL_BACKUP_DIR}/filestore_${DB_NAME}_inc_${TIMESTAMP}.tar.gz"
                log "INFO" "Membuat DELTA incremental archive (siklus '${CYCLE_ID}') ke '${ARCHIVE_FILE}'..."
            fi

            tar --listed-incremental="$WORK_SNAR" -czf "$ARCHIVE_FILE" -C "${FILESTORE_PATH%/}" "$DB_NAME"
            ARCHIVE_SIZE="$(du -h "$ARCHIVE_FILE" | cut -f1)"
            TARGET_INC="${RCLONE_REMOTE}/filestore-inc/cycle_${CYCLE_ID}"
            log "INFO" "Arsip incremental selesai (${ARCHIVE_SIZE}). Mengupload ke '${TARGET_INC}/'..."
            rclone copy "$ARCHIVE_FILE" "${TARGET_INC}/" "${RCLONE_FLAGS[@]}"

            INC_RETENTION_DAYS=$(( RETENTION_DAYS + INC_BASE_CYCLE_DAYS ))
            apply_rclone_retention "${RCLONE_REMOTE}/filestore-inc/" "$INC_RETENTION_DAYS"
            ;;

        restic)
            require_host_path_mode
            if ! command -v restic >/dev/null 2>&1; then
                log "ERROR" "Perintah 'restic' belum terinstall di sistem."
                exit 1
            fi
            if [[ -z "$RESTIC_PASSWORD" ]]; then
                log "ERROR" "RESTIC_PASSWORD wajib diisi di $CONFIG_FILE untuk mode 'restic'."
                exit 1
            fi

            export RESTIC_REPOSITORY="rclone:${RCLONE_REMOTE}/restic-repo"
            export RESTIC_PASSWORD

            if ! restic snapshots >/dev/null 2>&1; then
                if [[ "$DRY_RUN" == true ]]; then
                    log "INFO" "[DRY-RUN] Repository restic belum ada; akan di-init pada eksekusi nyata."
                else
                    log "INFO" "Menginisialisasi repository restic baru di '${RESTIC_REPOSITORY}'..."
                    restic init
                fi
            fi

            SRC_FILESTORE="${FILESTORE_PATH%/}/${DB_NAME}"
            if [[ "$DRY_RUN" == true ]]; then
                log "INFO" "[DRY-RUN] Simulasi restic backup untuk '${DUMP_FILE}' dan '${SRC_FILESTORE}'..."
                if restic snapshots >/dev/null 2>&1; then
                    restic backup --dry-run "$DUMP_FILE" "$SRC_FILESTORE"
                fi
            else
                log "INFO" "Menjalankan restic backup terenkripsi ke '${RESTIC_REPOSITORY}'..."
                restic backup "$DUMP_FILE" "$SRC_FILESTORE"
                log "INFO" "Menerapkan retensi restic (--keep-daily ${RETENTION_DAYS}) + prune..."
                restic forget --keep-daily "$RETENTION_DAYS" --prune
            fi
            ;;
    esac
fi

# --- 3. Pembersihan Cache Backup Lokal ---
if [[ "$DRY_RUN" == false ]]; then
    log "INFO" "Membersihkan backup lokal lebih dari ${LOCAL_RETENTION_DAYS} hari di ${LOCAL_BACKUP_DIR}..."
    find "$LOCAL_BACKUP_DIR" -maxdepth 1 -type f \( -name "db_${DB_NAME}_*.dump" -o -name "filestore_${DB_NAME}_*.tar.gz" -o -name "odoo_${DB_NAME}_*.zip" \) -mtime +"$LOCAL_RETENTION_DAYS" -delete
fi

log "INFO" "Backup Odoo '${DB_NAME}' (mode: $( [[ "$DB_ONLY" == true ]] && echo 'db-only' || echo "$MODE" )) selesai dengan sukses."
if [[ "$DRY_RUN" == false ]]; then
    send_telegram "✅ Backup Odoo [${DB_NAME}] mode '${MODE}' pada $(uname -n) SELESAI (DB: ${DUMP_SIZE}, retensi Drive: ${RETENTION_DAYS} hari)."
fi
