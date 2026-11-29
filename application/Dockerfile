ARG ALPINE_VERSION=3.24
FROM node:22-alpine${ALPINE_VERSION} AS dependencies
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund

FROM alpine:${ALPINE_VERSION} AS runtime
ENV NODE_ENV=production
RUN apk upgrade --no-cache \
    && apk add --no-cache ca-certificates libstdc++ \
    && addgroup -S -g 1000 node \
    && adduser -S -D -u 1000 -G node node
WORKDIR /app
COPY --from=dependencies /usr/local/bin/node /usr/local/bin/node
COPY --from=dependencies /app/node_modules ./node_modules
COPY package.json broker.js events.js clients.js telemetry.js otel-bootstrap.js ./
USER 1000:1000
RUN node --version

FROM runtime AS worker
COPY worker ./worker
EXPOSE 8081
ENV OTEL_SERVICE_NAME=catalog-worker
CMD ["node", "--import", "./otel-bootstrap.js", "worker/index.js"]

FROM runtime AS api
COPY index.js init-db.js init-broker.js ./
EXPOSE 8080
ENV OTEL_SERVICE_NAME=catalog-api
CMD ["node", "--import", "./otel-bootstrap.js", "index.js"]
