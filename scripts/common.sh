# Shared by the install and update scripts, inlined into them by release.sh
VERSION='@VERSION@'
REPO='@REPO@'
BASE_URL=${LTSTATS_BASE_URL:-https://github.com/$REPO/releases/download/$VERSION}
CHECKSUMS='
@CHECKSUMS@
'

die() {
    echo "$*" >&2
    exit 1
}

need_root() {
    [ "$(id -u)" = 0 ] || die "This script needs to be run as root."
}

arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo x86_64 ;;
        i?86) echo i686 ;;
        aarch64|arm64) echo arm64 ;;
        armv6l|armv7l|armv8l) echo armhf ;;
        riscv64) echo riscv64 ;;
        *) die "Unsupported architecture: $(uname -m)" ;;
    esac
}

checksum() { # NAME
    echo "$CHECKSUMS" | awk -v name="$1" '$2 == name { print $1 }'
}

matches() { # FILE NAME
    [ -e "$1" ] && [ "$(sha256sum "$1" | cut -d ' ' -f 1)" = "$(checksum "$2")" ]
}

# Downloads a release file, verifies it and only then puts it in place
download() { # NAME DESTINATION MODE
    local tmp
    [ -n "$(checksum "$1")" ] || die "No checksum known for $1."
    tmp=$(mktemp)
    if command -v curl > /dev/null; then
        curl -fsSL "$BASE_URL/$1" -o "$tmp" || die "Downloading $1 failed."
    else
        wget -q "$BASE_URL/$1" -O "$tmp" || die "Downloading $1 failed (install curl or wget)."
    fi
    matches "$tmp" "$1" || die "Checksum mismatch for $1."
    install -m "$3" "$tmp" "$2"
    rm -f "$tmp"
}

# ltstats-update always fetches the updater of the latest release
write_update_command() {
    printf '#!/bin/sh\n# Updates the LTstats server/agent on this machine to the latest release\ntmp=$(mktemp) && curl -fsSL "https://github.com/%s/releases/latest/download/update.sh" -o "$tmp" && bash "$tmp" "$@"\nrm -f "$tmp"\n' "$REPO" > /usr/local/sbin/ltstats-update
    chmod 755 /usr/local/sbin/ltstats-update
}

create_user() {
    id ltstats > /dev/null 2>&1 || useradd -r -M -s /usr/sbin/nologin ltstats || die "Creating the ltstats user failed."
}

# The agent and server need an accurate clock: use the distribution's NTP client
ensure_time_sync() {
    if systemctl is-active --quiet systemd-timesyncd || systemctl is-active --quiet chrony || systemctl is-active --quiet chronyd || systemctl is-active --quiet ntp || systemctl is-active --quiet ntpd || systemctl is-active --quiet ntpsec; then
        return
    fi
    timedatectl set-ntp true 2> /dev/null || echo "WARNING: no NTP client is running, please install chrony or systemd-timesyncd."
}

remove_old_ntp_client() {
    [ -e /etc/systemd/system/ltstats_ntp.service ] || return 0
    systemctl disable --now ltstats_ntp 2> /dev/null
    rm -f /etc/systemd/system/ltstats_ntp.service /bin/ltstats_ntp
    systemctl daemon-reload
    ensure_time_sync
}

# ping checks use unprivileged ICMP sockets, which the kernel only allows for the groups in this range
allow_ping() {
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
}

hardening() {
    cat << 'EOF'
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
CapabilityBoundingSet=
ProtectSystem=strict
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
LockPersonality=true
MemoryDenyWriteExecute=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
SystemCallArchitectures=native
UMask=0077
EOF
}

write_server_unit() { # DATA_PATH PORT
    {
        printf '[Unit]\nDescription=LTstats monitoring server\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\n'
        printf 'ExecStart=/bin/ltstats_server "%s" 128 %s\nUser=ltstats\nReadWritePaths="%s"\n' "$1" "$2" "$1"
        hardening
        printf '\n[Install]\nWantedBy=multi-user.target\n'
    } > /etc/systemd/system/ltstats_server.service
    systemctl daemon-reload
}

write_inventory_units() { # DOMAIN
    cat > /etc/systemd/system/ltstats_inventory.service << EOF
[Unit]
Description=LTstats inventory collector (SMART, filesystems, interfaces)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/ltstats_inventory $1
NoNewPrivileges=true
CapabilityBoundingSet=CAP_SYS_RAWIO CAP_SYS_ADMIN CAP_DAC_READ_SEARCH
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
EOF
    cat > /etc/systemd/system/ltstats_inventory.timer << EOF
[Unit]
Description=Run the LTstats inventory collector regularly

[Timer]
OnBootSec=2min
OnUnitActiveSec=30min
RandomizedDelaySec=2min

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
}

write_agent_unit() { # DOMAIN PATHS
    {
        printf '[Unit]\nDescription=LTstats monitoring agent\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\n'
        printf 'ExecStart=/bin/ltstats_agent %s /etc/monitoring_token%s\nUser=ltstats\nProtectHome=read-only\n' "$1" "${2:+ $2}"
        hardening
        printf '\n[Install]\nWantedBy=multi-user.target\n'
    } > /etc/systemd/system/ltstats_agent.service
    systemctl daemon-reload
}
