#!/usr/bin/env bash

# `//...` covers the lazy graph with --experimental_dormant_deps (see .bazelrc).
# This asserts that the same cycle fails as eager deps, and that the lazy one
# fails without the flag, where lazy_deps fall back to deps.

set -uo pipefail

cd "$(dirname "$0")" || exit 1

BAZEL="${BAZEL:-bazel}"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

log="$(mktemp)"
trap 'rm -f "$log"' EXIT

expect_cycle() {
    if "$BAZEL" build --lockfile_mode=off "$@" >"$log" 2>&1; then
        fail "built a cycle: $*"
    fi
    if ! grep -q "cycle in dependency graph" "$log"; then
        cat "$log" >&2
        fail "no cycle diagnostic for: $*"
    fi
}

expect_cycle -- //cycle:a
expect_cycle --noexperimental_dormant_deps -- //:a

"$BAZEL" query --lockfile_mode=off --noexperimental_dormant_deps 'deps(//...)' >"$log" 2>&1 || { cat "$log" >&2; fail "query without --experimental_dormant_deps"; }

echo "PASS: a lazy cycle analyzes only as dormant dependencies"
