#!/usr/bin/env bash
#
# TrueNAS SCALE Idle Shutdown Script - MM:SS COUNTDOWN
# Includes ZFS Scrub & SMART Test detailed progress via Telegram
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOT_DIR="$(dirname "$SCRIPT_DIR")"

source "$BOT_DIR/config.sh"
source "$BOT_DIR/lib/telegram.sh"
source "$BOT_DIR/modules/appsupdate.sh"

mkdir -p "$INACTIVITY_SHUTDOWN_LOG_DIR"
log="$INACTIVITY_SHUTDOWN_LOG_DIR/idle.log"
stats_file="$INACTIVITY_SHUTDOWN_LOG_DIR/nas_stats.log"
next_check_file="$INACTIVITY_SHUTDOWN_LOG_DIR/next_check.ts"   # epoch del prossimo controllo scelto
CALLBACK_ACTIVE_FILE="$RUN_DIR/inactivity_shutdown_active"

### CONFIG ###
SLEEP_PACKETS="$1"
FORCE_COUNTDOWN=false
if [[ "${2:-}" == "--force" ]]; then
    FORCE_COUNTDOWN=true
elif [[ -n "${2:-}" ]]; then
    echo "Invalid inactivity shutdown mode: $2" >&2
    exit 1
fi
HOSTNAME="$(hostname -s)"
CHAT_ID=${CHAT_ID:-${ALLOWED_USER_ID[0]}}
CHAT_ID=${CHAT_ID%%,*}
CHAT_ID=${CHAT_ID//[[:space:]]/}
WAIT_MINUTES=5
MAX_POSTPONE_HOURS=5 
################

if [[ -z "$SLEEP_PACKETS" ]]; then
    exit 1
fi

if [[ -z "$CHAT_ID" ]]; then
    echo "CHAT_ID or an allowed user ID is required" >&2
    exit 1
fi

ACTIVE_CALLBACK_MESSAGE_ID=""

set_inactivity_callback_message() {
    local message_id=$1 boot_id temp_file
    [[ "$message_id" =~ ^[0-9]+$ ]] || return 1
    boot_id=$(</proc/sys/kernel/random/boot_id)
    temp_file=$(mktemp "$CALLBACK_ACTIVE_FILE.XXXXXX") || return 1
    if ! printf '%s %s %s\n' "$$" "$message_id" "$boot_id" > "$temp_file" ||
        ! chmod 644 "$temp_file" ||
        ! mv -f -- "$temp_file" "$CALLBACK_ACTIVE_FILE"; then
        rm -f -- "$temp_file"
        return 1
    fi
    ACTIVE_CALLBACK_MESSAGE_ID="$message_id"
}

clear_inactivity_callback_message() {
    local active_pid
    if [[ -r "$CALLBACK_ACTIVE_FILE" ]]; then
        read -r active_pid _ < "$CALLBACK_ACTIVE_FILE"
        [[ "$active_pid" == "$$" ]] && rm -f -- "$CALLBACK_ACTIVE_FILE"
    fi
    ACTIVE_CALLBACK_MESSAGE_ID=""
}

take_queued_inactivity_callback() {
    local callback_file claimed_file payload message_id
    for callback_file in "$RUN_DIR/inactivity_shutdown_callback.$$."*.json; do
        [[ -f "$callback_file" ]] || continue
        claimed_file="${callback_file%.json}.processing"
        [[ ! -e "$claimed_file" ]] || continue
        mv -- "$callback_file" "$claimed_file" 2>/dev/null || continue
        payload=$(<"$claimed_file")
        rm -f -- "$claimed_file"
        message_id=$(jq -r '.message_id // empty' <<< "$payload")
        [[ "$message_id" == "$ACTIVE_CALLBACK_MESSAGE_ID" ]] || continue
        CB_DATA=$(jq -r '.data // empty' <<< "$payload")
        CB_SENDER=$(jq -r '.sender // empty' <<< "$payload")
        CB_ID=""
        [[ -n "$CB_DATA" ]] && return 0
    done
    return 1
}

inactivity_callback_cleanup() {
    local callback_file
    clear_inactivity_callback_message
    for callback_file in "$RUN_DIR/inactivity_shutdown_callback.$$."*; do
        [[ -f "$callback_file" ]] && rm -f -- "$callback_file"
    done
}
trap inactivity_callback_cleanup EXIT

is_authorized_callback() {
    local sender_id=$1 allowed normalized
    [[ -n "$sender_id" ]] || return 1
    for allowed in "${ALLOWED_USER_ID[@]}"; do
        normalized=${allowed//,/}
        normalized=${normalized//[[:space:]]/}
        [[ "$sender_id" == "$normalized" ]] && return 0
    done
    return 1
}
build_schedule_keyboard() {
    local now first limit ts
    local -a items=()
    now=$(date +%s)
    first=$(( (now / 1800 + 1) * 1800 ))
    limit=$(( now + MAX_POSTPONE_HOURS * 3600 ))
    for (( ts=first; ts<=limit; ts+=1800 )); do
        items+=("$(date -d "@$ts" +%H:%M)|sched_$ts")
    done
    printf '%s\n' "${items[@]}" | jq -R -s -c '
        split("\n")
        | map(select(length > 0) | split("|") | {text: .[0], callback_data: .[1]})
        | [range(0; length; 3) as $i | .[$i:$i+3]]
        | . + [[{text: "⬅️ BACK", callback_data: "schedule_back"}]]
        | {inline_keyboard: .}'
}


interface=$(ip route | awk '/default/ {print $5}')
rx=$(awk "/$interface:/ {print \$3}" /proc/net/dev)
tx=$(awk "/$interface:/ {print \$11}" /proc/net/dev)

if apps_update_confirmation_pending; then
    echo "[$(date '+%H:%M:%S')] Shutdown check deferred: app update confirmation is pending" >> "$log"
    echo "$rx $tx" > "$stats_file"
    exit 0
fi

# --- 0. PROSSIMO CONTROLLO POSTICIPATO ---
if [[ -f "$next_check_file" ]]; then
    POSTPONE_TS=$(cat "$next_check_file" 2>/dev/null)
    NOW_TS=$(date +%s)
    if [[ "$POSTPONE_TS" =~ ^[0-9]+$ ]] && [ "$NOW_TS" -lt "$POSTPONE_TS" ]; then
        echo "[$(date '+%H:%M:%S')] Check postponed until $(date -d "@$POSTPONE_TS" '+%H:%M %d/%m/%Y') - skipping (baseline updated)" >> "$log"
        echo "$rx $tx" > "$stats_file"
        exit 0
    fi
    echo "[$(date '+%H:%M:%S')] Postponed time reached (or invalid file) - resuming normal checks" >> "$log"
    rm -f "$next_check_file"
fi

echo "Current Values - $(date)" >> "$log"
echo -e "rx: $rx tx: $tx\n" >> "$log"

# --- 1. SCRUB DETECTION ---
scrub=0
SCRUB_MSG=""
if zpool status | grep -q "scrub in progress"; then
    scrub=1
    # Get general scrub status info
    SCRUB_LINE=$(zpool status | grep -E "[0-9.]+%\s*done" | head -n 1)
    POOL_NAME=$(zpool status | grep "pool:" | awk '{print $2}')
    
    if [[ -n "$SCRUB_LINE" ]]; then
        SCRUB_PCT=$(echo "$SCRUB_LINE" | grep -oE '[0-9.]+%' | head -1)
        SCRUB_ETA=$(echo "$SCRUB_LINE" | grep -oE '[0-9a-zA-Z:]+ to go' | sed 's/ to go//' | head -1)
        SCRUB_MSG="\n  • Pool: <b>${POOL_NAME}</b> (${SCRUB_PCT})\n  • ETA: <b>${SCRUB_ETA:-Calculating...}</b>"
        
        # List physical disks in the pool with model and size
        SCRUB_MSG+="\n  • <i>Disks in pool</i>:"
        for d_path in $(zpool list -v -H -P "$POOL_NAME" | grep -oE '/dev/(sd[a-z]+|nvme[0-9]+n[0-9]+)'); do
            D_INFO=$(lsblk -d -n -o MODEL,SIZE "$d_path" 2>/dev/null | xargs)
            SCRUB_MSG+="\n    - <code>${d_path}</code> <i>(${D_INFO})</i>"
        done
    fi
fi

# --- 2. SMART DETECTION ---
smart_running=0
SMART_MSG=""

ACTIVE_JOBS=$(midclt call core.get_jobs '[["state", "=", "RUNNING"]]' 2>/dev/null)
SMART_JOBS=$(echo "$ACTIVE_JOBS" | jq -c '[.[] | select((.method != null and (.method | test("smart"; "i"))) or (.description != null and (.description | test("smart"; "i"))))]')

if [[ $(echo "$SMART_JOBS" | jq 'length') -gt 0 ]]; then
    smart_running=1
    while read -r job; do
        PCT=$(echo "$job" | jq -r '.progress.percent // 0 | floor')
        DISK_RAW=$(echo "$job" | grep -oE '\b(sd[a-z]+|nvme[0-9]+n[0-9]+)\b' | head -1)
        
        if [[ -n "$DISK_RAW" ]]; then
            DISK_NAME="/dev/$DISK_RAW"
            DISK_INFO=$(lsblk -d -n -o MODEL,SIZE "$DISK_NAME" 2>/dev/null | xargs)
            SMART_MSG+="\n  • <code>${DISK_NAME}</code> <i>(${DISK_INFO})</i>: <b>${PCT}%</b>"
        else
            DESC_FALLBACK=$(echo "$job" | jq -r '.description // "Unknown Disk"')
            SMART_MSG+="\n  • ${DESC_FALLBACK}: <b>${PCT}%</b>"
        fi
    done < <(echo "$SMART_JOBS" | jq -c '.[]')
fi

# --- CHECK PREVIOUS STATS ---
if [[ -f "$stats_file" || "$FORCE_COUNTDOWN" == true ]]; then
    if [[ -f "$stats_file" ]]; then
        read -r p_rx p_tx p_msg_id < "$stats_file"
    else
        p_rx=$rx
        p_tx=$tx
        p_msg_id=""
    fi

    echo "Previous Values" >> "$log"
    echo "p_rx: $p_rx p_tx: $p_tx" >> "$log"

    echo "$rx $tx" > "$stats_file"

    t_rx=$((p_rx + SLEEP_PACKETS))
    t_tx=$((p_tx + SLEEP_PACKETS))

    echo "Threshold Values" >> "$log"
    echo -e "t_rx: $t_rx t_tx: $t_tx\n" >> "$log"
    
    # --- IDLE CHECK ---
    if [[ "$FORCE_COUNTDOWN" == true || ( "$rx" -le "$t_rx" && "$tx" -le "$t_tx" ) ]]; then
        
        # --- CHECK IF SHUTDOWN IS ALLOWED ---
        if [[ "$scrub" -eq 0 ]] && [[ "$smart_running" -eq 0 ]]; then
            echo "[$(date '+%H:%M:%S')] CHECK IF SHUTDOWN IS ALLOWED - NO SCRUB/SMART" >> "$log"
            # Check for apps that have updates available
            APPS_TO_UPDATE=$(apps_updates_available)
            APPS_QUERY_STATUS=$?
            if (( APPS_QUERY_STATUS != 0 )); then
                echo "[$(date '+%H:%M:%S')] ERROR: Unable to check application updates" >> "$log"
                tg_send "$CHAT_ID" "⚠️ Unable to check TrueNAS application updates before shutdown." > /dev/null
                APPS_TO_UPDATE=""
            fi
            echo "[$(date '+%H:%M:%S')] APPS_TO_UPDATE: $APPS_TO_UPDATE" >> "$log"
            
            if [[ -n "$APPS_TO_UPDATE" ]]; then
                APP_LIST=""
                for app in $APPS_TO_UPDATE; do
                    APP_LIST+="\n  • <code>$app</code>"
                done
                
                UPDATE_SECONDS=$((WAIT_MINUTES * 60))
                UPDATE_KEYBOARD='{"inline_keyboard": [[{"text": "❌ SKIP UPDATES", "callback_data": "skip_updates"}], [{"text": "⚡ UPDATE NOW", "callback_data": "update_now"}]]}'
                
                M_U=$((UPDATE_SECONDS / 60))
                S_U=$((UPDATE_SECONDS % 60))
                TIME_STR_U=$(printf "%02d:%02d" $M_U $S_U)
                
                UPDATE_MSG_INIT="📦 <b>TrueNAS App Updates</b>\nUpdates available for:$APP_LIST\n\nStarting updates in <b>$TIME_STR_U</b>... ⏳"
                UPDATE_PAYLOAD=$(jq -n --arg cid "$CHAT_ID" --arg txt "$(echo -e "$UPDATE_MSG_INIT")" --argjson kb "$UPDATE_KEYBOARD" '{chat_id: $cid, text: $txt, parse_mode: "HTML", reply_markup: $kb}')
                
                OFFSET=$(curl -s "https://api.telegram.org/bot$TOKEN/getUpdates" | jq '.result[-1].update_id // 0')
                OFFSET=$((OFFSET + 1))
                UPDATE_SEND_RES=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/sendMessage" -H "Content-Type: application/json" -d "$UPDATE_PAYLOAD")
                UPDATE_MSG_ID=$(echo "$UPDATE_SEND_RES" | jq -r '.result.message_id // empty')
                if ! set_inactivity_callback_message "$UPDATE_MSG_ID"; then
                    echo "[$(date '+%H:%M:%S')] Unable to register the app update prompt for callbacks" >> "$log"
                fi
                
                SKIP_UPDATE=0
                UPDATE_COUNTER=0
                
                # --- INITIAL TIME STRING ---
                M_U=$((UPDATE_SECONDS / 60))
                S_U=$((UPDATE_SECONDS % 60))
                PREV_TIME_STR_U=$(printf "%02d:%02d" $M_U $S_U)
                
                APPS_UPDATE_CONFIRMATION_PENDING=0
                while [ $UPDATE_SECONDS -gt 0 ]; do
                    if apps_update_confirmation_pending; then
                        APPS_UPDATE_CONFIRMATION_PENDING=1
                        break
                    fi
                    for i in {1..10}; do
                        # Decrementa il timer SUBITO all'inizio
                        UPDATE_SECONDS=$((UPDATE_SECONDS - 1))
                        UPDATE_COUNTER=$((UPDATE_COUNTER + 1))
                        
                        # Aggiorna il messaggio solo ogni 10 secondi e solo se il tempo è cambiato
                        if [ $UPDATE_COUNTER -ge 10 ]; then
                            M_U=$((UPDATE_SECONDS / 60))
                            S_U=$((UPDATE_SECONDS % 60))
                            TIME_STR_U=$(printf "%02d:%02d" $M_U $S_U)
                            
                            if [ "$TIME_STR_U" != "$PREV_TIME_STR_U" ]; then
                                UPDATE_MSG_TEXT="📦 <b>TrueNAS App Updates</b>\nUpdates available for:$APP_LIST\n\nStarting updates in <b>$TIME_STR_U</b>... ⏳"
                                UPDATE_EDIT_PAYLOAD=$(jq -n --arg cid "$CHAT_ID" --arg mid "$UPDATE_MSG_ID" --arg txt "$(echo -e "$UPDATE_MSG_TEXT")" --argjson kb "$UPDATE_KEYBOARD" '{chat_id: $cid, message_id: $mid, text: $txt, parse_mode: "HTML", reply_markup: $kb}')
                                
                                UPDATE_RESP=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/editMessageText" -H "Content-Type: application/json" -d "$UPDATE_EDIT_PAYLOAD")
                            [[ $(echo "$UPDATE_RESP" | jq -r '.ok // false') != "true" ]] && echo "[$(date '+%H:%M:%S')] UPDATE ERROR: $UPDATE_RESP" >> "$log"
                                PREV_TIME_STR_U="$TIME_STR_U"
                            fi
                            UPDATE_COUNTER=0
                        fi
                        
                        [ $UPDATE_SECONDS -le 0 ] && break 2
                        
                        # Check dei pulsanti solo ogni 4 secondi (ogni 4ª iterazione)
                        if [ $((i % 4)) -eq 0 ]; then
                            RESPONSE=$(curl -s --connect-timeout 1 --max-time 1 "https://api.telegram.org/bot$TOKEN/getUpdates?offset=$OFFSET&timeout=0")
                            if apps_update_confirmation_pending; then
                                APPS_UPDATE_CONFIRMATION_PENDING=1
                                break 2
                            fi
                            NEW_OFFSET=$(echo "$RESPONSE" | jq '.result[-1].update_id // empty')
                            [ -n "$NEW_OFFSET" ] && OFFSET=$((NEW_OFFSET + 1))
                            
                            CB_DATA=$(echo "$RESPONSE" | jq -r '.result[-1].callback_query.data // empty')
                            CB_ID=$(echo "$RESPONSE" | jq -r '.result[-1].callback_query.id // empty')
                            CB_SENDER=$(echo "$RESPONSE" | jq -r '.result[-1].callback_query.from.id // empty')
                            if [[ -z "$CB_DATA" ]]; then
                                take_queued_inactivity_callback
                            fi
                            
                            if [ -n "$CB_DATA" ]; then
                                if ! is_authorized_callback "$CB_SENDER"; then
                                    [[ -n "$CB_ID" ]] && answer_cb "$CB_ID" "Unauthorized." true
                                    continue
                                fi
                                [[ -n "$CB_ID" ]] && answer_cb "$CB_ID"
                                
                                if [ "$CB_DATA" == "skip_updates" ]; then
                                    SKIP_UPDATE=1
                                    break 2
                                elif [ "$CB_DATA" == "update_now" ]; then
                                    UPDATE_SECONDS=0
                                    break 2
                                fi
                            fi
                        fi
                        
                        sleep 1
                    done
                done
                clear_inactivity_callback_message
                
                if (( APPS_UPDATE_CONFIRMATION_PENDING )); then
                    tg_edit "$CHAT_ID" "$UPDATE_MSG_ID" "⏸️ <b>Shutdown postponed</b>
An app update confirmation is pending. The shutdown countdown will restart on the next inactivity check."
                    echo "[$(date '+%H:%M:%S')] Shutdown countdown deferred for app update confirmation" >> "$log"
                    echo "$rx $tx" > "$stats_file"
                    exit 0
                fi

                if [ "$SKIP_UPDATE" -eq 1 ]; then
                    if [[ -n "$UPDATE_MSG_ID" ]]; then
                        DONE_MSG="📦 <b>TrueNAS App Updates</b>\n❌ <i>Updates skipped by user.</i>\nProceeding to shutdown flow..."
                        SKIP_RESP=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/editMessageText" -H "Content-Type: application/json" -d "$(jq -n --arg cid "$CHAT_ID" --arg mid "$UPDATE_MSG_ID" --arg txt "$(echo -e "$DONE_MSG")" '{chat_id: $cid, message_id: $mid, text: $txt, parse_mode: "HTML"}')")
                        [[ $(echo "$SKIP_RESP" | jq -r '.ok // false') != "true" ]] && echo "[$(date '+%H:%M:%S')] SKIP_UPDATES ERROR: $SKIP_RESP" >> "$log"
                    fi
                    sleep 3
                else
                    if apps_update_all "$APPS_TO_UPDATE" "$CHAT_ID" "$UPDATE_MSG_ID" "$log"; then
                        DONE_MSG="📦 <b>TrueNAS App Updates</b>\n✅ Updates completed successfully for:$APP_LIST\n\nProceeding to idle shutdown..."
                    else
                        DONE_MSG="📦 <b>TrueNAS App Updates</b>\n⚠️ One or more updates failed for:$APP_LIST\n\nProceeding to idle shutdown..."
                    fi
                    if [[ -n "$UPDATE_MSG_ID" ]]; then
                        echo "[$(date '+%H:%M:%S')] Sending completion message to Telegram (MSG_ID: $UPDATE_MSG_ID)" >> "$log"
                        DONE_RESP=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/editMessageText" -H "Content-Type: application/json" -d "$(jq -n --arg cid "$CHAT_ID" --arg mid "$UPDATE_MSG_ID" --arg txt "$(echo -e "$DONE_MSG")" '{chat_id: $cid, message_id: $mid, text: $txt, parse_mode: "HTML"}')")
                        [[ $(echo "$DONE_RESP" | jq -r '.ok // false') != "true" ]] && echo "[$(date '+%H:%M:%S')] DONE_UPDATES ERROR: $DONE_RESP" >> "$log"
                    else
                        echo "[$(date '+%H:%M:%S')] WARNING: UPDATE_MSG_ID is empty! Cannot send completion message" >> "$log"
                    fi
                    sleep 3
                fi
            fi

            # request user confirmation with countdown and buttons

            echo "IDLE detected - starting MM:SS countdown" >> "$log"
            rm -f "$stats_file"

            TOTAL_SECONDS=$((WAIT_MINUTES * 60))

            KEYBOARD_DEFAULT='{"inline_keyboard": [[{"text": "❌ CANCEL SHUTDOWN", "callback_data": "cancel_shutdown"}], [{"text": "⚡ SHUTDOWN NOW", "callback_data": "ask_shutdown_now"}], [{"text": "🕒 SET NEXT CHECK TIME", "callback_data": "ask_schedule"}]]}'
            KEYBOARD_CONFIRM='{"inline_keyboard": [[{"text": "✅ YES (Shutdown)", "callback_data": "confirm_yes"}, {"text": "⛔ NO (Go Back)", "callback_data": "confirm_no"}]]}'

            UI_STATE="default"

            # --- INITIAL MESSAGE ---
            M=$((TOTAL_SECONDS / 60))
            S=$((TOTAL_SECONDS % 60))
            TIME_STR=$(printf "%02d:%02d" $M $S)

            MSG_INIT="⚠️ *TrueNAS is Inactive ($HOSTNAME)*
The system will shut down in *$TIME_STR*... ⏳
Select an option below:"

            PAYLOAD=$(jq -n --arg cid "$CHAT_ID" --arg txt "$MSG_INIT" --argjson kb "$KEYBOARD_DEFAULT" \
            '{chat_id: $cid, text: $txt, parse_mode: "Markdown", reply_markup: $kb}')

            OFFSET=$(curl -s "https://api.telegram.org/bot$TOKEN/getUpdates" | jq '.result[-1].update_id // 0')
            OFFSET=$((OFFSET + 1))
            SEND_RES=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/sendMessage" -H "Content-Type: application/json" -d "$PAYLOAD")
            MAIN_MSG_ID=$(echo "$SEND_RES" | jq '.result.message_id')
            if ! set_inactivity_callback_message "$MAIN_MSG_ID"; then
                echo "[$(date '+%H:%M:%S')] Unable to register the shutdown prompt for callbacks" >> "$log"
            fi

            if apps_update_confirmation_pending; then
                tg_edit "$CHAT_ID" "$MAIN_MSG_ID" "⏸️ *Shutdown postponed.* An app update confirmation is pending."
                echo "[$(date '+%H:%M:%S')] Shutdown countdown deferred for app update confirmation" >> "$log"
                echo "$rx $tx" > "$stats_file"
                exit 0
            fi

            CANCELLED=0
            NEXT_CHECK_TS=""
            UPDATE_COUNTER=0
            
            # --- INITIAL VALUES FOR COMPARISON ---
            M=$((TOTAL_SECONDS / 60))
            S=$((TOTAL_SECONDS % 60))
            PREV_TIME_STR=$(printf "%02d:%02d" $M $S)
            PREV_UI_STATE="$UI_STATE"

            # --- COUNTDOWN LOOP ---
            APPS_UPDATE_CONFIRMATION_PENDING=0
            while [ $TOTAL_SECONDS -gt 0 ]; do
                if apps_update_confirmation_pending; then
                    APPS_UPDATE_CONFIRMATION_PENDING=1
                    break
                fi
                # --- BUTTON HANDLING LOOP ---
                for i in {1..10}; do
                    # Decrementa il timer SUBITO all'inizio
                    TOTAL_SECONDS=$((TOTAL_SECONDS - 1))
                    UPDATE_COUNTER=$((UPDATE_COUNTER + 1))
                    
                    # Aggiorna il messaggio solo ogni 10 secondi e solo se il tempo è cambiato
                    if [ $UPDATE_COUNTER -ge 10 ] || [ "$UI_STATE" != "$PREV_UI_STATE" ]; then
                        M=$((TOTAL_SECONDS / 60))
                        S=$((TOTAL_SECONDS % 60))
                        TIME_STR=$(printf "%02d:%02d" $M $S)

                                                NL=$'\n'
                        HEADER="⚠️ *TrueNAS is Inactive ($HOSTNAME)*${NL}The system will shut down in *$TIME_STR*... ⏳"

                        case "$UI_STATE" in
                            confirm)
                                CURRENT_KEYBOARD="$KEYBOARD_CONFIRM"
                                MSG_TEXT="${HEADER}${NL}❓ *Are you sure you want to shut down NOW?*"
                                ;;
                            schedule)
                                CURRENT_KEYBOARD=$(build_schedule_keyboard)
                                MSG_TEXT="${HEADER}${NL}🕒 *Pick the time of the next shutdown check.*${NL}The shutdown is cancelled and every check before that time is ignored."
                                ;;
                            *)
                                CURRENT_KEYBOARD="$KEYBOARD_DEFAULT"
                                MSG_TEXT="${HEADER}${NL}Select an option below:"
                                ;;
                        esac

                        # Aggiorna solo se il tempo o lo stato UI è cambiato
                        if [ "$TIME_STR" != "$PREV_TIME_STR" ] || [ "$UI_STATE" != "$PREV_UI_STATE" ]; then
                            EDIT_PAYLOAD=$(jq -n --arg cid "$CHAT_ID" --arg mid "$MAIN_MSG_ID" --arg txt "$MSG_TEXT" --argjson kb "$CURRENT_KEYBOARD" \
                            '{chat_id: $cid, message_id: $mid, text: $txt, parse_mode: "Markdown", reply_markup: $kb}')
                            
                            COUNTDOWN_RESP=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/editMessageText" -H "Content-Type: application/json" -d "$EDIT_PAYLOAD")
                            [[ $(echo "$COUNTDOWN_RESP" | jq -r '.ok // false') != "true" ]] && echo "[$(date '+%H:%M:%S')] COUNTDOWN ERROR: $COUNTDOWN_RESP" >> "$log"
                            PREV_TIME_STR="$TIME_STR"
                            PREV_UI_STATE="$UI_STATE"
                        fi
                        UPDATE_COUNTER=0
                    fi

                    [ $TOTAL_SECONDS -le 0 ] && break 2

                    # Check dei pulsanti solo ogni 4 secondi (ogni 4ª iterazione)
                    if [ $((i % 4)) -eq 0 ]; then
                        RESPONSE=$(curl -s --connect-timeout 1 --max-time 1 "https://api.telegram.org/bot$TOKEN/getUpdates?offset=$OFFSET&timeout=0")
                        if apps_update_confirmation_pending; then
                            APPS_UPDATE_CONFIRMATION_PENDING=1
                            break 2
                        fi
                        
                        NEW_OFFSET=$(echo "$RESPONSE" | jq '.result[-1].update_id // empty')
                        [ -n "$NEW_OFFSET" ] && OFFSET=$((NEW_OFFSET + 1))

                        CB_DATA=$(echo "$RESPONSE" | jq -r '.result[-1].callback_query.data // empty')
                        CB_ID=$(echo "$RESPONSE" | jq -r '.result[-1].callback_query.id // empty')
                        CB_SENDER=$(echo "$RESPONSE" | jq -r '.result[-1].callback_query.from.id // empty')
                        if [[ -z "$CB_DATA" ]]; then
                            take_queued_inactivity_callback
                        fi

                        if [ -n "$CB_DATA" ]; then
                            if ! is_authorized_callback "$CB_SENDER"; then
                                [[ -n "$CB_ID" ]] && answer_cb "$CB_ID" "Unauthorized." true
                                continue
                            fi
                            [[ -n "$CB_ID" ]] && answer_cb "$CB_ID"

                            if [ "$CB_DATA" == "cancel_shutdown" ]; then
                                CANCELLED=1
                                break 2
                            elif [ "$CB_DATA" == "ask_shutdown_now" ]; then
                                UI_STATE="confirm"
                                break 
                            elif [ "$CB_DATA" == "confirm_yes" ]; then
                                TOTAL_SECONDS=0
                                break 2 
                            elif [ "$CB_DATA" == "confirm_no" ]; then
                                UI_STATE="default"
                                break 
                            elif [ "$CB_DATA" == "ask_schedule" ]; then
                                UI_STATE="schedule"
                                break
                            elif [ "$CB_DATA" == "schedule_back" ]; then
                                UI_STATE="default"
                                break
                            elif [[ "$CB_DATA" == sched_* ]]; then
                                SEL_TS="${CB_DATA#sched_}"
                                NOW_SEL=$(date +%s)
                                if [[ "$SEL_TS" =~ ^[0-9]+$ ]] && [ "$SEL_TS" -gt "$NOW_SEL" ] && [ "$SEL_TS" -le $((NOW_SEL + MAX_POSTPONE_HOURS * 3600)) ]; then
                                    NEXT_CHECK_TS="$SEL_TS"
                                    break 2
                                fi
                            fi
                        fi
                    fi
                    
                    sleep 1 
                done
            done
            clear_inactivity_callback_message

            if (( APPS_UPDATE_CONFIRMATION_PENDING )); then
                tg_edit "$CHAT_ID" "$MAIN_MSG_ID" "⏸️ *Shutdown postponed.* An app update confirmation is pending."
                echo "[$(date '+%H:%M:%S')] Shutdown countdown deferred for app update confirmation" >> "$log"
                echo "$rx $tx" > "$stats_file"
                exit 0
            fi

            # --- CANCEL HANDLING ---
            if [ "$CANCELLED" -eq 1 ]; then
                curl -s -X POST "https://api.telegram.org/bot$TOKEN/editMessageText" \
                     -H "Content-Type: application/json" \
                 -d "$(jq -n --arg cid "$CHAT_ID" --arg mid "$MAIN_MSG_ID" '{chat_id: $cid, message_id: $mid, text: "✅ *Shutdown Cancelled!* The NAS will stay online.", parse_mode: "Markdown"}')" 2>&1 | jq -r 'if .ok != true then . else empty end' >> "$log"
                exit 0
            fi
            # --- POSTPONED NEXT CHECK HANDLING ---
            if [ -n "$NEXT_CHECK_TS" ]; then
                echo "$NEXT_CHECK_TS" > "$next_check_file"
                NEXT_CHECK_LABEL=$(date -d "@$NEXT_CHECK_TS" '+%H:%M (%d/%m/%Y)')
                echo "[$(date '+%H:%M:%S')] Shutdown cancelled - next check scheduled at $NEXT_CHECK_LABEL" >> "$log"
                curl -s -X POST "https://api.telegram.org/bot$TOKEN/editMessageText" \
                    -H "Content-Type: application/json" \
                    -d "$(jq -n --arg cid "$CHAT_ID" --arg mid "$MAIN_MSG_ID" --arg txt "🕒 *Shutdown postponed.* Next check at *$NEXT_CHECK_LABEL*. Every check before then will be ignored." '{chat_id: $cid, message_id: $mid, text: $txt, parse_mode: "Markdown"}')" 2>&1 | jq -r 'if .ok != true then . else empty end' >> "$log"
                exit 0
            fi
            # --- FINAL SHUTDOWN MESSAGE ---
            curl -s -X POST "https://api.telegram.org/bot$TOKEN/editMessageText" \
                 -H "Content-Type: application/json" \
                 -d "$(jq -n --arg cid "$CHAT_ID" --arg mid "$MAIN_MSG_ID" '{chat_id: $cid, message_id: $mid, text: "💤 *Shutting down now.* Goodbye! 👋", parse_mode: "Markdown"}')" 2>&1 | jq -r 'if .ok != true then . else empty end' >> "$log"

            "$BOT_DIR/shutdown-tapo_timer/shutdown-tapo_timer.sh"
            
        else
            # --- MAINTENANCE BLOCK (SCRUB / SMART) ---
            LAST_UPDATE=$(date "+%H:%M:%S %d/%m/%Y")
            
            if [[ "$scrub" -eq 1 && "$smart_running" -eq 1 ]]; then
                TASK_TITLE="Scrub & S.M.A.R.T."
            elif [[ "$scrub" -eq 1 ]]; then
                TASK_TITLE="ZFS Scrub Active"
            elif [[ "$smart_running" -eq 1 ]]; then
                TASK_TITLE="S.M.A.R.T. Test Active"
            fi
            
            BLOCKED_MSG="🛡️ <b>TrueNAS $TASK_TITLE ($HOSTNAME)</b>\nShutdown paused for active tasks:\n"
            if [[ "$scrub" -eq 1 ]]; then
                BLOCKED_MSG+="\n🔄 <b>ZFS Scrub</b>\n"
                BLOCKED_MSG+="$SCRUB_MSG\n"
            fi

            # --- SMART SECTION ---
            if [[ "$smart_running" -eq 1 ]]; then
                BLOCKED_MSG+="\n💿 <b>S.M.A.R.T. Tests</b>\n"
                BLOCKED_MSG+="$SMART_MSG\n"
            fi
            BLOCKED_MSG+="\n\n<i>Last update: $LAST_UPDATE</i>"
            
            # Try to update existing message if ID is available
            if [[ -n "$p_msg_id" ]]; then
                EDIT_PAYLOAD=$(jq -n --arg cid "$CHAT_ID" --arg mid "$p_msg_id" --arg txt "$(echo -e "$BLOCKED_MSG")" '{chat_id: $cid, message_id: $mid, text: $txt, parse_mode: "HTML"}')
                API_RESP=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/editMessageText" -H "Content-Type: application/json" -d "$EDIT_PAYLOAD")
                
                if [ "$(echo "$API_RESP" | jq -r '.ok')" != "true" ]; then
                    echo "[$(date '+%H:%M:%S')] MAINTENANCE UPDATE ERROR: $API_RESP" >> "$log"
                    NEW_MSG_ID=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/sendMessage" -H "Content-Type: application/json" -d "$(jq -n --arg cid "$CHAT_ID" --arg txt "$(echo -e "$BLOCKED_MSG")" '{chat_id: $cid, text: $txt, parse_mode: "HTML"}')" | jq -r '.result.message_id // empty')
                    echo "$rx $tx $NEW_MSG_ID" > "$stats_file"
                else
                    echo "$rx $tx $p_msg_id" > "$stats_file"
                fi
            else
                NEW_MSG_ID=$(curl -s -X POST "https://api.telegram.org/bot$TOKEN/sendMessage" -H "Content-Type: application/json" -d "$(jq -n --arg cid "$CHAT_ID" --arg txt "$(echo -e "$BLOCKED_MSG")" '{chat_id: $cid, text: $txt, parse_mode: "HTML"}')" | jq -r '.result.message_id // empty')
                echo "$rx $tx $NEW_MSG_ID" > "$stats_file"
            fi
        fi
    fi
else
    echo "$rx $tx" > "$stats_file"
fi

exit 0