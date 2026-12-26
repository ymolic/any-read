FROM node:24-bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg ca-certificates tini \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY server/ ./server/
COPY mcp/ ./mcp/

RUN mkdir -p /data \
    && chown -R node:node /data /app \
    && chmod 0700 /data

USER node

ENV NODE_ENV=production \
    READ_HOST=0.0.0.0 \
    READ_PORT=9620 \
    READ_DB=/data/anyread.sqlite \
    READ_AUDIO_DIR=/data/audio \
    READ_TRUST_PROXY=0

EXPOSE 9620
VOLUME ["/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD node -e "fetch('http://127.0.0.1:' + (process.env.READ_PORT || 9620) + '/read/v1/health').then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))"

ENTRYPOINT ["/usr/bin/tini", "-s", "--"]
CMD ["node", "server/server.mjs"]
