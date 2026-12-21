#!/bin/bash
# LTstats notifications: Telegram and/or e-mail (msmtp).
#
#   ./notify.sh NAME TYPE STILL_MET [VALUE]   called by the server (see exec.json)
#   ./notify.sh --setup                       configure the Telegram bot
#   ./notify.sh --test                        send a test message
#
# The settings are in notify.conf next to this script (readable only by the ltstats user).

DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
CONF="$DIR/notify.conf"
TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN:-}
TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID:-}
SMTP_SENDTO=${SMTP_SENDTO:-}
# shellcheck source=/dev/null
[ -r "$CONF" ] && . "$CONF"
TELEGRAM_API=${TELEGRAM_API:-https://api.telegram.org}

# The URL contains the bot token, so it is passed on stdin to keep it out of the process list
telegram() { # METHOD [curl options]...
    local method=$1
    shift
    printf 'url = "%s/bot%s/%s"\n' "$TELEGRAM_API" "$TELEGRAM_BOT_TOKEN" "$method" | curl -sS --max-time 20 -K - "$@"
}

send() { # SUBJECT MESSAGE
    local status=1
    if [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
        telegram sendMessage --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" --data-urlencode "text=$1
$2" | grep -q '"ok":true' && status=0
    fi
    if [ -n "$SMTP_SENDTO" ] && command -v msmtp > /dev/null; then
        printf 'Subject: %s\n\n%s\n' "$1" "$2" | msmtp "$SMTP_SENDTO" && status=0
    fi
    return $status
}

setup() {
    echo "1. Talk to @BotFather in Telegram, send /newbot and copy the token."
    read -r -s -p "Bot token: " TELEGRAM_BOT_TOKEN
    echo
    if [[ ! $TELEGRAM_BOT_TOKEN =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        echo "This does not look like a bot token." >&2
        exit 1
    fi
    echo "2. Send any message to your bot (or add it to a group and write there)."
    read -r -p "Press Enter when done..."
    TELEGRAM_CHAT_ID=$(telegram getUpdates | grep -o '"chat":{"id":-\?[0-9]*' | tail -n 1 | grep -o -- '-\?[0-9]*$')
    if [ -z "$TELEGRAM_CHAT_ID" ]; then
        read -r -p "No message found. Enter the chat ID manually: " TELEGRAM_CHAT_ID
    fi
    if [[ ! $TELEGRAM_CHAT_ID =~ ^-?[0-9]+$ ]]; then
        echo "Invalid chat ID." >&2
        exit 1
    fi
    (
        umask 077
        printf 'TELEGRAM_BOT_TOKEN=%q\nTELEGRAM_CHAT_ID=%q\nSMTP_SENDTO=%q\n' "$TELEGRAM_BOT_TOKEN" "$TELEGRAM_CHAT_ID" "$SMTP_SENDTO" > "$CONF"
    )
    [ "$(id -u)" = 0 ] && chown --reference="$DIR" "$CONF"
    if send "LTstats" "Telegram notifications are working."; then
        echo "Test message sent, saved to $CONF."
    else
        echo "Saved to $CONF, but sending the test message failed." >&2
        exit 1
    fi
}

case "$1" in
    --setup) setup; exit ;;
    --test) send "LTstats" "Test message."; exit ;;
esac

NAME=$1
TYPE=$2
STILL_MET=$3
VALUE=$4

case "$TYPE" in
    DOWN) label="DOWN"; detail="no data for $VALUE minutes" ;;
    CPU_USAGE) label="CPU usage"; detail="$VALUE%" ;;
    CPU_IOWAIT) label="CPU iowait"; detail="$VALUE%" ;;
    CPU_STEAL) label="CPU steal"; detail="$VALUE%" ;;
    RAM_USAGE) label="RAM usage"; detail="$VALUE%" ;;
    SWAP_USAGE) label="Swap usage"; detail="$VALUE%" ;;
    DISK_USAGE) label="Disk usage"; detail="$VALUE%" ;;
    NET_RX) label="Network in"; detail="$VALUE bit/s" ;;
    NET_TX) label="Network out"; detail="$VALUE bit/s" ;;
    DISK_READ) label="Disk read"; detail="$VALUE B/s" ;;
    DISK_WRITE) label="Disk write"; detail="$VALUE B/s" ;;
    *) label=$TYPE; detail=$VALUE ;;
esac

if [ "$TYPE" = "DOWN" ]; then
    if [ "$STILL_MET" = "TRUE" ]; then
        send "🔴 DOWN: $NAME" "$NAME: $detail"
    else
        send "🟢 UP: $NAME" "$NAME is back up"
    fi
elif [ "$STILL_MET" = "TRUE" ]; then
    send "⚠️ $label: $NAME" "Above the threshold${VALUE:+: $detail}"
else
    send "✅ $label: $NAME" "Back to normal${VALUE:+: $detail}"
fi
