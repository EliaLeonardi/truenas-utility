#!/bin/bash

BOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BOT_DIR/config.sh"
source "$BOT_DIR/lib/telegram.sh"
source "$BOT_DIR/lib/torrent_silence.sh"

#loading bot funtionality
for module in "$BOT_DIR"/modules/*.sh; do source "$module"; done

is_authorized() {
    local allowed uid
    [[ -n "$1" ]] || return 1
    for allowed in "${ALLOWED_USER_ID[@]}"; do
        uid="${allowed//,/}"
        uid="${uid//[[:space:]]/}"
        [[ "$uid" == "$1" ]] && return 0
    done
    return 1
}

# Extract a field from the current Telegram update JSON.
# Use printf and a pipe instead of a here-string to avoid writing sensitive input to a temporary file.
field() { printf '%s' "$UPDATE" | jq -r "$1 // empty"; }

inactivity_shutdown_callback() {
    local active_file="$RUN_DIR/inactivity_shutdown_active"
    local active_pid active_message_id active_boot_id current_boot_id
    local callback_file temp_file

    case "$CALLBACK_DATA" in
        skip_updates|update_now|cancel_shutdown|ask_shutdown_now|confirm_yes|confirm_no|ask_schedule|schedule_back|sched_*) ;;
        *)
            answer_cb "$CALLBACK_ID" "This inactivity shutdown action is not supported." true
            return 1
            ;;
    esac

    if [[ ! -r "$active_file" ]]; then
        answer_cb "$CALLBACK_ID" "This inactivity shutdown prompt has expired." true
        return 0
    fi

    IFS=' ' read -r active_pid active_message_id active_boot_id < "$active_file"
    current_boot_id=$(</proc/sys/kernel/random/boot_id)
    if [[ ! "$active_pid" =~ ^[0-9]+$ || ! "$active_message_id" =~ ^[0-9]+$ ||
          "$active_message_id" != "$CB_MSG_ID" || "$active_boot_id" != "$current_boot_id" ]] ||
        [[ ! -d "/proc/$active_pid" ]]; then
        answer_cb "$CALLBACK_ID" "This inactivity shutdown prompt has expired." true
        return 0
    fi

    if [[ ! "$UPDATE_ID" =~ ^[0-9]+$ ]]; then
        answer_cb "$CALLBACK_ID" "Unable to process this inactivity shutdown action." true
        return 1
    fi

    callback_file="$RUN_DIR/inactivity_shutdown_callback.$active_pid.$UPDATE_ID.json"
    temp_file=$(mktemp "$RUN_DIR/.inactivity_callback.XXXXXX") || {
        answer_cb "$CALLBACK_ID" "Unable to process this inactivity shutdown action." true
        return 1
    }
    if ! jq -cn --arg data "$CALLBACK_DATA" --arg sender "$SENDER_ID" \
        --arg message_id "$CB_MSG_ID" \
        '{data: $data, sender: $sender, message_id: $message_id}' > "$temp_file" ||
        ! mv -f -- "$temp_file" "$callback_file"; then
        rm -f -- "$temp_file"
        answer_cb "$CALLBACK_ID" "Unable to process this inactivity shutdown action." true
        return 1
    fi

    answer_cb "$CALLBACK_ID" "Applying your choice."
}

handle_update() {
    # Get the sender ID from either a message or callback update.
    SENDER_ID=$(field '.message.from.id // .callback_query.from.id')
    is_authorized "$SENDER_ID" || return 0     # Ignore unauthorized users.

    # Extract the fields needed to handle Telegram messages and callbacks.
    MESSAGE_TEXT=$(field '.message.text')
    MSG_CHAT_ID=$(field '.message.chat.id')
    MSG_ID=$(field '.message.message_id')
    # Extract inline-button callback data and its target message.
    CALLBACK_DATA=$(field '.callback_query.data')
    CALLBACK_ID=$(field '.callback_query.id')
    CB_CHAT_ID=$(field '.callback_query.message.chat.id')
    CB_MSG_ID=$(field '.callback_query.message.message_id')
    UPDATE_ID=$(field '.update_id')

    # Route callback buttons to the appropriate handler.
    if [[ -n "$CALLBACK_DATA" ]]; then
        case "$CALLBACK_DATA" in
            apps_update_*) apps_update_callback ;;
            shell_*)       shell_callback ;;
            cert_manual_*) certificate_callback ;;
            torrent_silence\|*) torrent_silence_callback ;;
            skip_updates|update_now|cancel_shutdown|ask_shutdown_now|confirm_yes|confirm_no|ask_schedule|schedule_back|sched_*) inactivity_shutdown_callback ;;
            *)             torrent_callback ;;
        esac
    # Route text as shell input when a shell session is waiting for it.
    elif shell_wants_text; then
        shell_handle_text
    else
        # Dispatch bot commands to their module handlers.
        case "$MESSAGE_TEXT" in
            /shell*)              shell_command ;;
            /torrentstatus*)      torrent_command ;;
            /silenttorrent|/silenttorrent@*) torrent_silence_command ;;
            /appsupdate*) apps_update_command ;;
            /apps*)               apps_command ;;
            /renewcert*)          certificate_command ;;
            /speedtest*)          speedtest_command ;;
            /ping*)               system_ping ;;
            /reboot*)             system_reboot ;;
            /shutdown*)           system_shutdown ;;
            /inactivityshutdown*) system_inactivity_shutdown ;;
        esac
    fi
}

# Load the last processed Telegram update offset, starting at 0 if unavailable.
OFFSET=$(cat "$OFFSET_FILE" 2>/dev/null || echo 0)
echo "🤖 Telegram Bot running in Real-Time (Long Polling)..."

API_CHECK=$(curl -sS --max-time 15 "$TG_API/getMe" 2>&1)
if ! printf '%s' "$API_CHECK" | jq -e '.ok == true' >/dev/null 2>&1; then
    echo "❌ Telegram API/getMe failed: $(printf '%s' "$API_CHECK" | jq -r '.description // .' 2>/dev/null)" >&2
    exit 1
fi

echo "✅ Telegram API reachable."

while true; do
    # Expire an inactive torrent session before processing updates.
    torrent_check_timeout
    UPDATES=$(curl -sS --connect-timeout 10 --max-time 45 "$TG_API/getUpdates?offset=$OFFSET&timeout=30" 2>&1)
    if ! printf '%s' "$UPDATES" | jq -e '.ok == true' >/dev/null 2>&1; then
        echo "❌ Telegram getUpdates failed: $(printf '%s' "$UPDATES" | jq -r '.description // .' 2>/dev/null)" >&2
        sleep 5
        continue
    fi
    shell_refresh_state

    # Process one update at a time and keep the offset from stdin-safe commands.
    while read -r UPDATE <&3; do
        # Advance past this update and persist it before handling the action.
        OFFSET=$(( $(field '.update_id') + 1 ))
        echo "$OFFSET" > "$OFFSET_FILE"
        handle_update
    done 3< <(printf '%s' "$UPDATES" | jq -c '.result[]?' 2>/dev/null)

    sleep 1
done
