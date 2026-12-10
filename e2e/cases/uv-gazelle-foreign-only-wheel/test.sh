#!/usr/bin/env bash
#
# `bazel test //...` skips a test whose dependencies are incompatible with the
# platform, which is how the manifest test fails when a package with no wheel
# for the indexing platform loses its fallback. Naming the test makes the
# incompatibility an error.
set -euo pipefail

cd "$(dirname "$0")/.."  # e2e/cases workspace root

BAZEL="${BAZEL:-bazel}"

"$BAZEL" test --lockfile_mode=off //uv-gazelle-foreign-only-wheel:test
