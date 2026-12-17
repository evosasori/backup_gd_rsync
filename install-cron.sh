#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/backup.env"
BACKUP_SCRIPT="${SCRIPT_DIR}/odoo-backup.sh"
CRON_TAG="# odoo-gdrive-backup"
REMOVE_MODE=false

usage() {
    cat <<'EOF'
Penggunaan: install-cron.sh [OPSI]

Memasang atau menghapus jadwal cron otomatis untuk odoo-backup.sh.

Opsi:
  --config <file>   Gunakan file env tertentu (default: ./backup.env)
  --remove          Hapus cron job backup dari crontab
  -h, --help        Tampilkan bantuan ini
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Error: --config membutuhkan path file." >&2
                exit 1
            fi
            CONFIG_FILE="$2"
            shift 2
            ;;
        --remove)
            REMOVE_MODE=true
            shift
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

if ! command -v crontab >/dev/null 2>&1; then
    echo "Error: Perintah 'crontab' tidak ditemukan di sistem ini." >&2
    exit 1
fi

EXISTING_CRON="$(crontab -l 2>/dev/null || true)"
FILTERED_CRON="$(printf '%s\n' "$EXISTING_CRON" | grep -vF "$CRON_TAG" || true)"

if [[ "$REMOVE_MODE" == true ]]; then
    printf '%s\n' "$FILTERED_CRON" | awk 'NF || NR > 1' | crontab -
    echo "Cron job dengan penanda '${CRON_TAG}' telah dihapus."
    exit 0
fi

CRON_SCHEDULE="0 23 * * *"
LOG_FILE="/var/log/odoo-backup.log"

if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    CRON_SCHEDULE="${CRON_SCHEDULE:-0 23 * * *}"
    LOG_FILE="${LOG_FILE:-/var/log/odoo-backup.log}"
else
    echo "Info: '${CONFIG_FILE}' belum ada, memakai jadwal default '${CRON_SCHEDULE}'."
fi

if [[ ! -x "$BACKUP_SCRIPT" ]]; then
    chmod +x "$BACKUP_SCRIPT"
fi

CRON_LINE="${CRON_SCHEDULE} ${BACKUP_SCRIPT} --config ${CONFIG_FILE} >> ${LOG_FILE} 2>&1 ${CRON_TAG}"

{
    if [[ -n "$FILTERED_CRON" ]]; then
        printf '%s\n' "$FILTERED_CRON"
    fi
    printf '%s\n' "$CRON_LINE"
} | crontab -

echo "Cron job berhasil dipasang/diperbarui:"
echo "  ${CRON_LINE}"
