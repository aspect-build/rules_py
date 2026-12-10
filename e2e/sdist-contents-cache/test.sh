#!/usr/bin/env bash
#
# Asserts that a reproducible sdist_build repo is keyed on the bytes of its
# sdist. The sdist comes from a find-links style `file://` URL with no hash in
# uv.lock, so its `src` label stays the same when the archive changes. The
# repo contents cache lives outside the output base and survives
# `clean --expunge`, so a stale entry there would outlive it.
set -uo pipefail

case_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$case_dir/../.." && pwd)"
BAZEL="${BAZEL:-bazel}"
PYTHON="${PYTHON:-python3}"
SDIST_BUILD_REPO="sdist_build__sdist_contents_cache_fixture__demo__1_0"

work="$(mktemp -d "${TMPDIR:-/tmp}/sdcc.XXXXXX")"
workspace="$work/workspace"
dist="$work/dist"
archive="$dist/demo-1.0.tar.gz"
user_roots=("$work/control/root" "$work/main/root")

cleanup() {
    local root
    for root in "${user_roots[@]}"; do
        (cd "$workspace" && "$BAZEL" --output_user_root="$root" shutdown) >/dev/null 2>&1
    done
    chmod -R u+w "$work" 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

sha256() {
    if command -v sha256sum >/dev/null; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

# write_sdist <pure|native>: the native flavour adds a C source, which the
# configure tool detects. Both use static pyproject metadata only, so the tool
# reports the repo as reproducible.
write_sdist() {
    "$PYTHON" - "$archive" "$1" <<'PY'
import io
import sys
import tarfile

archive, flavour = sys.argv[1:]
members = {
    "demo-1.0/PKG-INFO": "Metadata-Version: 2.1\nName: demo\nVersion: 1.0\n",
    "demo-1.0/pyproject.toml": (
        "[build-system]\nrequires = []\nbuild-backend = \"backend\"\nbackend-path = [\".\"]\n\n"
        "[project]\nname = \"demo\"\nversion = \"1.0\"\n"
    ),
    "demo-1.0/backend.py": "",
    "demo-1.0/demo/__init__.py": "",
}
if flavour == "native":
    members["demo-1.0/demo/_speedups.c"] = "int demo_answer(void) { return 42; }\n"
with tarfile.open(archive, "w:gz") as tar:
    for name, content in sorted(members.items()):
        data = content.encode()
        info = tarfile.TarInfo(name)
        info.size = len(data)
        info.mtime = 0
        tar.addfile(info, io.BytesIO(data))
PY
}

write_workspace() {
    mkdir -p "$workspace" "$dist"
    cp "$repo_root/.bazelversion" "$workspace/.bazelversion"
    touch "$workspace/BUILD.bazel"
    cat >"$workspace/MODULE.bazel" <<EOF
module(name = "sdist_contents_cache_fixture")

bazel_dep(name = "rules_py")

local_path_override(
    module_name = "rules_py",
    path = "$repo_root",
)

interpreters = use_extension("@rules_py//py:extensions.bzl", "python_interpreters")
interpreters.toolchain(python_version = "3.11")
use_repo(interpreters, "python_interpreters")

register_toolchains("@python_interpreters//:all")

uv = use_extension("@rules_py//uv:extensions.bzl", "uv")
uv.declare_hub(hub_name = "pypi")
uv.project(
    default_build_dependencies = [],
    hub_name = "pypi",
    lock = "//:uv.lock",
    pyproject = "//:pyproject.toml",
)
use_repo(uv, "pypi", "$SDIST_BUILD_REPO")
EOF
    cat >"$workspace/pyproject.toml" <<EOF
[project]
name = "sdist_contents_cache_fixture"
version = "0.0.0"
requires-python = ">=3.11"
dependencies = ["demo==1.0"]
EOF
    cat >"$workspace/uv.lock" <<EOF
version = 1
revision = 3
requires-python = ">=3.11"

[[package]]
name = "demo"
version = "1.0"
source = { registry = "file://$dist" }
sdist = { url = "file://$archive" }

[[package]]
name = "sdist-contents-cache-fixture"
version = "0.0.0"
source = { virtual = "." }
dependencies = [
    { name = "demo" },
]

[package.metadata]
requires-dist = [{ name = "demo", specifier = "==1.0" }]
EOF
}

# bazel_in <client> <args...>: each client has its own output user root and
# repository cache, so the control case cannot see the main case's cache.
bazel_in() {
    local client="$1"
    shift
    (
        cd "$workspace" &&
            "$BAZEL" \
                --nohome_rc --nosystem_rc \
                --output_user_root="$work/$client/root" \
                "$@" \
                --lockfile_mode=off \
                --repository_cache="$work/$client/repository_cache" \
                --repo_contents_cache="$work/$client/repo_contents_cache" \
                --repo_env=DO_NOT_TRACK=1
    )
}

# generated_rule <client>: the wheel rule sdist_build wrote into its BUILD.
generated_rule() {
    local client="$1" log="$work/$1.log" output_base build_file
    if ! bazel_in "$client" query "@$SDIST_BUILD_REPO//:whl" >"$log" 2>&1; then
        cat "$log" >&2
        fail "$client could not load @$SDIST_BUILD_REPO"
    fi
    output_base="$(bazel_in "$client" info output_base 2>/dev/null)"
    build_file="$(compgen -G "$output_base/external/*$SDIST_BUILD_REPO/BUILD.bazel" | head -n 1)"
    [ -n "$build_file" ] || fail "$client has no BUILD.bazel for @$SDIST_BUILD_REPO"
    grep -oE '^pep517_(native_)?whl\(' "$build_file" | tr -d '('
}

# fetched_sha256 <client>: the sha256 of the sdist Bazel downloaded.
fetched_sha256() {
    local output_base fetched
    output_base="$(bazel_in "$1" info output_base 2>/dev/null)"
    fetched="$(compgen -G "$output_base/external/*sdist__demo__*/file/demo-1.0.tar.gz" | head -n 1)"
    [ -n "$fetched" ] || fail "$1 never downloaded demo-1.0.tar.gz"
    sha256 "$fetched"
}

write_workspace

write_sdist native
rule="$(generated_rule control)" || exit 1
[ "$rule" = "pep517_native_whl" ] ||
    fail "control: a native sdist with an empty cache yields '$rule', want pep517_native_whl"

write_sdist pure
rule="$(generated_rule main)" || exit 1
[ "$rule" = "pep517_whl" ] ||
    fail "a pure-Python sdist yields '$rule', want pep517_whl"

write_sdist native
native_sha256="$(sha256 "$archive")"
bazel_in main clean --expunge >"$work/expunge.log" 2>&1 || {
    cat "$work/expunge.log" >&2
    fail "clean --expunge failed"
}
rule="$(generated_rule main)" || exit 1
[ "$(fetched_sha256 main)" = "$native_sha256" ] ||
    fail "Bazel did not download the new sdist after clean --expunge"
[ "$rule" = "pep517_native_whl" ] ||
    fail "sdist_build is stale: Bazel downloaded the new sdist, which has a C source, but the repo contents cache served the BUILD generated from the old one ($rule, want pep517_native_whl)"

echo "PASS: a changed sdist at the same URL regenerates its reproducible sdist_build repo"
