"""Toolchain-agnostic wheel processing with caller-supplied tools."""

load("@rules_python//python:packaging.bzl", "PyWheelInfo")

_TOOLCHAIN = "//py:wheel_processor_toolchain_type"

WheelProcessorToolchainInfo = provider(
    doc = "Executable tools and inputs carried as `ToolchainInfo.wheel_processor` for `py_wheel_process`.",
    fields = {
        "tools": "dict[str, File]: role names mapped to executable files.",
        "files": "depset[File]: transitive input files required by the declared tools.",
        "runfiles": "list[FilesToRunProvider]: runfiles providers for executable tool rules.",
    },
)

def _toolchain_impl(ctx):
    tools = {}
    files = []
    runfiles = []
    for target, role in ctx.attr.tools.items():
        if role in tools:
            fail("Duplicate tool role: " + role)
        info = target[DefaultInfo]
        executable = info.files_to_run.executable
        if executable == None:
            candidates = info.files.to_list()
            if len(candidates) != 1:
                fail("Tool %s must provide an executable or a single file" % target.label)
            executable = candidates[0]
        tools[role] = executable
        files.extend([info.files, info.default_runfiles.files, info.data_runfiles.files])
        if info.files_to_run.executable != None:
            runfiles.append(info.files_to_run)
    return [platform_common.ToolchainInfo(
        wheel_processor = WheelProcessorToolchainInfo(
            tools = tools,
            files = depset(transitive = files),
            runfiles = runfiles,
        ),
    )]

wheel_processor_toolchain = rule(
    implementation = _toolchain_impl,
    doc = """Define a toolchain for `//py:wheel_processor_toolchain_type`.

Maps executable rules or single-file shims to named tool roles (by default
`python` and `wheel_processor`), collecting their transitive files and runfiles
into `WheelProcessorToolchainInfo` on `ToolchainInfo.wheel_processor`.
""",
    attrs = {
        "tools": attr.label_keyed_string_dict(
            doc = "Mapping from tool target label to role name.",
            allow_files = True,
            cfg = "exec",
            mandatory = True,
        ),
    },
    provides = [platform_common.ToolchainInfo],
)

def _platform_impl(_settings, attr):
    return {"//command_line_option:platforms": str(attr.platform)}

_platform_transition = transition(
    implementation = _platform_impl,
    inputs = [],
    outputs = ["//command_line_option:platforms"],
)

def _resolve_toolchain_info(toolchain):
    if hasattr(toolchain, "wheel_processor"):
        return toolchain.wheel_processor
    return toolchain

def _impl(ctx):
    wheel = ctx.attr.wheel[0][PyWheelInfo]
    toolchain = _resolve_toolchain_info(ctx.toolchains[_TOOLCHAIN])
    for role in [ctx.attr.python_tool, ctx.attr.processor_tool]:
        if role not in toolchain.tools:
            fail("Wheel processor toolchain is missing tool role: " + role)
    basename = wheel.wheel.basename.rsplit("-", 1)[0] + "-" + ctx.attr.platform_tag + ".whl"
    output = ctx.actions.declare_file(ctx.label.name + "/" + basename)
    name_file = ctx.actions.declare_file(ctx.label.name + ".name")
    args = ctx.actions.args()
    args.add(ctx.file._adapter)
    args.add("--wheel", wheel.wheel)
    args.add("--name-file", wheel.name_file)
    args.add("--output", output)
    args.add("--output-name", name_file)
    args.add("--platform-tag", ctx.attr.platform_tag)
    args.add("--processor", toolchain.tools[ctx.attr.processor_tool])
    args.add("--")
    args.add_all(ctx.attr.processor_args)
    ctx.actions.run(
        executable = toolchain.tools[ctx.attr.python_tool],
        arguments = [args],
        inputs = depset([wheel.wheel, wheel.name_file, ctx.file._adapter], transitive = [toolchain.files]),
        tools = toolchain.runfiles,
        outputs = [output, name_file],
        mnemonic = "PyWheelProcess",
        progress_message = "Processing wheel %s" % ctx.label,
        env = {"SOURCE_DATE_EPOCH": "315532800"},
        toolchain = _TOOLCHAIN,
    )
    return [
        DefaultInfo(files = depset([output])),
        PyWheelInfo(wheel = output, name_file = name_file),
        OutputGroupInfo(wheel_name = depset([name_file])),
    ]

py_wheel_process = rule(
    implementation = _impl,
    doc = """Process a built wheel with caller-registered executable tools.

processor_args substitutes {wheel} with a staged canonical input wheel path
and {output_dir} with an empty directory. The processor must place exactly one
wheel there, preserve its distribution/version/build/Python/ABI identity, and
emit the requested platform tags in its filename and WHEEL metadata. This
assertion is not an ABI compatibility check; choose a processor that performs
required validation. platform_tag may contain dot-separated tags in any order.
The toolchain provides `WheelProcessorToolchainInfo` on
`ToolchainInfo.wheel_processor` (created with `wheel_processor_toolchain`),
supplying `tools` (role names mapped to executable Files), `files` (a depset of
tool inputs), and `runfiles` (a list of FilesToRunProvider values). Both the
adapter's Python interpreter and the processor are declared tools resolved from
`//py:wheel_processor_toolchain_type`. Set `exec_compatible_with` to select the
intended execution platform. No container runtime, image layout, or compiler is
assumed. Use `py_wheel_dist` to export the canonical output filename recorded
in `PyWheelInfo`.
""",
    attrs = {
        "wheel": attr.label(mandatory = True, providers = [PyWheelInfo], cfg = _platform_transition),
        "platform": attr.label(mandatory = True, providers = [platform_common.PlatformInfo]),
        "processor_args": attr.string_list(mandatory = True),
        "platform_tag": attr.string(mandatory = True),
        "python_tool": attr.string(default = "python"),
        "processor_tool": attr.string(default = "wheel_processor"),
        "_adapter": attr.label(default = ":process_wheel.py", allow_single_file = True),
        "_allowlist_function_transition": attr.label(default = "@bazel_tools//tools/allowlists/function_transition_allowlist"),
    },
    provides = [PyWheelInfo],
    toolchains = [_TOOLCHAIN],
)
