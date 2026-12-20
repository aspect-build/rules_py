#!/usr/bin/env bash
#
# End-to-end `bazel coverage` check for both test drivers.
#
# `bazel test //...` exercises the drivers themselves. This script exercises the
# *coverage* path, which only fires under `bazel coverage`: Bazel sets
# COVERAGE_MANIFEST / COVERAGE_OUTPUT_FILE and collects each test's LCOV. It
# asserts that both pytest_main.py and unittest_main.py emit Bazel-consumable
# LCOV for the shared library `foo.py`, with the SF: path fixup (coveragepy#963)
# and the FN: two-field fixup (bazel#25118) applied.
#
# Can't be an sh_test (needs a real top-level `bazel coverage`); the
# cases/test.sh aggregator runs it. Override bazel with $BAZEL.
set -euo pipefail

cd "$(dirname "$0")/.."  # e2e/cases workspace root

BAZEL="${BAZEL:-bazel}"

# Extra arguments go to `bazel coverage`.
check_coverage() {
    local target="$1"
    local datfile="$2"
    shift 2

    echo "== bazel coverage ${target} =="
    # ^//coverage-drivers instruments this case's own sources (foo.py + the test
    # src) and excludes the @pypi_coverage_drivers wheels.
    "$BAZEL" coverage --instrumentation_filter=^//coverage-drivers "$@" "${target}"

    [[ -s "${datfile}" ]] || {
        echo "FAIL: coverage data missing or empty: ${datfile}" >&2
        exit 1
    }

    # foo.py must appear under its workspace path; the SF: fixup rewrites
    # coverage.py's symlink-followed (coveragepy#963) or CWD-relative path back
    # to the manifest entry.
    grep -qE '^SF:coverage-drivers/foo\.py$' "${datfile}" || {
        echo "FAIL: no SF:coverage-drivers/foo.py record in ${datfile}" >&2
        cat "${datfile}" >&2
        exit 1
    }

    # At least one line hit inside foo.py's own record — its functions ran.
    awk '/^SF:coverage-drivers\/foo\.py$/ { in_foo = 1; next } /^end_of_record$/ { in_foo = 0 } in_foo && /^DA:[0-9]+,[1-9]/ { hit = 1 } END { exit hit ? 0 : 1 }' "${datfile}" || {
        echo "FAIL: no covered lines (DA:<line>,>=1) in foo.py's record in ${datfile}" >&2
        cat "${datfile}" >&2
        exit 1
    }

    # FN: records must be two-field (FN:<line>,<name>); the three-field
    # coverage.py shape breaks Bazel's LCOV parser (bazel#25118).
    if grep -qE '^FN:[0-9]+,[0-9]+,' "${datfile}"; then
        echo "FAIL: FN: records still three-field — bazel#25118 fixup regressed" >&2
        cat "${datfile}" >&2
        exit 1
    fi

    echo "OK: ${target} emitted LCOV with foo.py coverage and the expected fixups."
}

# Only a config file read by coverage, or RULES_PY_COVERAGE_BRANCH=1, enables
# branch coverage.
check_branches() {
    local datfile="$1"

    grep -q '^BRDA:' "${datfile}" || {
        echo "FAIL: no BRDA: records in ${datfile}; coverage ignored the branch config" >&2
        cat "${datfile}" >&2
        exit 1
    }
}

check_no_branches() {
    local datfile="$1"

    if grep -q '^BRDA:' "${datfile}"; then
        echo "FAIL: BRDA: records in ${datfile}, with no branch config and no RULES_PY_COVERAGE_BRANCH" >&2
        exit 1
    fi
}

# foo.absolute()'s negative branch (foo.py line 11) runs only in a subprocess.
check_subprocess() {
    local datfile="$1"

    awk '/^SF:coverage-drivers\/foo\.py$/ { in_foo = 1; next } /^end_of_record$/ { in_foo = 0 } in_foo && /^DA:11,[1-9]/ { hit = 1 } END { exit hit ? 0 : 1 }' "${datfile}" || {
        echo "FAIL: no DA:11,>=1 in foo.py's record in ${datfile}; the subprocess was not measured" >&2
        cat "${datfile}" >&2
        exit 1
    }
}

check_coverage //coverage-drivers:coverage_pytest_test bazel-testlogs/coverage-drivers/coverage_pytest_test/coverage.dat
check_no_branches bazel-testlogs/coverage-drivers/coverage_pytest_test/coverage.dat
check_coverage //coverage-drivers:coverage_pytest_codegen_test bazel-testlogs/coverage-drivers/coverage_pytest_codegen_test/coverage.dat
check_coverage //coverage-drivers:coverage_pytest_chdir_test bazel-testlogs/coverage-drivers/coverage_pytest_chdir_test/coverage.dat
# chdir_data/pyproject.toml is only found if coverage starts after the chdir.
check_branches bazel-testlogs/coverage-drivers/coverage_pytest_chdir_test/coverage.dat
# The runfiles-relative COVERAGE_RCFILE must not be resolved against the chdir.
check_coverage //coverage-drivers:coverage_pytest_chdir_rcfile_test bazel-testlogs/coverage-drivers/coverage_pytest_chdir_rcfile_test/coverage.dat
check_branches bazel-testlogs/coverage-drivers/coverage_pytest_chdir_rcfile_test/coverage.dat
for rc in data_file relative_files source source_dirs source_pkgs; do
    check_coverage "//coverage-drivers:coverage_pytest_rcfile_${rc}_test" "bazel-testlogs/coverage-drivers/coverage_pytest_rcfile_${rc}_test/coverage.dat"
done
check_coverage //coverage-drivers:coverage_unittest_test bazel-testlogs/coverage-drivers/coverage_unittest_test/coverage.dat
check_no_branches bazel-testlogs/coverage-drivers/coverage_unittest_test/coverage.dat
# Neither target has a coverage config: the environment alone turns branches on.
for driver in pytest unittest; do
    check_coverage "//coverage-drivers:coverage_${driver}_test" "bazel-testlogs/coverage-drivers/coverage_${driver}_test/coverage.dat" --test_env=RULES_PY_COVERAGE_BRANCH=1
    check_branches "bazel-testlogs/coverage-drivers/coverage_${driver}_test/coverage.dat"
done
for driver in pytest unittest; do
    check_coverage "//coverage-drivers:coverage_${driver}_subprocess_test" "bazel-testlogs/coverage-drivers/coverage_${driver}_subprocess_test/coverage.dat"
    check_subprocess "bazel-testlogs/coverage-drivers/coverage_${driver}_subprocess_test/coverage.dat"
    # The subprocess measures branches too, or its data would not combine.
    check_coverage "//coverage-drivers:coverage_${driver}_subprocess_test" "bazel-testlogs/coverage-drivers/coverage_${driver}_subprocess_test/coverage.dat" --test_env=RULES_PY_COVERAGE_BRANCH=1
    check_branches "bazel-testlogs/coverage-drivers/coverage_${driver}_subprocess_test/coverage.dat"
    check_subprocess "bazel-testlogs/coverage-drivers/coverage_${driver}_subprocess_test/coverage.dat"
done
# Too large for COVERAGE_PROCESS_CONFIG, the config reaches the subprocess in a file.
check_coverage //coverage-drivers:coverage_pytest_subprocess_oversized_config_test bazel-testlogs/coverage-drivers/coverage_pytest_subprocess_oversized_config_test/coverage.dat
check_subprocess bazel-testlogs/coverage-drivers/coverage_pytest_subprocess_oversized_config_test/coverage.dat

echo "All coverage driver checks passed."
