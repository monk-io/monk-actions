#!/bin/sh
# Extra node pools for a cloud capsule (the provision action's `extra-pools` input): differently
# sized peers for side workloads, e.g. security scanners, kept apart from the app.
#
# One pool per line: `tag=<tag> instance-type=<type> count=<n> [disk-size=<gb>]`. Blank lines and
# lines starting with # are skipped. Each pool's peers carry its tag ONLY, never the branch tag, so
# `monk update -t <branch-tag>` never places the app there; a runnable reaches a pool through
# `affinity: tag: <tag>`.

# Prints one normalized line per pool, `<tag> <instance-type> <count> <disk-size or ->`, for the
# spec on stdin. $1 is the branch tag, which a pool may not reuse (nor `system`). Fails, with the
# reason on stderr, on the first bad line.
extra_pools_parse() {
    local branch_tag="$1" n=0 line word key value tag itype count disk seen=" "
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line=$(printf '%s' "$line" | tr '\t\r' '  ')
        case "$(printf '%s' "$line" | sed 's/^ *//')" in ""|"#"*) continue ;; esac
        tag=""; itype=""; count=""; disk="-"
        set -f
        for word in $line; do
            key="${word%%=*}"; value="${word#*=}"
            if [ "$key" = "$word" ] || [ -z "$value" ]; then
                set +f
                echo "extra-pools line $n: '$word' isn't key=value" >&2; return 1
            fi
            case "$key" in
                tag) tag="$value" ;;
                instance-type) itype="$value" ;;
                count) count="$value" ;;
                disk-size) disk="$value" ;;
                *) set +f; echo "extra-pools line $n: unknown key '$key' (expected tag, instance-type, count, disk-size)" >&2; return 1 ;;
            esac
        done
        set +f
        [ -n "$tag" ] || { echo "extra-pools line $n: tag= is required" >&2; return 1; }
        [ -n "$itype" ] || { echo "extra-pools line $n: instance-type= is required" >&2; return 1; }
        [ -n "$count" ] || { echo "extra-pools line $n: count= is required" >&2; return 1; }
        case "$tag" in
            *[!A-Za-z0-9_.-]*) echo "extra-pools line $n: tag '$tag' may only contain letters, digits, '.', '_' and '-'" >&2; return 1 ;;
        esac
        if [ "$tag" = "$branch_tag" ] || [ "$tag" = "system" ]; then
            echo "extra-pools line $n: tag '$tag' is taken (the branch tag and 'system' are the app's and the registry's)" >&2; return 1
        fi
        case "$seen" in *" $tag "*) echo "extra-pools line $n: tag '$tag' is listed twice" >&2; return 1 ;; esac
        seen="$seen$tag "
        case "$itype" in *[!A-Za-z0-9_.:-]*) echo "extra-pools line $n: instance-type '$itype' looks wrong" >&2; return 1 ;; esac
        case "$count" in ""|*[!0-9]*) echo "extra-pools line $n: count '$count' isn't a whole number" >&2; return 1 ;; esac
        if [ "$count" -lt 1 ] || [ "$count" -gt 20 ]; then
            echo "extra-pools line $n: count must be 1 to 20" >&2; return 1
        fi
        if [ "$disk" != "-" ]; then
            case "$disk" in *[!0-9]*) echo "extra-pools line $n: disk-size '$disk' isn't a whole number of GB" >&2; return 1 ;; esac
        fi
        printf '%s %s %s %s\n' "$tag" "$itype" "$count" "$disk"
    done
}

# $1: the cluster's peers as a JSON array (monk_peers_json); $2: a tag. Prints how many peers carry it.
extra_pools_count() {
    printf '%s' "$1" | jq --arg tag "$2" '[.[] | select((.tags // []) | index($tag))] | length'
}

# What to grow. stdin: extra_pools_parse output; $1: the peers JSON. Prints `<tag> <type> <missing>
# <disk>` for each pool short of its count (a pool with more peers than asked for is left alone;
# shrinking is by hand).
extra_pools_plan() {
    local tag itype count disk have
    while read -r tag itype count disk; do
        [ -n "$tag" ] || continue
        have=$(extra_pools_count "$1" "$tag") || return 1
        if [ "$have" -lt "$count" ]; then
            printf '%s %s %s %s\n' "$tag" "$itype" $((count - have)) "$disk"
        fi
    done
}
