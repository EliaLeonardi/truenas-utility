# /speedtest (CLI ufficiale Ookla)

SPEEDTEST_BIN="$RUN_DIR/speedtest"

speedtest_run() {
    if [[ ! -x "$SPEEDTEST_BIN" ]]; then
        if ! curl -fsSL "https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-x86_64.tgz" |
            tar xz -C "$RUN_DIR" speedtest; then
            echo "Unable to download or extract the Ookla speedtest binary" >&2
            return 1
        fi
        chmod +x "$SPEEDTEST_BIN" || return 1
    fi
    # Keep Ookla's user configuration in the bot's run directory.
    HOME="$RUN_DIR" timeout 60 "$SPEEDTEST_BIN" --accept-license --accept-gdpr -f json 2>/dev/null
}

speedtest_summary() {
    local json=$1 ping down up
    ping=$(jq -r '.ping.latency' <<< "$json" | awk '{printf "%.2f ms", $1}')
    down=$(jq -r '.download.bandwidth' <<< "$json" | awk '{printf "%.2f Mbps", ($1 * 8 / 1000000)}')
    up=$(jq -r '.upload.bandwidth' <<< "$json" | awk '{printf "%.2f Mbps", ($1 * 8 / 1000000)}')
    printf '⬇️ Download: %s\n⬆️ Upload: %s\n🏓 Ping: %s' "$down" "$up" "$ping"
}

speedtest_command() {
    local text wait_id json
    printf -v text "⏳ <b>Speedtest in progress...</b>\n<i>Running official Ookla test, please wait approx 30 seconds...</i>"
    wait_id=$(tg_send "$MSG_CHAT_ID" "$text")

    if json=$(speedtest_run) && [[ -n "$json" ]]; then
        local isp server summary url
        isp=$(esc "$(jq -r '.isp' <<< "$json")")
        server=$(esc "$(jq -r '.server.name + " (" + .server.location + ")"' <<< "$json")")
        summary=$(speedtest_summary "$json")
        url=$(jq -r '.result.url' <<< "$json")

        if [[ -n "$summary" && "$summary" != *"null"* ]]; then
            printf -v text "🚀 <b>Speedtest Completed:</b>\n\n🌐 <b>ISP:</b> %s\n🏢 <b>Server:</b> %s\n%s\n📊 <b>Result:</b> <a href=\"%s\">Ookla Link</a>" "$isp" "$server" "$summary" "$url"
        else
            printf -v text "🚀 <b>Speedtest Completed:</b>\n\n<pre>JSON parsing error.</pre>"
        fi
    else
        printf -v text "❌ <b>Error running official speedtest:</b>\n<code>Test failed or timed out.</code>"
    fi

    tg_edit "$MSG_CHAT_ID" "$wait_id" "$text"
}
