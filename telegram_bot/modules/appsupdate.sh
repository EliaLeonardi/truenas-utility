# TrueNAS application update helpers.

APPS_UPDATE_PENDING_CHAT_ID=""
APPS_UPDATE_PENDING_MESSAGE_ID=""
APPS_UPDATE_PENDING_IDS=""

apps_update_confirmation_pending() {
    local owner_pid=""
    [[ -r "$APPS_UPDATE_PENDING_FILE" ]] || return 1
    IFS= read -r owner_pid < "$APPS_UPDATE_PENDING_FILE"
    if [[ "$owner_pid" =~ ^[0-9]+$ ]] && kill -0 "$owner_pid" 2>/dev/null; then
        return 0
    fi
    rm -f "$APPS_UPDATE_PENDING_FILE"
    return 1
}

apps_updates_available() {
    local apps_json
    apps_json=$(midclt call app.query 2>/dev/null) || {
        echo "Unable to query TrueNAS applications for updates." >&2
        return 1
    }
    if ! jq -e 'type == "array"' <<< "$apps_json" >/dev/null 2>&1; then
        echo "TrueNAS returned an invalid application list while checking updates." >&2
        return 1
    fi

    jq -r '.[] | select(.upgrade_available == true or .update_available == true) | .id // empty' <<< "$apps_json"
}

apps_update_log() {
    local log_file=$1 message=$2
    [[ -n "$log_file" ]] || return 0
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$message" >> "$log_file"
}

apps_update_all() {
    local app_ids=$1 chat_id=${2:-} message_id=${3:-} log_file=${4:-}
    local app job_id app_json app_state upgrade_available update_available max_wait
    local failed=0

    if [[ -z "$app_ids" ]]; then
        echo "apps_update_all: application IDs are required" >&2
        return 2
    fi
    if [[ -n "$log_file" ]]; then
        mkdir -p "$(dirname "$log_file")" || return 1
    fi

    while IFS= read -r app; do
        [[ -n "$app" ]] || continue
        apps_update_log "$log_file" "Starting update for $app"
        if [[ -n "$chat_id" && -n "$message_id" ]]; then
            tg_edit "$chat_id" "$message_id" "📦 <b>TrueNAS App Updates</b>
Updating <code>$(esc "$app")</code>... ⏳" || apps_update_log "$log_file" "Unable to update Telegram progress for $app"
        fi

        job_id=$(midclt call app.upgrade "$app" 2>/dev/null)
        if [[ ! "$job_id" =~ ^[0-9]+$ ]]; then
            apps_update_log "$log_file" "Failed to start update for $app (job ID: ${job_id:-empty})"
            (( failed += 1 ))
            continue
        fi
        if ! midclt call core.job_wait "$job_id" >/dev/null 2>&1; then
            apps_update_log "$log_file" "Update job $job_id failed for $app"
            (( failed += 1 ))
            continue
        fi

        max_wait=270
        while (( max_wait > 0 )); do
            app_json=$(midclt call app.query "[[\"id\", \"=\", \"$app\"]]" 2>/dev/null) || app_json=""
            if jq -e 'type == "array" and length > 0' <<< "$app_json" >/dev/null 2>&1; then
                app_state=$(jq -r '.[0].state // "UNKNOWN"' <<< "$app_json" | tr '[:lower:]' '[:upper:]')
                upgrade_available=$(jq -r '.[0].upgrade_available // false' <<< "$app_json")
                update_available=$(jq -r '.[0].update_available // false' <<< "$app_json")
                if [[ ("$app_state" == "ACTIVE" || "$app_state" == "STOPPED" || "$app_state" == "RUNNING") &&
                    "$upgrade_available" == "false" && "$update_available" == "false" ]]; then
                    break
                fi
            else
                app_state="UNKNOWN"
                upgrade_available="unknown"
                update_available="unknown"
            fi
            sleep 10
            (( max_wait -= 1 ))
        done

        if (( max_wait == 0 )); then
            apps_update_log "$log_file" "Timed out waiting for $app (state: $app_state, upgrade: $upgrade_available, update: $update_available)"
            (( failed += 1 ))
        else
            apps_update_log "$log_file" "Update completed for $app"
        fi
    done <<< "$app_ids"

    return "$(( failed > 0 ))"
}

apps_update_command() {
    local app_ids app_list="" app message_id keyboard

    if [[ -n "$APPS_UPDATE_PENDING_MESSAGE_ID" ]]; then
        tg_send "$MSG_CHAT_ID" "An application update confirmation is already pending." > /dev/null
        return 0
    fi
    if apps_update_confirmation_pending; then
        tg_send "$MSG_CHAT_ID" "An application update confirmation is already pending." > /dev/null
        return 0
    fi
    if ! app_ids=$(apps_updates_available); then
        tg_send "$MSG_CHAT_ID" "⚠️ Unable to check TrueNAS application updates." > /dev/null
        return 1
    fi
    if [[ -z "$app_ids" ]]; then
        tg_send "$MSG_CHAT_ID" "✅ No TrueNAS application updates are available." > /dev/null
        return 0
    fi

    while IFS= read -r app; do
        [[ -n "$app" ]] && app_list+=$'\n'"• <code>$(esc "$app")</code>"
    done <<< "$app_ids"
    keyboard=$(jq -cn '[[{text:"❌ Cancel",callback_data:"apps_update_cancel"},{text:"✅ Update now",callback_data:"apps_update_confirm"}]]')
    printf '%s\n' "$$" > "$APPS_UPDATE_PENDING_FILE" || {
        echo "Unable to create application update confirmation lock" >&2
        return 1
    }
    message_id=$(tg_send "$MSG_CHAT_ID" "📦 <b>TrueNAS App Updates</b>
Updates available for:$app_list

Do you want to install these updates?" "$keyboard" false)
    if [[ -z "$message_id" || "$message_id" == "null" ]]; then
        rm -f "$APPS_UPDATE_PENDING_FILE"
        echo "Unable to send application update status to Telegram" >&2
        return 1
    fi

    APPS_UPDATE_PENDING_CHAT_ID=$MSG_CHAT_ID
    APPS_UPDATE_PENDING_MESSAGE_ID=$message_id
    APPS_UPDATE_PENDING_IDS=$app_ids
}

apps_update_callback() {
    local log_file="$INACTIVITY_SHUTDOWN_LOG_DIR/apps-update.log"
    local app_list="" app update_result

    case "$CALLBACK_DATA" in
        apps_update_confirm|apps_update_cancel) ;;
        *) return 1 ;;
    esac

    if [[ "$CB_CHAT_ID" != "$APPS_UPDATE_PENDING_CHAT_ID" ||
          "$CB_MSG_ID" != "$APPS_UPDATE_PENDING_MESSAGE_ID" ||
          -z "$APPS_UPDATE_PENDING_MESSAGE_ID" ]]; then
        answer_cb "$CALLBACK_ID" "This update confirmation has expired." true
        return 0
    fi

    answer_cb "$CALLBACK_ID"
    if [[ "$CALLBACK_DATA" == "apps_update_cancel" ]]; then
        rm -f "$APPS_UPDATE_PENDING_FILE"
        APPS_UPDATE_PENDING_CHAT_ID=""
        APPS_UPDATE_PENDING_MESSAGE_ID=""
        APPS_UPDATE_PENDING_IDS=""
        tg_edit "$CB_CHAT_ID" "$CB_MSG_ID" "🟡 <b>Application updates cancelled.</b>"
        return $?
    fi

    while IFS= read -r app; do
        [[ -n "$app" ]] && app_list+=$'\n'"• <code>$(esc "$app")</code>"
    done <<< "$APPS_UPDATE_PENDING_IDS"

    if apps_update_all "$APPS_UPDATE_PENDING_IDS" "$CB_CHAT_ID" "$CB_MSG_ID" "$log_file"; then
        update_result="✅ All confirmed application updates completed."
    else
        update_result="⚠️ One or more application updates failed. Check the update log."
    fi

    rm -f "$APPS_UPDATE_PENDING_FILE"
    APPS_UPDATE_PENDING_CHAT_ID=""
    APPS_UPDATE_PENDING_MESSAGE_ID=""
    APPS_UPDATE_PENDING_IDS=""
    tg_edit "$CB_CHAT_ID" "$CB_MSG_ID" "📦 <b>TrueNAS App Updates</b>
$update_result$app_list" || {
        echo "Unable to send application update result to Telegram" >&2
        return 1
    }
}
