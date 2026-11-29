#!/bin/sh
# Hands a secret from fetch-metadata to a later job without it appearing in that job's log.
#
# GitHub prints every action input (`with:`) and step `env:` at the top of the step's log, and a
# job output that contains a masked value is dropped. So a secret can't travel between jobs as is,
# nor encoded (base64 of a value is readable by anyone who reads the log). fetch-metadata seals each
# one instead: AES-256-CBC under a key derived (PBKDF2-SHA256, random salt) from the capsule token,
# the MONK_CAPSULE_TOKEN secret. The sealed form is safe to print. A later job opens it with the
# same token, which it gets as a secret input, so GitHub masks the token wherever it's printed.
#
# Sealed values look like `sealed:v1:<base64>`. Open one by hand (e.g. in a workflow run step):
#   printf '%s' "${VALUE#sealed:v1:}" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 \
#     -a -A -pass env:MONK_CAPSULE_TOKEN | sed '1s/^monk-handoff://'

HANDOFF_PREFIX="sealed:v1:"
# Sealed before the secret and checked on opening, so a wrong key fails instead of returning the
# garbage that passes CBC's padding check about one time in 256.
HANDOFF_MAGIC="monk-handoff:"

# Prints $1 sealed under the key in env $2 (default MONK_CAPSULE_TOKEN).
handoff_seal() {
    local out
    out=$(printf '%s%s' "$HANDOFF_MAGIC" "$1" | openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 -salt -a -A \
        -pass "env:${2:-MONK_CAPSULE_TOKEN}") || return 1
    [ -n "$out" ] || return 1
    printf '%s%s' "$HANDOFF_PREFIX" "$out"
}

# Prints the secret in handed-off value $1, opened with the key in env $2 (default
# MONK_CAPSULE_TOKEN). $3 names the value in error messages. Accepts:
#   - a sealed value (needs the key);
#   - the double-base64 form an older fetch-metadata emitted, with a warning that it was in the log.
handoff_open() {
    local value="$1" keyvar="${2:-MONK_CAPSULE_TOKEN}" name="${3:-value}" key out
    case "$value" in
        "$HANDOFF_PREFIX"*)
            eval key=\${$keyvar:-}
            if [ -z "$key" ]; then
                echo "::error::$name is sealed by fetch-metadata; pass the capsule token (the monk-token given to fetch-metadata, e.g. \${{ secrets.MONK_CAPSULE_TOKEN }}) as this action's monk-token input" >&2
                return 1
            fi
            if ! out=$(printf '%s' "${value#"$HANDOFF_PREFIX"}" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
                -md sha256 -a -A -pass "env:$keyvar" 2>/dev/null); then
                out=""
            fi
            case "$out" in
                "$HANDOFF_MAGIC"?*) printf '%s' "${out#"$HANDOFF_MAGIC"}" ;;
                *)
                    echo "::error::$name couldn't be opened: monk-token isn't the token fetch-metadata sealed it with" >&2
                    return 1 ;;
            esac
            ;;
        *)
            echo "::warning::$name arrived double-base64'd from an older fetch-metadata, which shows it in the job log; update fetch-metadata and pass monk-token to this action" >&2
            printf '%s' "$value" | base64 -di | base64 -di
            ;;
    esac
}
