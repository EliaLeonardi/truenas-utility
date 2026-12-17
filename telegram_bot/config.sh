# general configuration of telegram bot

SECRETS_FILE="/mnt/shared-data/Scripts/.nas_secret"   # Bot, qBittorrent, DuckDNS, and Tapo credentials
if [ ! -r "$SECRETS_FILE" ]; then
    echo "Missed secrets file: $SECRETS_FILE" >&2
    exit 1
fi
source "$SECRETS_FILE"

export TAPO_EMAIL TAPO_PASSWORD TAPO_HOST
TAPO_TIMER_SECONDS="${TAPO_TIMER_SECONDS:-180}"
TAPO_SHUTDOWN_WAIT_SECONDS="${TAPO_SHUTDOWN_WAIT_SECONDS:-30}"
export TAPO_TIMER_SECONDS TAPO_SHUTDOWN_WAIT_SECONDS
TAPO_PYTHON="$BOT_DIR/shutdown-tapo_timer/tapo_env/bin/python"
TAPO_SCRIPT="$BOT_DIR/shutdown-tapo_timer/tapo_timer.py"

if [[ -z "${ALLOWED_USER_ID[*]}" ]]; then
    echo "ALLOWED_USER_ID not set in $SECRETS_FILE" >&2
    exit 1
fi

SCRIPTS_DIR="/mnt/shared-data/Scripts"
INACTIVITY_SHUTDOWN_DIR="$BOT_DIR/inactivity_shutdown"
INACTIVITY_SHUTDOWN_LOG_DIR="$INACTIVITY_SHUTDOWN_DIR/log"

# Nginx Proxy Manager certificate renewal settings.
DOMAINS="truenas002.duckdns.org"
NPM_CONTAINER="ix-nginx-proxy-manager-npm-1"
NPM_CERT_NAME="npm-30"
NPM_CERTS_BASE="/mnt/.ix-apps/app_mounts/nginx-proxy-manager/certs"
CERT_FULLCHAIN="$NPM_CERTS_BASE/live/$NPM_CERT_NAME/fullchain.pem"
CERT_PRIVKEY="$NPM_CERTS_BASE/live/$NPM_CERT_NAME/privkey.pem"
TRUENAS_CERT_BASE_NAME="truenas002_duckdns_org"
NPM_DUCK_CRED="/etc/letsencrypt/credentials/credentials-30"

# Temp file
RUN_DIR="$BOT_DIR/run"
mkdir -p "$RUN_DIR" && chmod 700 "$RUN_DIR"
OFFSET_FILE="$RUN_DIR/tg_offset.txt"
APPS_UPDATE_PENDING_FILE="$RUN_DIR/apps_update_pending.pid"
TORRENT_SILENCE_FILE="$RUN_DIR/torrent_silence_until"

# Recupera l'offset del vecchio script, per non rieseguire comandi gia' gestiti (es. /reboot)
#OLD_OFFSET_FILE="$SCRIPTS_DIR/telegram_bot/tg_offset.txt"
#if [[ ! -f "$OFFSET_FILE" && -f "$OLD_OFFSET_FILE" ]]; then
#    cp "$OLD_OFFSET_FILE" "$OFFSET_FILE"
#fi
