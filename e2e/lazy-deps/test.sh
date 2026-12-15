#!/usr/bin/env bash

# `//...` covers the lazy graph with --experimental_dormant_deps (see .bazelrc).
# This asserts that the same cycle fails as eager deps, and that the lazy one
# fails without either flag, where lazy_deps fall back to deps.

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
expect_cycle --no@rules_py//py:enable_lazy_deps -- //:a
expect_cycle --noexperimental_dormant_deps -- //typeonly:x
expect_cycle --no@rules_py//py:enable_lazy_deps -- //typeonly:x

# Without --@rules_py//py:enable_lazy_deps no executable resolves a `.lazy`
# node, so deps that have none build with --experimental_dormant_deps alone.
"$BAZEL" test --lockfile_mode=off --no@rules_py//py:enable_lazy_deps -- \
    //no_node:other_package_test //no_node:through_library_test //no_node:declared_later_test \
    >"$log" 2>&1 || { cat "$log" >&2; fail "deps without a .lazy node, with the flag off"; }

# A module reached only through lazy_deps is an input of the tests that
# materialize it: breaking it fails them, whatever the cache holds.
"$BAZEL" test --lockfile_mode=off -- //runtime:runtime_test >"$log" 2>&1 || { cat "$log" >&2; fail "runtime_test"; }
cp runtime/c.py "$log.c"
trap 'cp "$log.c" runtime/c.py; rm -f "$log" "$log.c" runtime/c.py.orig' EXIT
sed -i.orig 's/return "c"/return "broken"/' runtime/c.py
if "$BAZEL" test --lockfile_mode=off -- //runtime:runtime_test >"$log" 2>&1; then
    cp "$log.c" runtime/c.py
    fail "a change to a module reached only through lazy_deps did not rerun the test"
fi
cp "$log.c" runtime/c.py
rm -f runtime/c.py.orig

"$BAZEL" query --lockfile_mode=off --noexperimental_dormant_deps 'deps(//...)' >"$log" 2>&1 || { cat "$log" >&2; fail "query without --experimental_dormant_deps"; }

# Built-in type checking on an executable sees type_deps materialized from its
# closure and rejects a real type mismatch against them.
if "$BAZEL" build --lockfile_mode=off --@rules_py//py:type_check -- //typeonly:ill_typed_test >"$log" 2>&1; then
    fail "ill_typed_test passed type checking; type_deps did not reach ty"
fi
if ! grep -q "invalid-argument-type" "$log"; then
    cat "$log" >&2
    fail "expected invalid-argument-type diagnostic for //typeonly:ill_typed_test"
fi

echo "PASS: a lazy cycle analyzes only as dormant dependencies, and lazy-only modules invalidate their tests"
