#!/usr/bin/env bash
set -euo pipefail
mode=""
version=""
while [[ $# -gt 3 ]]; do
  case "$1" in
    --invalidation-mode) mode="$2"; shift 2 ;;
    --expect-version) version="$2"; shift 2 ;;
    *) echo "stub compiler: unexpected argument $1" >&2; exit 2 ;;
  esac
done
printf 'rules_py stub compiler\nmode=%s\nversion=%s\ndfile=%s\n' "$mode" "$version" "$2" > "$3"
