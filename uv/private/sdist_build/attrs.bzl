"""Helpers for validating source-build attributes."""

def validate_build_attrs(
        console_scripts,
        resource_set,
        env,
        config_settings,
        monitor_memory,
        pre_build_patches,
        pre_build_patch_strip,
        cargo_lock,
        supported,
        toolchains,
        cc_deps,
        error):
    """Fails when a configured source-build attribute is unsupported.

    Args:
        console_scripts: Complete source-build entry points, or None when unset.
        resource_set: Resource set name, where "default" means unset.
        env: Environment variables for the wheel-build action.
        config_settings: PEP 517 config settings for the build frontend.
        monitor_memory: Whether to monitor the wheel-build action's memory.
        pre_build_patches: Patches applied before building the wheel.
        pre_build_patch_strip: Strip count for pre-build patches.
        cargo_lock: A user-supplied Cargo.lock, or None.
        supported: Names of attributes consumed by the selected build path.
        toolchains: Toolchains used by the wheel-build action.
        cc_deps: CcInfo targets whose headers and archives feed the native build.
        error: Failure message with one `{}` slot for unsupported names.
    """
    active = []
    if console_scripts != None:
        active.append("console_scripts")
    if resource_set != "default":
        active.append("resource_set")
    if env:
        active.append("env")
    if config_settings:
        active.append("config_settings")
    if monitor_memory:
        active.append("monitor_memory")
    if pre_build_patches:
        active.append("pre_build_patches")
    if pre_build_patch_strip != 1:
        active.append("pre_build_patch_strip")
    if cargo_lock:
        active.append("cargo_lock")
    if toolchains:
        active.append("toolchains")
    if cc_deps:
        active.append("cc_deps")
    unsupported = [name for name in active if name not in supported]
    if unsupported:
        fail(error.format(", ".join(unsupported)))
