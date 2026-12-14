# Nginx Proxy Manager and TrueNAS certificate status/renewal helpers.

CERT_MANUAL_PENDING_CHAT_ID=""
CERT_MANUAL_PENDING_MESSAGE_ID=""

certificate_status() {
    local domain expiry expiry_epoch current_epoch days_left icon
    CERT_STATUS="<b>SSL Certificates Status:</b>"
    EXPIRING_CERTS=()

    for domain in $DOMAINS; do
        expiry=$(openssl x509 -enddate -noout -in "$CERT_FULLCHAIN" 2>/dev/null | cut -d= -f2)
        if [[ -n "$expiry" ]] && expiry_epoch=$(date -d "$expiry" +%s 2>/dev/null); then
            current_epoch=$(date +%s)
            days_left=$(( (expiry_epoch - current_epoch) / 86400 ))
            if (( days_left > 30 )); then icon="🟢"
            elif (( days_left > 10 )); then icon="🟡"
            else icon="🔴"
            fi
            CERT_STATUS+=$'\n'"$icon <code>$(esc "$domain")</code>: <b>$days_left days left</b>"
            (( days_left <= 30 )) && EXPIRING_CERTS+=("$domain|$days_left")
        else
            CERT_STATUS+=$'\n'"⚠️ <code>$(esc "$domain")</code>: Unable to verify"
        fi
    done
}

certificate_countdown_text() {
    printf '⚠️ <b>SSL Certificate Renewal</b>\n\nThe following certificate(s) expire soon:\n\n%b\nAutomatic renewal will start in <b>%s</b> ⏳\nPress <b>Update Now</b> to renew immediately, or <b>Cancel</b> to skip.' "$2" "$1"
}

certificate_command() {
    local keyboard message_id
    if [[ -n "$CERT_MANUAL_PENDING_MESSAGE_ID" ]]; then
        tg_send "$MSG_CHAT_ID" "A certificate renewal confirmation is already pending." > /dev/null
        return 0
    fi

    keyboard=$(jq -cn '[[{text:"❌ Cancel",callback_data:"cert_manual_cancel"},{text:"✅ Confirm",callback_data:"cert_manual_confirm"}]]')
    message_id=$(tg_send "$MSG_CHAT_ID" "🔐 <b>Manual SSL Certificate Renewal</b>

This will force-renew the NPM certificate and update the TrueNAS certificate, regardless of its current expiry date.

Do you want to continue?" "$keyboard")
    if [[ -z "$message_id" || "$message_id" == "null" ]]; then
        echo "Unable to send manual certificate renewal confirmation to Telegram" >&2
        return 1
    fi

    CERT_MANUAL_PENDING_CHAT_ID=$MSG_CHAT_ID
    CERT_MANUAL_PENDING_MESSAGE_ID=$message_id
}

certificate_callback() {
    local cert_list="" domain
    case "$CALLBACK_DATA" in
        cert_manual_cancel|cert_manual_confirm) ;;
        *) return 1 ;;
    esac

    if [[ "$CB_CHAT_ID" != "$CERT_MANUAL_PENDING_CHAT_ID" ||
          "$CB_MSG_ID" != "$CERT_MANUAL_PENDING_MESSAGE_ID" ]]; then
        answer_cb "$CALLBACK_ID" "This renewal confirmation has expired." true
        return 0
    fi

    answer_cb "$CALLBACK_ID"
    if [[ "$CALLBACK_DATA" == "cert_manual_cancel" ]]; then
        CERT_MANUAL_PENDING_CHAT_ID=""
        CERT_MANUAL_PENDING_MESSAGE_ID=""
        tg_edit "$CB_CHAT_ID" "$CB_MSG_ID" "🟡 <b>Certificate renewal cancelled.</b>"
        return 0
    fi

    for domain in $DOMAINS; do
        cert_list+="${domain}|manual"$'\n'
    done
    CERT_MANUAL_PENDING_CHAT_ID=""
    CERT_MANUAL_PENDING_MESSAGE_ID=""
    certificate_renew "$CB_CHAT_ID" "$cert_list" "$CB_MSG_ID" true
}

certificate_renew() {
    local chat_id=$1 cert_list=$2 wait_seconds=300 countdown message_id=${3:-} offset immediate=${4:-false}
    local previous_time counter=0 i response new_offset callback_data callback_id callback_message_id callback_sender_id update
    local certbot_out certbot_exit attempt new_cert new_key datestamp new_cert_name new_cert_id
    local npm_line state current_ui_cert current_ftp_cert old_cert_ids cert_id delete_failures=""
    local ui_ok=0 expiry_raw ui_port ui_line status err_snippet payload
    local ftp_ok=0 ftp_line="⚠️ FTP/SFTP TLS certificate not assigned"
    local extra_line="" extra_key extra_value extra_payload extra_check extra_ok=0 extra_failed=0
    local old_cert_ids="" cert_usage_csv=","
    local certbot_log_rate_limit=0 retry_after=""
    local list_with_icons="" entry domain days_left icon cancelled=0

    if [[ -z "$chat_id" ]]; then
        echo "certificate_renew: chat ID is required" >&2
        return 2
    fi
    if [[ -z "$DUCKDNS_TOKEN" ]]; then
        if [[ -n "$message_id" ]]; then
            tg_edit "$chat_id" "$message_id" "❌ <b>SSL Certificate Renewal — Failed</b>

DUCKDNS_TOKEN is missing from the secrets file." > /dev/null
        else
            tg_send "$chat_id" "❌ <b>SSL Certificate Renewal — Failed</b>

DUCKDNS_TOKEN is missing from the secrets file." > /dev/null
        fi
        return 1
    fi

    while IFS='|' read -r domain days_left; do
        [[ -n "$domain" ]] || continue
        if [[ "$days_left" == "manual" ]]; then
            icon="🔄"
            list_with_icons+="  • $icon <code>$(esc "$domain")</code>: <b>manual renewal</b>"$'\n'
        else
            if (( days_left <= 10 )); then icon="🔴"; else icon="🟡"; fi
            list_with_icons+="  • $icon <code>$(esc "$domain")</code>: <b>$days_left days left</b>"$'\n'
        fi
    done <<< "$cert_list"

    if [[ "$immediate" != true ]]; then
        countdown=$(certificate_countdown_text "05:00" "$list_with_icons")
        payload=$(jq -n --arg cid "$chat_id" --arg txt "$countdown" \
            '{chat_id: $cid, text: $txt, parse_mode: "HTML", reply_markup: {inline_keyboard: [[{text: "❌ Cancel", callback_data: "cert_cancel"}], [{text: "🔄 Update Now", callback_data: "cert_update_now"}]]}}')
        message_id=$(curl -sS -X POST "$TG_API/sendMessage" -H "Content-Type: application/json" -d "$payload" | jq -r '.result.message_id // empty')
        if [[ -z "$message_id" ]]; then
            echo "Unable to send certificate renewal prompt to Telegram" >&2
            return 1
        fi

        offset=$(curl -sS "$TG_API/getUpdates" | jq -r '.result[-1].update_id // 0')
        offset=$((offset + 1))
        previous_time="05:00"

        while (( wait_seconds > 0 )); do
            sleep 1
            wait_seconds=$((wait_seconds - 1))
            counter=$((counter + 1))
            if (( counter >= 10 )); then
                countdown=$(printf '%02d:%02d' "$((wait_seconds / 60))" "$((wait_seconds % 60))")
                if [[ "$countdown" != "$previous_time" ]]; then
                    tg_edit "$chat_id" "$message_id" "$(certificate_countdown_text "$countdown" "$list_with_icons")" \
                        "$(jq -cn '[ [{text:"❌ Cancel",callback_data:"cert_cancel"}], [{text:"🔄 Update Now",callback_data:"cert_update_now"}] ]')"
                    previous_time=$countdown
                fi
                counter=0
            fi

            if (( wait_seconds % 4 == 0 )); then
                response=$(curl -sS --connect-timeout 1 --max-time 2 "$TG_API/getUpdates?offset=$offset&timeout=0")
                new_offset=$(jq -r '.result[-1].update_id // empty' <<< "$response")
                [[ -n "$new_offset" ]] && offset=$((new_offset + 1))
                while IFS= read -r update; do
                    callback_data=$(jq -r '.callback_query.data // empty' <<< "$update")
                    [[ "$callback_data" == "cert_cancel" || "$callback_data" == "cert_update_now" ]] || continue
                    callback_message_id=$(jq -r '.callback_query.message.message_id // empty' <<< "$update")
                    [[ "$callback_message_id" == "$message_id" ]] || continue
                    callback_sender_id=$(jq -r '.callback_query.from.id // empty' <<< "$update")
                    local allowed normalized_allowed authorized=0
                    for allowed in "${ALLOWED_USER_ID[@]}"; do
                        normalized_allowed=${allowed//,/}
                        normalized_allowed=${normalized_allowed//[[:space:]]/}
                        if [[ -n "$callback_sender_id" && "$callback_sender_id" == "$normalized_allowed" ]]; then
                            authorized=1
                            break
                        fi
                    done
                    (( authorized )) || continue
                    callback_id=$(jq -r '.callback_query.id // empty' <<< "$update")
                    answer_cb "$callback_id"
                    if [[ "$callback_data" == "cert_cancel" ]]; then cancelled=1; else wait_seconds=0; fi
                    break
                done < <(jq -c '.result[]?' <<< "$response")
                (( cancelled )) && break
                (( wait_seconds == 0 )) && break
            fi
        done

        if (( cancelled )); then
            tg_edit "$chat_id" "$message_id" "🟡 <b>SSL Certificate Renewal</b>
Certificate(s) <b>not updated</b> (skipped by user):

$list_with_icons
<i>No changes were made.</i>"
            return 0
        fi
    elif [[ -z "$message_id" ]]; then
        echo "certificate_renew: existing message ID is required for immediate renewal" >&2
        return 2
    fi

    tg_edit "$chat_id" "$message_id" "🔄 <b>SSL Certificate Renewal</b>
Renewing certificate(s), please wait...

$list_with_icons
<i>Waiting for renewal outcome... ⏳</i>"

    if ! docker exec "$NPM_CONTAINER" mkdir -p "$(dirname "$NPM_DUCK_CRED")" ||
        ! printf 'dns_duckdns_token=%s\n' "$DUCKDNS_TOKEN" |
            docker exec -i "$NPM_CONTAINER" sh -c "cat > '$NPM_DUCK_CRED' && chmod 600 '$NPM_DUCK_CRED'"; then
        docker exec "$NPM_CONTAINER" rm -f "$NPM_DUCK_CRED" >/dev/null 2>&1 || true
        tg_edit "$chat_id" "$message_id" "❌ <b>SSL Certificate Renewal — Failed</b>

Unable to prepare the DuckDNS credentials in the NPM container."
        return 1
    fi

    certbot_exit=1
    for attempt in 1 2; do
        certbot_out=$(docker exec "$NPM_CONTAINER" certbot renew \
            --cert-name "$NPM_CERT_NAME" --force-renewal --no-random-sleep-on-renew 2>&1)
        certbot_exit=$?
        (( certbot_exit == 0 )) && break
        if grep -qi -E '429|rate.?limit|too many certificates|Retry-After' <<< "$certbot_out" ||
            docker exec "$NPM_CONTAINER" sh -lc \
                "tail -n 20 /var/log/letsencrypt/letsencrypt.log 2>/dev/null | grep -qi -E '429|rateLimited|too many certificates|rate.?limit'"; then
            break
        fi
        (( attempt < 2 )) && sleep 60
    done
    docker exec "$NPM_CONTAINER" rm -f "$NPM_DUCK_CRED" >/dev/null 2>&1

    if (( certbot_exit != 0 )); then
        err_snippet=$(esc "$(tail -5 <<< "$certbot_out")")
        if docker exec "$NPM_CONTAINER" sh -lc \
            "tail -n 30 /var/log/letsencrypt/letsencrypt.log 2>/dev/null | grep -qi -E '429|rateLimited|too many certificates|rate.?limit'"; then
            certbot_log_rate_limit=1
        fi
        if (( certbot_log_rate_limit )) ||
            grep -qi -E '429|rate.?limit|too many certificates|Retry-After' <<< "$certbot_out"; then
            retry_after=$(docker exec "$NPM_CONTAINER" sh -lc \
                "grep -o 'retry after [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9] UTC' /var/log/letsencrypt/letsencrypt.log 2>/dev/null | tail -1")
            [[ -n "$retry_after" ]] || retry_after="the Let’s Encrypt retry time shown in the Certbot log"
            tg_edit "$chat_id" "$message_id" "⚠️ <b>SSL Certificate Renewal — Let’s Encrypt Rate Limit</b>

The certificate is valid and has not been changed.

Let’s Encrypt rejected the renewal because too many certificates were issued for the same domains in the last 7 days.

Retry after: <b>$retry_after</b>

<i>The script will not retry automatically when this limit is reached.</i>"
            return 1
        fi
        tg_edit "$chat_id" "$message_id" "❌ <b>SSL Certificate Renewal — Failed</b>

<pre>$err_snippet</pre>
<i>NPM and TrueNAS UI were NOT updated.</i>"
        return 1
    fi

    npm_line="⚠️ nginx is not ready, please check NPM"
    if docker restart "$NPM_CONTAINER" >/dev/null 2>&1; then
        for ((i = 1; i <= 60; i++)); do
            state=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$NPM_CONTAINER" 2>/dev/null)
            if [[ "$state" == "healthy" || "$state" == "running" ]]; then
                npm_line="✅ nginx restarted"
                break
            fi
            sleep 3
        done
    fi

    new_cert=$(cat "$CERT_FULLCHAIN" 2>/dev/null)
    new_key=$(cat "$CERT_PRIVKEY" 2>/dev/null)
    if [[ -z "$new_cert" || -z "$new_key" ]]; then
        tg_edit "$chat_id" "$message_id" "⚠️ <b>SSL Certificate Renewal — Partial</b>

✅ certbot renewed successfully (NPM updated)
❌ Could not read the new certificate files — TrueNAS UI NOT updated."
        return 1
    fi

    datestamp=$(date '+%Y%m%d_%H%M%S')
    new_cert_name="${TRUENAS_CERT_BASE_NAME}_${datestamp}"
    midclt call certificate.create \
        "{\"name\": \"$new_cert_name\", \"certificate\": $(jq -Rs . <<< "$new_cert"), \"privatekey\": $(jq -Rs . <<< "$new_key"), \"create_type\": \"CERTIFICATE_CREATE_IMPORTED\"}" \
        >/dev/null 2>&1
    new_cert_id=$(midclt call certificate.query 2>/dev/null |
        jq -r --arg name "$new_cert_name" '.[] | select(.name == $name) | .id' |
        head -1)
    if [[ ! "$new_cert_id" =~ ^[0-9]+$ ]]; then
        tg_edit "$chat_id" "$message_id" "⚠️ <b>SSL Certificate Renewal — Partial</b>

✅ certbot renewed successfully (NPM updated)
❌ Failed to import the certificate into TrueNAS UI."
        return 1
    fi

    current_ui_cert=$(midclt call system.general.config 2>/dev/null | jq -r '.ui_certificate.id // empty')
    [[ -n "$current_ui_cert" && "$current_ui_cert" != "null" ]] && cert_usage_csv+="$current_ui_cert,"
    if midclt call system.general.update "{\"ui_certificate\": $new_cert_id}" >/dev/null 2>&1 &&
        [[ "$(midclt call system.general.config 2>/dev/null | jq -r '.ui_certificate.id // empty')" == "$new_cert_id" ]]; then
        ui_ok=1
    fi

    current_ftp_cert=$(midclt call ftp.config 2>/dev/null | jq -r '.ssltls_certificate // empty')
    [[ -n "$current_ftp_cert" && "$current_ftp_cert" != "null" ]] && cert_usage_csv+="$current_ftp_cert,"
    if [[ -n "$current_ftp_cert" && "$current_ftp_cert" != "null" ]]; then
        if midclt call ftp.update "{\"ssltls_certificate\": $new_cert_id}" >/dev/null 2>&1 &&
            [[ "$(midclt call ftp.config 2>/dev/null | jq -r '.ssltls_certificate // empty')" == "$new_cert_id" ]]; then
            ftp_ok=1
            if midclt call service.restart ftp >/dev/null 2>&1; then
                ftp_line="✅ FTP/SFTP TLS certificate assigned and FTP reloaded"
            else
                ftp_line="⚠️ FTP/SFTP certificate assigned but FTP reload failed"
            fi
        fi
    else
        ftp_line="🟡 FTP/SFTP TLS is not configured"
    fi

    extra_line="🟡 No other TrueNAS certificate assignments found"
    for config_pair in \
        "system.advanced.config system.advanced.update" \
        "directoryservices.config directoryservices.update"; do
        read -r config_method update_method <<< "$config_pair"
        while IFS=$'\t' read -r extra_key extra_value; do
            [[ -n "$extra_key" ]] || continue
            extra_payload=$(jq -n --arg key "$extra_key" --argjson value "$new_cert_id" '{($key):$value}')
            if midclt call "$update_method" "$extra_payload" >/dev/null 2>&1; then
                extra_check=$(midclt call "$config_method" 2>/dev/null |
                    jq -r --arg key "$extra_key" '.[$key] // empty | if type=="object" then (.id // empty) else . end')
                if [[ "$extra_check" == "$new_cert_id" ]]; then
                    extra_ok=1
                    extra_line="✅ Other TrueNAS certificate assignment updated: $extra_key"
                else
                    extra_line="⚠️ Could not update TrueNAS certificate assignment: $extra_key"
                    extra_failed=1
                fi
            else
                extra_line="⚠️ Could not update TrueNAS certificate assignment: $extra_key"
                extra_failed=1
            fi
        done < <(midclt call "$config_method" 2>/dev/null |
            jq -r --arg csv "$cert_usage_csv" '
                to_entries[] |
                select(.key | ascii_downcase | contains("cert")) |
                (.value | if type=="object" then (.id // empty) else . end) as $v |
                select($v != null and $v != "" and ($csv | contains("," + ($v|tostring) + ","))) |
                [.key, ($v|tostring)] | @tsv')
    done

    if (( ui_ok )) && (( extra_failed == 0 )) &&
        [[ -z "$current_ftp_cert" || "$current_ftp_cert" == "null" || $ftp_ok -eq 1 ]]; then
        old_cert_ids=$(midclt call certificate.query 2>/dev/null |
            jq -r --arg base "$TRUENAS_CERT_BASE_NAME" --arg newid "$new_cert_id" \
                '.[] | select(.name | startswith($base)) | select(.id != ($newid | tonumber)) | .id')
        for cert_id in $old_cert_ids; do
            midclt call certificate.delete "$cert_id" >/dev/null 2>&1 || delete_failures+="$cert_id "
        done
    else
        delete_failures="not attempted: old certificate remains in use "
    fi

    expiry_raw=$(openssl x509 -enddate -noout -in "$CERT_FULLCHAIN" 2>/dev/null | cut -d= -f2)
    ui_port=$(midclt call system.general.config 2>/dev/null | jq -r '.ui_httpsport // empty')
    ui_line="⚠️ Dashboard is not responding, please check it"
    if midclt call system.general.ui_restart >/dev/null 2>&1; then
        sleep 15
        for ((i = 1; i <= 40; i++)); do
            if [[ -n "$ui_port" ]] && curl -ks --max-time 3 -o /dev/null "https://127.0.0.1:$ui_port/"; then
                ui_line="✅ TrueNAS dashboard restarted"
                break
            fi
            sleep 3
        done
    fi

    status="✅ <b>SSL Certificate Renewal — All done successfully</b>"
    if [[ "$npm_line" == ⚠️* || "$ui_line" == ⚠️* || "$ftp_line" == ⚠️* || "$extra_line" == ⚠️* ]] ||
        (( ! ui_ok )) || [[ -n "$delete_failures" ]] ||
        [[ -n "$current_ftp_cert" && "$current_ftp_cert" != "null" && $ftp_ok -eq 0 ]]; then
        status="⚠️ <b>SSL Certificate Renewal — Completed with warnings</b>"
    fi
    (( ui_ok )) || ui_line+=$'\n'"⚠️ Certificate not assigned to the WebUI"
    [[ $ftp_ok -eq 0 && -n "$current_ftp_cert" && "$current_ftp_cert" != "null" ]] &&
        ftp_line="⚠️ FTP/SFTP TLS certificate could not be reassigned"
    [[ -n "$delete_failures" ]] && ui_line+=$'\n'"⚠️ Some old certificates could not be deleted"
    tg_edit "$chat_id" "$message_id" "$status

$list_with_icons
$npm_line
$ui_line
$ftp_line
$extra_line
🗓 New expiry date: $(esc "$expiry_raw")"
}
