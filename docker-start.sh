#!/bin/bash
# Entry point of the Docker image
set -eu

if [ -n "${SMTP_HOST:-}" ]; then
    (umask 077 && cat > /etc/msmtprc << EOF
defaults
auth plain
tls on
tls_starttls off
tls_trust_file /etc/ssl/certs/ca-certificates.crt
account default
host $SMTP_HOST
port ${SMTP_PORT:-465}
user $SMTP_USER
from $SMTP_USER
password "$SMTP_PASSWORD"
EOF
    )
fi
export SMTP_SENDTO=${SMTP_SENDTO:-}

# the web pages belong to the image, so that they are updated with it
cp /release/status.html /release/monitor.html /release/admin.html /release/apexcharts.min.js /status/
[ -e /status/notify.sh ] || install -m 700 /release/notify.sh /status/notify.sh

if [ ! -f /status/data.json ]; then
    PASSWORD=${ADMIN_PASSWORD:-}
    if [ -z "$PASSWORD" ]; then
        PASSWORD=$(head -c 18 /dev/urandom | base64)
        echo "Generated admin password: $PASSWORD"
    fi
    printf '{"time":%s,"hash":"%s","monitors":{},"pages":{"main":["Main page",true,[]]},"hide":[],"notifications":{"every":60,"sample":30},"copy":""}' \
        "$(date +%s)" "$(printf %s "$PASSWORD" | sha256sum | cut -d ' ' -f 1)" > /status/data.json
    echo '["/status/notify.sh","NAME","TYPE","STILL_MET","VALUE"]' > /status/exec.json
fi

exec /bin/ltstats_server /status 128 8080
