#!/bin/sh
# Tests for scripts/handoff.sh. Run: sh tests/handoff.test.sh (needs openssl; also under busybox).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/../scripts/handoff.sh"

FAILS=0
eq() { # name expected actual
    if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "  expected: $2"; echo "  actual:   $3"; FAILS=$((FAILS + 1)); fi
}
fails() { # name command...
    n="$1"; shift
    if "$@" > /dev/null 2>&1; then echo "FAIL $n (succeeded)"; FAILS=$((FAILS + 1)); else echo "ok   $n"; fi
}

export MONK_CAPSULE_TOKEN="capsule-token-$$"
SECRET='p4ss w/ $pecial "chars" & = signs'

sealed=$(handoff_seal "$SECRET")
case "$sealed" in sealed:v1:*) echo "ok   sealed prefix" ;; *) echo "FAIL sealed prefix: $sealed"; FAILS=$((FAILS + 1)) ;; esac
case "$sealed" in *"$SECRET"*) echo "FAIL secret in sealed form"; FAILS=$((FAILS + 1)) ;; *) echo "ok   secret not in sealed form" ;; esac
legacy=$(printf '%s' "$SECRET" | base64 | tr -d '\n' | base64 | tr -d '\n')
case "$sealed" in *"$legacy"*) echo "FAIL legacy form in sealed form"; FAILS=$((FAILS + 1)) ;; *) echo "ok   not the double-base64 form" ;; esac
eq "one line"                 1 "$(printf '%s\n' "$sealed" | wc -l | tr -d ' ')"
eq "salted: two seals differ" 1 "$([ "$sealed" != "$(handoff_seal "$SECRET")" ] && echo 1 || echo 0)"

eq "opens with the token"     "$SECRET" "$(handoff_open "$sealed")"
export MONK_HANDOFF_KEY="$MONK_CAPSULE_TOKEN"
eq "opens with a named key"   "$SECRET" "$(handoff_open "$sealed" MONK_HANDOFF_KEY x)"
eq "long JWT-sized secret"    "$(printf 'x%.0s' $(seq 1 2000))" "$(handoff_open "$(handoff_seal "$(printf 'x%.0s' $(seq 1 2000))")")"

export WRONG_KEY="not-the-token"
fails "wrong key fails"       handoff_open "$sealed" WRONG_KEY x
i=0; wrong=0
while [ $i -lt 300 ]; do
    export WRONG_KEY="wrong-$i"
    handoff_open "$sealed" WRONG_KEY x > /dev/null 2>&1 && wrong=$((wrong + 1))
    i=$((i + 1))
done
eq "300 wrong keys all fail"  0 "$wrong"
unset NO_KEY 2>/dev/null || true
fails "missing key fails"     handoff_open "$sealed" NO_KEY x
eq "missing key says which input" 1 "$(handoff_open "$sealed" NO_KEY registry-password-b64 2>&1 >/dev/null | grep -c 'monk-token')"
fails "truncated value fails" handoff_open "sealed:v1:U2FsdGVk" MONK_HANDOFF_KEY x

eq "legacy double-base64 still opens" "$SECRET" "$(handoff_open "$legacy" NO_KEY x 2>/dev/null)"
eq "legacy warns"             1 "$(handoff_open "$legacy" NO_KEY x 2>&1 >/dev/null | grep -c '::warning::')"

# The manual recipe in handoff.sh's header opens it too.
eq "manual openssl recipe" "$SECRET" "$(VALUE="$sealed"; printf '%s' "${VALUE#sealed:v1:}" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 -a -A -pass env:MONK_CAPSULE_TOKEN | sed '1s/^monk-handoff://')"

[ "$FAILS" -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
