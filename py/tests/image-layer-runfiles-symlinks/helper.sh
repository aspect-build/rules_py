#!/usr/bin/env bash
set -euo pipefail

f=bazel_tools/tools/bash/runfiles/runfiles.bash
if [[ -f "${RUNFILES_DIR:-/dev/null}/$f" ]]; then
  source "${RUNFILES_DIR}/$f"
elif [[ -f "${RUNFILES_MANIFEST_FILE:-/dev/null}" ]]; then
  source "$(grep -m1 "^$f " "$RUNFILES_MANIFEST_FILE" | cut -d ' ' -f 2-)"
elif [[ -f "$0.runfiles/$f" ]]; then
  source "$0.runfiles/$f"
else
  echo >&2 "ERROR: cannot find $f"
  exit 1
fi

root_path="$(rlocation rs_root/config.txt)"
sym_path="$(rlocation _main/rs_sym/config.txt)"
test -f "$root_path"
test -f "$sym_path"
printf "root=%s\n" "$(cat "$root_path")"
printf "sym=%s\n" "$(cat "$sym_path")"
