#!/bin/sh
set -e
. "$(dirname "$0")/monk-json.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

. "$(dirname "$0")/workload-secrets.sh"
. "$(dirname "$0")/extra-pools.sh"

printf "${GREEN}Monk Capsules - Provision on Existing Cluster${NC}\n"

# Validate required env vars
for var in ENVIRONMENT_NAME MONK_CAPSULE_TOKEN MONK_SUBSCRIPTION_API_BASE MONK_AUTH_SERVICE_URL MONK_API_PREFIX MONK_PROJECT_SLUG TARGET_CLUSTER_ID; do
    eval val=\$$var
    if [ -z "$val" ]; then
        printf "${RED}Error: $var is required${NC}\n"
        exit 1
    fi
done

PEER_POOL_TAG="${PEER_POOL_TAG:-capsule-pool}"
AUTH_HEADER="Authorization: Bearer $MONK_CAPSULE_TOKEN"
BRANCH_NAME="${BRANCH_NAME:-$ENVIRONMENT_NAME}"
GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-}"
GITHUB_ENVIRONMENT="${GITHUB_ENVIRONMENT:-capsule-$ENVIRONMENT_NAME}"
NOW_UTC="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

# Mint a short-lived JIT CLI token from the capsule master token
mint_jit_token() {
    local perms="$1"
    local name="${2:-jit-$$}"
    local ttl="${3:-60}"
    if ! JIT_RESPONSE=$(curl -sf -X POST "$MONK_AUTH_SERVICE_URL/api-keys" \
        -H "Authorization: Bearer $MONK_CAPSULE_TOKEN" \
        -H "Content-Type: application/json" \
        -d "{\"name\":\"$name\",\"permissions\":$perms,\"expires_in_minutes\":$ttl}"); then
        printf "${RED}Error: Failed to mint JIT token${NC}\n" >&2
        return 1
    fi
    JIT_TOKEN=$(echo "$JIT_RESPONSE" | jq -r '.jwt // empty')
    if [ -z "$JIT_TOKEN" ]; then
        printf "${RED}Error: JIT token response did not include jwt${NC}\n" >&2
        return 1
    fi
    echo "$JIT_TOKEN"
}

TARGET_CLUSTER_TOKEN="${TARGET_CLUSTER_TOKEN:-}"
if [ -n "$TARGET_CLUSTER_TOKEN" ]; then
    printf "${GREEN}Using service token for cluster authentication.${NC}\n"
    export MONK_SERVICE_TOKEN="$TARGET_CLUSTER_TOKEN"
else
    printf "${GREEN}Minting JIT CLI token...${NC}\n"
    CLI_PERMS="[\"manage:/projects/$MONK_PROJECT_SLUG/clusters/**\",\"manage:/projects/$MONK_PROJECT_SLUG/secrets/**\",\"manage:/projects/$MONK_PROJECT_SLUG/registry/**\"]"
    MONK_JIT_CLI_TOKEN=$(mint_jit_token "$CLI_PERMS" "provision-on-cluster-$ENVIRONMENT_NAME" 90)
    if [ -z "$MONK_JIT_CLI_TOKEN" ] || [ "$MONK_JIT_CLI_TOKEN" = "null" ]; then
        printf "${RED}Error: JIT CLI token mint returned empty${NC}\n"
        exit 1
    fi
    export MONK_SERVICE_TOKEN="$MONK_JIT_CLI_TOKEN"
fi
export MONK_CLI_NO_FANCY=true
export MONK_CLI_NO_COLOR=true
export MONK_NO_INTERACTIVE=true

# ============================================================================
# Step 1: Retrieve target cluster info from backend
# ============================================================================
printf "${GREEN}Fetching target cluster info...${NC}\n"
CLUSTER_HTTP_CODE=$(curl -s -o /tmp/cluster_response.json -w "%{http_code}" \
    "$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/clusters/$TARGET_CLUSTER_ID" \
    -H "$AUTH_HEADER")
if [ "$CLUSTER_HTTP_CODE" != "200" ]; then
    printf "${RED}Error: Failed to fetch target cluster (HTTP $CLUSTER_HTTP_CODE)${NC}\n"
    cat /tmp/cluster_response.json 2>/dev/null || true
    exit 1
fi
MONKCODE=$(jq -r '.monkcode // empty' /tmp/cluster_response.json)
CLUSTER_ID=$(jq -r '.clusterId // empty' /tmp/cluster_response.json)
CLUSTER_NAME=$(jq -r '.name // empty' /tmp/cluster_response.json)
if [ -z "$MONKCODE" ]; then
    printf "${RED}Error: Target cluster has no monkcode${NC}\n"
    exit 1
fi
printf "${GREEN}Target cluster: $CLUSTER_NAME (ID: $CLUSTER_ID)${NC}\n"

# ============================================================================
# Step 2: Verify pool nodes are available
# ============================================================================
export MONK_SOCKET="monkcode://$MONKCODE"

printf "${GREEN}Listing peers with pool tag '$PEER_POOL_TAG'...${NC}\n"
PEERS_JSON=$(monk_peers_json) || {
    printf "${RED}Error: could not read the cluster's peers${NC}\n"
    exit 1
}
POOL_COUNT=$(echo "$PEERS_JSON" | jq --arg tag "$PEER_POOL_TAG" '[.[] | select(.tags != null and (.tags | index($tag)))] | length')

if [ "$POOL_COUNT" -eq 0 ]; then
    printf "${RED}Error: No peers found with pool tag '$PEER_POOL_TAG'${NC}\n"
    exit 1
fi
printf "${GREEN}Found $POOL_COUNT peer(s) in pool — deploying across all.${NC}\n"

# Extra pools (input extra-pools) aren't grown in cluster mode: the cluster is shared and its
# machines are its owner's. A runnable with `affinity: tag: <tag>` still runs on peers of that
# cluster that carry the tag, so each pool is checked for peers and a missing one is reported.
if [ -n "$(printf '%s' "${EXTRA_POOLS:-}" | tr -d ' \t\r\n')" ]; then
    EXTRA_POOLS_PLAN=$(printf '%s\n' "$EXTRA_POOLS" | extra_pools_parse "$PEER_POOL_TAG") || {
        printf "${RED}Error: invalid extra-pools input${NC}\n"
        exit 1
    }
    printf '%s\n' "$EXTRA_POOLS_PLAN" | while read -r tag itype count disk; do
        [ -n "$tag" ] || continue
        have=$(extra_pools_count "$PEERS_JSON" "$tag")
        if [ "$have" -eq 0 ]; then
            echo "::warning title=extra-pools not grown in cluster mode::The shared cluster has no peer tagged '$tag', so runnables with affinity tag '$tag' won't be placed. Cluster mode doesn't add machines to a shared cluster; tag existing peers '$tag' (monk cluster peer-tags) or grow the cluster with that tag."
        else
            printf "${GREEN}Extra pool '$tag': the shared cluster has $have peer(s) with that tag (cluster mode uses them as they are; instance-type and count apply in cloud mode only).${NC}\n"
        fi
    done
fi

# ============================================================================
# Step 3: Seed scoped secrets for this environment
# WORKLOAD_SECRETS: see workload-secrets.sh.
# ============================================================================
seed_scoped_secret() {
    if [ -n "$2" ]; then
        monk secrets add --scope "$ENVIRONMENT_NAME" "$1=$2"
    else
        printf "${YELLOW}Warning: value for $1 is empty, skipping${NC}\n"
    fi
}

if [ -n "$WORKLOAD_SECRETS" ]; then
    printf "${GREEN}Seeding scoped secrets for environment '$ENVIRONMENT_NAME'...${NC}\n"
    each_workload_secret seed_scoped_secret
    printf "${GREEN}Scoped secrets configured.${NC}\n"
else
    printf "${YELLOW}No workload secrets to seed.${NC}\n"
fi

# ============================================================================
# Step 4: Create/update environment in backend
# ============================================================================
ENV_PATH="$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/projects/$MONK_PROJECT_SLUG/environments/$ENVIRONMENT_NAME"

printf "${GREEN}Checking if environment exists: $ENVIRONMENT_NAME...${NC}\n"
ENV_HTTP_CODE=$(curl -s -o /tmp/existing_env_response.json -w "%{http_code}" "$ENV_PATH" -H "$AUTH_HEADER")

CAPSULE_PAYLOAD=$(jq -n \
    --arg branch "$BRANCH_NAME" \
    --arg repo "$GITHUB_REPOSITORY" \
    --arg org "$MONK_ORG_SLUG" --arg api_prefix "$MONK_API_PREFIX" \
    --arg project "$MONK_PROJECT_SLUG" \
    --arg cluster "$CLUSTER_NAME" \
    --arg ghenv "$GITHUB_ENVIRONMENT" \
    --arg now "$NOW_UTC" \
    '{source:"dynenv",branch:$branch,repository:$repo,orgSlug:$org,projectSlug:$project,clusterName:$cluster,githubEnvironment:$ghenv,status:"provisioned",updatedAt:$now}')

if [ "$ENV_HTTP_CODE" = "200" ]; then
    printf "${GREEN}Environment exists, updating...${NC}\n"
    curl -sf -X PATCH "$ENV_PATH" \
        -H "$AUTH_HEADER" -H "Content-Type: application/json" \
        -d "{\"settings\":{\"capsule\":$CAPSULE_PAYLOAD}}" > /dev/null
else
    printf "${GREEN}Creating environment '$ENVIRONMENT_NAME'...${NC}\n"
    curl -sf -X POST "$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/environments" \
        -H "$AUTH_HEADER" -H "Content-Type: application/json" \
        -d "{\"name\":\"$ENVIRONMENT_NAME\",\"clusterId\":\"$CLUSTER_ID\",\"projectSlug\":\"$MONK_PROJECT_SLUG\",\"settings\":{\"capsule\":$CAPSULE_PAYLOAD}}" > /dev/null
fi

# Link cluster to environment (idempotent)
printf "${GREEN}Linking cluster to environment...${NC}\n"
if curl -sf -X PUT "$ENV_PATH/cluster" \
    -H "$AUTH_HEADER" -H "Content-Type: application/json" \
    -d "{\"clusterId\":\"$CLUSTER_ID\",\"force\":true}" > /dev/null 2>&1; then
    # Recorded only once the link is in place: the mode says the linked cluster is a shared one, and
    # the cleanup of a cloud capsule never destroys a cluster recorded that way.
    curl -sf -X PATCH "$ENV_PATH" \
        -H "$AUTH_HEADER" -H "Content-Type: application/json" \
        -d '{"settings":{"capsule":{"mode":"cluster"}}}' > /dev/null 2>&1 || true
fi

printf "${GREEN}Provisioning on existing cluster complete! Environment '$ENVIRONMENT_NAME' ready on cluster '$CLUSTER_NAME'.${NC}\n"
