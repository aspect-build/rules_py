#!/usr/bin/env bash
#
# These cases assert module-extension evaluation failures, so they cannot be
# sh_tests under //...; CI runs this script directly.
set -uo pipefail

case_dir="$(cd "$(dirname "$0")" && pwd)"
BAZEL="${BAZEL:-bazel}"
failure_log="$(mktemp)"
trap 'rm -f "$failure_log"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

expect_failure() {
    local fixture="$1"
    local expected="$2"

    if (
        cd "$case_dir/$fixture" &&
            "$BAZEL" query --lockfile_mode=off -- '@python_interpreters//:*'
    ) >"$failure_log" 2>&1; then
        fail "$fixture unexpectedly succeeded"
    fi
    if ! grep -Fq "$expected" "$failure_log"; then
        cat "$failure_log" >&2
        fail "$fixture did not report: $expected"
    fi
}

# The inverse of expect_failure: the extension must evaluate and the query must
# list the expected target.
expect_success() {
    local fixture="$1"
    local expected="$2"

    if ! (
        cd "$case_dir/$fixture" &&
            "$BAZEL" query --lockfile_mode=off -- '@python_interpreters//:*'
    ) >"$failure_log" 2>&1; then
        cat "$failure_log" >&2
        fail "$fixture unexpectedly failed"
    fi
    if ! grep -Fq "$expected" "$failure_log"; then
        cat "$failure_log" >&2
        fail "$fixture did not list: $expected"
    fi
}

# A release index read from a local file must not be cached in the lockfile
# facts under the base_url it did not come from.
expect_no_cached_index() {
    local fixture="$1"
    local needle="$2"
    local lock="$case_dir/$fixture/MODULE.bazel.lock"

    rm -f "$lock"
    if ! (
        cd "$case_dir/$fixture" &&
            "$BAZEL" query --lockfile_mode=update -- '@python_interpreters//:*'
    ) >"$failure_log" 2>&1; then
        cat "$failure_log" >&2
        rm -f "$lock"
        fail "$fixture unexpectedly failed"
    fi
    if [[ ! -f "$lock" ]]; then
        fail "$fixture did not write a lockfile to inspect"
    fi
    if grep -Fq "$needle" "$lock"; then
        rm -f "$lock"
        fail "$fixture cached the local release index under $needle"
    fi
    rm -f "$lock"
}

# Like expect_success, for a query other than the interpreters one.
expect_query_success() {
    local fixture="$1"
    local query="$2"
    local expected="$3"

    if ! (
        cd "$case_dir/$fixture" &&
            "$BAZEL" query --lockfile_mode=off -- "$query"
    ) >"$failure_log" 2>&1; then
        cat "$failure_log" >&2
        fail "$fixture unexpectedly failed"
    fi
    if ! grep -Fq "$expected" "$failure_log"; then
        cat "$failure_log" >&2
        fail "$fixture did not list: $expected"
    fi
}

# Like expect_failure, but the failure is a rule-analysis error (not a
# module-extension evaluation error), so drive it with `build` on a target.
expect_analysis_failure() {
    local fixture="$1"
    local target="$2"
    local expected="$3"

    if (
        cd "$case_dir/$fixture" &&
            "$BAZEL" build --lockfile_mode=off -- "$target"
    ) >"$failure_log" 2>&1; then
        fail "$fixture unexpectedly succeeded"
    fi
    if ! grep -Fq "$expected" "$failure_log"; then
        cat "$failure_log" >&2
        fail "$fixture did not report: $expected"
    fi
}

expect_failure \
    root-invalid-python \
    "module 'root_invalid_python' requested invalid python_version '3.14.3'; expected major.minor"
expect_failure \
    dependency-invalid-python \
    "module 'invalid_python_dependency' requested invalid python_version '3.14.3.1'; expected major.minor"
expect_failure \
    root-invalid-release \
    "PBS release identifiers must be eight decimal digits, got '2026-03-03'"
expect_failure \
    root-invalid-sha256sums-key \
    "interpreters.configure(sha256sums) has a key '20260101' that is not in releases."
# A checked-in SHA256SUMS resolves the index without reaching base_url, which
# is unresolvable in this fixture.
expect_success \
    local-sha256sums \
    "@python_interpreters//"
expect_no_cached_index \
    local-sha256sums \
    "example.invalid"
# Dependency modules do not own release selection. The invalid root tag must be
# reached without rejecting the dependency's deliberately invalid release tag.
expect_failure \
    dependency-invalid-release \
    "module 'dependency_invalid_release' requested invalid python_version '3.14.0a'"
# rules_py and another dependency both register the default rules_py_tools,
# and the root registers none: the repository is created once (#1582).
expect_query_success \
    dependency-default-tools \
    '@rules_py_tools//:*' \
    "@rules_py_tools//"
# A target Python toolchain whose runtime lacks an in-build interpreter (a
# system interpreter) must be rejected; rules_py does not support them. Cover
# both guards: current_py_toolchain (:probe) and py_semantics (:venv_sys, the
# venv/PEX/wheel path).
expect_analysis_failure \
    system-interpreter-runtime \
    //:probe \
    "system interpreters are not supported"
expect_analysis_failure \
    system-interpreter-runtime \
    //:venv_sys \
    "must provide an in-build \`interpreter\` file"

bash "$case_dir/python-version-scope/test.sh"

echo "PASS: interpreter configuration is validated at the owning module boundary"
