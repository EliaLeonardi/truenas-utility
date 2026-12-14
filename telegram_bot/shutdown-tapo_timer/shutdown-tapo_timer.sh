#!/usr/bin/env bash
set -euo pipefail

BOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$BOT_DIR/config.sh"

if [[ -z "${TAPO_EMAIL:-}" || -z "${TAPO_PASSWORD:-}" || -z "${TAPO_HOST:-}" ]]; then
    echo "TAPO_EMAIL, TAPO_PASSWORD, and TAPO_HOST must be set in $SECRETS_FILE" >&2
    exit 1
fi

if [[ ! "$TAPO_TIMER_SECONDS" =~ ^[1-9][0-9]*$ ]]; then
    echo "TAPO_TIMER_SECONDS must be a positive integer." >&2
    exit 1
fi
if [[ ! "$TAPO_SHUTDOWN_WAIT_SECONDS" =~ ^[0-9]+$ ]]; then
    echo "TAPO_SHUTDOWN_WAIT_SECONDS must be a non-negative integer." >&2
    exit 1
fi

"$TAPO_PYTHON" "$TAPO_SCRIPT" off "$TAPO_TIMER_SECONDS"
echo "Waiting $TAPO_SHUTDOWN_WAIT_SECONDS seconds before shutting down the NAS..."
sleep "$TAPO_SHUTDOWN_WAIT_SECONDS"
/sbin/shutdown -h now