#!/bin/sh
set -e
. "$(dirname "$0")/monk-json.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

. "$(dirname "$0")/workload-secrets.sh"
. "$(dirname "$0")/extra-pools.sh"

printf "${GREEN}Monk Capsules - Provision${NC}\n"
printf "${GREEN}Creating cluster: $CLUSTER_NAME${NC}\n"

# Validate required env vars
for var in CLUSTER_NAME ENVIRONMENT_NAME MONK_CAPSULE_TOKEN MONK_SUBSCRIPTION_API_BASE MONK_AUTH_SERVICE_URL MONK_API_PREFIX MONK_PROJECT_SLUG CLOUD_PROVIDER CLOUD_REGION CLOUD_INSTANCE_TYPE CLOUD_INSTANCE_COUNT; do
    eval val=\$$var
    if [ -z "$val" ]; then
        printf "${RED}Error: $var is required${NC}\n"
        exit 1
    fi
done

# Extra node pools (input extra-pools): checked before anything is created, so a typo fails fast.
EXTRA_POOLS_PLAN=""
if [ -n "$(printf '%s' "${EXTRA_POOLS:-}" | tr -d ' \t\r\n')" ]; then
    EXTRA_POOLS_PLAN=$(printf '%s\n' "$EXTRA_POOLS" | extra_pools_parse "${BRANCH_TAG:-}") || {
        printf "${RED}Error: invalid extra-pools input${NC}\n"
        exit 1
    }
fi

AUTH_HEADER="Authorization: Bearer $MONK_CAPSULE_TOKEN"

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

printf "${GREEN}Minting JIT CLI token...${NC}\n"
CLI_PERMS="[\"manage:/projects/$MONK_PROJECT_SLUG/clusters/**\",\"manage:/projects/$MONK_PROJECT_SLUG/secrets/**\",\"manage:/projects/$MONK_PROJECT_SLUG/registry/**\"]"
MONK_JIT_CLI_TOKEN=$(mint_jit_token "$CLI_PERMS" "provision-$CLUSTER_NAME" 90)
if [ -z "$MONK_JIT_CLI_TOKEN" ] || [ "$MONK_JIT_CLI_TOKEN" = "null" ]; then
    printf "${RED}Error: JIT CLI token mint returned empty${NC}\n"
    exit 1
fi
printf "${GREEN}JIT CLI token minted.${NC}\n"

# Best-effort: sync backend cluster members into Monk cluster users.
sync_cluster_users() {
    local cluster_id="$1"
    local monkcode="$2"

    # A personal account has no members route and no teammates to sync.
    if [ "$MONK_API_PREFIX" = "personal" ]; then
        return 0
    fi

    if [ -z "$cluster_id" ] || [ -z "$monkcode" ]; then
        printf "${YELLOW}Skipping cluster user sync: cluster ID or monkcode is missing.${NC}\n"
        return 0
    fi

    printf "${GREEN}Syncing cluster users from subscription service...${NC}\n"
    MEMBERS_HTTP_CODE=$(curl -s -o /tmp/cluster_members_response.json -w "%{http_code}" \
        "$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/clusters/$cluster_id/members" \
        -H "$AUTH_HEADER")
    if [ "$MEMBERS_HTTP_CODE" -lt 200 ] || [ "$MEMBERS_HTTP_CODE" -ge 300 ]; then
        printf "${YELLOW}Warning: Failed to retrieve cluster members for sync (HTTP $MEMBERS_HTTP_CODE). Continuing without sync.${NC}\n"
        cat /tmp/cluster_members_response.json 2>/dev/null || true
        return 0
    fi

    if ! monk --json --no-interactive --nofancy --nocolor -s "monkcode://$monkcode" cluster users list > /tmp/cluster_users_existing_raw.json 2>/tmp/cluster_users_existing.err; then
        printf "${YELLOW}Warning: Failed to list existing cluster users. Continuing without sync.${NC}\n"
        cat /tmp/cluster_users_existing.err 2>/dev/null || true
        return 0
    fi
    tail -n 1 /tmp/cluster_users_existing_raw.json > /tmp/cluster_users_existing.json

    if ! jq -r '
        .[]? |
        [
          ((.email // .Email // .User.Email // "") | tostring | ascii_downcase),
          (((.role // .Role // "member") | tostring | ascii_downcase) | if . == "owner" or . == "admin" then "admin" else "user" end)
        ] |
        select(.[0] != "") |
        @tsv
      ' /tmp/cluster_members_response.json | sort -u > /tmp/cluster_users_desired.tsv; then
        printf "${YELLOW}Warning: Failed to parse desired cluster members for sync. Continuing without sync.${NC}\n"
        return 0
    fi

    if ! existing_users=$(monk_users_array < /tmp/cluster_users_existing.json); then
        printf "${YELLOW}Warning: Failed to parse existing cluster users. Continuing without sync.${NC}\n"
        return 0
    fi
    printf '%s' "$existing_users" | jq -r '
        .[] |
        [
          ((.email // .Email // "") | tostring | ascii_downcase),
          ((.role // .Role // "user") | tostring | ascii_downcase)
        ] |
        select(.[0] != "") |
        @tsv
      ' | sort -u > /tmp/cluster_users_present.tsv

    added=0
    updated=0
    removed=0
    failed=""

    while IFS="$(printf '\t')" read -r email role; do
        [ -n "$email" ] || continue
        present_role=$(awk -F '\t' -v email="$email" '$1 == email { print $2; exit }' /tmp/cluster_users_present.tsv)
        if [ -z "$present_role" ]; then
            if monk --json --no-interactive --nofancy --nocolor -s "monkcode://$monkcode" cluster users add --email "$email" --role "$role" > /tmp/cluster_user_add.json 2>/tmp/cluster_user_add.err; then
                added=$((added + 1))
            else
                printf "${YELLOW}Warning: Failed to add cluster user $email. Continuing.${NC}\n"
                cat /tmp/cluster_user_add.err 2>/dev/null || true
                failed="$failed add:$email"
            fi
        elif [ "$present_role" != "$role" ] && [ "$present_role" != "owner" ]; then
            if monk --json --no-interactive --nofancy --nocolor -s "monkcode://$monkcode" cluster users add --email "$email" --role "$role" > /tmp/cluster_user_update.json 2>/tmp/cluster_user_update.err; then
                updated=$((updated + 1))
            else
                printf "${YELLOW}Warning: Failed to update cluster user $email. Continuing.${NC}\n"
                cat /tmp/cluster_user_update.err 2>/dev/null || true
                failed="$failed update:$email"
            fi
        fi
    done < /tmp/cluster_users_desired.tsv

    while IFS="$(printf '\t')" read -r email role; do
        [ -n "$email" ] || continue
        if [ "$role" = "owner" ]; then
            continue
        fi
        if ! awk -F '\t' -v email="$email" '$1 == email { found = 1 } END { exit found ? 0 : 1 }' /tmp/cluster_users_desired.tsv; then
            if monk --json --no-interactive --nofancy --nocolor -s "monkcode://$monkcode" cluster users remove --email "$email" > /tmp/cluster_user_remove.json 2>/tmp/cluster_user_remove.err; then
                removed=$((removed + 1))
            else
                printf "${YELLOW}Warning: Failed to remove cluster user $email. Continuing.${NC}\n"
                cat /tmp/cluster_user_remove.err 2>/dev/null || true
                failed="$failed remove:$email"
            fi
        fi
    done < /tmp/cluster_users_present.tsv

    if [ -n "$failed" ]; then
        printf "${YELLOW}Cluster user sync incomplete (+%s ~%s -%s). Not done:%s. The next push to this branch retries.${NC}\n" \
            "$added" "$updated" "$removed" "$failed"
        # An annotation, so it shows on the run summary. Counts only: the log line has the emails.
        echo "::warning::Cluster user sync incomplete: $(printf '%s' "$failed" | wc -w | tr -d ' ') member change(s) not applied. The next push to this branch retries; the log lists them."
    else
        printf "${GREEN}Cluster user sync complete (+%s ~%s -%s).${NC}\n" "$added" "$updated" "$removed"
    fi
}

# Configure Monk CLI for non-interactive CI usage
export MONK_SERVICE_TOKEN="$MONK_JIT_CLI_TOKEN"
export MONK_CLI_NO_FANCY=true
export MONK_CLI_NO_COLOR=true
export MONK_NO_INTERACTIVE=true

CREATED_CLUSTER=false
CLUSTER_REGISTERED=false

# Runs on every exit. A cluster this run created but never registered has no
# record, so nothing (not even the destroy workflow) can find it later: nuke it
# now while this container is still joined to it. A registered one is kept for
# the destroy workflow, which can reach it through its record.
# On EXIT rather than ERR: an explicit `exit 1` (e.g. the backend refusing the
# registration over a plan limit) does not fire ERR, and used to leave the
# droplet running with nothing tracking it.
cleanup_on_failure() {
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    if [ "$CREATED_CLUSTER" != "true" ]; then
        printf "${YELLOW}Provisioning failed. No new cluster was created, so there is nothing to clean up.${NC}\n"
    elif [ "$CLUSTER_REGISTERED" = "true" ]; then
        printf "${YELLOW}Provisioning failed. Cluster $CLUSTER_NAME is registered and kept; run the workflow with action=destroy to remove it.${NC}\n"
    else
        printf "${YELLOW}Provisioning failed before cluster $CLUSTER_NAME was registered. Deleting it so it does not keep running untracked...${NC}\n"
        if monk cluster nuke --force --remove-volumes --remove-snapshots; then
            printf "${GREEN}Cluster $CLUSTER_NAME deleted.${NC}\n"
        else
            printf "${RED}Could not delete cluster $CLUSTER_NAME. Delete its machines in your $CLOUD_PROVIDER account by hand.${NC}\n"
        fi
    fi
}
trap cleanup_on_failure EXIT

# True when the connected cluster reports the ingress plugin as enabled. The CLI prints its JSON on
# stderr, so both streams are read; no output is "not enabled" (jq -e exits 0 on empty input).
ingress_enabled() {
    plugins_out=$(monk --json plugins list 2>&1 | tail -n 1)
    [ -n "$plugins_out" ] || return 1
    printf '%s' "$plugins_out" | monk_plugin_enabled ingress
}

# Enable the ingress plugin, retrying while the system templates sync on a
# fresh cluster (too early and monkd answers "templates/monk/system/traefik is
# not a valid runnable"). `plugins enable` exits 0 even when the daemon answers
# success:false, so the result is confirmed with `plugins list`. Idempotent: a
# reused cluster that already has ingress returns at once.
ensure_ingress() {
    if ingress_enabled; then
        printf "${GREEN}Ingress plugin already enabled.${NC}\n"
        return 0
    fi
    attempt=1
    while [ "$attempt" -le 8 ]; do
        printf "${GREEN}Enabling ingress plugin (attempt $attempt/8)...${NC}\n"
        monk --json plugins enable ingress >/tmp/ingress_enable.json 2>/tmp/ingress_enable.err || true
        if ingress_enabled; then
            printf "${GREEN}Ingress plugin enabled.${NC}\n"
            return 0
        fi
        cat /tmp/ingress_enable.json /tmp/ingress_enable.err 2>/dev/null || true
        attempt=$((attempt + 1))
        if [ "$attempt" -le 8 ]; then sleep 20; fi
    done
    return 1
}

# Grows each extra pool (input extra-pools) up to its count, in the capsule's provider and region,
# with the pool's tag only: never the branch tag, so `monk update -t <branch-tag>` keeps the app off
# it, and runnables reach it through `affinity: tag: <tag>`. Idempotent: peers that already carry
# a pool's tag count toward it, so a re-provision grows only what's missing. Works on a new cluster
# (local daemon joined) and on an existing one (MONK_SOCKET); an existing cluster grows with the
# provider credentials it was created with.
ensure_extra_pools() {
    [ -n "$EXTRA_POOLS_PLAN" ] || return 0
    local peers todo tag itype missing disk region zone disk_flags name
    peers=$(monk_peers_json) || { printf "${RED}Error: could not read the cluster's peers for extra-pools${NC}\n"; return 1; }
    todo=$(printf '%s\n' "$EXTRA_POOLS_PLAN" | extra_pools_plan "$peers") || return 1
    if [ -z "$todo" ]; then
        printf "${GREEN}Extra pools already in place: $(printf '%s\n' "$EXTRA_POOLS_PLAN" | awk '{printf "%s%s=%s", (NR > 1 ? ", " : ""), $1, $3}').${NC}\n"
        return 0
    fi
    region="$CLOUD_REGION"
    zone=""
    if [ -n "$CLOUD_ZONE" ] && { [ "$CLOUD_PROVIDER" = "gcp" ] || [ "$CLOUD_PROVIDER" = "aws" ]; }; then
        zone="--zone $CLOUD_ZONE"
    fi
    printf '%s\n' "$todo" | while read -r tag itype missing disk; do
        [ -n "$tag" ] || continue
        disk_flags=""
        if [ "$disk" != "-" ] && [ "$CLOUD_PROVIDER" != "digitalocean" ] && [ "$CLOUD_PROVIDER" != "hetzner" ]; then
            disk_flags="--disk-size $disk"
        elif [ "$disk" != "-" ]; then
            printf "${YELLOW}extra-pools: disk-size is ignored on $CLOUD_PROVIDER (the instance type sets it).${NC}\n"
        fi
        case "$CLOUD_PROVIDER" in
            gcp)   disk_flags="$disk_flags --disk-type pd-standard" ;;
            aws)   disk_flags="$disk_flags --disk-type gp2" ;;
            azure) disk_flags="$disk_flags --disk-type Standard_LRS" ;;
        esac
        # Instance names: the cluster's, then the pool's tag. 63 is the shortest provider limit (GCP).
        name=$(printf '%s-%s' "$CLUSTER_NAME" "$tag" | tr 'A-Z_.' 'a-z--' | cut -c1-63 | sed 's/-*$//')
        printf "${GREEN}Growing extra pool '$tag' ($missing x $itype in $region, tag $tag only)...${NC}\n"
        # shellcheck disable=SC2086
        monk cluster grow \
            --name "$name" \
            --tag "$tag" \
            --provider "$CLOUD_PROVIDER" \
            --region "$region" \
            --instance-type "$itype" \
            --num-instances "$missing" \
            $disk_flags $zone || { printf "${RED}Error: growing extra pool '$tag' failed${NC}\n"; exit 1; }
    done || return 1
    # Confirm, so a grow that exited 0 without adding peers doesn't pass for done.
    peers=$(monk_peers_json) || return 1
    todo=$(printf '%s\n' "$EXTRA_POOLS_PLAN" | extra_pools_plan "$peers") || return 1
    if [ -n "$todo" ]; then
        printf "${RED}Error: extra pools still short after growing: %s${NC}\n" "$(printf '%s' "$todo" | awk '{printf "%s%s missing %s", (NR > 1 ? ", " : ""), $1, $3}')"
        return 1
    fi
    printf "${GREEN}Extra pools ready.${NC}\n"
}

# ============================================================================
# I.A -- Reconcile environment and cluster (idempotent)
# ============================================================================
BRANCH_NAME="${BRANCH_NAME:-$ENVIRONMENT_NAME}"
GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-}"
GITHUB_ENVIRONMENT="${GITHUB_ENVIRONMENT:-capsule-$ENVIRONMENT_NAME}"
NOW_UTC="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
ENV_PATH="$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/projects/$MONK_PROJECT_SLUG/environments/$ENVIRONMENT_NAME"

ENV_EXISTS=false
USE_EXISTING_CLUSTER=false
REGISTRY_SETUP_REQUIRED=false
ENV_CLUSTER_ID=""
CLUSTER_ID=""
# The id of the cluster this run created, recorded as the capsule's own so that cleanup can tell it
# from one the environment was linked to later. A reused cluster (the environment's link, or one
# found by name) is not recorded here: it may have been relinked to a shared cluster, and recording
# it would let cleanup destroy that. An id recorded by an earlier run stays, the platform keeps it.
OWN_CLUSTER_ID=""
MONKCODE=""

printf "${GREEN}Checking if environment exists: $ENVIRONMENT_NAME...${NC}\n"
ENV_HTTP_CODE=$(curl -s -o /tmp/existing_env_response.json -w "%{http_code}" "$ENV_PATH" \
    -H "$AUTH_HEADER")
if [ "$ENV_HTTP_CODE" = "200" ]; then
    ENV_EXISTS=true
    ENV_CLUSTER_ID=$(jq -r '.cluster.clusterId // .clusterExternalId // empty' /tmp/existing_env_response.json)
    MONKCODE=$(jq -r '.cluster.monkcode // empty' /tmp/existing_env_response.json)
    if [ -n "$ENV_CLUSTER_ID" ] && [ -n "$MONKCODE" ]; then
        CLUSTER_ID="$ENV_CLUSTER_ID"
        USE_EXISTING_CLUSTER=true
        printf "${GREEN}Found existing environment linked to cluster $CLUSTER_ID. Reusing.${NC}\n"
    else
        printf "${YELLOW}Environment exists but has no usable cluster link. Will provision and relink.${NC}\n"
    fi
elif [ "$ENV_HTTP_CODE" = "404" ]; then
    printf "${GREEN}Environment does not exist yet. Will create it.${NC}\n"
else
    printf "${RED}Error: Failed to query environment (HTTP $ENV_HTTP_CODE)${NC}\n"
    cat /tmp/existing_env_response.json 2>/dev/null || true
    exit 1
fi

# Fast path: if environment already has a linked, reachable cluster with registry secret,
# skip expensive provisioning and continue workflow with existing resources.
if [ "$ENV_EXISTS" = "true" ] && [ "$USE_EXISTING_CLUSTER" = "true" ]; then
    printf "${GREEN}Checking whether existing capsule cluster is already provisioned...${NC}\n"
    export MONK_SOCKET="monkcode://$MONKCODE"
    if monk --json secrets get -r system/registry registry-auth >/tmp/existing_registry_secret_check.json 2>&1; then
        printf "${GREEN}Existing capsule is already provisioned. Ensuring cluster record is up to date...${NC}\n"
        curl -s -o /dev/null -w "" -X POST "$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/clusters" \
            -H "$AUTH_HEADER" \
            -H "Content-Type: application/json" \
            -d "{\"clusterId\":\"$CLUSTER_ID\",\"name\":\"$CLUSTER_NAME\",\"monkcode\":\"$MONKCODE\",\"projectSlug\":\"$MONK_PROJECT_SLUG\"}" || true
        # Extra pools added since the capsule was created are grown here too.
        if ! ensure_extra_pools; then
            exit 1
        fi
        sync_cluster_users "$CLUSTER_ID" "$MONKCODE"
        printf "${GREEN}Skipping provisioning step.${NC}\n"
        exit 0
    fi
    printf "${YELLOW}Existing capsule cluster is missing registry setup or unreachable. Continuing reconciliation.${NC}\n"
    REGISTRY_SETUP_REQUIRED=true
fi

if [ "$USE_EXISTING_CLUSTER" != "true" ] && [ "$ENV_EXISTS" != "true" ]; then
    printf "${GREEN}Checking for an existing cluster record named $CLUSTER_NAME...${NC}\n"
    CLUSTERS_HTTP_CODE=$(curl -s -o /tmp/existing_clusters_response.json -w "%{http_code}" \
        "$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/clusters" \
        -H "$AUTH_HEADER")
    if [ "$CLUSTERS_HTTP_CODE" -ge 200 ] && [ "$CLUSTERS_HTTP_CODE" -lt 300 ]; then
        CANDIDATE_CLUSTER_ID=$(jq -r --arg name "$CLUSTER_NAME" '[.[] | select((.name // "") == $name)][0].clusterId // empty' /tmp/existing_clusters_response.json)
        CANDIDATE_MONKCODE=$(jq -r --arg name "$CLUSTER_NAME" '[.[] | select((.name // "") == $name)][0].monkcode // empty' /tmp/existing_clusters_response.json)
        if [ -n "$CANDIDATE_CLUSTER_ID" ] && [ -n "$CANDIDATE_MONKCODE" ]; then
            CLUSTER_ID="$CANDIDATE_CLUSTER_ID"
            MONKCODE="$CANDIDATE_MONKCODE"
            USE_EXISTING_CLUSTER=true
            printf "${GREEN}Found existing cluster record $CLUSTER_ID by name. Reusing.${NC}\n"
        fi
    else
        printf "${YELLOW}Warning: Could not list org clusters (HTTP $CLUSTERS_HTTP_CODE). Continuing with fresh provisioning.${NC}\n"
    fi
fi

if [ "$USE_EXISTING_CLUSTER" = "true" ]; then
    printf "${GREEN}Connecting to existing cluster via MONK_SOCKET...${NC}\n"
    export MONK_SOCKET="monkcode://$MONKCODE"
    if monk --json cluster info >/tmp/existing_cluster_info.json 2>&1; then
        printf "${GREEN}Connected to existing cluster.${NC}\n"
    else
        printf "${YELLOW}Warning: Failed to reach existing cluster via MONK_SOCKET. Falling back to fresh provisioning.${NC}\n"
        USE_EXISTING_CLUSTER=false
        CLUSTER_ID=""
        MONKCODE=""
        unset MONK_SOCKET
    fi
fi

if [ "$USE_EXISTING_CLUSTER" = "true" ] && [ "$REGISTRY_SETUP_REQUIRED" != "true" ]; then
    printf "${GREEN}Checking registry credentials on existing cluster...${NC}\n"
    if monk --json secrets get -r system/registry registry-auth >/tmp/existing_registry_secret_check.json 2>&1; then
        printf "${GREEN}Existing cluster already has registry credentials.${NC}\n"
    else
        printf "${YELLOW}Registry credentials missing on existing cluster. Will configure registry on this cluster.${NC}\n"
        REGISTRY_SETUP_REQUIRED=true
    fi
fi

if [ "$USE_EXISTING_CLUSTER" != "true" ] || [ "$REGISTRY_SETUP_REQUIRED" = "true" ]; then
    if [ "$USE_EXISTING_CLUSTER" != "true" ]; then
        unset MONK_SOCKET
        # Start the Monk daemon in background (not running by default in CI container)
        printf "${GREEN}Starting Monk daemon...${NC}\n"
        monkd > /tmp/monkd.log 2>&1 &
        printf "${GREEN}Waiting for daemon to initialize (up to 60s)...${NC}\n"
        MONK_WAIT_ELAPSED=0
        while [ $MONK_WAIT_ELAPSED -lt 60 ]; do
            if monk --no-interactive --nofancy --nocolor --json version > /dev/null 2>&1; then
                printf "${GREEN}Daemon responded after ${MONK_WAIT_ELAPSED}s.${NC}\n"
                break
            fi
            sleep 2
            MONK_WAIT_ELAPSED=$((MONK_WAIT_ELAPSED + 2))
        done
        if [ $MONK_WAIT_ELAPSED -ge 60 ]; then
            printf "${RED}Daemon failed to start within 60s. Log:${NC}\n"
            cat /tmp/monkd.log 2>/dev/null || true
            exit 1
        fi
        sleep 5

        # A.2 Create new cluster
        printf "${GREEN}Creating new cluster: $CLUSTER_NAME...${NC}\n"
        monk cluster new -n "$CLUSTER_NAME"
        CREATED_CLUSTER=true

        # A.3 Inject cloud provider credentials
        printf "${GREEN}Adding cloud provider: $CLOUD_PROVIDER...${NC}\n"
        case "$CLOUD_PROVIDER" in
            digitalocean)
                monk cluster provider add --provider digitalocean --digitalocean-token "$DO_API_TOKEN"
                ;;
            hetzner)
                monk cluster provider add --provider hetzner --hetzner-token "$HCLOUD_TOKEN"
                ;;
            aws)
                monk cluster provider add --provider aws --access-key "$AWS_ACCESS_KEY_ID" --secret-key "$AWS_SECRET_ACCESS_KEY"
                ;;
            azure)
                (
                    AZURE_SDK_AUTH_FILE="$(mktemp)"
                    cleanup() { rm -f "$AZURE_SDK_AUTH_FILE"; }
                    trap cleanup EXIT
                    printf '%s' "$AZURE_SDK_AUTH" > "$AZURE_SDK_AUTH_FILE"
                    monk cluster provider add --provider azure --azure-sdk-auth "$AZURE_SDK_AUTH_FILE" --azure-resource-group "$AZURE_RESOURCE_GROUP"
                )
                ;;
            gcp)
                (
                    GCP_SERVICE_ACCOUNT_FILE="$(mktemp)"
                    cleanup() { rm -f "$GCP_SERVICE_ACCOUNT_FILE"; }
                    trap cleanup EXIT
                    printf '%s' "$GCP_SERVICE_ACCOUNT_KEY" > "$GCP_SERVICE_ACCOUNT_FILE"
                    monk cluster provider add --provider gcp --service-account-file "$GCP_SERVICE_ACCOUNT_FILE"
                )
                ;;
            *)
                printf "${RED}Error: Unknown cloud provider: $CLOUD_PROVIDER${NC}\n"
                exit 1
                ;;
        esac

        # A.4 Grow cluster (provision instances)
        # Region/zone handling per provider:
        #   GCP/AWS: --region <region> --zone <zone>  (e.g. us-east-1 + us-east-1a)
        #   others:  --region <region>
        GROW_REGION="$CLOUD_REGION"
        ZONE_FLAG=""
        if [ -n "$CLOUD_ZONE" ] && { [ "$CLOUD_PROVIDER" = "gcp" ] || [ "$CLOUD_PROVIDER" = "aws" ]; }; then
            ZONE_FLAG="--zone $CLOUD_ZONE"
        fi
        printf "${GREEN}Growing cluster ($CLOUD_INSTANCE_COUNT x $CLOUD_INSTANCE_TYPE in $GROW_REGION)...${NC}\n"
        DISK_SIZE_FLAG=""
        if [ -n "$CLOUD_DISK_SIZE" ] && [ "$CLOUD_PROVIDER" != "digitalocean" ] && [ "$CLOUD_PROVIDER" != "hetzner" ]; then
            DISK_SIZE_FLAG="--disk-size $CLOUD_DISK_SIZE"
        fi
        # Disk type defaults per provider (CLI requires an explicit value; not applicable to DigitalOcean or Hetzner).
        DISK_TYPE_FLAG=""
        case "$CLOUD_PROVIDER" in
            gcp)     DISK_TYPE_FLAG="--disk-type pd-standard" ;;
            aws)     DISK_TYPE_FLAG="--disk-type gp2" ;;
            azure)   DISK_TYPE_FLAG="--disk-type Standard_LRS" ;;
        esac
        monk cluster grow \
            --name "$CLUSTER_NAME" \
            --tag "$BRANCH_TAG" \
            --provider "$CLOUD_PROVIDER" \
            --region "$GROW_REGION" \
            --instance-type "$CLOUD_INSTANCE_TYPE" \
            --num-instances "$CLOUD_INSTANCE_COUNT" \
            --generate-domain \
            --generate-ssl-cert \
            $DISK_SIZE_FLAG $DISK_TYPE_FLAG $ZONE_FLAG

        # A.5 Extract cluster info
        printf "${GREEN}Extracting cluster information...${NC}\n"
        CLUSTER_INFO=$(monk --json cluster info 2>&1 | tail -n 1)
        MONKCODE=$(echo "$CLUSTER_INFO" | jq -r '.data.monkcode')
        CLUSTER_ID=$(echo "$CLUSTER_INFO" | jq -r '.data.id')

        if [ -z "$MONKCODE" ] || [ "$MONKCODE" = "null" ]; then
            printf "${RED}Error: Failed to extract monkcode from cluster info${NC}\n"
            exit 1
        fi
        if [ -n "$CLUSTER_ID" ] && [ "$CLUSTER_ID" != "null" ]; then
            OWN_CLUSTER_ID="$CLUSTER_ID"
        fi
        printf "${GREEN}Cluster ready. ID: $CLUSTER_ID${NC}\n"

        # Ingress is ensured at the end (B.4), for new and reused clusters alike.
        REGISTRY_SETUP_REQUIRED=true
    fi

    if [ "$REGISTRY_SETUP_REQUIRED" = "true" ]; then
        # A.6 Set up per-cluster container registry
        printf "${GREEN}Setting up container registry...${NC}\n"

        # A.6.1 Ensure a peer has the "system" tag (registry runs on the system-tagged peer)
        printf "${GREEN}Ensuring system tag on a cluster peer...${NC}\n"
        PEERS_JSON=$(monk_peers_json) || {
            printf "${RED}Error: could not read the cluster's peers${NC}\n"
            exit 1
        }
        SYSTEM_PEER_ID=$(echo "$PEERS_JSON" | jq -r '[.[] | select(.tags != null and (.tags | contains(["system"])))][0].id // empty')
        if [ -z "$SYSTEM_PEER_ID" ]; then
            # A peer of the app (branch tag) first: an extra pool's peer has no domain.
            SYSTEM_PEER_ID=$(echo "$PEERS_JSON" | jq -r --arg bt "${BRANCH_TAG:-}" '
                ([.[] | select(.name != "local" and ((.tags // []) | index($bt)))][0].id)
                // ([.[] | select(.name != "local" and (.domain // "") != "")][0].id)
                // ([.[] | select(.name != "local")][0].id) // empty')
            if [ -z "$SYSTEM_PEER_ID" ]; then
                printf "${RED}Error: No suitable peer found for system tag${NC}\n"
                exit 1
            fi
            EXISTING_TAGS=$(echo "$PEERS_JSON" | jq -r --arg id "$SYSTEM_PEER_ID" '[.[] | select(.id == $id)][0].tags // [] | join(",")')
            if [ -n "$EXISTING_TAGS" ]; then
                SYSTEM_TAGS="system,$EXISTING_TAGS"
            else
                SYSTEM_TAGS="system"
            fi
            monk cluster peer-tags --id "$SYSTEM_PEER_ID" --tag "$SYSTEM_TAGS"
            printf "${GREEN}Tagged peer $SYSTEM_PEER_ID with system tag.${NC}\n"
        else
            printf "${GREEN}System-tagged peer already exists: $SYSTEM_PEER_ID${NC}\n"
        fi

        SYSTEM_PEER_DOMAIN=$(echo "$PEERS_JSON" | jq -r --arg id "$SYSTEM_PEER_ID" '[.[] | select(.id == $id)][0].domain // empty')
        if [ -z "$SYSTEM_PEER_DOMAIN" ]; then
            printf "${RED}Error: No domain found for system peer. Ensure --generate-domain was used during grow.${NC}\n"
            exit 1
        fi

        # A.6.2 Load registry template (default path is bundled with the action image;
        # callers may override REGISTRY_TEMPLATE_PATH for local testing)
        REGISTRY_TEMPLATE_PATH="${REGISTRY_TEMPLATE_PATH:-/opt/monk-actions/scripts/registry-template.yaml}"
        if [ ! -f "$REGISTRY_TEMPLATE_PATH" ]; then
            printf "${RED}Error: Registry template not found at $REGISTRY_TEMPLATE_PATH${NC}\n"
            exit 1
        fi
        monk load "$REGISTRY_TEMPLATE_PATH"

        # A.6.3 Generate registry credentials and htpasswd
        REGISTRY_USERNAME="monk"
        REGISTRY_PASSWORD=$(head -c 16 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 16)
        # Generate bcrypt hash compatible with nginx (htpasswd installed via workflow step)
        HTPASSWD=$(htpasswd -nbBC 10 "$REGISTRY_USERNAME" "$REGISTRY_PASSWORD")
        # Ensure nginx-compatible $2y$ prefix
        HTPASSWD=$(echo "$HTPASSWD" | sed 's/\$2b\$/\$2y\$/;s/\$2a\$/\$2y\$/')
        monk secrets add -r system/nginx "htpasswd=$HTPASSWD"

        # A.6.4 Run registry and nginx services on system-tagged peer
        printf "${GREEN}Starting registry service...${NC}\n"
        monk run -t system system/registry
        printf "${GREEN}Starting nginx proxy...${NC}\n"
        monk run -t system system/nginx

        # A.6.5 Determine registry address and configure docker login
        REGISTRY_PORT=7080
        REGISTRY_ADDRESS="${SYSTEM_PEER_DOMAIN}:${REGISTRY_PORT}"
        printf "${GREEN}Registry available at: $REGISTRY_ADDRESS${NC}\n"

        # Wait for registry to be ready and configure docker login
        RETRIES=0
        REGISTRY_READY=false
        while [ "$RETRIES" -lt 5 ]; do
            RETRIES=$((RETRIES + 1))
            printf "  Waiting for registry to be ready (attempt $RETRIES/5)...\n"
            sleep 10
            if monk registry --server "$REGISTRY_ADDRESS" -u "$REGISTRY_USERNAME" -p "$REGISTRY_PASSWORD" 2>/dev/null; then
                REGISTRY_READY=true
                break
            fi
        done
        if [ "$REGISTRY_READY" != "true" ]; then
            printf "${RED}Error: Registry did not become ready in time${NC}\n"
            exit 1
        fi
        printf "${GREEN}Docker login configured for registry.${NC}\n"

        # A.6.6 Store registry credentials as a cluster secret for later retrieval
        REGISTRY_CREDS_JSON=$(printf '{"username":"%s","password":"%s","address":"%s","domain":"%s","source":"auto","tlsVerify":true}' \
            "$REGISTRY_USERNAME" "$REGISTRY_PASSWORD" "$REGISTRY_ADDRESS" "$SYSTEM_PEER_DOMAIN")
        monk secrets add -r system/registry "registry-auth=$REGISTRY_CREDS_JSON"
        printf "${GREEN}Registry credentials stored as cluster secret.${NC}\n"
    fi
fi

# A.7 Inject workload secrets
# WORKLOAD_SECRETS: see workload-secrets.sh.
seed_global_secret() {
    if [ -n "$2" ]; then
        monk secrets add -g "$1=$2"
    else
        printf "${YELLOW}Warning: value for $1 is empty, skipping${NC}\n"
    fi
}

if [ -n "$WORKLOAD_SECRETS" ]; then
    printf "${GREEN}Seeding workload secrets into cluster...${NC}\n"
    each_workload_secret seed_global_secret
    printf "${GREEN}Workload secrets configured.${NC}\n"
else
    printf "${YELLOW}No workload secrets to seed.${NC}\n"
fi

# ============================================================================
# I.B -- Create and populate environment in backend
# ============================================================================
printf "${GREEN}Syncing with subscription service...${NC}\n"

# B.1 Upsert cluster record
printf "${GREEN}Registering cluster in backend...${NC}\n"
HTTP_CODE=$(curl -s -o /tmp/cluster_response.json -w "%{http_code}" -X POST "$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/clusters" \
    -H "$AUTH_HEADER" \
    -H "Content-Type: application/json" \
    -d "{\"clusterId\":\"$CLUSTER_ID\",\"name\":\"$CLUSTER_NAME\",\"monkcode\":\"$MONKCODE\",\"projectSlug\":\"$MONK_PROJECT_SLUG\"}")
if [ "$HTTP_CODE" -lt 200 ] || [ "$HTTP_CODE" -ge 300 ]; then
    printf "${RED}Error: Failed to register cluster in backend (HTTP $HTTP_CODE)${NC}\n"
    cat /tmp/cluster_response.json 2>/dev/null || true
    exit 1
fi
printf "${GREEN}Cluster registered.${NC}\n"
CLUSTER_REGISTERED=true

# B.2 Ensure environment exists and is linked to the resolved cluster
CAPSULE_SETTINGS_PAYLOAD=$(jq -n \
    --arg branch "$BRANCH_NAME" \
    --arg repository "$GITHUB_REPOSITORY" \
    --arg githubEnvironment "$GITHUB_ENVIRONMENT" \
    --arg status "provisioned" \
    --arg now "$NOW_UTC" \
    --arg ownClusterId "$OWN_CLUSTER_ID" \
    '{
      settings: {
        capsule: ({
          source: "dynenv",
          mode: "cloud",
          branch: $branch,
          repository: $repository,
          githubEnvironment: $githubEnvironment,
          status: $status,
          updatedAt: $now
        } + (if $ownClusterId == "" then {} else {ownClusterId: $ownClusterId} end))
      }
    }')

if [ "$ENV_EXISTS" = "true" ]; then
    printf "${GREEN}Environment exists. Reconciling link and metadata...${NC}\n"
    if [ -z "$ENV_CLUSTER_ID" ] || [ "$ENV_CLUSTER_ID" != "$CLUSTER_ID" ]; then
        LINK_HTTP_CODE=$(curl -s -o /tmp/env_link_response.json -w "%{http_code}" -X PUT "$ENV_PATH/cluster" \
            -H "$AUTH_HEADER" \
            -H "Content-Type: application/json" \
            -d "{\"clusterId\":\"$CLUSTER_ID\",\"force\":true}")
        if [ "$LINK_HTTP_CODE" -lt 200 ] || [ "$LINK_HTTP_CODE" -ge 300 ]; then
            printf "${RED}Error: Failed to link environment to cluster (HTTP $LINK_HTTP_CODE)${NC}\n"
            cat /tmp/env_link_response.json 2>/dev/null || true
            exit 1
        fi
        ENV_CLUSTER_ID="$CLUSTER_ID"
        printf "${GREEN}Environment linked to cluster $CLUSTER_ID.${NC}\n"
    else
        printf "${GREEN}Environment already linked to cluster $CLUSTER_ID.${NC}\n"
    fi

    PATCH_HTTP_CODE=$(curl -s -o /tmp/env_patch_response.json -w "%{http_code}" -X PATCH "$ENV_PATH" \
        -H "$AUTH_HEADER" \
        -H "Content-Type: application/json" \
        -d "$CAPSULE_SETTINGS_PAYLOAD")
    if [ "$PATCH_HTTP_CODE" -lt 200 ] || [ "$PATCH_HTTP_CODE" -ge 300 ]; then
        printf "${RED}Error: Failed to update capsule metadata (HTTP $PATCH_HTTP_CODE)${NC}\n"
        cat /tmp/env_patch_response.json 2>/dev/null || true
        exit 1
    fi
    printf "${GREEN}Environment metadata updated.${NC}\n"
else
    printf "${GREEN}Creating environment: $ENVIRONMENT_NAME...${NC}\n"
    ENV_CREATE_PAYLOAD=$(jq -n \
        --arg name "$ENVIRONMENT_NAME" \
        --arg clusterId "$CLUSTER_ID" \
        --arg ownClusterId "$OWN_CLUSTER_ID" \
        --arg projectSlug "$MONK_PROJECT_SLUG" \
        --arg branch "$BRANCH_NAME" \
        --arg repository "$GITHUB_REPOSITORY" \
        --arg githubEnvironment "$GITHUB_ENVIRONMENT" \
        --arg status "provisioned" \
        --arg now "$NOW_UTC" \
        '{
          name: $name,
          clusterId: $clusterId,
          projectSlug: $projectSlug,
          settings: {
            capsule: ({
              source: "dynenv",
              mode: "cloud",
              branch: $branch,
              repository: $repository,
              githubEnvironment: $githubEnvironment,
              status: $status,
              updatedAt: $now
            } + (if $ownClusterId == "" then {} else {ownClusterId: $ownClusterId} end))
          }
        }')
    HTTP_CODE=$(curl -s -o /tmp/env_response.json -w "%{http_code}" -X POST "$MONK_SUBSCRIPTION_API_BASE/$MONK_API_PREFIX/environments" \
        -H "$AUTH_HEADER" \
        -H "Content-Type: application/json" \
        -d "$ENV_CREATE_PAYLOAD")
    if [ "$HTTP_CODE" -lt 200 ] || [ "$HTTP_CODE" -ge 300 ]; then
        printf "${RED}Error: Failed to create environment in backend (HTTP $HTTP_CODE)${NC}\n"
        cat /tmp/env_response.json 2>/dev/null || true
        exit 1
    fi
    ENV_EXISTS=true
    ENV_CLUSTER_ID="$CLUSTER_ID"
    printf "${GREEN}Environment created and linked to cluster.${NC}\n"
fi

# B.3 Registry credentials are stored as cluster secrets (step A.6.6),
# and retrieved via monk secrets get in the fetch-metadata workflow job.

# B.4 Ingress. Without it the preview has no route, so the capsule isn't ready.
# This runs after the cluster is registered, so a failure keeps the cluster and
# a re-run reuses it and retries the enable.
if ! ensure_ingress; then
    printf "${RED}Error: The ingress plugin could not be enabled, so the preview would not be reachable.${NC}\n"
    printf "${RED}The cluster is kept. Re-run this workflow to retry.${NC}\n"
    monk cluster exit --force || true
    exit 1
fi

# B.4.1 Extra pools, after the cluster is registered: a failure keeps the cluster and a re-run grows
# only what's missing.
if ! ensure_extra_pools; then
    monk cluster exit --force || true
    exit 1
fi

# B.5 Members. Last, so the preview doesn't wait on one CLI call per member; it never fails the run,
# and the next push to the branch syncs whoever is still missing.
sync_cluster_users "$CLUSTER_ID" "$MONKCODE"

# ============================================================================
# I.C -- Exit cluster to avoid runner remaining as a connected peer
# ============================================================================
printf "${GREEN}Exiting cluster (local node disconnect)...${NC}\n"
monk cluster exit --force
printf "${GREEN}Disconnected from cluster.${NC}\n"

printf "${GREEN}Provisioning complete! Cluster $CLUSTER_NAME is ready.${NC}\n"
