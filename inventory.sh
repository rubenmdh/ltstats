#!/bin/bash
# LTstats inventory collector: drive health (SMART), filesystems, network interfaces and temperatures.
# Separate from the agent: it runs every now and then as root (smartctl needs it), only reads, and sends one JSON document.
#
# Usage: ltstats_inventory DOMAIN [TOKEN_PATH]
#        ltstats_inventory --print            show what would be sent
# Optional tools: smartmontools (SMART), iproute2 (interfaces), zfsutils (pools)

export LC_ALL=C

# makes a JSON string out of stdin
json_string() {
    awk 'BEGIN { printf "\"" } {
        gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/[\001-\037]/, " ")
        if (NR > 1) printf "\\n"
        printf "%s", $0
    } END { printf "\"" }'
}

# joins the non-empty lines of stdin with commas
json_array() {
    awk 'BEGIN { printf "[" } NF { if (n++) printf ","; print } END { printf "]" }'
}

filesystems() {
    df -P -T -B1 2> /dev/null | awk '
        function str(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return "\"" s "\"" }
        NR > 1 && $2 !~ /^(tmpfs|devtmpfs|squashfs|overlay|efivarfs|ramfs|fuse\.lxcfs|fuse)$/ && $3 > 0 {
            mount = $7
            for (i = 8; i <= NF; ++i) mount = mount " " $i
            printf "{\"fs\":%s,\"type\":%s,\"size\":%.0f,\"used\":%.0f,\"avail\":%.0f,\"mount\":%s}\n", str($1), str($2), $3, $4, $5, str(mount)
        }' | json_array
}

interfaces() {
    local json
    json=$(ip -j addr show 2> /dev/null)
    echo "${json:-[]}"
}

temperatures() {
    local input dir name label value
    for input in /sys/class/hwmon/hwmon*/temp*_input; do
        [ -r "$input" ] || continue
        dir=${input%/*}
        value=$(cat "$input" 2> /dev/null)
        [[ $value =~ ^-?[0-9]+$ ]] || continue
        name=$(cat "$dir/name" 2> /dev/null)
        label=$(cat "${input%_input}_label" 2> /dev/null)
        printf '{"name":%s,"c":%s}\n' "$(echo "$name ${label:-${input##*/}}" | json_string)" "$((value / 1000))"
    done | json_array
}

smart() {
    command -v smartctl > /dev/null || { echo '[]'; return; }
    local device type output
    smartctl --scan 2> /dev/null | while read -r device _ type _; do
        # --scan reports SATA disks as "scsi", let smartctl detect those itself
        local type_option=()
        [ "$type" = scsi ] || type_option=(-d "$type")
        # -n standby: don't spin up sleeping disks
        output=$(smartctl -n standby -j -i -H -A "${type_option[@]}" "$device" 2> /dev/null < /dev/null)
        [[ $output == "{"* && $output == *'"model_name"'* ]] && tr -d '\n' <<< "$output" && echo
    done | json_array
}

pools() {
    command -v zpool > /dev/null || { echo '[]'; return; }
    zpool list -H -p -o name,size,alloc,health 2> /dev/null | while read -r name size alloc health; do
        printf '{"name":%s,"size":%s,"alloc":%s,"health":%s}\n' "$(echo "$name" | json_string)" "${size:-0}" "${alloc:-0}" "$(echo "$health" | json_string)"
    done | json_array
}

collect() {
    local os
    # shellcheck source=/dev/null
    os=$(. /etc/os-release 2> /dev/null && echo "$PRETTY_NAME")
    printf '{"v":1,"hostname":%s,"os":%s,"disks":%s,"interfaces":%s,"temps":%s,"smart":%s,"pools":%s,"mdstat":%s}' \
        "$(uname -n | json_string)" "$(echo "$os" | json_string)" "$(filesystems)" "$(interfaces)" "$(temperatures)" "$(smart)" "$(pools)" \
        "$(grep -A 2 '^md' /proc/mdstat 2> /dev/null | json_string)"
}

if [ "$1" = "--print" ]; then
    collect
    echo
    exit
fi
[ -n "$1" ] || { echo "Usage: $0 DOMAIN [TOKEN_PATH] | --print" >&2; exit 99; }
TOKEN=$(tr -d '\n' < "${2:-/etc/monitoring_token}") || exit 1
case "$1" in
    *://*) URL=$1/inventory ;;
    *) URL=https://$1/inventory ;;
esac
# the token is not passed as an argument, to keep it out of the process list
collect | curl -fsS --max-time 30 -H @<(printf 'X-Token: %s\n' "$TOKEN") -H 'Content-Type: application/json' --data-binary @- "$URL"
