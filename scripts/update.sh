#!/bin/bash
# Updates whatever part of LTstats is installed on this machine to the release this script belongs to.
# A backup is made first and a failed start is rolled back. Set LEAVE_HTML=1 to keep customized web pages.
# Also upgrades installations of the upstream project (lukastautz/ltstats).
#@COMMON@

need_root
ARCH=$(arch) || exit 1
FAILED=0

server_data() {
    sed -n 's/^ExecStart=\S* "\{0,1\}\([^" ]*\)"\{0,1\} .*/\1/p' /etc/systemd/system/ltstats_server.service
}

# A release can change only the web files, so the binary alone doesn't say whether there is something to update
server_current() {
    local data file
    matches /bin/ltstats_server "ltstats_server_$ARCH" || return 1
    data=$(server_data)
    matches "$data/apexcharts.min.js" apexcharts.min.js || return 1
    if [ -z "$LEAVE_HTML" ]; then
        for file in status.html monitor.html admin.html; do
            matches "$data/$file" "$file" || return 1
        done
    fi
    # a customized notify.sh is kept, the released one is then next to it
    matches "$data/notify.sh" notify.sh || matches "$data/notify.sh.new" notify.sh
}

update_server() {
    local unit=/etc/systemd/system/ltstats_server.service data port backup staging file
    data=$(server_data)
    port=$(sed -n 's/^ExecStart=.* \([0-9]*\)$/\1/p' "$unit")
    port=${port:-9999}
    [ -f "$data/data.json" ] || die "Could not find the data directory in $unit."

    # everything is downloaded and verified before the running server is touched
    staging=$(mktemp -d)
    download "ltstats_server_$ARCH" "$staging/ltstats_server" 755
    for file in status.html monitor.html admin.html apexcharts.min.js notify.sh; do
        download "$file" "$staging/$file" 600
    done

    create_user
    systemctl stop ltstats_server
    backup="${data%/}-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    (umask 077 && tar -czf "$backup" -C "$data" .) || { systemctl start ltstats_server; die "Backup failed, nothing was changed."; }
    cp -p /bin/ltstats_server "$staging/ltstats_server.old"
    cp -p "$unit" "$staging/unit.old"

    install -m 755 "$staging/ltstats_server" /bin/ltstats_server
    install -m 600 "$staging/apexcharts.min.js" "$data/apexcharts.min.js"
    if [ -z "$LEAVE_HTML" ]; then
        for file in status.html monitor.html admin.html; do
            install -m 600 "$staging/$file" "$data/$file"
        done
    fi
    if [ ! -e "$data/notify.sh" ]; then
        install -m 700 "$staging/notify.sh" "$data/notify.sh"
    elif ! cmp -s "$staging/notify.sh" "$data/notify.sh"; then
        install -m 700 "$staging/notify.sh" "$data/notify.sh.new"
        echo "Your notify.sh was kept, the new one (with Telegram support) is $data/notify.sh.new"
    fi
    chown -R ltstats "$data"
    allow_ping
    write_server_unit "$data" "$port"
    systemctl start ltstats_server
    sleep 3

    if systemctl is-active --quiet ltstats_server && curl -s -o /dev/null --max-time 10 "http://127.0.0.1:$port/"; then
        echo "Server updated to $VERSION. Backup: $backup"
    else
        echo "The new server did not start, rolling back." >&2
        systemctl stop ltstats_server
        install -m 755 "$staging/ltstats_server.old" /bin/ltstats_server
        cp -p "$staging/unit.old" "$unit"
        rm -f "$data/auth" "$data/exec.json"
        tar -xzf "$backup" -C "$data"
        systemctl daemon-reload
        systemctl start ltstats_server
        FAILED=1
    fi
    rm -rf "$staging"
}

update_agent() {
    local unit=/etc/systemd/system/ltstats_agent.service domain paths old
    if matches /bin/ltstats_agent "ltstats_agent_$ARCH"; then
        echo "The agent is already up to date."
        return
    fi
    domain=$(sed -n 's/^ExecStart=\S* \(\S*\).*/\1/p' "$unit")
    paths=$(sed -n 's/^ExecStart=\S* \S* \S*//p' "$unit")
    paths=${paths# }
    old=$(mktemp)
    cp -p /bin/ltstats_agent "$old"
    cp -p "$unit" "$old.unit"
    create_user
    download "ltstats_agent_$ARCH" /bin/ltstats_agent 755
    write_agent_unit "$domain" "$paths"
    systemctl restart ltstats_agent
    sleep 3
    if systemctl is-active --quiet ltstats_agent; then
        echo "Agent updated to $VERSION."
    else
        echo "The new agent did not start, rolling back." >&2
        install -m 755 "$old" /bin/ltstats_agent
        cp -p "$old.unit" "$unit"
        systemctl daemon-reload
        systemctl restart ltstats_agent
        FAILED=1
    fi
    rm -f "$old" "$old.unit"
}

if [ -e /etc/systemd/system/ltstats_server.service ]; then
    if server_current; then
        echo "The server is already up to date."
    else
        update_server
    fi
fi
if [ -e /etc/systemd/system/ltstats_agent.service ]; then
    update_agent
    if [ -e /usr/local/bin/ltstats_inventory ]; then
        matches /usr/local/bin/ltstats_inventory inventory.sh || download inventory.sh /usr/local/bin/ltstats_inventory 755
    else
        echo "To collect SMART data and network interfaces, run the install command from the admin area again on this system."
    fi
fi
remove_old_ntp_client
if [ -e /etc/systemd/system/ltstats_server.service ] || [ -e /etc/systemd/system/ltstats_agent.service ]; then
    write_update_command
fi
exit $FAILED
