# /ping, /reboot, /shutdown, /inactivityshutdown

system_ping() {
    tg_send "$MSG_CHAT_ID" "🏓 <b>Pong!</b> The NAS/Server is online and the bot is listening in Real-time." > /dev/null
}

system_reboot() {
    local text
    printf -v text "🔄 <b>TrueNAS Rebooting...</b>\nThe NAS is going down for a graceful restart"
    tg_send "$MSG_CHAT_ID" "$text" '[]' false > /dev/null
    sync
    sleep 2
    sudo /sbin/shutdown -r now
}

system_shutdown() {
    local text
    printf -v text "🔌 <b>System Shutting Down...</b>\nThe NAS is powering off and smart plug will be switched off"
    tg_send "$MSG_CHAT_ID" "$text" '[]' false > /dev/null
    sync
    sleep 2
    if ! sudo "$BOT_DIR/shutdown-tapo_timer/shutdown-tapo_timer.sh"; then
        tg_send "$MSG_CHAT_ID" "⚠️ Shutdown failed. Check the bot logs and sudo permissions." > /dev/null
        return 1
    fi
}

system_inactivity_shutdown() {
    sudo "$SCRIPTS_DIR/telegram_bot/inactivity_shutdown/inactivity-shutdown.sh" 9999999999
}
