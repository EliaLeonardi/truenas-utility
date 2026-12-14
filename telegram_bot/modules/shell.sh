# Root command: /shell
SSH_TARGET=""          # Empty runs locally with "sudo -n bash -c".
                       # For example, "root@127.0.0.1" uses SSH (passwordless key required).
SSH_KEY=""             # Optional private SSH key path.
SHELL_MAX_SEC=600      # Maximum command duration.
EDIT_INTERVAL=2        # Seconds between output checks.
SHELL_MAX_FAILS=3      # Wrong passwords allowed before locking.
SHELL_LOCK_SEC=300     # Lock duration.

SHELL_OUT="$RUN_DIR/shell_out.txt"
SHELL_RC="$RUN_DIR/shell_rc.txt"
SHELL_PID_FILE="$RUN_DIR/shell_pid.txt"

# State: idle | waiting_pass | waiting_cmd | waiting_confirm | running
SHELL_STATE="idle"
SHELL_CHAT_ID=""
SHELL_MSG_ID=""
SHELL_CMD=""
SHELL_FAILS=0
SHELL_LOCK_UNTIL=0

SHELL_KB_CANCEL='[[{"text":"❌ Cancel","callback_data":"shell_cancel|x"}]]'
SHELL_KB_CONFIRM='[[{"text":"✅ Run as root","callback_data":"shell_ok|x"},{"text":"❌ Cancel","callback_data":"shell_cancel|x"}]]'
SHELL_KB_RUN='[[{"text":"⛔ Stop","callback_data":"shell_stop|x"}]]'
SHELL_KB_DONE='[[{"text":"🖥️ New command","callback_data":"shell_new|x"},{"text":"🔒 Close session","callback_data":"shell_cancel|x"}]]'
SHELL_KB_BACK='[[{"text":"🔒 Close session","callback_data":"shell_cancel|x"}]]'

# The last argument passed to RUNNER is the command string.
if [[ -n "$SSH_TARGET" ]]; then
    RUNNER=(ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new)
    [[ -n "$SSH_KEY" ]] && RUNNER+=(-i "$SSH_KEY")
    RUNNER+=("$SSH_TARGET")
else
    RUNNER=(sudo -n bash -c)
fi

# Exit code: 0 = correct | 7 = wrong | 127 = unix_chkpwd not found | other = error
CHKPWD_SNIPPET='for b in /sbin/unix_chkpwd /usr/sbin/unix_chkpwd; do [ -x "$b" ] && { "$b" root nonull && exit 0; exit 7; }; done; exit 127'
verify_root_password() {
    [[ -z "$1" ]] && return 7
    printf '%s\0' "$1" | timeout 10 "${RUNNER[@]}" "$CHKPWD_SNIPPET" > /dev/null 2>&1
}


shell_prompt_text() {
    printf "🖥️ <b>Root command</b>\n✅ Password accepted.\n\nSend the command to run as <b>root</b> in your next message.\n<i>Non-interactive commands only (no stdin, no TTY).</i>"
}

# shell_enter send|edit prompts for the password; do not call it inside $(...).
shell_enter() {
    local mode=$1 text kb left
    left=$(( SHELL_LOCK_UNTIL - $(date +%s) ))
    if (( left > 0 )); then
        SHELL_STATE="idle"
        printf -v text "🔒 <b>Root command locked</b>\n\nToo many wrong passwords. Try again in %ss." "$left"
        kb=$SHELL_KB_BACK
    else
        SHELL_STATE="waiting_pass"
        printf -v text "🔐 <b>Root command</b>\n\nSend the <b>root password</b> in your next message.\n<i>The message is deleted from the chat right after the check.</i>"
        kb=$SHELL_KB_CANCEL
    fi
    if [[ "$mode" == "send" ]]; then
        SHELL_MSG_ID=$(tg_send "$SHELL_CHAT_ID" "$text" "$kb")
    else
        tg_edit "$SHELL_CHAT_ID" "$SHELL_MSG_ID" "$text" "$kb"
    fi
}

shell_command() {
    if [[ "$SHELL_STATE" == "running" ]]; then
        tg_send "$MSG_CHAT_ID" "⏳ A root command is still running." > /dev/null
        return
    fi
    SHELL_CHAT_ID="$MSG_CHAT_ID"
    shell_enter send
}

# True when the received message is the expected password or command.
shell_wants_text() {
    [[ "$SHELL_STATE" == "waiting_pass" || "$SHELL_STATE" == "waiting_cmd" ]] &&
    [[ -n "$MESSAGE_TEXT" && "$MESSAGE_TEXT" != /* && "$MSG_CHAT_ID" == "$SHELL_CHAT_ID" ]]
}

shell_handle_text() {
    if [[ "$SHELL_STATE" == "waiting_pass" ]]; then
        shell_handle_password
    else
        SHELL_CMD="$MESSAGE_TEXT"
        SHELL_STATE="waiting_confirm"
        local text
        printf -v text '⚠️ <b>Confirm root execution</b>\n\n<pre>%s</pre>\n\nRun this command as <b>root</b>?' "$(esc "${SHELL_CMD:0:500}")"
        tg_edit "$SHELL_CHAT_ID" "$SHELL_MSG_ID" "$text" "$SHELL_KB_CONFIRM"
    fi
}

shell_handle_password() {
    tg_delete "$MSG_CHAT_ID" "$MSG_ID"
    verify_root_password "$MESSAGE_TEXT"
    local rc=$? text
    MESSAGE_TEXT=""

    if (( rc == 0 )); then
        SHELL_FAILS=0
        SHELL_STATE="waiting_cmd"
        tg_edit "$SHELL_CHAT_ID" "$SHELL_MSG_ID" "$(shell_prompt_text)" "$SHELL_KB_CANCEL"
    elif (( rc == 7 )); then
        SHELL_FAILS=$((SHELL_FAILS + 1))
        if (( SHELL_FAILS >= SHELL_MAX_FAILS )); then
            SHELL_FAILS=0
            SHELL_LOCK_UNTIL=$(( $(date +%s) + SHELL_LOCK_SEC ))
            shell_enter edit
        else
            printf -v text "❌ <b>Wrong password</b> (%s/%s)\n\nSend the <b>root password</b> again, or cancel." "$SHELL_FAILS" "$SHELL_MAX_FAILS"
            tg_edit "$SHELL_CHAT_ID" "$SHELL_MSG_ID" "$text" "$SHELL_KB_CANCEL"
        fi
    else
        SHELL_STATE="idle"
        printf -v text "⚠️ <b>Could not verify the password</b> (exit code %s).\n\nCheck that the bot can run <code>sudo -n</code> and that <code>unix_chkpwd</code> exists." "$rc"
        tg_edit "$SHELL_CHAT_ID" "$SHELL_MSG_ID" "$text" "$SHELL_KB_BACK"
    fi
}

shell_callback() {
    if [[ "$CB_MSG_ID" != "$SHELL_MSG_ID" ]]; then
        answer_cb "$CALLBACK_ID" "This root command panel is no longer active. Send /shell" true
        return
    fi

    case "${CALLBACK_DATA%%|*}" in
        shell_ok)
            if [[ "$SHELL_STATE" == "waiting_confirm" && -n "$SHELL_CMD" ]]; then
                SHELL_STATE="running"
                rm -f "$SHELL_RC" "$SHELL_PID_FILE"   # Clear old status before starting in the background.
                answer_cb "$CALLBACK_ID" "Running as root..."
                run_shell_live "$SHELL_CHAT_ID" "$SHELL_MSG_ID" "$SHELL_CMD" 3<&- &
            else
                answer_cb "$CALLBACK_ID" "Nothing to confirm" true
            fi
            ;;
        shell_stop)
            if [[ "$SHELL_STATE" == "running" && -f "$SHELL_PID_FILE" ]]; then
                kill -TERM "$(cat "$SHELL_PID_FILE")" 2>/dev/null
                answer_cb "$CALLBACK_ID" "Stopping..."
            else
                answer_cb "$CALLBACK_ID" "No command running" true
            fi
            ;;
        shell_new|shell_cancel)
            if [[ "$SHELL_STATE" == "running" ]]; then
                answer_cb "$CALLBACK_ID" "A root command is still running" true
                return
            fi
            SHELL_CMD=""
            if [[ "$CALLBACK_DATA" == shell_new* ]]; then
                shell_enter edit
            else
                SHELL_STATE="idle"
                local text
                printf -v text "🔒 <b>Root command</b>\n\nSession closed."
                tg_edit "$CB_CHAT_ID" "$CB_MSG_ID" "$text"
            fi
            answer_cb "$CALLBACK_ID"
            ;;
        *)
            answer_cb "$CALLBACK_ID"
            ;;
    esac
}

shell_refresh_state() {
    if [[ "$SHELL_STATE" == "running" && -f "$SHELL_RC" ]]; then
        SHELL_STATE="idle"
    fi
}

# Clean output (ANSI, carriage returns, control characters), escape HTML, and retain the last ~3500 characters.
clean_output() {
    tail -c 20000 "$SHELL_OUT" 2>/dev/null \
    | tr '\r' '\n' \
    | sed -E 's/\x1b\[[0-9;?]*[a-zA-Z]//g' \
    | tr -d '\000-\010\013\014\016-\037' \
    | iconv -c -f UTF-8 -t UTF-8 \
    | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
    | tail -c 3500 \
    | sed '1s/^[a-z]\{1,4\};//'
}

# Run the command in the background and update the message when the output changes.
run_shell_live() {
    local chat_id=$1 msg_id=$2 cmd=$3
    local shown_cmd
    shown_cmd=$(esc "${cmd:0:300}")
    : > "$SHELL_OUT"

    (
        timeout --kill-after=5 "$SHELL_MAX_SEC" "${RUNNER[@]}" "$cmd" </dev/null >"$SHELL_OUT" 2>&1 &
        echo $! > "$SHELL_PID_FILE"
        wait $!
        echo $? > "$SHELL_RC"
    ) &

    local last_hash="" done_flag=false fails=0
    local text body rc status_line kb hash

    while true; do
        # Check completion before reading output so the final read is complete.
        [[ -f "$SHELL_RC" ]] && done_flag=true

        body=$(clean_output)
        [[ -z "$body" ]] && body="(no output)"

        if $done_flag; then
            rc=$(cat "$SHELL_RC")
            case "$rc" in
                0)       status_line="✅ Finished (exit code 0)" ;;
                124)     status_line="⏱️ Timed out after ${SHELL_MAX_SEC}s (exit code 124)" ;;
                143|137) status_line="⛔ Stopped (exit code $rc)" ;;
                *)       status_line="⚠️ Finished with exit code $rc" ;;
            esac
            kb=$SHELL_KB_DONE
        else
            status_line="⏳ Running..."
            kb=$SHELL_KB_RUN
        fi

        printf -v text '🖥️ <b>Root command</b>\n<pre>%s</pre>\n\n<b>Output:</b>\n<pre>%s</pre>\n%s' "$shown_cmd" "$body" "$status_line"
        hash=$(printf '%s' "$text" | md5sum | cut -d' ' -f1)

        if [[ "$hash" != "$last_hash" ]]; then
            if tg_edit "$chat_id" "$msg_id" "$text" "$kb"; then
                last_hash=$hash
                fails=0
            else
                fails=$((fails + 1))
                sleep 3
            fi
        fi

        if $done_flag && { [[ "$hash" == "$last_hash" ]] || (( fails >= 5 )); }; then
            break
        fi
        sleep "$EDIT_INTERVAL"
    done
}
