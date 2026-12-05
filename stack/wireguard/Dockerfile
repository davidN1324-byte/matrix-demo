# The matrix stack's wg1 tunnel in a container: home 10.9.0.2 <-> VPS 10.9.0.1 (UDP 51821).
# Separate from any other tunnel on the VPS (e.g. wg0). Guide: docs/public/wireguard.md
FROM alpine:3.22
RUN apk add --no-cache wireguard-tools-wg iproute2 iptables iptables-legacy
COPY entrypoint.sh /entrypoint.sh
ENTRYPOINT ["sh", "/entrypoint.sh"]
