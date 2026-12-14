# TrueNAS application status helpers.

apps_wait_until_settled() {
    local max_retries=${1:-40} sleep_time=${2:-15} apps_json transitioning total
    local attempt

    sleep 90
    for ((attempt = 1; attempt <= max_retries; attempt++)); do
        apps_json=$(midclt call app.query 2>/dev/null) || apps_json=""
        if [[ -n "$apps_json" ]] && jq -e 'type == "array"' <<< "$apps_json" >/dev/null 2>&1; then
            transitioning=$(jq '[.[] | select(.state != "RUNNING" and .state != "STOPPED")] | length' <<< "$apps_json")
            total=$(jq 'length' <<< "$apps_json")
            if (( total > 0 && transitioning == 0 )); then
                return 0
            fi
        fi
        sleep "$sleep_time"
    done
    return 1
}

apps_status_list() {
    local apps_json app state app_lower icon status_icon result=""

    apps_json=$(midclt call app.query 2>/dev/null) || {
        printf '⚠️ Unable to query TrueNAS applications.'
        return 1
    }
    if ! jq -e 'type == "array"' <<< "$apps_json" >/dev/null 2>&1; then
        printf '⚠️ TrueNAS returned an invalid application list.'
        return 1
    fi

    while IFS=$'\t' read -r app state; do
        [[ -n "$app" ]] || continue
        icon="📦"
        app_lower=${app,,}
        case "$app_lower" in
            *plex*)                                      icon="🎬" ;;
            *jellyfin*|*emby*)                           icon="🍿" ;;
            *jellystat*)                                 icon="📊" ;;
            *qbit*|*transmission*|*deluge*)              icon="📥" ;;
            *radarr*)                                    icon="🎥" ;;
            *sonarr*)                                    icon="📺" ;;
            *yamtrack*)                                  icon="🎞️" ;;
            *prowlarr*|*jackett*)                        icon="🔎" ;;
            *nextcloud*|*owncloud*)                      icon="☁️" ;;
            *pihole*|*adguard*)                          icon="🛡️" ;;
            *homeassistant*|*home-assistant*)            icon="🏠" ;;
            *vaultwarden*|*bitwarden*)                   icon="🔐" ;;
            *syncthing*)                                 icon="🔄" ;;
            *tailscale*|*wireguard*|*gluetun*|*gluten*) icon="🔒" ;;
            *duckdns*|*duck*)                            icon="🦆" ;;
            *nginx*|*traefik*)                           icon="🚦" ;;
            *photoprism*|*immich*)                       icon="📸" ;;
            *byparr*)                                    icon="☁️" ;;
            *truenas*)                                   icon="🦈" ;;
            *mysql*|*postgres*|*mariadb*)                icon="🗄️" ;;
        esac
        case "${state^^}" in
            RUNNING) status_icon="🟢" ;;
            STOPPED) status_icon="🔴" ;;
            *)       status_icon="🟡" ;;
        esac
        if [[ -n "$result" ]]; then result+=$'\n'; fi
        result+="$status_icon $icon $(esc "$app")"
    done < <(jq -r '.[] | [(.id // .name // "Unknown app"), (.state // "UNKNOWN")] | @tsv' <<< "$apps_json")

    printf '%s' "${result:-No applications found.}"
}

apps_command() {
    local app_list
    app_list=$(apps_status_list) || {
        tg_send "$MSG_CHAT_ID" "$(esc "$app_list")" > /dev/null
        return 1
    }
    tg_send "$MSG_CHAT_ID" "<b>TrueNAS applications:</b>
$app_list" > /dev/null
}
