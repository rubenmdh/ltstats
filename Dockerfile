# LTstats server image. Build the release files first:
#   ./build.sh && ./release.sh dev && docker build -t ltstats .
FROM debian:trixie-slim

ARG TARGETARCH

RUN apt-get update && \
    apt-get install -y --no-install-recommends msmtp curl ca-certificates && \
    rm -rf /var/lib/apt/lists/*

COPY dist/release/ /release/
COPY docker-start.sh /start.sh

RUN case "$TARGETARCH" in amd64) a=x86_64 ;; 386) a=i686 ;; arm) a=armhf ;; *) a="$TARGETARCH" ;; esac && \
    install -m 755 "/release/ltstats_server_docker_$a" /bin/ltstats_server && \
    chmod 755 /start.sh && mkdir /status

VOLUME ["/status"]
EXPOSE 8080
ENTRYPOINT ["/start.sh"]
