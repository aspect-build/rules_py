"""Common transition implementation used by the various terminals."""

load("@rules_py_config//:config.bzl", "PYTHON_VERSION_SCOPE")

_DEP_GROUP_FLAG = "@rules_py//uv/private/constraints/dep_group:dep_group"
_DEP_GROUP_BASELINE_FLAG = "@rules_py//uv/private/constraints/dep_group:baseline"

# Under project scope these flags live in the config repository and
# //py/private/interpreter only aliases them. A transition that reads a flag
# through an alias sees its default, and writes the default back when it
# doesn't overwrite the flag (bazelbuild/bazel#31372), so name the actual flags.
_VERSION_FLAGS_PACKAGE = "@rules_py_config//" if PYTHON_VERSION_SCOPE == "project" else "@rules_py//py/private/interpreter"

# Our own python_version flag, replacing the rules_python one.
_PYTHON_VERSION_FLAG = _VERSION_FLAGS_PACKAGE + ":python_version"
_PYTHON_VERSION_BASELINE_FLAG = _VERSION_FLAGS_PACKAGE + ":baseline_python_version"

# rules_python's flag, kept for backward compatibility during migration.
_RPY_VERSION_FLAG = "@rules_python//python/config_settings:python_version"
_RPY_VERSION_BASELINE_FLAG = _VERSION_FLAGS_PACKAGE + ":baseline_rules_python_version"

_FREETHREADED_FLAG = "@rules_py//py/private/interpreter:freethreaded"
_FREETHREADED_BASELINE_FLAG = "@rules_py//py/private/interpreter:baseline_freethreaded"
_RPY_FREETHREADED_FLAG = "@rules_python//python/config_settings:py_freethreaded"
_RPY_FREETHREADED_BASELINE_FLAG = "@rules_py//py/private/interpreter:baseline_rules_python_freethreaded"

_BASELINE_UNSET = "<unset>"

# Every terminal-attr-driven flag with its baseline shadow. A baseline records
# the inherited value the first time a terminal changes the flag so
# `reset_python_flags_transition` can restore it on runtime-data edges (the
# bool flag is stored as "true"/"false"). A terminal that leaves every flag at
# its inherited value is a no-op: it captures no baseline, so its subtree
# shares the caller's configuration.
_FLAG_BASELINE_PAIRS = [
    (_PYTHON_VERSION_FLAG, _PYTHON_VERSION_BASELINE_FLAG),
    (_FREETHREADED_FLAG, _FREETHREADED_BASELINE_FLAG),
    (_DEP_GROUP_FLAG, _DEP_GROUP_BASELINE_FLAG),

    # rules_python's flags are kept in sync with ours, so they share the same baseline.
    (_RPY_VERSION_FLAG, _RPY_VERSION_BASELINE_FLAG),
    (_RPY_FREETHREADED_FLAG, _RPY_FREETHREADED_BASELINE_FLAG),
]

_ALL_FLAGS = [flag for pair in _FLAG_BASELINE_PAIRS for flag in pair]

def _stringify(value):
    if type(value) == "bool":
        return "true" if value else "false"
    return value

def _capture_baseline(settings, flag, baseline_flag, new_value):
    if settings[baseline_flag] == _BASELINE_UNSET and new_value != settings[flag]:
        return _stringify(settings[flag])
    return settings[baseline_flag]

# Free-threaded CPython builds exist from 3.13 onward; toolchain resolution
# remains the authority for which exact versions ship one.
def _freethreaded_available(version):
    parts = version.split(".")
    if len(parts) < 2 or not parts[0].isdigit() or not parts[1].isdigit():
        return True
    return (int(parts[0]), int(parts[1])) >= (3, 13)

def _python_transition_base(settings, attr, validate, sync_unpinned_rules_python = True):
    # Direct callers of the transition may declare no freethreaded attr.
    mode = getattr(attr, "freethreaded", "")
    if mode:
        freethreaded = mode == "true"
        ours_freethreaded = freethreaded
        rpy_freethreaded = "yes" if freethreaded else "no"
    else:
        # The bool flag has no unset state, so inheriting also honors
        # rules_python's flag.
        freethreaded = settings[_FREETHREADED_FLAG] or settings[_RPY_FREETHREADED_FLAG] == "yes"
        if sync_unpinned_rules_python:
            ours_freethreaded = freethreaded
            rpy_freethreaded = "yes" if freethreaded else "no"
        else:
            ours_freethreaded = settings[_FREETHREADED_FLAG]
            rpy_freethreaded = settings[_RPY_FREETHREADED_FLAG]

    if attr.python_version:
        ours = str(attr.python_version)
        rpy = ours
    else:
        # No pin: our flag stays as inherited; resolving rules_python's default
        # into it would fork the whole closure. Except on the launcher's own
        # rule transition, rules_python's flag follows ours so toolchains and
        # hubs gated on it see the same version.
        ours = settings[_PYTHON_VERSION_FLAG]
        if sync_unpinned_rules_python:
            rpy = ours or settings[_RPY_VERSION_FLAG]
        else:
            rpy = settings[_RPY_VERSION_FLAG]
    version = ours or rpy

    if validate and freethreaded and version and not _freethreaded_available(version):
        fail("{}: free-threaded mode requires Python 3.13+, but the selected python_version is \"{}\"; set freethreaded = False or raise python_version".format(
            attr.name,
            version,
        ))

    acc = {
        _FREETHREADED_FLAG: ours_freethreaded,
        _PYTHON_VERSION_FLAG: ours,
        # `py_venv`, `py_binary`, and `py_test` carry the attr; other rules inherit the group.
        _DEP_GROUP_FLAG: getattr(attr, "dep_group", "") or settings[_DEP_GROUP_FLAG],

        # Keep rules_python names alive
        _RPY_FREETHREADED_FLAG: rpy_freethreaded,
        _RPY_VERSION_FLAG: rpy,
    }
    for flag, baseline_flag in _FLAG_BASELINE_PAIRS:
        acc[baseline_flag] = _capture_baseline(settings, flag, baseline_flag, acc[flag])
    return acc

def _python_transition_impl(settings, attr):
    return _python_transition_base(settings, attr, validate = True)

python_transition = transition(
    implementation = _python_transition_impl,
    inputs = _ALL_FLAGS,
    outputs = _ALL_FLAGS,
)

def _launcher_python_transition_impl(settings, attr):
    return _python_transition_base(settings, attr, validate = True, sync_unpinned_rules_python = False)

launcher_python_transition = transition(
    implementation = _launcher_python_transition_impl,
    inputs = _ALL_FLAGS,
    outputs = _ALL_FLAGS,
)

# The launcher -> venv edge. Validation never runs here: the venv's own rule
# transition always applies next, may override either half of a version/GIL
# combination, and is the sole authority for rejecting the final configuration.
def _venv_python_transition_impl(settings, attr):
    return _python_transition_base(settings, attr, validate = False)

venv_python_transition = transition(
    implementation = _venv_python_transition_impl,
    inputs = _ALL_FLAGS,
    outputs = _ALL_FLAGS,
)

# Runtime data is outside the Python environment selected by terminal attrs.
# Return every setting those attrs can override to its inherited value, then
# clear the scratch state so data targets share the caller's canonical
# configuration.
def _reset_python_flags_transition_impl(settings, _attr):
    acc = {}
    for flag, baseline_flag in _FLAG_BASELINE_PAIRS:
        baseline = settings[baseline_flag]
        if baseline == _BASELINE_UNSET:
            acc[flag] = settings[flag]
        elif type(settings[flag]) == "bool":
            acc[flag] = baseline == "true"
        else:
            acc[flag] = baseline
        acc[baseline_flag] = _BASELINE_UNSET
    return acc

reset_python_flags_transition = transition(
    implementation = _reset_python_flags_transition_impl,
    inputs = _ALL_FLAGS,
    outputs = _ALL_FLAGS,
)

# Build toolchains of a source-built wheel never select wheels, so they need
# no dep group. Restoring the inherited group keeps them, and the exec tools
# they build, in the caller's configuration instead of one per group.
def _reset_dep_group_transition_impl(settings, _attr):
    baseline = settings[_DEP_GROUP_BASELINE_FLAG]
    return {
        _DEP_GROUP_FLAG: settings[_DEP_GROUP_FLAG] if baseline == _BASELINE_UNSET else baseline,
        _DEP_GROUP_BASELINE_FLAG: _BASELINE_UNSET,
    }

reset_dep_group_transition = transition(
    implementation = _reset_dep_group_transition_impl,
    inputs = [_DEP_GROUP_FLAG, _DEP_GROUP_BASELINE_FLAG],
    outputs = [_DEP_GROUP_FLAG, _DEP_GROUP_BASELINE_FLAG],
)
