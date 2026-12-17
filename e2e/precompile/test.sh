#!/usr/bin/env bash
#
# CI runs `//...` in the default `off` mode before this script. Here the same
# targets run under the two modes that ship bytecode, then the cases a test
# target cannot express: `bazel coverage` of a sourceless test, which must fall
# back to pycache and report its sources, and the checked-hash validation of
# bytecode rules_py reuses from rules_python, which must fail the build when
# that bytecode is unchecked.
set -euo pipefail

cd "$(dirname "$0")" # e2e/precompile

BAZEL="${BAZEL:-bazel}"
FLAGS=(--lockfile_mode=off)

for mode in pycache sourceless; do
    "$BAZEL" test "${FLAGS[@]}" "--@rules_py//py:precompile=${mode}" -- //...
    "$BAZEL" test "${FLAGS[@]}" "--@rules_py//py:precompile=${mode}" --@rules_py//py:experimental_indexed_imports=true -- //...
done

"$BAZEL" coverage "${FLAGS[@]}" --combined_report=lcov -- //:sourceless_cov_test
report="$("$BAZEL" info "${FLAGS[@]}" output_path)/_coverage/_coverage_report.dat"
if ! grep -qE '^SF:(.*/)?greet\.py$' "${report}"; then
    echo "FAIL: the coverage report of the sourceless test names no greet.py:" >&2
    cat "${report}" >&2
    exit 1
fi
if ! grep -qE '^DA:[0-9]+,[1-9][0-9]*$' "${report}"; then
    echo "FAIL: the coverage report of the sourceless test hits no line:" >&2
    cat "${report}" >&2
    exit 1
fi

checked=(--@rules_py//py:precompile=pycache --@rules_py//py:pyc_invalidation_mode=checked-hash)
"$BAZEL" build "${FLAGS[@]}" "${checked[@]}" -- //:checked_bin
log="$(mktemp)"
trap 'rm -f "${log}"' EXIT
if "$BAZEL" build "${FLAGS[@]}" "${checked[@]}" -- //:unchecked_bin >"${log}" 2>&1; then
    echo "FAIL: unchecked-hash bytecode from rules_python built under checked-hash" >&2
    exit 1
fi
if ! grep -q "cannot reuse bytecode that is not checked-hash" "${log}"; then
    echo "FAIL: //:unchecked_bin failed under checked-hash without the pyc_check message:" >&2
    cat "${log}" >&2
    exit 1
fi

echo "OK: pycache and sourceless suites, sourceless coverage and the checked-hash validation"
