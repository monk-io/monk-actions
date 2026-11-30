#!/bin/sh
# Tests for the provision action's extra-pools: scripts/extra-pools.sh, and ensure_extra_pools as
# written in scripts/dynenv-provision.sh, run against a stand-in `monk` that keeps a list of peers.
# Run: sh tests/extra-pools.test.sh (needs jq; also under busybox).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/../scripts/extra-pools.sh"
SCRIPT="$HERE/../scripts/dynenv-provision.sh"

FAILS=0
eq() { # name expected actual
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "  expected: $2"; echo "  actual:   $3"; FAILS=$((FAILS + 1)); fi
}
rejects() { # name spec [branch-tag]
    if printf '%s\n' "$2" | extra_pools_parse "${3:-feat-a}" > /dev/null 2>&1; then
        echo "FAIL $1 (accepted)"; FAILS=$((FAILS + 1)); else echo "ok   $1"; fi
}

# ── parsing
eq "one pool" "binario-scanners s-4vcpu-8gb 1 -" \
    "$(echo 'tag=binario-scanners instance-type=s-4vcpu-8gb count=1' | extra_pools_parse feat-a)"
eq "any order, disk, blank and comment lines, tabs, CRLF" "$(printf 'scan t3.large 2 80\ngpu g5.xlarge 1 -')" \
    "$(printf '# side pools\n\n count=2\tdisk-size=80 instance-type=t3.large tag=scan\r\ntag=gpu instance-type=g5.xlarge count=1\n' | extra_pools_parse feat-a)"
eq "no trailing newline" "scan x 1 -" "$(printf 'tag=scan instance-type=x count=1' | extra_pools_parse feat-a)"
rejects "missing count"            "tag=scan instance-type=x"
rejects "missing tag"              "instance-type=x count=1"
rejects "missing instance-type"    "tag=scan count=1"
rejects "count zero"               "tag=scan instance-type=x count=0"
rejects "count too big"            "tag=scan instance-type=x count=21"
rejects "count not a number"       "tag=scan instance-type=x count=two"
rejects "disk not a number"        "tag=scan instance-type=x count=1 disk-size=80GB"
rejects "unknown key"              "tag=scan instance-type=x count=1 region=fra1"
rejects "not key=value"            "tag=scan s-1vcpu count=1"
rejects "empty value"              "tag= instance-type=x count=1"
rejects "the branch tag"           "tag=feat-a instance-type=x count=1" feat-a
rejects "the system tag"           "tag=system instance-type=x count=1"
rejects "bad tag characters"       "tag=a/b instance-type=x count=1"
rejects "a glob is not expanded"   "tag=* instance-type=x count=1"
rejects "the same tag twice"       "$(printf 'tag=s instance-type=x count=1\ntag=s instance-type=y count=1')"

# ── planning
PEERS='[{"id":"1","name":"feat-a-1","tags":["feat-a","system"],"domain":"d1"},{"id":"2","name":"x","tags":["scan"]},{"id":"3","name":"local","tags":null}]'
eq "count by tag"          1 "$(extra_pools_count "$PEERS" scan)"
eq "tags null is no tag"   0 "$(extra_pools_count "$PEERS" gpu)"
eq "plan: only what's missing" "$(printf 'scan t 1 -\ngpu g 2 50')" \
    "$(printf 'scan t 2 -\ngpu g 2 50\n' | extra_pools_plan "$PEERS")"
eq "plan: nothing when complete" "" "$(printf 'scan t 1 -\n' | extra_pools_plan "$PEERS")"

# ── ensure_extra_pools, as written in the provision script, against a stand-in monk
code=$(awk '/^ensure_extra_pools\(\) \{/ {f=1} f {print} f && /^\}/ {exit}' "$SCRIPT")
eq "ensure_extra_pools found in the provision script" 1 "$([ -n "$code" ] && echo 1 || echo 0)"
eval "$code"
RED=""; GREEN=""; YELLOW=""; NC=""
STATE=$(mktemp); GROWS=$(mktemp)
monk_peers_json() { cat "$STATE"; }
monk() { # records `cluster grow` and adds the peers it asked for, tagged as asked
    [ "$1 $2" = "cluster grow" ] || return 0
    echo "$*" >> "$GROWS"
    local tag="" n=0; shift 2
    while [ $# -gt 0 ]; do case "$1" in --tag) tag=$2; shift ;; --num-instances) n=$2; shift ;; esac; shift; done
    [ "${NOOP_GROW:-0}" = 1 ] && return 0
    jq --arg t "$tag" --argjson n "$n" '. + [range($n) | {id: ("g" + tostring), name: "g", tags: [$t]}]' "$STATE" > "$STATE.new" && mv "$STATE.new" "$STATE"
}
CLUSTER_NAME=binario-feat-a CLOUD_PROVIDER=digitalocean CLOUD_REGION=fra1 CLOUD_ZONE="" BRANCH_TAG=feat-a
echo '[{"id":"1","name":"binario-feat-a-1","tags":["feat-a","system"],"domain":"d"}]' > "$STATE"
EXTRA_POOLS_PLAN=$(echo 'tag=binario-scanners instance-type=s-4vcpu-8gb count=1' | extra_pools_parse feat-a)

ensure_extra_pools > /dev/null; rc=$?
eq "first provision: succeeds" 0 "$rc"
eq "first provision: one grow" 1 "$(grep -c . "$GROWS")"
eq "grow: pool tag, type, count, provider, region" 1 \
    "$(grep -c -- '--tag binario-scanners --provider digitalocean --region fra1 --instance-type s-4vcpu-8gb --num-instances 1' "$GROWS")"
eq "grow: never the branch tag" 0 "$(grep -c -- '--tag feat-a' "$GROWS")"
eq "grow: instance name from cluster and pool" 1 "$(grep -c -- '--name binario-feat-a-binario-scanners ' "$GROWS")"
eq "pool peer has the pool tag only" '["binario-scanners"]' "$(jq -c '[.[] | select(.id | startswith("g"))][0].tags' "$STATE")"

: > "$GROWS"
ensure_extra_pools > /dev/null; rc=$?
eq "re-provision: succeeds" 0 "$rc"
eq "re-provision: grows nothing" 0 "$(grep -c . "$GROWS")"

EXTRA_POOLS_PLAN=$(echo 'tag=binario-scanners instance-type=s-4vcpu-8gb count=3' | extra_pools_parse feat-a)
ensure_extra_pools > /dev/null
eq "count raised to 3: grows the 2 missing" 1 "$(grep -c -- '--num-instances 2' "$GROWS")"
eq "count raised to 3: now 3 peers" 3 "$(extra_pools_count "$(cat "$STATE")" binario-scanners)"

: > "$GROWS"
EXTRA_POOLS_PLAN=$(printf 'tag=gpu instance-type=g count=1 disk-size=100\n' | extra_pools_parse feat-a)
CLOUD_PROVIDER=gcp CLOUD_ZONE=europe-west1-b
ensure_extra_pools > /dev/null
eq "gcp: disk size, disk type and zone passed" 1 \
    "$(grep -c -- '--disk-size 100 --disk-type pd-standard --zone europe-west1-b' "$GROWS")"

EXTRA_POOLS_PLAN=$(printf 'tag=late instance-type=g count=1\n' | extra_pools_parse feat-a)
NOOP_GROW=1 ensure_extra_pools > /dev/null 2>&1; rc=$?
eq "a grow that adds no peer fails the step" 1 "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"

EXTRA_POOLS_PLAN=""
: > "$GROWS"
ensure_extra_pools > /dev/null; rc=$?
eq "no extra-pools: nothing happens" "0 0" "$rc $(grep -c . "$GROWS")"

# ── the registry's system peer is one of the app's, never a pool's (which has no domain)
pick=$(sed -n '/A peer of the app (branch tag) first/,/empty.)/p' "$SCRIPT" | sed -n "/jq -r/,/empty')/p" | sed "1s/.*jq -r --arg bt \"\${BRANCH_TAG:-}\" '//; \$s/')\$//")
eq "system peer selection found" 1 "$([ -n "$pick" ] && echo 1 || echo 0)"
PEERS='[{"id":"local","name":"local","tags":null},{"id":"pool","name":"p","tags":["scan"]},{"id":"app","name":"a","tags":["feat-a"],"domain":"d"}]'
eq "system peer: the branch-tagged peer, not the first" app "$(printf '%s' "$PEERS" | jq -r --arg bt feat-a "$pick")"

rm -f "$STATE" "$GROWS"
[ "$FAILS" -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
