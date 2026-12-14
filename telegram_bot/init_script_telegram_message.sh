#!/bin/bash

BOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BOT_DIR/config.sh"
source "$BOT_DIR/lib/telegram.sh"
for module in "$BOT_DIR"/modules/*.sh; do
    source "$module"
done

STARTUP_CHAT_ID=${CHAT_ID:-${ALLOWED_USER_ID[0]}}
STARTUP_CHAT_ID=${STARTUP_CHAT_ID%%,*}
STARTUP_CHAT_ID=${STARTUP_CHAT_ID//[[:space:]]/}
if [[ -z "$STARTUP_CHAT_ID" ]]; then
    echo "CHAT_ID or an allowed user ID is required for startup notifications" >&2
    exit 1
fi

startup_send() {
    local message_id
    message_id=$(tg_send "$STARTUP_CHAT_ID" "$1" '[]' false) || return 1
    [[ -n "$message_id" && "$message_id" != "null" ]]
}

if ! apps_wait_until_settled; then
    startup_send "⚠️ <b>NAS Boot Warning!</b>
The system has started, but some apps are taking too long to deploy or have failed. Please check the TrueNAS dashboard." ||
        echo "Unable to send the NAS startup warning to Telegram" >&2
    exit 1
fi

APP_LIST=$(apps_status_list) || {
    startup_send "⚠️ <b>NAS Boot Warning!</b>
Unable to retrieve the TrueNAS application status." ||
        echo "Unable to send the NAS startup warning to Telegram" >&2
    exit 1
}

SPEEDTEST_STATUS="<b>Speed Test:</b>"
if SPEEDTEST_JSON=$(speedtest_run) && [[ -n "$SPEEDTEST_JSON" ]]; then
    SPEEDTEST_STATUS+=$'\n'"$(speedtest_summary "$SPEEDTEST_JSON")"
else
    SPEEDTEST_STATUS+=$'\n'"⚠️ Speed test failed or timed out."
fi

certificate_status
MESSAGE_TEXT="✅ <b>NAS Boot Complete!</b>
All applications are online and ready.

<b>Applications:</b>
$APP_LIST

$SPEEDTEST_STATUS

$CERT_STATUS"

if ! startup_send "$MESSAGE_TEXT"; then
    echo "Unable to send the NAS startup notification to Telegram" >&2
    exit 1
fi

if (( ${#EXPIRING_CERTS[@]} > 0 )); then
    CERT_LIST=""
    for entry in "${EXPIRING_CERTS[@]}"; do
        CERT_LIST+="${entry}"$'\n'
    done
    certificate_renew "$STARTUP_CHAT_ID" "$CERT_LIST" || exit 1
fi

exit 0
