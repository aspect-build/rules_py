"""Declare toolchains"""

load("@bazel_tools//tools/build_defs/repo:http.bzl", "http_file")
load("//py/private:scie.bzl", "SCIENCE_VERSION", "SCIE_JUMP_VERSION", "SCIE_PLATFORMS", "SCIE_TOOLS_REPOSITORY", "scie_tool_repo_name", "scie_tools_repo")
load("//py/private/toolchain:repo.bzl", "toolchains_repo")
load("//py/private/toolchain:ty.bzl", "TY_PLATFORMS", "ty_repository")
load("//py/private/toolchain:ty_versions.bzl", "DEFAULT_TY_VERSION", "TY_VERSIONS")

DEFAULT_TOOLS_REPOSITORY = "rules_py_tools"

def rules_py_toolchains(name = DEFAULT_TOOLS_REPOSITORY, ty_version = DEFAULT_TY_VERSION):
    """Create toolchain repositories for rules_py.

    Args:
        name: prefix used in created repositories
        ty_version: version of ty backing the default type checker toolchain
    """
    if ty_version not in TY_VERSIONS:
        fail("ty version {} is not known to rules_py; choose one of: {}".format(
            ty_version,
            ", ".join(sorted(TY_VERSIONS.keys())),
        ))
    ty_repo_prefix = name + "_ty"
    for platform, triple in TY_PLATFORMS.items():
        ty_repository(
            name = "{}_{}".format(ty_repo_prefix, platform),
            version = ty_version,
            platform = triple,
            sha256 = TY_VERSIONS[ty_version][triple],
        )

    toolchains_repo(name = name, ty_repo_prefix = ty_repo_prefix)

    http_file(
        name = "rules_py_pex_2_104_1",
        urls = ["https://files.pythonhosted.org/packages/ed/91/015d90559ac5e3e7f0ef0cd9bdb1556d2617ea6ea05c2d4fce653e624484/pex-2.104.1-py3.py312-none-any.whl"],
        sha256 = "2e4006752f61de052e45d9dad2e8e3fc59b56cc41372d53618fa412f164870f4",
        downloaded_file_path = "pex-2.104.1-py3.py312-none-any.whl",
    )

    # science and scie-jump build a py_pex_binary's scie; see //py/private:scie.bzl.
    for platform, info in SCIE_PLATFORMS.items():
        http_file(
            name = scie_tool_repo_name("science", platform),
            urls = ["https://github.com/a-scie/lift/releases/download/v{}/science-fat-{}".format(SCIENCE_VERSION, platform)],
            sha256 = info.science_sha256,
            downloaded_file_path = "science",
            executable = True,
        )
        http_file(
            name = scie_tool_repo_name("scie_jump", platform),
            urls = ["https://github.com/a-scie/jump/releases/download/v{}/scie-jump-{}".format(SCIE_JUMP_VERSION, platform)],
            sha256 = info.scie_jump_sha256,
            downloaded_file_path = "scie-jump",
            executable = True,
        )
    scie_tools_repo(name = SCIE_TOOLS_REPOSITORY)
