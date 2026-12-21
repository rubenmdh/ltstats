#!/bin/sh
# Assembles the release files from the output of build.sh into dist/release.
# Usage: ./release.sh VERSION [OWNER/REPOSITORY]
set -eu

ROOT=$(cd "$(dirname "$0")" && pwd)
DIST=${DIST:-$ROOT/dist}
OUT=$DIST/release
VERSION=${1:?Usage: ./release.sh VERSION [OWNER/REPOSITORY]}
REPO=${2:-rubenmdh/ltstats}

rm -rf "$OUT"
mkdir -p "$OUT"
cp "$DIST"/ltstats_agent_* "$DIST"/ltstats_server_* "$OUT/"
cp "$ROOT/apexcharts.min.js" "$ROOT/notify.sh" "$ROOT/inventory.sh" "$OUT/"
cp "$ROOT/status-source.html" "$OUT/status.html"
cp "$ROOT/monitor-source.html" "$OUT/monitor.html"

checksums() {
    (cd "$OUT" && sha256sum -- *)
}

script() { # NAME: inline common.sh with the checksums of everything released so far
    checksums > "$DIST/SHA256SUMS.tmp"
    sed -e "/^#@COMMON@\$/{
r $ROOT/scripts/common.sh
d
}" "$ROOT/scripts/$1" | sed -e "/^@CHECKSUMS@\$/{
r $DIST/SHA256SUMS.tmp
d
}" -e "s|@VERSION@|$VERSION|g" -e "s|@REPO@|$REPO|g" > "$OUT/$1"
    rm "$DIST/SHA256SUMS.tmp"
}

# order matters: admin.html contains the hash of the agent installer, the server scripts the hash of admin.html
script install_agent.sh
agent_hash=$(sha256sum "$OUT/install_agent.sh" | cut -d ' ' -f 1)
url="https://github.com/$REPO/releases/download/$VERSION/install_agent.sh"
command="curl -fsSL $url -o install.sh \&\& echo \"$agent_hash  install.sh\" \| sha256sum -c \&\& sudo bash install.sh DOMAIN TOKEN inventory \"ADDITIONAL_PATHS\" # NAME"
sed "s|@AGENT_COMMAND@|$command|" "$ROOT/admin-source.html" > "$OUT/admin.html"
script update.sh
script install_server.sh
checksums > "$DIST/SHA256SUMS"
mv "$DIST/SHA256SUMS" "$OUT/SHA256SUMS"
echo "Release $VERSION is in $OUT"
