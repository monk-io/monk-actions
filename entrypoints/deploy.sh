#!/bin/sh
set -e

. /opt/monk-actions/scripts/handoff.sh

# Credentials arrive one of two ways:
#  - Capsule flows: sealed by fetch-metadata (scripts/handoff.sh), opened here with
#    the monk-token input (MONK_HANDOFF_KEY).
#  - Static CI/CD flows: plain MONKCODE / MONK_SERVICE_TOKEN env vars mapped
#    straight from repo secrets — used as-is.
# The handed-off variants take precedence when both are set.
if [ -n "$MONKCODE_B64" ]; then
    MONKCODE=$(handoff_open "$MONKCODE_B64" MONK_HANDOFF_KEY monkcode-b64)
    echo "::add-mask::$MONKCODE"
    export MONKCODE
fi
if [ -n "$MONK_JIT_CLI_TOKEN_B64" ]; then
    MONK_SERVICE_TOKEN=$(handoff_open "$MONK_JIT_CLI_TOKEN_B64" MONK_HANDOFF_KEY monk-jit-cli-token-b64)
    echo "::add-mask::$MONK_SERVICE_TOKEN"
    export MONK_SERVICE_TOKEN
fi
unset MONK_HANDOFF_KEY

/opt/monk-actions/scripts/dynenv-deploy.sh
DEPLOY_RC=$?

# Best-effort preview URL extraction. Never fails the action.
/opt/monk-actions/scripts/preview-url.sh || true

# A deploy whose preview doesn't answer is not a success (see the script for
# when this fails the run and when it only warns).
/opt/monk-actions/scripts/preview-health.sh || exit 1

exit $DEPLOY_RC
