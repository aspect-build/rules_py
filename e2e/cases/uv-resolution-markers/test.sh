#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
BAZEL="${BAZEL:-bazel}"

assert_installs() {
    local platform="$1" dep_group="$2" target="$3" expected="$4" actual
    actual="$("$BAZEL" cquery \
        --lockfile_mode=off \
        "--platforms=//uv-resolution-markers:${platform}" \
        "--@rules_py//uv/private/constraints/dep_group=${dep_group}" \
        --output=starlark \
        --starlark:expr=target.label.name \
        -- "filter('//uv-resolution-markers:.*_install$', deps(${target}))" |
        LC_ALL=C sort)"
    if [[ "$actual" != "$expected" ]]; then
        printf 'FAIL: platform=%s dep_group=%s target=%s\nExpected:\n%s\nActual:\n%s\n' \
            "$platform" "$dep_group" "$target" "$expected" "$actual" >&2
        exit 1
    fi
}

assert_installs darwin_arm64 dev '@pypi_resolution_markers//torch' \
    $'torch_macos_install'
assert_installs darwin_arm64 dev '@pypi_resolution_markers//nvidia_cublas' \
    ''
assert_installs darwin_arm64 dev '@pypi_resolution_markers//torchvision' \
    $'pillow_install\ntorch_macos_install\ntorchvision_install'

assert_installs linux_x86_64 dev '@pypi_resolution_markers//torch' \
    $'nvidia_cublas_install\ntorch_cuda_install'
assert_installs linux_x86_64 dev '@pypi_resolution_markers//nvidia_cublas' \
    $'nvidia_cublas_install'
assert_installs linux_x86_64 dev '@pypi_resolution_markers//torchvision' \
    $'nvidia_cublas_install\nnvidia_helper_install\ntorch_cuda_install\ntorchvision_cuda_install'

assert_installs linux_aarch64 dev '@pypi_resolution_markers//torch' \
    $'nvidia_cublas_install\ntorch_cuda_install'
assert_installs linux_aarch64 dev '@pypi_resolution_markers//torchvision' \
    $'nvidia_cublas_install\nnvidia_helper_install\ntorch_cuda_install\ntorchvision_install'

assert_installs darwin_arm64 resolution-markers-no-groups '@pypi_resolution_markers//torch' \
    $'torch_macos_install'
assert_installs darwin_arm64 resolution-markers-no-groups '@pypi_resolution_markers//nvidia_cublas' \
    ''
assert_installs darwin_arm64 resolution-markers-no-groups '@pypi_resolution_markers//torchvision' \
    $'pillow_install\ntorch_macos_install\ntorchvision_install'

assert_installs linux_x86_64 resolution-markers-no-groups '@pypi_resolution_markers//torch' \
    $'nvidia_cublas_install\ntorch_cuda_install'
assert_installs linux_x86_64 resolution-markers-no-groups '@pypi_resolution_markers//nvidia_cublas' \
    $'nvidia_cublas_install'
assert_installs linux_x86_64 resolution-markers-no-groups '@pypi_resolution_markers//torchvision' \
    $'nvidia_cublas_install\nnvidia_helper_install\ntorch_cuda_install\ntorchvision_install'

echo "PASS: resolution-markers select only platform-matching forks and dependencies"
