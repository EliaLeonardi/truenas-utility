# qBittorrent: /torrentstatus command, menus, and inline buttons

# Torrent session timeout (5 minutes).
TIMEOUT_SEC=300
COOKIE_FILE="$RUN_DIR/qbit_cookie.txt"

ACTIVE_CHAT_ID=""
ACTIVE_MSG_ID=""
LAST_INTERACTION_TIME=0
SESSION_ACTIVE=false

qbit_login() {
    curl -s -c "$COOKIE_FILE" --header "Referer: $QBIT_URL" --data "username=$QBIT_USER&password=$QBIT_PASS" "$QBIT_URL/api/v2/auth/login" > /dev/null
}

# Send an action request to a qBittorrent API endpoint.
qbit_action() {
    curl -s -b "$COOKIE_FILE" -e "$QBIT_URL" -d "$2" "$QBIT_URL/api/v2/torrents/$1" > /dev/null
    sleep 1
}

generate_main_menu() {
    local torrents_json=$(curl -s -b "$COOKIE_FILE" "$QBIT_URL/api/v2/torrents/info")
    if [[ -z "$torrents_json" || "$torrents_json" == "[]" ]]; then
        jq -n '{text: "<i>No torrents found in qBittorrent.</i>", keyboard: []}'
        return
    fi

    local text_header="📋 <b>Current Torrents Status:</b>\n\n"

    local text_body=$(echo "$torrents_json" | jq -r '
      [ .[] |
        (if (.state | test("error|missingFiles|stalledDL")) then "🔴"
         elif (.state | test("downloading|metaDL|forcedDL")) then "🟡"
         elif (.state | test("pausedDL|pausedUP|stoppedDL|stoppedUP")) then "⚪"
         elif (.state | test("queuedDL|queuedUP|allocating")) then "🟠"
         elif (.state | test(".*UP$|uploading|completed")) then "🟢"
         else "⚪" end) as $icon |
        ((.progress * 1000 | round) / 10) as $pct |
        ((.size / 1073741824 * 100 | round) / 100) as $gb |
        ((.dlspeed / 1048576 * 10 | round) / 10) as $mbps |
        (if .eta >= 8640000 then "-" elif (.eta / 3600) >= 1 then "\(.eta / 3600 | floor)h \((.eta % 3600) / 60 | floor)m" else "\(.eta / 60 | floor)m" end) as $time |
        (.name | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")) as $safe_name |
        "\($icon) <b>\($safe_name)</b>\n    ↳ \($pct)% of \($gb)GB | 🚀 \($mbps) MB/s | ⏳ \($time)"
      ] | join("\n\n")
    ')

    local full_text
    printf -v full_text "%b%b" "$text_header" "$text_body"

    local keyboard=$(echo "$torrents_json" | jq -c '
      [ .[] |
        (.name | if length > 30 then (.[0:27] + "...") else . end) as $short_name |
        [{"text": "⚙️ \($short_name)", "callback_data": "info|\(.hash)"}]
      ]
    ')

    jq -n --arg txt "$full_text" --argjson kb "$keyboard" '{text: $txt, keyboard: $kb}'
}

generate_detail_menu() {
    local hash=$1
    local torrents_json=$(curl -s -b "$COOKIE_FILE" "$QBIT_URL/api/v2/torrents/info?hashes=$hash")

    local state=$(echo "$torrents_json" | jq -r '.[0].state')
    local name=$(echo "$torrents_json" | jq -r '.[0].name | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")')
    local prog=$(echo "$torrents_json" | jq -r '.[0].progress')
    local size=$(echo "$torrents_json" | jq -r '.[0].size')
    local dlspeed=$(echo "$torrents_json" | jq -r '.[0].dlspeed')
    local eta_raw=$(echo "$torrents_json" | jq -r '.[0].eta')

    local gb=$(awk "BEGIN {printf \"%.2f\", $size/1073741824}")
    local pct=$(awk "BEGIN {printf \"%.1f\", $prog*100}")
    local mbps=$(awk "BEGIN {printf \"%.1f\", $dlspeed/1048576}")

    local time="-"
    if [[ "$eta_raw" != "8640000" && "$eta_raw" -gt 0 ]]; then
        if [[ "$eta_raw" -ge 3600 ]]; then
            time="$((eta_raw / 3600))h $(((eta_raw % 3600) / 60))m"
        else
            time="$((eta_raw / 60))m"
        fi
    fi

    local text
    printf -v text "🔍 <b>Torrent Details:</b>\n\n📂 <b>Name:</b> <i>%s</i>\n💾 <b>Size:</b> %s GB\n📈 <b>Progress:</b> %s%%\n🚀 <b>Speed:</b> %s MB/s\n⏳ <b>ETA:</b> %s\n⚙️ <b>API State:</b> <code>%s</code>" "$name" "$gb" "$pct" "$mbps" "$time" "$state"

    local keyboard=""
    if [[ "$state" =~ ^(downloading|uploading|metaDL|forcedDL)$ ]]; then
        keyboard=$(jq -n --arg h "$hash" '
          [
            [{"text": "⏸️ Pause/Stop", "callback_data": "pause|\($h)"}, {"text": "⬆️ Move to Top", "callback_data": "queue|\($h)"}],
            [{"text": "🗑️ Remove", "callback_data": "menu_del|\($h)"}],
            [{"text": "🔙 Back to List", "callback_data": "back|main"}]
          ]
        ')
    else
        keyboard=$(jq -n --arg h "$hash" '
          [
            [{"text": "▶️ Start/Resume", "callback_data": "start|\($h)"}],
            [{"text": "🗑️ Remove", "callback_data": "menu_del|\($h)"}],
            [{"text": "🔙 Back to List", "callback_data": "back|main"}]
          ]
        ')
    fi

    jq -n --arg txt "$text" --argjson kb "$keyboard" '{text: $txt, keyboard: $kb}'
}

generate_delete_menu() {
    local hash=$1
    local text
    printf -v text "⚠️ <b>WARNING</b>\n\nWhat exactly do you want to delete?"

    local keyboard=$(jq -n --arg h "$hash" '
      [
        [{"text": "📄 Only Torrent (Keep Files)", "callback_data": "del_tor|\($h)"}],
        [{"text": "🔥 Torrent + Downloaded Data", "callback_data": "del_data|\($h)"}],
        [{"text": "🔙 Cancel", "callback_data": "info|\($h)"}]
      ]
    ')
    jq -n --arg txt "$text" --argjson kb "$keyboard" '{text: $txt, keyboard: $kb}'
}

torrent_command() {
    qbit_login
    local menu=$(generate_main_menu)
    ACTIVE_CHAT_ID="$MSG_CHAT_ID"
    ACTIVE_MSG_ID=$(tg_send "$ACTIVE_CHAT_ID" "$(jq -r '.text' <<< "$menu")" "$(jq -c '.keyboard' <<< "$menu")")
    LAST_INTERACTION_TIME=$(date +%s)
    SESSION_ACTIVE=true
}

torrent_silence_command() {
    local keyboard message_id
    keyboard=$(jq -cn '
      [range(1; 13) |
        . as $interval |
        ($interval * 30) as $minutes |
        {
          text: (
            if $minutes == 30 then "30 minutes"
            elif $minutes % 60 == 0 then
              "\($minutes / 60) " + (if $minutes == 60 then "hour" else "hours" end)
            else
              "\($minutes / 60 | floor) hour and 30 minutes"
            end
          ),
          callback_data: "torrent_silence|\($minutes * 60)"
        }
      ] as $options |
      [range(0; ($options | length); 2) as $index | $options[$index:($index + 2)]] +
      [
        [{"text": "Cancel active silence", "callback_data": "torrent_silence|clear"}],
        [{"text": "Close", "callback_data": "torrent_silence|cancel"}]
      ]
    ') || {
        echo "Unable to create torrent silence duration menu" >&2
        return 1
    }
    message_id=$(tg_send "$MSG_CHAT_ID" \
        "How long would you like to silence completed-torrent notifications? (up to 6 hours)" \
        "$keyboard") || {
        echo "Unable to send torrent silence duration menu" >&2
        return 1
    }
    if [[ -z "$message_id" || "$message_id" == "null" ]]; then
        echo "Telegram did not return a message ID for the torrent silence menu" >&2
        return 1
    fi
}

torrent_silence_callback() {
    local duration=${CALLBACK_DATA#*|} expires_at confirmation

    if [[ "$duration" == "clear" ]]; then
        if ! torrent_silence_clear "$TORRENT_SILENCE_FILE"; then
            answer_cb "$CALLBACK_ID" "Unable to cancel the silence setting." true
            return 1
        fi

        answer_cb "$CALLBACK_ID"
        tg_edit "$CB_CHAT_ID" "$CB_MSG_ID" \
            "Silence cancelled. Completed-torrent notifications will be sent normally."
        return
    fi

    if [[ "$duration" == "cancel" ]]; then
        answer_cb "$CALLBACK_ID"
        tg_edit "$CB_CHAT_ID" "$CB_MSG_ID" "Operation cancelled."
        return
    fi

    if [[ ! "$duration" =~ ^[0-9]+$ ]] ||
        (( duration < 1800 || duration > 21600 || duration % 1800 != 0 )); then
        answer_cb "$CALLBACK_ID" "Invalid duration." true
        return 1
    fi

    if ! torrent_silence_set "$TORRENT_SILENCE_FILE" "$duration"; then
        answer_cb "$CALLBACK_ID" "Unable to save the silence setting." true
        return 1
    fi

    expires_at=$(date -d "@$(($(date +%s) + duration))" '+%H:%M') || {
        answer_cb "$CALLBACK_ID" "The setting was saved, but I couldn't calculate its expiration time." true
        return 1
    }
    confirmation="🔕 Completed-torrent notifications silenced for $((duration / 60)) minutes (until $expires_at)."
    answer_cb "$CALLBACK_ID"
    tg_edit "$CB_CHAT_ID" "$CB_MSG_ID" "$confirmation"
}

torrent_callback() {
    if [[ "$SESSION_ACTIVE" != true || "$CB_MSG_ID" != "$ACTIVE_MSG_ID" ]]; then
        answer_cb "$CALLBACK_ID" "Session expired or invalid. Please send /torrentstatus" true
        return
    fi
    LAST_INTERACTION_TIME=$(date +%s)
    qbit_login

    local action=${CALLBACK_DATA%%|*} hash=${CALLBACK_DATA#*|} menu=""
    case "$action" in
        back)     menu=$(generate_main_menu) ;;
        info)     menu=$(generate_detail_menu "$hash") ;;
        menu_del) menu=$(generate_delete_menu "$hash") ;;
        pause)    qbit_action stop "hashes=$hash";    menu=$(generate_main_menu) ;;
        start)    qbit_action start "hashes=$hash";   menu=$(generate_main_menu) ;;
        queue)    qbit_action topPrio "hashes=$hash"; menu=$(generate_main_menu) ;;
        del_tor)  qbit_action delete "hashes=$hash&deleteFiles=false"; menu=$(generate_main_menu) ;;
        del_data) qbit_action delete "hashes=$hash&deleteFiles=true";  menu=$(generate_main_menu) ;;
    esac

    answer_cb "$CALLBACK_ID"
    if [[ -n "$menu" ]]; then
        tg_edit "$CB_CHAT_ID" "$CB_MSG_ID" "$(jq -r '.text' <<< "$menu")" "$(jq -c '.keyboard' <<< "$menu")"
    fi
}

torrent_check_timeout() {
    [[ "$SESSION_ACTIVE" == true ]] || return 0
    (( $(date +%s) - LAST_INTERACTION_TIME >= TIMEOUT_SEC )) || return 0

    qbit_login
    local text
    printf -v text "🔒 <i>Session expired (5 min inactivity). Send /torrentstatus to interact again.</i>\n\n%s" "$(generate_main_menu | jq -r '.text')"
    tg_edit "$ACTIVE_CHAT_ID" "$ACTIVE_MSG_ID" "$text"
    SESSION_ACTIVE=false
}
