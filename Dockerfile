ARG MONK_CI_VERSION=latest
FROM registry.monk.io/monk-ci:${MONK_CI_VERSION}

# Capsule scripts need curl, jq (likely already in monk-ci) and htpasswd for
# generating the per-cluster registry password hash; openssl seals and opens the
# secrets fetch-metadata hands to later jobs (scripts/handoff.sh).
RUN apk add --no-cache curl jq apache2-utils openssl

COPY scripts/      /opt/monk-actions/scripts/
COPY entrypoints/  /opt/monk-actions/entrypoints/

RUN chmod +x /opt/monk-actions/scripts/*.sh /opt/monk-actions/entrypoints/*.sh

# Each action.yml overrides ENTRYPOINT; this default is just a safety net.
ENTRYPOINT ["/bin/sh", "-c", "echo 'monk-actions image — override entrypoint per action'; exit 1"]
