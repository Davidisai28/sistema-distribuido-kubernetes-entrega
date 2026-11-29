FROM node:22-alpine AS bundle
WORKDIR /web
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY telemetry.js ./
RUN npm run build

FROM nginx/nginx-unprivileged:1.31-alpine-otel
USER 0:0
RUN apk upgrade --no-cache
ARG SITE=site1
COPY --chmod=755 otel-resolver.envsh /docker-entrypoint.d/19-otel-resolver.envsh
COPY --from=bundle /web/dist/telemetry.js /usr/share/nginx/html/telemetry.js
COPY nginx.container.conf.template /etc/nginx/templates/default.conf.template
COPY ${SITE}/index.html /usr/share/nginx/html/index.html
COPY catalog.js catalog.css /usr/share/nginx/html/
ENV API_UPSTREAM=application:8080 \
    OTEL_NGINX_TRACE=off OTEL_GRPC_UPSTREAM=127.0.0.1:4317 OTEL_HTTP_UPSTREAM=127.0.0.1:4318
RUN if ! grep -Esq '^[[:space:]]*load_module.*ngx_otel_module' /etc/nginx/nginx.conf /etc/nginx/modules/*.conf; then \
      nginx_otel_module=$(find /usr/lib/nginx/modules -name ngx_otel_module.so -print -quit) && \
      test -n "$nginx_otel_module" && sed -i "1i load_module $nginx_otel_module;" /etc/nginx/nginx.conf; \
    fi
USER 101:101
EXPOSE 8080
