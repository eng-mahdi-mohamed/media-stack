# Custom Caddy build with the Cloudflare DNS-01 module
# (the official image does not include DNS provider plugins)
FROM caddy:2-builder AS builder
RUN xcaddy build --with github.com/caddy-dns/cloudflare

FROM caddy:2
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
