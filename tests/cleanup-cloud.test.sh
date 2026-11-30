#!/bin/sh
# Runs scripts/dynenv-cleanup.sh (cloud mode) against stub `curl`, `monk` and `sleep`, to check what
# it does to the cluster an environment is linked to. Run: sh tests/cleanup-cloud.test.sh (needs jq).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../scripts/dynenv-cleanup.sh"
FAILS=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "  expected: $2"; echo "  actual:   $3"; FAILS=$((FAILS + 1)); fi
}

T=$(mktemp -d)
mkdir "$T/bin"
export STUB_LOG="$T/log" ENV_JSON="$T/env.json"

# curl: records "METHOD URL", answers by URL, honours -o and -w '%{http_code}'.
cat > "$T/bin/curl" <<'S'
#!/bin/sh
out=""; fmt=""; method="GET"; url=""; data=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift ;;
        -w) fmt="$2"; shift ;;
        -X) method="$2"; shift ;;
        -d) data="$2"; shift ;;
        -H) shift ;;
        -*) ;;
        *) url="$1" ;;
    esac
    shift
done
echo "$method $url" >> "$STUB_LOG"
[ -z "$data" ] || echo "$method $url $(printf %s "$data" | tr -d ' \n')" >> "$STUB_LOG.bodies"
code=200; body='{}'
case "$method $url" in
    "POST "*/api-keys) body='{"jwt":"jit-token"}' ;;
    "GET "*/environments/*) code="${ENV_GET_CODE:-200}"; body=$(cat "$ENV_JSON") ;;
    "DELETE "*/environments/*/cluster) code="${UNLINK_CODE:-204}"; body='{"error":"unlink refused"}' ;;
    "DELETE "*/clusters/*) code="${DELETE_CLUSTER_CODE:-204}"; body='{"error":"cluster refused"}' ;;
    "DELETE "*/environments/*) code="${DELETE_ENV_CODE:-204}"; body='{"error":"environment refused"}' ;;
    "DELETE "*) code=204; body='' ;;
esac
[ -z "$out" ] || printf '%s' "$body" > "$out"
[ -n "$out" ] || printf '%s' "$body"
case "$fmt" in *http_code*) printf '%s' "$code" ;; esac
# Like curl without -f: a response with a status is exit 0 whatever the status; only -f (and no -w) fails on it.
[ -n "$fmt" ] && exit 0
case "$code" in 2??) exit 0 ;; *) exit 22 ;; esac
S

# monk: nuke and peers fail the way MONK_FAILURE says.
cat > "$T/bin/monk" <<'S'
#!/bin/sh
echo "monk $*" >> "$STUB_LOG"
case "$*" in
    *"cluster nuke"*|*"cluster peers"*)
        case "$MONK_FAILURE" in
            access) echo "FAILping monk error: [-32098] user auth0|x doesn't have access to the cluster" >&2 ;;
            *) echo "dial tcp 10.0.0.1:2138: connection refused" >&2 ;;
        esac
        exit 1 ;;
esac
exit 0
S
printf '#!/bin/sh\nexit 0\n' > "$T/bin/sleep"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/monkd"
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

export CLUSTER_NAME=proj-feat ENVIRONMENT_NAME=feat MONK_CAPSULE_TOKEN=t \
    MONK_SUBSCRIPTION_API_BASE=https://api MONK_AUTH_SERVICE_URL=https://auth \
    MONK_API_PREFIX=orgs/o MONK_PROJECT_SLUG=p CAPSULE_DELETE_RECORDS=true

run() { # linked cluster name, failure kind, mode provision recorded (none when empty), own cluster id recorded (none when empty)
    : > "$STUB_LOG"
    settings='{}'
    [ -z "${3:-}" ] || settings=$(printf '{"capsule":{"mode":"%s"}}' "$3")
    [ -z "${4:-}" ] || settings=$(printf '{"capsule":{"mode":"%s","ownClusterId":"%s"}}' "$3" "$4")
    printf '{"cluster":{"name":"%s","clusterId":"cid","monkcode":"mc"},"settings":%s}' "$1" "$settings" > "$ENV_JSON"
    MONK_FAILURE="$2" sh "$SCRIPT" > "$T/out" 2>&1
    echo $?
}
called() { grep -c "$1" "$STUB_LOG"; }

# A cluster the environment is linked to but that isn't the capsule's own (a shared cluster that
# another mode's environments use) must not be nuked or deleted; the environment is still cleaned.
check "shared cluster: cleanup succeeds" 0 "$(run shared-cluster access cloud)"
check "shared cluster: not nuked" 0 "$(called 'cluster nuke')"
check "shared cluster: platform record kept" 0 "$(called 'DELETE https://api/orgs/o/clusters/')"
check "shared cluster: environment unlinked and deleted" 2 "$(grep -c 'DELETE https://api/orgs/o/projects/p/environments/feat' "$STUB_LOG")"
check "shared cluster: says so" 1 "$(grep -c "Leaving that cluster running" "$T/out")"
check "shared cluster: annotated on the run" 1 "$(grep -c '^::warning title=Cluster left running::' "$T/out")"

# A link that doesn't say which cluster it is can't be shown to be the capsule's own.
printf '{"cluster":{"clusterId":"cid","monkcode":"mc"},"settings":{"capsule":{"mode":"cloud"}}}' > "$ENV_JSON"
: > "$STUB_LOG"; MONK_FAILURE=access sh "$SCRIPT" > "$T/out" 2>&1
check "unnamed cluster: not nuked, record kept" 00 "$(called 'cluster nuke')$(called 'DELETE https://api/orgs/o/clusters/')"

# The capsule's own cluster that refuses access is not gone: the record stays and cleanup fails.
rc=$(run proj-feat access cloud)
check "own cluster, access refused: cleanup fails" 1 "$rc"
check "own cluster, access refused: not called gone" 0 "$(grep -c 'Cluster nuked' "$T/out")"
check "own cluster, access refused: platform record kept" 0 "$(called 'DELETE https://api/orgs/o/clusters/')"

# The capsule's own cluster that no longer answers is gone: its record is removed.
rc=$(run proj-feat refused cloud)
check "own cluster, gone: cleanup succeeds" 0 "$rc"
check "own cluster, gone: platform record deleted" 1 "$(called 'DELETE https://api/orgs/o/clusters/cid')"

# The cluster provision recorded as created for the environment is the capsule's own whatever the
# running workflow computes as its name: a delete event runs the default branch's copy, whose name
# prefix can differ from the copy that provisioned.
rc=$(run other-prefix-feat refused cloud cid)
check "recorded id matches, name differs: cleanup succeeds" 0 "$rc"
check "recorded id matches, name differs: platform record deleted" 1 "$(called 'DELETE https://api/orgs/o/clusters/cid')"
check "recorded id matches, name differs: named by what it is" 1 "$(grep -c 'Nuking cluster other-prefix-feat' "$T/out")"

# A recorded id that isn't the linked cluster's means the environment was relinked since: left running,
# even though the name matches.
rc=$(run proj-feat access cloud other-id)
check "recorded id differs, name matches: cleanup finishes" 0 "$rc"
check "recorded id differs, name matches: not nuked" 0 "$(called 'cluster nuke')"
check "recorded id differs, name matches: record kept" 0 "$(called 'DELETE https://api/orgs/o/clusters/')"

# A blank recorded id (nothing recorded) is the legacy case: the name decides, as before.
printf '{"cluster":{"name":"proj-feat","clusterId":"cid","monkcode":"mc"},"settings":{"capsule":{"mode":"cloud","ownClusterId":""}}}' > "$ENV_JSON"
: > "$STUB_LOG"; MONK_FAILURE=refused sh "$SCRIPT" > "$T/out" 2>&1
check "blank recorded id, name matches: the capsule's own, record deleted" 1 "$(called 'DELETE https://api/orgs/o/clusters/cid')"
printf '{"cluster":{"name":"other-prefix-feat","clusterId":"cid","monkcode":"mc"},"settings":{"capsule":{"mode":"cloud","ownClusterId":""}}}' > "$ENV_JSON"
: > "$STUB_LOG"; MONK_FAILURE=refused sh "$SCRIPT" > "$T/out" 2>&1
check "blank recorded id, name differs: left running" 0 "$(called 'DELETE https://api/orgs/o/clusters/')"

# A recorded id with no cluster linked leaves nothing to destroy or deregister here: the environment's
# record is removed and no cluster is touched.
printf '{"cluster":null,"settings":{"capsule":{"mode":"cloud","ownClusterId":"cid"}}}' > "$ENV_JSON"
: > "$STUB_LOG"; MONK_FAILURE=refused sh "$SCRIPT" > "$T/out" 2>&1; rc=$?
check "recorded id, no cluster linked: finishes" 0 "$rc"
check "recorded id, no cluster linked: no cluster touched" 00 "$(called 'cluster nuke')$(called 'DELETE https://api/orgs/o/clusters/')"

# The recorded mode has to be "cloud" for the capsule's own cluster to be destroyed: "cluster", a mode
# this script doesn't know, or nothing recorded (an environment provisioned before the mode was
# recorded) leaves a cluster named like the capsule's own running.
for mode in cluster shared Cluster ""; do
    rc=$(run proj-feat access "$mode")
    check "recorded '${mode:-nothing}', named like the capsule's own: cleanup finishes" 0 "$rc"
    check "recorded '${mode:-nothing}', named like the capsule's own: not nuked" 0 "$(called 'cluster nuke')"
    check "recorded '${mode:-nothing}', named like the capsule's own: record kept" 0 "$(called 'DELETE https://api/orgs/o/clusters/')"
done
rc=$(run proj-feat refused cloud)
check "recorded cloud, named like the capsule's own: destroyed" 0 "$rc"
check "recorded cloud, named like the capsule's own: platform record deleted" 1 "$(called 'DELETE https://api/orgs/o/clusters/cid')"

# "cloud" is not enough on its own: a cluster the environment was relinked to is not the capsule's own.
rc=$(run other-cluster access cloud)
check "recorded cloud, another cluster: cleanup finishes" 0 "$rc"
check "recorded cloud, another cluster: not nuked" 0 "$(called 'cluster nuke')"
check "recorded cloud, another cluster: record kept" 0 "$(called 'DELETE https://api/orgs/o/clusters/')"

# A backend delete the platform refuses doesn't fail the run (the cluster is gone and the next destroy
# removes the rest), but it must not report success: it says what is left and marks the capsule failed.
printf '{"cluster":{"name":"proj-feat","clusterId":"cid","monkcode":"mc"},"settings":{"capsule":{"mode":"cloud","ownClusterId":"cid"}}}' > "$ENV_JSON"
runenv() { # extra env as VAR=value; prints the exit code, leaves the log and output behind
    : > "$STUB_LOG"; : > "$STUB_LOG.bodies"; env "$@" MONK_FAILURE=refused sh "$SCRIPT" > "$T/out" 2>&1; echo $?
}
status_set() { grep -c "PATCH .*environments/feat .*\"status\":\"$1\"" "$STUB_LOG.bodies"; }
check "all deletes succeed: ok" 0 "$(runenv UNLINK_CODE=204)"
check "all deletes succeed: says completed" 1 "$(grep -c 'Cleanup completed successfully' "$T/out")"
check "all deletes succeed: capsule marked destroyed, not failed" "1 0" "$(status_set destroyed) $(status_set failed)"
check "environment delete refused: run passes" 0 "$(runenv DELETE_ENV_CODE=409)"
check "environment delete refused: not reported as success" 0 "$(grep -c 'Cleanup completed successfully' "$T/out")"
check "environment delete refused: says it finished with errors" 1 "$(grep -c 'Cleanup finished with errors' "$T/out")"
check "environment delete refused: names it with the status" 1 "$(grep -q 'delete environment (HTTP 409)' "$T/out" && echo 1 || echo 0)"
check "environment delete refused: annotated as an error on the run" 1 "$(grep -c '^::error title=Capsule records not removed::' "$T/out")"
check "environment delete refused: capsule left marked failed" 1 "$(status_set failed)"
check "unlink refused: run passes, every refusal listed" "0 1" "$(runenv UNLINK_CODE=403 DELETE_CLUSTER_CODE=400 DELETE_ENV_CODE=400) $(grep -q 'unlink cluster from environment (HTTP 403), delete cluster record (HTTP 400), delete environment (HTTP 400)' "$T/out" && echo 1 || echo 0)"
check "already gone (404) is not a failure" "0 0" "$(runenv UNLINK_CODE=404 DELETE_CLUSTER_CODE=404 DELETE_ENV_CODE=404) $(grep -c 'records not removed' "$T/out")"
check "server error on cluster record: reported, run passes" "0 1" "$(runenv DELETE_CLUSTER_CODE=500) $(grep -c 'Cleanup finished with errors' "$T/out")"

# A deprovision keeps the environment, but its unlink still has to work.
check "deprovision, unlink refused: reported, run passes" "0 1" "$(runenv CAPSULE_DELETE_RECORDS=false UNLINK_CODE=403) $(grep -c 'Cleanup finished with errors' "$T/out")"
check "deprovision, all fine: completed" "0 1" "$(runenv CAPSULE_DELETE_RECORDS=false) $(grep -c 'Cleanup completed successfully' "$T/out")"

# The destroy is safe to run again after a partial one. The environment is still linked to the cluster
# that is gone, so the retry goes through the nuke again (the cluster no longer answers) and removes
# what the first run could not. A destroy after that finds nothing and finishes.
check "retry after a partial destroy: first run leaves records" "0 1" "$(runenv UNLINK_CODE=403 DELETE_CLUSTER_CODE=400 DELETE_ENV_CODE=400) $(grep -c 'Cleanup finished with errors' "$T/out")"
check "retry after a partial destroy: second run completes" "0 1" "$(runenv) $(grep -c 'Cleanup completed successfully' "$T/out")"
check "retry after a partial destroy: retry removed all three records" 1 "$(grep -q 'DELETE https://api/orgs/o/projects/p/environments/feat/cluster' "$STUB_LOG" && grep -q 'DELETE https://api/orgs/o/clusters/cid' "$STUB_LOG" && grep -q 'DELETE https://api/orgs/o/projects/p/environments/feat$' "$STUB_LOG" && echo 1 || echo 0)"
check "retry after a partial destroy: capsule ends destroyed, not failed" "1 0" "$(status_set destroyed) $(status_set failed)"
check "retry after the environment is gone: finishes at once" "0 1 0" "$(runenv ENV_GET_CODE=404) $(grep -c 'already cleaned up' "$T/out") $(called 'DELETE')"

rm -rf "$T"
[ "$FAILS" -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
