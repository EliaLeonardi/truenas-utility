# TrueNAS Utility Scripts

A collection of Bash and Python utilities for a TrueNAS SCALE system. The
scripts integrate Jellyfin, qBittorrent, Telegram, TrueNAS applications,
Nginx Proxy Manager, and a Tapo smart plug.

These scripts are intended for the NAS on which they are configured. Several
paths and service names are installation-specific and are currently set in
the scripts rather than discovered automatically.

## Repository layout

```text
.
├── .gitignore
├── .nas_secret                         # Shared, private shell configuration
├── jellyfin/
│   └── check_jellyfin_streams.sh
├── qbittorrent/
│   ├── .nas_secret                     # Separate, minimal private config
│   └── torrents_status-telegram.sh
└── telegram_bot/
    ├── bot.sh                          # Long-polling Telegram bot
    ├── config.sh                       # Paths, defaults, NAS-specific settings
    ├── init_script_telegram_message.sh # Startup status notification
    ├── lib/
    │   └── telegram.sh                 # Telegram API helpers
    ├── modules/
    │   ├── apps.sh                     # TrueNAS application status
    │   ├── appsupdate.sh               # Application update confirmation/workflow
    │   ├── certificate.sh              # Certificate status and renewal
    │   ├── shell.sh                    # Confirmed, privileged command session
    │   ├── speedtest.sh                # Ookla speed test
    │   ├── system.sh                   # Ping, reboot, shutdown commands
    │   └── torrent.sh                  # qBittorrent status and controls
    ├── inactivity_shutdown/
    │   └── inactivity-shutdown.sh     # Activity checks and shutdown workflow
    └── shutdown-tapo_timer/
        ├── shutdown-tapo_timer.sh      # Set plug timer, then shut down NAS
        └── tapo_timer.py               # Tapo countdown API implementation
```

Runtime directories and files listed in [`.gitignore`](.gitignore) are
created by the scripts or provisioned locally. They are intentionally not
tracked as source files.

## Secret configuration

There are **two separate files** named `.nas_secret`. Both are shell files
loaded with Bash `source`, not dotenv files. Use one `NAME="value"` assignment
per setting, quote values, and keep the files readable only by the account(s)
that need them. Never put real credentials in this README, commit either
secret file, or paste its contents into logs or support requests.

The examples below show variable names and placeholder values only. Replace
every placeholder locally; do not copy real values into tracked files.

### Repository-root `.nas_secret`

Path: `<repository>/.nas_secret` (currently
`/mnt/shared-data/Scripts/.nas_secret`). `telegram_bot/config.sh`,
`jellyfin/check_jellyfin_streams.sh`, and the bot's modules load this file.
It supplies configuration for the Telegram bot and its NAS integrations:

| Variable | Used for |
| --- | --- |
| `TOKEN` | Telegram Bot API token. |
| `CHAT_ID` | Default Telegram destination for notifications. |
| `ALLOWED_USER_ID` | Bash array of Telegram user IDs allowed to issue bot commands. |
| `QBIT_URL` | qBittorrent Web API URL used by the bot's torrent controls. |
| `QBIT_USER`, `QBIT_PASS` | qBittorrent Web UI credentials. |
| `JELLYFIN_URL` | Jellyfin server base URL. |
| `JELLYFIN_API_KEY` | Jellyfin API key. |
| `JELLYFIN_QBIT_URL` | qBittorrent Web API URL used by the Jellyfin stream checker. |
| `DUCKDNS_TOKEN` | DuckDNS credential used during certificate renewal. |
| `TAPO_EMAIL`, `TAPO_PASSWORD` | Tapo account credentials. |
| `TAPO_HOST` | Network address/host of the Tapo device. |
| `TAPO_TIMER_SECONDS` | Optional plug countdown duration; defaults to `180` seconds. |
| `TAPO_SHUTDOWN_WAIT_SECONDS` | Optional delay after setting the plug timer; defaults to `30` seconds. |

Example shape (placeholders only):

```bash
TOKEN="REPLACE_WITH_TELEGRAM_BOT_TOKEN"
CHAT_ID="REPLACE_WITH_TELEGRAM_CHAT_ID"
ALLOWED_USER_ID=("REPLACE_WITH_ALLOWED_TELEGRAM_USER_ID")

QBIT_URL="http://REPLACE_WITH_QBITTORRENT_HOST:PORT"
QBIT_USER="REPLACE_WITH_QBITTORRENT_USERNAME"
QBIT_PASS="REPLACE_WITH_QBITTORRENT_PASSWORD"

JELLYFIN_URL="http://REPLACE_WITH_JELLYFIN_HOST:PORT"
JELLYFIN_API_KEY="REPLACE_WITH_JELLYFIN_API_KEY"
JELLYFIN_QBIT_URL="http://REPLACE_WITH_QBITTORRENT_HOST:PORT"

DUCKDNS_TOKEN="REPLACE_WITH_DUCKDNS_TOKEN"
TAPO_EMAIL="REPLACE_WITH_TAPO_ACCOUNT_EMAIL"
TAPO_PASSWORD="REPLACE_WITH_TAPO_ACCOUNT_PASSWORD"
TAPO_HOST="REPLACE_WITH_TAPO_DEVICE_ADDRESS"
TAPO_TIMER_SECONDS="180"
TAPO_SHUTDOWN_WAIT_SECONDS="30"
```

`ALLOWED_USER_ID` must be a Bash array. To authorize more than one user, add
more quoted IDs inside the parentheses, separated by spaces. The bot checks
this allowlist before dispatching commands. Configure only the integrations
you intend to use, but provide every setting required by those scripts.

### `qbittorrent/.nas_secret`

Path: `<repository>/qbittorrent/.nas_secret`. This is a separate, smaller
configuration loaded by `qbittorrent/torrents_status-telegram.sh`; that script
does not load the repository-root secret file. It needs:

| Variable | Used for |
| --- | --- |
| `TOKEN` | Telegram Bot API token used to send the completion notification. |
| `CHAT_ID` | Telegram destination for the completion notification. |
| `QBIT_URL` | qBittorrent Web API URL. |
| `QBIT_USER`, `QBIT_PASS` | qBittorrent Web UI credentials. |

Example shape (placeholders only):

```bash
TOKEN="REPLACE_WITH_TELEGRAM_BOT_TOKEN"
CHAT_ID="REPLACE_WITH_TELEGRAM_CHAT_ID"
QBIT_URL="http://REPLACE_WITH_QBITTORRENT_HOST:PORT"
QBIT_USER="REPLACE_WITH_QBITTORRENT_USERNAME"
QBIT_PASS="REPLACE_WITH_QBITTORRENT_PASSWORD"
```

Keep the two files independent: the qBittorrent hook only needs the second
file, while the bot and Jellyfin checker use the root file. Both files are
ignored by Git. Set restrictive ownership and permissions appropriate to the
account running each script (for example, mode `600` when one account needs
read/write access).

## Utilities

### Jellyfin stream checker

`jellyfin/check_jellyfin_streams.sh` reads Jellyfin sessions and qBittorrent
download activity. It notifies Jellyfin sessions about network usage and,
when there are active streams and downloads, stops qBittorrent transfers; it
starts them again when streaming ends. Run it periodically using the NAS
scheduler of your choice; this repository does not install a schedule.

It requires the root `.nas_secret`, `curl`, `jq`, and network access to both
services. The account running it must be able to write in `jellyfin/`.

### qBittorrent completion notification

`qbittorrent/torrents_status-telegram.sh` is intended to be called as a
qBittorrent **torrent-completion hook**. It expects two arguments: the
completed torrent name and its size in bytes. It retrieves the remaining
torrent queue and sends a Telegram message. Configure the qBittorrent
completion action to pass those two values in that order.

It requires `curl`, `jq`, and `awk`, plus the private
`qbittorrent/.nas_secret` file.

### Telegram bot

Start `telegram_bot/bot.sh` under the account that owns its configuration and
has access to the TrueNAS middleware and services. It long-polls Telegram and
loads all shell modules from `telegram_bot/modules/`.

Supported commands:

| Command | Action |
| --- | --- |
| `/ping` | Check that the bot is responding. |
| `/apps` | Show TrueNAS application status. |
| `/appsupdate` | Review available application updates and ask for confirmation before installing. |
| `/torrentstatus` | Browse, pause/start, reprioritize, or remove qBittorrent torrents. Removing torrent data requires explicit confirmation. |
| `/silenttorrent` | Choose a silence period, in 30-minute increments up to 6 hours, for completed-torrent notifications only. Cancel it early with the “Cancel active silence” button; the setting is cleared after a NAS restart. |
| `/speedtest` | Run Ookla Speedtest and report the result. |
| `/renewcert` | Ask for confirmation before forcing certificate renewal. |
| `/inactivityshutdown` | Start the inactivity shutdown workflow. |
| `/shell` | Open a privileged command session with password check and confirmation. |
| `/reboot` | Reboot the NAS. |
| `/shutdown` | Schedule the Tapo plug to turn off, then shut down the NAS. |

The `/shell`, reboot, shutdown, certificate-renewal, application-update, and
torrent-removal features can make significant system changes. Keep the bot
allowlist restricted to trusted user IDs and verify the confirmation prompts
and sudo policy before enabling these commands.

`telegram_bot/init_script_telegram_message.sh` is a separate startup
notification script. It waits for applications to settle, reports their
status and certificate state, and runs a speed test. It is suitable for a
TrueNAS startup task if that behavior is desired.

### Inactivity shutdown and Tapo timer

`telegram_bot/inactivity_shutdown/inactivity-shutdown.sh` checks system
activity and TrueNAS jobs, communicates with the configured Telegram chat,
and manages the idle-shutdown countdown and postpone actions. It expects a
numeric first argument used as its network-counter change threshold. The bot's
`/inactivityshutdown` command starts the countdown in forced mode, so it does
not require an existing network-counter baseline or a low-traffic check.
Scheduled invocations continue to use the network-counter threshold.

`telegram_bot/shutdown-tapo_timer/shutdown-tapo_timer.sh` sets a hardware
countdown on the Tapo device, waits the configured grace period, and then
shuts down the NAS. `tapo_timer.py` implements the Tapo countdown operation.
The Python script uses the `plugp100` package; `config.sh` expects its
interpreter at `telegram_bot/shutdown-tapo_timer/tapo_env/bin/python`.

### Certificate management

`telegram_bot/modules/certificate.sh` checks and renews the configured
certificate through Certbot in the Nginx Proxy Manager container, then imports
and assigns the renewed certificate in TrueNAS. The NPM container name, paths,
domain, and certificate names are installation-specific settings in
`telegram_bot/config.sh`; review them before using certificate commands.

## Ignored local files and directories

The following paths are excluded by [`.gitignore`](.gitignore). They are
local configuration, generated state, caches, or logs—not source files—and
should not be committed. Scripts create the runtime directories/files when
needed. Avoid replacing existing local state with blank placeholder files.

| Ignored path | Purpose |
| --- | --- |
| `.nas_secret` | Repository-root credentials and integration settings described above. |
| `qbittorrent/.nas_secret` | Separate, minimal Telegram/qBittorrent hook credentials described above. |
| `telegram_bot/shutdown-tapo_timer/tapo_env/` | Local Python virtual environment and installed `plugp100` dependencies. Recreate it for the target system/Python version if needed; do not copy virtualenv binaries between incompatible hosts. |
| `telegram_bot/run/` | Private/generated bot runtime state. Includes Telegram update offset (`tg_offset.txt`), qBittorrent session cookie (`qbit_cookie.txt`), privileged command output/exit status/process ID (`shell_out.txt`, `shell_rc.txt`, `shell_pid.txt`), and the downloaded Ookla `speedtest` binary. |
| `telegram_bot/run/.config/` | Ookla Speedtest CLI user configuration, kept under the bot's private runtime directory. |
| `telegram_bot/inactivity_shutdown/log/` | Inactivity-shutdown and application-update logs (`idle.log`, `apps-update.log`) and the scheduled next-check timestamp (`next_check.ts`). The script may also create statistics/state files here. |
| `jellyfin/check_jellyfin_streams.log` | Optional/local log output for the Jellyfin checker; the script itself prints status to its output stream. |
| `jellyfin/jellyfin_stream_count.txt` | Jellyfin checker state: previous stream count and download count, used to detect transitions. |

The bot creates `telegram_bot/run/` with restrictive permissions. Secret files
and session cookies should remain private even though they are ignored:
`.gitignore` prevents accidental tracking but does not encrypt data or remove
it from Git history if it was committed previously.

## Runtime requirements and deployment notes

- TrueNAS SCALE/Linux with Bash and the TrueNAS `midclt` middleware CLI.
- `curl`, `jq`, and common command-line utilities used by the scripts.
- `docker`, `openssl`, and Certbot access for the certificate workflow.
- `zpool`, `lsblk`, and system job access for inactivity/scrub/SMART checks.
- A compatible Python environment with `plugp100` for Tapo timer features.
- Network access from the NAS to Telegram and the configured services.
- The scripts use the absolute repository path
  `/mnt/shared-data/Scripts` in `telegram_bot/config.sh`; adjust that setting
  if the checkout is elsewhere.
- Some bot actions invoke `sudo`, TrueNAS middleware methods, container
  operations, or system shutdown. Configure only the required privileges and
  test the non-destructive status commands first.

No systemd service, cron job, or TrueNAS scheduled task is installed by this
repository. Configure the desired startup and periodic invocations in the
TrueNAS UI or your own service manager.
