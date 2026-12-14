# Shared functions for Telegram API operations.

TG_API="https://api.telegram.org/bot$TOKEN"

# Escape user-provided text so Telegram interprets it safely as HTML.
esc() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# Send a message with an optional inline keyboard and print its message ID.
tg_send() {
    local payload
    payload=$(jq -n --arg cid "$1" --arg txt "$2" --argjson kb "${3:-[]}" --argjson quiet "${4:-true}" \
        '{chat_id: $cid, text: $txt, parse_mode: "HTML", disable_notification: $quiet, reply_markup: {inline_keyboard: $kb}}')
    curl -s -X POST "$TG_API/sendMessage" -H "Content-Type: application/json" -d "$payload" | jq -r '.result.message_id'
}

# Edit an existing message with optional inline keyboard; return success status.
tg_edit() {
    local payload
    payload=$(jq -n --arg cid "$1" --arg mid "$2" --arg txt "$3" --argjson kb "${4:-[]}" \
        '{chat_id: $cid, message_id: ($mid|tonumber), text: $txt, parse_mode: "HTML", reply_markup: {inline_keyboard: $kb}}')
    curl -s -X POST "$TG_API/editMessageText" -H "Content-Type: application/json" -d "$payload" | jq -e '.ok == true' > /dev/null 2>&1
}

# Delete a message from a chat.
tg_delete() {
    curl -s -X POST "$TG_API/deleteMessage" -d "chat_id=$1" -d "message_id=$2" > /dev/null
}

# Acknowledge an inline-button callback, optionally showing text or an alert.
answer_cb() {
    curl -s "$TG_API/answerCallbackQuery" \
        -d "callback_query_id=$1" --data-urlencode "text=$2" -d "show_alert=${3:-false}" > /dev/null
}
