#!/bin/bash
# LTstats agent installer for systems using systemd
#@COMMON@

need_root
ARCH=$(arch) || exit 1
DOMAIN=$1
TOKEN=$2
OPTION=$3
ADDITIONAL_PATHS=$4
[ -n "$DOMAIN" ] && [[ $TOKEN =~ ^[0-9a-fA-F]{32}$ ]] || die "Usage: $0 DOMAIN TOKEN [no-inventory] [\"PATHS\"]"

create_user
ensure_time_sync
remove_old_ntp_client
systemctl stop ltstats_agent 2> /dev/null
download "ltstats_agent_$ARCH" /bin/ltstats_agent 755
(umask 077 && echo "$TOKEN" > /etc/monitoring_token)
chown ltstats /etc/monitoring_token
chmod 600 /etc/monitoring_token
write_agent_unit "$DOMAIN" "$ADDITIONAL_PATHS"
systemctl enable --now ltstats_agent
write_update_command

if [ "$OPTION" != "no-inventory" ]; then
    download inventory.sh /usr/local/bin/ltstats_inventory 755
    write_inventory_units "$DOMAIN"
    systemctl enable --now ltstats_inventory.timer
    systemctl start --no-block ltstats_inventory.service
    command -v smartctl > /dev/null || echo "Install smartmontools to see the drive health (SMART)."
else
    systemctl disable --now ltstats_inventory.timer 2> /dev/null
fi

echo "The LTstats agent has been installed, the first statistics will be visible in about a minute."
