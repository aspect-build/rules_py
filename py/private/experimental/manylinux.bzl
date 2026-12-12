"""Experimental auditwheel adapter using a caller-registered execution toolchain."""

load(":wheel.bzl", "py_wheel_process")

def py_auditwheel(name, wheel, platform, policy, platform_tag, **kwargs):
    """Experimental wheel repair using the toolchain's auditwheel executable.

    The caller supplies Python and auditwheel; no container setup is assumed.

    Args:
        name: Target name.
        wheel: Input target providing PyWheelInfo.
        platform: Target platform for the input wheel's native dependencies.
        policy: Policy passed to auditwheel's --plat option.
        platform_tag: Expected output platform tag, including any legacy aliases.
        **kwargs: Other py_wheel_process attributes, e.g. exec_compatible_with.
    """
    py_wheel_process(
        name = name,
        wheel = wheel,
        platform = platform,
        platform_tag = platform_tag,
        processor_args = ["repair", "--plat", policy, "--only-plat", "--wheel-dir", "{output_dir}", "{wheel}"],
        **kwargs
    )
