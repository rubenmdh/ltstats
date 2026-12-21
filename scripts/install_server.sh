#!/bin/bash
# LTstats server installer for systems using systemd
#@COMMON@

need_root
ARCH=$(arch) || exit 1
[ -e /bin/ltstats_server ] && die "The server is already installed, use ltstats-update instead."

read -r -p "Path where the data should be saved [/var/lib/ltstats]: " DATA
DATA=${DATA:-/var/lib/ltstats}
[[ $DATA = /* && $DATA != / && $DATA != *[\"\ %]* ]] || die "Please use an absolute path without spaces."
if [ ! -e "$DATA/data.json" ]; then
    [ -n "$(ls -A "$DATA" 2> /dev/null)" ] && die "$DATA is not empty and is no LTstats data directory."
    read -r -s -p "Enter the admin password: " PASSWORD
    echo
    read -r -s -p "Repeat the admin password: " REPEAT
    echo
    [ "$PASSWORD" = "$REPEAT" ] || die "The passwords differ."
    [ ${#PASSWORD} -ge 10 ] || die "Please use at least 10 characters."
fi
read -r -p "Port the server will listen on (localhost only, put a TLS reverse proxy in front) [9999]: " PORT
PORT=${PORT:-9999}
[[ $PORT =~ ^[0-9]+$ ]] || die "Invalid port."

create_user
ensure_time_sync
mkdir -p "$DATA" || die "Can't create $DATA."
download "ltstats_server_$ARCH" /bin/ltstats_server 755
for file in status.html monitor.html admin.html apexcharts.min.js; do
    download "$file" "$DATA/$file" 600
done
download notify.sh "$DATA/notify.sh" 700
download update.sh /usr/local/sbin/ltstats-update.release 600
printf '#!/bin/sh\n# Updates the LTstats server/agent on this machine to the latest release\ntmp=$(mktemp) && curl -fsSL "https://github.com/%s/releases/latest/download/update.sh" -o "$tmp" && bash "$tmp" "$@"\nrm -f "$tmp"\n' "$REPO" > /usr/local/sbin/ltstats-update
chmod 755 /usr/local/sbin/ltstats-update
rm -f /usr/local/sbin/ltstats-update.release

if [ ! -e "$DATA/data.json" ]; then
    printf '{"time":%s,"hash":"%s","monitors":{},"pages":{"main":["Main page",true,[]]},"hide":[],"notifications":{"every":60,"sample":30},"copy":""}' \
        "$(date +%s)" "$(printf %s "$PASSWORD" | sha256sum | cut -d ' ' -f 1)" > "$DATA/data.json"
    printf '["%s/notify.sh","NAME","TYPE","STILL_MET","VALUE"]' "$DATA" > "$DATA/exec.json"
fi
chown -R ltstats "$DATA"
chmod 700 "$DATA"
# ping checks use unprivileged ICMP sockets, which the kernel only allows for the groups in this range
if ! sysctl -n net.ipv4.ping_group_range | awk -v gid="$(id -g ltstats)" '{ exit !($1 <= gid && gid <= $2) }'; then
    GID=$(id -g ltstats)
    read -r LOW HIGH < <(sysctl -n net.ipv4.ping_group_range)
    if [ "$LOW" -le "$HIGH" ]; then # extend an existing range instead of replacing it
        [ "$LOW" -lt "$GID" ] || LOW=$GID
        [ "$HIGH" -gt "$GID" ] || HIGH=$GID
    else
        LOW=$GID HIGH=$GID
    fi
    echo "net.ipv4.ping_group_range = $LOW $HIGH" > /etc/sysctl.d/60-ltstats-ping.conf
    sysctl -q -p /etc/sysctl.d/60-ltstats-ping.conf || echo "Warning: ping checks won't work, net.ipv4.ping_group_range can't be set here."
fi
write_server_unit "$DATA" "$PORT"
systemctl enable --now ltstats_server

echo "The LTstats server has been installed."
echo "Telegram notifications: sudo -u ltstats $DATA/notify.sh --setup"
