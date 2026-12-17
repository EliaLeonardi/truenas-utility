#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(dirname "$SCRIPT_DIR")"
BOT_DIR="$SCRIPTS_DIR/telegram_bot"
SECRETS_FILE="$SCRIPT_DIR/.nas_secret"

if [[ ! -r "$SECRETS_FILE" ]]; then
    echo "Secrets file is not readable: $SECRETS_FILE" >&2
    exit 1
fi
if ! source "$SECRETS_FILE"; then
    echo "Failed to load secrets file: $SECRETS_FILE" >&2
    exit 1
fi

if [[ -z "${TOKEN:-}" || -z "${CHAT_ID:-}" || -z "${QBIT_URL:-}" ||
      -z "${QBIT_USER:-}" || -z "${QBIT_PASS:-}" ]]; then
    echo "Telegram/qBittorrent configuration is missing from $SECRETS_FILE" >&2
    exit 1
fi

if [[ ! -r "$BOT_DIR/lib/telegram.sh" ]]; then
    echo "Telegram library is not readable: $BOT_DIR/lib/telegram.sh" >&2
    exit 1
fi
if ! source "$BOT_DIR/lib/telegram.sh"; then
    echo "Failed to load the Telegram library" >&2
    exit 1
fi
if ! source "$BOT_DIR/lib/torrent_silence.sh"; then
    echo "Failed to load the torrent silence library" >&2
    exit 1
fi

TORRENT_SILENCE_FILE="$BOT_DIR/run/torrent_silence_until"

COMPLETED_NAME="${1:-}"
COMPLETED_BYTES="${2:-0}"

if [[ -z "$COMPLETED_NAME" ]]; then
    echo "Completed torrent name is missing" >&2
    exit 1
fi
if [[ ! "$COMPLETED_BYTES" =~ ^[0-9]+$ ]]; then
    echo "Invalid completed torrent size" >&2
    exit 1
fi

QBIT_URL="${QBIT_URL%/}"
COOKIE_FILE=$(mktemp) || {
    echo "Failed to create a temporary qBittorrent cookie file" >&2
    exit 1
}
trap 'rm -f "$COOKIE_FILE"' EXIT

LOGIN_CODE=$(curl -sS --connect-timeout 10 --max-time 20 -o /dev/null -w "%{http_code}" \
    -c "$COOKIE_FILE" --header "Referer: $QBIT_URL" \
    --data-urlencode "username=$QBIT_USER" --data-urlencode "password=$QBIT_PASS" \
    "$QBIT_URL/api/v2/auth/login") || {
    echo "Failed to connect to qBittorrent" >&2
    exit 1
}
if { [[ "$LOGIN_CODE" != "200" && "$LOGIN_CODE" != "204" ]]; } ||
    ! grep -q "QBT_SID" "$COOKIE_FILE"; then
    echo "qBittorrent login failed (HTTP $LOGIN_CODE)" >&2
    exit 1
fi

TORRENTS_JSON=$(curl -fsS --connect-timeout 10 --max-time 20 -b "$COOKIE_FILE" \
    --header "Referer: $QBIT_URL" "$QBIT_URL/api/v2/torrents/info") || {
    echo "Failed to retrieve the torrent list from qBittorrent" >&2
    exit 1
}
if ! jq -e 'type == "array"' <<< "$TORRENTS_JSON" >/dev/null; then
    echo "Invalid response from the qBittorrent API" >&2
    exit 1
fi

COMPLETED_GB=$(awk "BEGIN {printf \"%.2f\", $COMPLETED_BYTES/1073741824}")
SAFE_COMPLETED_NAME=$(esc "$COMPLETED_NAME")

TORRENT_LIST=$(jq -r --arg cname "$COMPLETED_NAME" '
  [
    .[] | select(.name != $cname) |
    (
      if ((.state // "") | test("error|missingFiles|stalledDL")) then "🔴"
      elif ((.state // "") | test("downloading|metaDL|forcedDL")) then "🟡"
      elif ((.state // "") | test("pausedDL|pausedUP")) then "⚪"
      elif ((.state // "") | test("queuedDL|queuedUP|allocating")) then "🟠"
      elif ((.state // "") | test(".*UP$|uploading|completed")) then "🟢"
      else "⚪" end
    ) as $icon |
    (
      if ((.state // "") | test("error|missingFiles|stalledDL")) then "Stalled"
      elif ((.state // "") | test("downloading|metaDL|forcedDL")) then "Downloading"
      elif ((.state // "") | test("pausedDL|pausedUP")) then "Paused"
      elif ((.state // "") | test("queuedDL|queuedUP|allocating")) then "Queued"
      elif ((.state // "") | test(".*UP$|uploading|completed")) then "Completed"
      else (.state // "Unknown") end
    ) as $status_text |
    ((.size / 1073741824 * 100 | round) / 100) as $gb |
    ((.progress * 1000 | round) / 10) as $pct |
    (.name | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")) as $safe_name |
    "\($icon) <b>\($safe_name)</b>\n      └ \($gb) GB • \($pct)% • <i>\($status_text)</i>"
  ] | join("\n\n")
' <<< "$TORRENTS_JSON") || {
    echo "Failed to format the torrent list" >&2
    exit 1
}

if [[ -z "$TORRENT_LIST" ]]; then
    TORRENT_LIST="<i>No other torrents in queue.</i>"
fi

MSG_TEXT="✅ <b>Download Completed:</b>
<i>$SAFE_COMPLETED_NAME</i> ($COMPLETED_GB GB)

📋 <b>Torrent Queue Status:</b>
$TORRENT_LIST"

QUIET_NOTIFICATION=false
if torrent_silence_is_active "$TORRENT_SILENCE_FILE"; then
    QUIET_NOTIFICATION=true
else
    SILENCE_STATUS=$?
    if (( SILENCE_STATUS > 1 )); then
        echo "Unable to check torrent notification silence state" >&2
        exit 1
    fi
fi

if ! MESSAGE_ID=$(tg_send "$CHAT_ID" "$MSG_TEXT" '[]' "$QUIET_NOTIFICATION") ||
    [[ -z "$MESSAGE_ID" || "$MESSAGE_ID" == "null" ]]; then
    echo "Failed to send the Telegram notification" >&2
    exit 1
fi
