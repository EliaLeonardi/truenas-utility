# /tapotimer schedules the smart plug to switch off after the configured delay.

tapo_timer_command() {
    if [[ -z "${TAPO_EMAIL:-}" || -z "${TAPO_PASSWORD:-}" || -z "${TAPO_HOST:-}" ]]; then
        tg_send "$MSG_CHAT_ID" "❌ <b>Tapo is not configured.</b> Set TAPO_EMAIL, TAPO_PASSWORD, and TAPO_HOST in .nas_secret." > /dev/null
        return 1
    fi

    local message_id
    message_id=$(tg_send "$MSG_CHAT_ID" "⏳ <b>Scheduling the smart-plug timer...</b>")
    if [[ -z "$message_id" || "$message_id" == "null" ]]; then
        echo "Unable to send Tapo timer status to Telegram" >&2
        return 1
    fi

    if "$TAPO_PYTHON" "$TAPO_SCRIPT" off "$TAPO_TIMER_SECONDS"; then
        tg_edit "$MSG_CHAT_ID" "$message_id" "✅ <b>Smart-plug timer set.</b>
The plug will switch off in $((TAPO_TIMER_SECONDS / 60)) minutes."
    else
        tg_edit "$MSG_CHAT_ID" "$message_id" "❌ <b>Could not set the smart-plug timer.</b>
Check the Tapo device connection and credentials."
        return 1
    fi
}
