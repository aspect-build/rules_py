<!-- Generated with Stardoc: http://skydoc.bazel.build -->

Toolchain-agnostic wheel processing APIs.

<a id="py_wheel_process"></a>

## py_wheel_process

<pre>
load("@rules_py//py:wheel_process.bzl", "py_wheel_process")

py_wheel_process(<a href="#py_wheel_process-name">name</a>, <a href="#py_wheel_process-platform">platform</a>, <a href="#py_wheel_process-platform_tag">platform_tag</a>, <a href="#py_wheel_process-processor_args">processor_args</a>, <a href="#py_wheel_process-processor_tool">processor_tool</a>, <a href="#py_wheel_process-python_tool">python_tool</a>, <a href="#py_wheel_process-wheel">wheel</a>)
</pre>

Process a built wheel with caller-registered executable tools.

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

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="py_wheel_process-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="py_wheel_process-platform"></a>platform |  -   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |
| <a id="py_wheel_process-platform_tag"></a>platform_tag |  -   | String | required |  |
| <a id="py_wheel_process-processor_args"></a>processor_args |  -   | List of strings | required |  |
| <a id="py_wheel_process-processor_tool"></a>processor_tool |  -   | String | optional |  `"wheel_processor"`  |
| <a id="py_wheel_process-python_tool"></a>python_tool |  -   | String | optional |  `"python"`  |
| <a id="py_wheel_process-wheel"></a>wheel |  -   | <a href="https://bazel.build/concepts/labels">Label</a> | required |  |


<a id="wheel_processor_toolchain"></a>

## wheel_processor_toolchain

<pre>
load("@rules_py//py:wheel_process.bzl", "wheel_processor_toolchain")

wheel_processor_toolchain(<a href="#wheel_processor_toolchain-name">name</a>, <a href="#wheel_processor_toolchain-tools">tools</a>)
</pre>

Define a toolchain for `//py:wheel_processor_toolchain_type`.

Maps executable rules or single-file shims to named tool roles (by default
`python` and `wheel_processor`), collecting their transitive files and runfiles
into `WheelProcessorToolchainInfo` on `ToolchainInfo.wheel_processor`.

**ATTRIBUTES**


| Name  | Description | Type | Mandatory | Default |
| :------------- | :------------- | :------------- | :------------- | :------------- |
| <a id="wheel_processor_toolchain-name"></a>name |  A unique name for this target.   | <a href="https://bazel.build/concepts/labels#target-names">Name</a> | required |  |
| <a id="wheel_processor_toolchain-tools"></a>tools |  Mapping from tool target label to role name.   | <a href="https://bazel.build/rules/lib/core/dict">Dictionary: Label -> String</a> | required |  |


<a id="WheelProcessorToolchainInfo"></a>

## WheelProcessorToolchainInfo

<pre>
load("@rules_py//py:wheel_process.bzl", "WheelProcessorToolchainInfo")

WheelProcessorToolchainInfo(<a href="#WheelProcessorToolchainInfo-tools">tools</a>, <a href="#WheelProcessorToolchainInfo-files">files</a>, <a href="#WheelProcessorToolchainInfo-runfiles">runfiles</a>)
</pre>

Executable tools and inputs carried as `ToolchainInfo.wheel_processor` for `py_wheel_process`.

**FIELDS**

| Name  | Description |
| :------------- | :------------- |
| <a id="WheelProcessorToolchainInfo-tools"></a>tools |  dict[str, File]: role names mapped to executable files.    |
| <a id="WheelProcessorToolchainInfo-files"></a>files |  depset[File]: transitive input files required by the declared tools.    |
| <a id="WheelProcessorToolchainInfo-runfiles"></a>runfiles |  list[FilesToRunProvider]: runfiles providers for executable tool rules.    |


