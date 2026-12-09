#!/usr/bin/env bash
set -euo pipefail

# Checks this test's runfiles: first argument is the Windows interpreter
# repository directory under TEST_SRCDIR, and each remaining argument is
# present:<path> or absent:<path> relative to it.
ROOT="${TEST_SRCDIR}/$1"
shift

errors=0

expect() {
    local want="${1%%:*}" path="${1#*:}"
    if [ -e "$ROOT/$path" ]; then
        local have=present
    else
        local have=absent
    fi
    if [ "$have" != "$want" ]; then
        echo "FAIL: $path is $have, want $want"
        errors=$((errors + 1))
    fi
}

for spec in "$@"; do expect "$spec"; done

[ "$errors" -eq 0 ]
