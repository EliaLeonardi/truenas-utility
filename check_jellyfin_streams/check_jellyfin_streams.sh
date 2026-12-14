#!/bin/bash

# Path per i comandi
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
SECRETS_FILE="$(dirname "$SCRIPT_DIR")/.nas_secret"

if [[ ! -r "$SECRETS_FILE" ]]; then
    echo "File dei secret non leggibile: $SECRETS_FILE" >&2
    exit 1
fi
source "$SECRETS_FILE"

if [[ -z "${JELLYFIN_URL:-}" || -z "${JELLYFIN_API_KEY:-}" || -z "${JELLYFIN_QBIT_URL:-}" || -z "${QBIT_USER:-}" || -z "${QBIT_PASS:-}" ]]; then
    echo "Configurazione Jellyfin/qBittorrent mancante in $SECRETS_FILE" >&2
    exit 1
fi

COOKIE_FILE="$SCRIPT_DIR/qbit_cookie.txt"
STATE_FILE="$SCRIPT_DIR/jellyfin_stream_count.txt"

# Nuovo formato di autenticazione (X-Emby-Token non e' piu' accettato)
JF_AUTH="Authorization: MediaBrowser Token=\"$JELLYFIN_API_KEY\""
# ======================

# --- Funzioni ---

# Invia un popup a una sessione Jellyfin: send_jf_message <session_id> <titolo> <testo>
send_jf_message() {
    local session_id="$1" header="$2" text="$3" json
    json=$(jq -n --arg h "$header" --arg m "$text" '{"Header": $h, "Text": $m, "TimeoutMs": 5000}')
    curl -s -m 10 -X POST "$JELLYFIN_URL/Sessions/$session_id/Message" \
         -H "$JF_AUTH" \
         -H "Content-Type: application/json" \
         -d "$json" > /dev/null
}

# POST su un endpoint torrents di qBittorrent per tutti i torrent, stampa il codice HTTP
qbit_post_all() {
    curl -s -m 10 -o /dev/null -w "%{http_code}" -b "$COOKIE_FILE" \
         --header "Referer: $JELLYFIN_QBIT_URL" --data "hashes=all" \
         "$JELLYFIN_QBIT_URL/api/v2/torrents/$1"
}

# qBittorrent 5.x usa stop/start, la 4.x usa pause/resume
qbit_stop_all() {
    local code
    code=$(qbit_post_all stop)
    [ "$code" = "404" ] && qbit_post_all pause > /dev/null
}

qbit_start_all() {
    local code
    code=$(qbit_post_all start)
    [ "$code" = "404" ] && qbit_post_all resume > /dev/null
}

# === 1. CONTROLLO JELLYFIN ===
RAW=$(curl -s -m 10 -w "\n%{http_code}" -H "$JF_AUTH" "$JELLYFIN_URL/Sessions")
HTTP_CODE=$(echo "$RAW" | tail -n1)
BODY=$(echo "$RAW" | sed '$d')

# Se l'API non risponde correttamente esco SENZA toccare lo stato:
# altrimenti sembrerebbe "0 stream" e i torrent ripartirebbero per errore.
if [ "$HTTP_CODE" != "200" ]; then
    echo "ERRORE Jellyfin: HTTP $HTTP_CODE (controlla URL e chiave API)" >&2
    exit 1
fi

SESSIONS_JSON=$(echo "$BODY" | jq '[.[] | select(.NowPlayingItem != null)]' 2>/dev/null)
STREAMS=$(echo "$SESSIONS_JSON" | jq 'length' 2>/dev/null)

if [[ ! "$STREAMS" =~ ^[0-9]+$ ]]; then
    echo "ERRORE: risposta Jellyfin non valida (jq non riesce a leggerla)" >&2
    exit 1
fi

SESSION_IDS=$(echo "$SESSIONS_JSON" | jq -r '.[].Id' 2>/dev/null)

echo "Current Jellyfin streams: $STREAMS"

# === 2. MESSAGGI JELLYFIN ===
PREV_STREAMS=$(sed -n '1p' "$STATE_FILE" 2>/dev/null)
PREV_DOWNLOADS=$(sed -n '2p' "$STATE_FILE" 2>/dev/null)
[[ "$PREV_STREAMS" =~ ^[0-9]+$ ]] || PREV_STREAMS=0
[[ "$PREV_DOWNLOADS" =~ ^[0-9]+$ ]] || PREV_DOWNLOADS=0

if [ "$STREAMS" -gt 0 ]; then

    # CASO A: 1 stream attivo (utente singolo)
    if [ "$STREAMS" -eq 1 ] && [ "$PREV_STREAMS" -ne 1 ]; then
        for ID in $SESSION_IDS; do
            echo "Sending 'Solo' message to session $ID"
            send_jf_message "$ID" "Network Info" "🟢 Only your stream is active. Maximum bandwidth available!" &
        done

    # CASO B: piu' stream attivi (nuovi accessi)
    elif [ "$STREAMS" -gt 1 ] && [ "$STREAMS" -gt "$PREV_STREAMS" ]; then
        for TARGET_ID in $SESSION_IDS; do
            echo "Sending stats to session $TARGET_ID"

            MSG=$(echo "$SESSIONS_JSON" | jq -r --arg target "$TARGET_ID" '
              "📡 NETWORK STATUS:\n\n" +
              ([.[] |
                (.UserName // .DeviceName // "User") as $name |
                (((.TranscodingInfo.Bitrate // .NowPlayingItem.MediaSources[0].Bitrate // 0) | tonumber) / 100000 | floor / 10) as $mbps |
                ((((.NowPlayingItem.RunTimeTicks // 0) | tonumber) - ((.PlayState.PositionTicks // 0) | tonumber)) / 600000000 | floor) as $mins |
                if .Id == $target then
                  "    👉 YOU: \($mbps)Mbps (⏳\($mins)m left)"
                else
                  "    👤 \($name): \($mbps)Mbps (⏳\($mins)m left)"
                end
              ] | join("\n"))
            ')

            send_jf_message "$TARGET_ID" "Network Stats" "$MSG" &
        done
    fi
fi

# === 3. LOGIN QBITTORRENT ===
LOGIN_CODE=$(curl -s -m 10 -o /dev/null -w "%{http_code}" -c "$COOKIE_FILE" --header "Referer: $JELLYFIN_QBIT_URL" \
    --data "username=$QBIT_USER&password=$QBIT_PASS" "$JELLYFIN_QBIT_URL/api/v2/auth/login")

# Le versioni vecchie rispondono 200 "Ok.", quelle recenti 204 senza corpo.
# In entrambi i casi il login e' riuscito solo se qBittorrent ha impostato il cookie di sessione.
if { [ "$LOGIN_CODE" != "200" ] && [ "$LOGIN_CODE" != "204" ]; } || ! grep -q "QBT_SID" "$COOKIE_FILE" 2>/dev/null; then
    echo "ERRORE qBittorrent: login fallito (HTTP $LOGIN_CODE)" >&2
    wait
    rm -f "$COOKIE_FILE"
    exit 1
fi

ACTIVE_DOWNLOADS=$(curl -s -m 10 -b "$COOKIE_FILE" --header "Referer: $JELLYFIN_QBIT_URL" \
    "$JELLYFIN_QBIT_URL/api/v2/torrents/info?filter=downloading" | jq 'length' 2>/dev/null)
[[ "$ACTIVE_DOWNLOADS" =~ ^[0-9]+$ ]] || ACTIVE_DOWNLOADS=0

echo "Active qBittorrent downloads: $ACTIVE_DOWNLOADS"

# === 4. AZIONE QBITTORRENT ===
if [ "$STREAMS" -gt 0 ] && [ "$ACTIVE_DOWNLOADS" -gt 0 ] && { [ "$PREV_STREAMS" -eq 0 ] || [ "$ACTIVE_DOWNLOADS" -ne "$PREV_DOWNLOADS" ]; }; then
    echo "Active stream -> Stopping torrents"

    DOWNLOADS_INFO=$(curl -s -m 10 -b "$COOKIE_FILE" --header "Referer: $JELLYFIN_QBIT_URL" \
        "$JELLYFIN_QBIT_URL/api/v2/torrents/info?filter=all" | jq -r '.[] |
        (if .state == "uploading" then "🟢"
         elif .state == "downloading" then "🟡"
         elif (.state | test("stalledDL|stalledUP")) then "🔴"
         else "🟠"
         end) as $status |
        (if .eta >= 8640000 then "∞"
         elif (.eta / 3600) >= 1 then "\(.eta / 3600 | floor)h"
         else "\(.eta / 60 | floor)m"
         end) as $time |
        "    \($status) \(.name) - \(.progress * 100 | floor)% - \(.size / 1073741824 | floor)GB - \($time)"
        ' 2>/dev/null)

    qbit_stop_all

    if [ -n "$DOWNLOADS_INFO" ]; then
        MSG="⏸️ DOWNLOADS STOPPED:

$DOWNLOADS_INFO"
        for SESSION_ID in $SESSION_IDS; do
            send_jf_message "$SESSION_ID" "Download Paused" "$MSG" &
        done
    fi

elif [ "$STREAMS" -eq 0 ] && [ "$PREV_STREAMS" -gt 0 ]; then
    echo "No active streams -> Starting torrents"
    qbit_start_all
fi

# === SALVATAGGIO STATO ===
printf "%s\n%s\n" "$STREAMS" "$ACTIVE_DOWNLOADS" > "$STATE_FILE"

# === PULIZIA ===
wait
rm -f "$COOKIE_FILE"
exit 0