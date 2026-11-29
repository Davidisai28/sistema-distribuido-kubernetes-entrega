FROM ubuntu:24.04
ARG WAZUH_PACKAGE_SHA256
RUN test -n "$WAZUH_PACKAGE_SHA256" \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl procps \
    && curl --fail --silent --show-error --location \
       https://packages.wazuh.com/4.x/apt/pool/main/w/wazuh-agent/wazuh-agent_4.14.10-1_amd64.deb -o /tmp/agent.deb \
    && printf '%s  /tmp/agent.deb\n' "$WAZUH_PACKAGE_SHA256" | sha256sum --check \
    && apt-get install -y --no-install-recommends /tmp/agent.deb
COPY start-agent.sh /usr/local/bin/start-agent
ENTRYPOINT ["sh", "/usr/local/bin/start-agent"]
