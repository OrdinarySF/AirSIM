FROM node:22-bookworm-slim@sha256:bb1bfa8eeb0ecbb463fc52f1b689d147b73f53cc57ab6cf0d22eb27504e27070
WORKDIR /app/self-hosted
COPY push-relay-worker/self-hosted/package*.json ./
RUN npm ci --omit=dev --no-audit --no-fund && node_modules/.bin/workerd --version \
 && mkdir -m 0700 /data && chown node:node /data
# Slim lacks an OS CA bundle. workerd loads one even with the APNs-only adapter.
RUN mkdir -p /etc/ssl/certs && node -e "require('fs').writeFileSync('/etc/ssl/certs/ca-certificates.crt', require('tls').rootCertificates.join('\n'))"
COPY LICENSE NOTICE THIRD_PARTY_NOTICES.md /app/
COPY push-relay-worker/src/*.mjs /app/src/
COPY push-relay-worker/self-hosted/*.mjs ./
COPY push-relay-worker/self-hosted/private/*.mjs ./private/
USER node
CMD ["node", "private/start.mjs"]
