"""Module extension for provisioning Python interpreters from python-build-standalone."""

load("@bazel_tools//tools/build_defs/repo:http.bzl", "http_file")
load(":repository.bzl", "python_interpreter", "python_interpreter_unavailable", "python_toolchains")
load(":sanitize.bzl", "sanitize")
load(":version_util.bzl", "is_decimal", "is_pre_release", "version_gt")
load(":versions.bzl", "DEFAULT_RELEASE_BASE_URL", "DEFAULT_RELEASE_DATES", "PLATFORMS", "parse_build_config", "validate_build_config")

# The GitHub API endpoint for resolving "latest" releases.
_GITHUB_API_LATEST = "https://api.github.com/repos/{owner}/{repo}/releases/latest"

# Default hub-level build configuration: the optimized, minimal redistributable.
_DEFAULT_BUILD_CONFIG = "install_only"

# Facts can outlive an extension implementation change, so index shape changes
# must use a new key rather than accepting cached data from the old schema.
# v2: mode keys became "default"/"freethreaded" and the default mode's archive
# suffix is build_config-dependent (folded into the facts key).
_RELEASE_INDEX_SCHEMA = 2

def _resolve_modes(build_config):
    """Build the ordered list of runtime modes to provision.

    "default" uses the hub-level build_config's archive on every platform;
    "freethreaded" parses each platform's own freethreaded_suffix, so
    free-threading stays a build-time select() (see the freethreaded
    config_setting in repository.bzl). Order is default-then-freethreaded to
    keep generated output stable.

    Each mode maps platform -> parse_build_config() dict (suffix, extension,
    strip_prefix, abi_flags, ...) in config_for_platform.
    """
    default = validate_build_config(build_config)

    return [
        {
            "name": "default",
            "repo_suffix": "",  # the default mode owns the unsuffixed repo name
            "freethreaded": False,
            "config_for_platform": {platform: default for platform in PLATFORMS},
        },
        {
            "name": "freethreaded",
            "repo_suffix": "freethreaded",
            "freethreaded": True,
            "config_for_platform": {
                platform: parse_build_config(info["freethreaded_suffix"])
                for platform, info in PLATFORMS.items()
            },
        },
    ]

def _parse_sha256sums(content, release_date, modes):
    """Parse a SHA256SUMS file into a structured index.

    Returns a dict mapping (major_minor, platform, runtime_mode) -> {
        "sha256": str,
        "filename": str,
        "full_version": str,
    }

    where runtime_mode is a mode name from _resolve_modes ("default" or
    "freethreaded"). When multiple patch versions exist for the same
    major.minor, only the newest is kept.
    """
    index = {}
    configured_assets = {}

    for mode in modes:
        for platform, config in mode["config_for_platform"].items():
            asset = "{}-{}.{}".format(
                platform,
                config["suffix"],
                config["extension"],
            )
            configured_assets[asset] = (platform, mode["name"])

    for line in content.split("\n"):
        line = line.strip()
        if not line or not line[0].isalnum():
            continue

        parts = line.split("  ", 1)
        if len(parts) != 2:
            parts = line.split(" ", 1)
            if len(parts) != 2:
                continue

        sha256 = parts[0].strip()
        filename = parts[1].strip()

        if not filename.startswith("cpython-") or "/" in filename or "\\" in filename:
            continue

        # Parse: cpython-{version}+{date}-{platform}-{suffix}.{ext}
        plus_idx = filename.find("+")
        if plus_idx < 0:
            continue
        version = filename[len("cpython-"):plus_idx]

        version_parts = version.split(".")
        if len(version_parts) < 2:
            continue
        major_minor = "{}.{}".format(version_parts[0], version_parts[1])

        # Match the release date and the complete platform, suffix, and extension.
        after_plus = filename[plus_idx + 1:]
        date_prefix = release_date + "-"
        if not after_plus.startswith(date_prefix):
            continue
        remainder = after_plus[len(date_prefix):]
        matched_asset = configured_assets.get(remainder)
        if not matched_asset:
            continue
        matched_platform, matched_mode = matched_asset

        key = "{}/{}/{}".format(major_minor, matched_platform, matched_mode)

        # Keep the newest patch version
        existing = index.get(key)
        if existing and not version_gt(version, existing["full_version"]):
            continue

        index[key] = {
            "sha256": sha256,
            "filename": filename,
            "full_version": version,
        }

    return index

def _release_index_facts_key(release_date, base_url, build_config):
    # build_config selects the default mode's archive, so it changes the parsed
    # index contents and must scope the cache key.
    return "release_index_v{}_{}_{}_{}".format(_RELEASE_INDEX_SCHEMA, release_date, base_url, build_config)

def _owner_repo_from_base_url(base_url):
    """Extract GitHub owner/repo from a base URL like https://github.com/{owner}/{repo}/releases/download."""
    parts = base_url.split("/")

    # Expected: ["https:", "", "github.com", "{owner}", "{repo}", "releases", "download"]
    if len(parts) >= 5 and "github.com" in parts[2]:
        return parts[3], parts[4]
    return None, None

def _resolve_latest(module_ctx, base_url):
    """Resolve "latest" to an actual release date tag via the GitHub releases API.

    Returns the tag_name string (e.g. "20260303").
    """
    owner, repo = _owner_repo_from_base_url(base_url)
    if not owner:
        fail(
            'Cannot resolve "latest" for base_url "{}": '.format(base_url) +
            "only GitHub-hosted repositories support automatic latest resolution. " +
            "Use an explicit release date instead.",
        )

    api_url = _GITHUB_API_LATEST.format(owner = owner, repo = repo)
    module_ctx.report_progress('Resolving "latest" PBS release via GitHub API')
    result_path = module_ctx.path("latest_release.json")
    module_ctx.download(
        url = [api_url],
        output = result_path,
    )
    content = module_ctx.read(result_path)
    release_info = json.decode(content)
    tag = release_info.get("tag_name")
    if not tag:
        fail('Could not resolve "latest" release from {}'.format(api_url))
    return tag

def _fetch_release_index(module_ctx, release_date, base_url, build_config, modes, facts, sha256sums = None):
    """Fetch and parse SHA256SUMS for a release, using facts as cache.

    When `sha256sums` is a label, the file is read from the workspace instead
    of being downloaded, and facts are not consulted.

    Returns the parsed index dict for this release date.
    """
    if sha256sums:
        index = _parse_sha256sums(module_ctx.read(sha256sums), release_date, modes)
        if not index:
            fail("No CPython assets found in {} for release date \"{}\".".format(sha256sums, release_date))
        return index

    facts_key = _release_index_facts_key(release_date, base_url, build_config)
    cached = facts.get(facts_key)
    if cached:
        return cached

    # Download SHA256SUMS
    sha256sums_url = "{}/{}/SHA256SUMS".format(base_url, release_date)
    module_ctx.report_progress("Fetching SHA256SUMS for PBS release {}".format(release_date))
    sha256sums_path = module_ctx.path("sha256sums_{}".format(release_date))
    module_ctx.download(
        url = [sha256sums_url],
        output = sha256sums_path,
    )
    content = module_ctx.read(sha256sums_path)

    index = _parse_sha256sums(content, release_date, modes)
    if not index:
        fail(
            "No CPython assets found in SHA256SUMS for release date \"{}\". ".format(release_date) +
            "Check that this is a valid python-build-standalone release date. " +
            "Available releases: https://github.com/astral-sh/python-build-standalone/releases",
        )
    return index

def _python_interpreters_impl(module_ctx):
    # Facts is a special Bazel type that supports .get() but is not iterable.
    # We read from it with .get(key) and build a new dict for output.
    facts = module_ctx.facts

    # Track whether the extension is reproducible. Using "latest" as a release
    # date makes it non-reproducible since the resolution depends on when it runs.
    is_reproducible = True

    # Collect release configuration from the root module only.
    # Non-root configure() tags are silently ignored — this allows rules_py
    # to carry a configure() for development without breaking downstream users.
    release_dates = []
    release_base_urls = {}  # date -> base_url
    release_sha256sums = {}  # date -> label of a local SHA256SUMS
    build_config = _DEFAULT_BUILD_CONFIG
    stdlib_bytecode = False
    has_configure = False

    for mod in module_ctx.modules:
        for tag in mod.tags.configure:
            if not mod.is_root:
                continue
            if has_configure:
                fail(
                    "Only one interpreters.configure() tag is allowed. " +
                    "Pass all release dates as a single list.",
                )
            has_configure = True
            build_config = tag.build_config
            stdlib_bytecode = tag.stdlib_bytecode
            base_url = tag.base_url if tag.base_url else DEFAULT_RELEASE_BASE_URL
            for date in tag.releases:
                if date == "latest":
                    is_reproducible = False
                    date = _resolve_latest(module_ctx, base_url)
                if len(date) != 8 or not is_decimal(date):
                    fail(
                        "PBS release identifiers must be eight decimal digits, got '{}'".format(date),
                    )
                if date not in release_dates:
                    release_dates.append(date)
                    release_base_urls[date] = base_url
            release_sha256sums = dict(tag.sha256sums)
            for date in release_sha256sums:
                if date not in release_dates:
                    fail("interpreters.configure(sha256sums) has a key '{}' that is not in releases.".format(date))

    if not has_configure:
        release_dates = list(DEFAULT_RELEASE_DATES)
        for date in release_dates:
            release_base_urls[date] = DEFAULT_RELEASE_BASE_URL

    # Sort newest-first for "prefer newest release" semantics
    release_dates = sorted(release_dates, reverse = True)

    # Resolve the runtime modes to provision. Validates build_config eagerly so
    # a typo fails before any downloads happen.
    modes = _resolve_modes(build_config)

    # Collect all requested Python versions. Any module can request a version,
    # but only the root module's pre_release flag and toolchain settings are
    # honored.
    requested_versions = []
    version_sources = {}  # major_minor -> list of module names (for error messages)
    allow_pre_release = set()  # major_minor
    root_settings = {}  # major_minor -> root-owned toolchain settings

    for mod in module_ctx.modules:
        for tag in mod.tags.toolchain:
            version = tag.python_version

            parts = version.split(".")
            if len(parts) != 2 or not is_decimal(parts[0]) or not is_decimal(parts[1]):
                fail(
                    (
                        "module '{}' requested invalid python_version '{}'; expected " +
                        "major.minor"
                    ).format(
                        mod.name,
                        version,
                    ),
                )
            major_minor = version

            if mod.is_root:
                settings = {
                    "config_settings": sorted([str(label) for label in tag.config_settings]),
                    "exec_compatible_with": sorted([str(label) for label in tag.exec_compatible_with]),
                    "target_compatible_with": sorted([str(label) for label in tag.target_compatible_with]),
                }
                if major_minor in root_settings and root_settings[major_minor] != settings:
                    fail(
                        "Conflicting root toolchain settings for Python {}: {} and {}. ".format(
                            major_minor,
                            root_settings[major_minor],
                            settings,
                        ) +
                        "Tags requesting the same Python version " +
                        "must use identical config_settings, target_compatible_with, and " +
                        "exec_compatible_with.",
                    )
                root_settings[major_minor] = settings

            if major_minor not in requested_versions:
                requested_versions.append(major_minor)
                version_sources[major_minor] = []
            version_sources[major_minor].append(mod.name)

            # Pre-release policy is root-module-only. A non-root module
            # requesting 3.15 needs the root to allow pre-releases for that
            # version.
            if mod.is_root and tag.pre_release:
                allow_pre_release.add(major_minor)

    if not requested_versions:
        return module_ctx.extension_metadata(
            facts = facts,
            reproducible = is_reproducible,
        )

    new_facts = {}
    release_indices = {}

    for date in release_dates:
        base_url = release_base_urls.get(date, DEFAULT_RELEASE_BASE_URL)
        index = _fetch_release_index(module_ctx, date, base_url, build_config, modes, facts, release_sha256sums.get(date))
        release_indices[date] = index

        # A local SHA256SUMS is the source of truth and is never cached: its
        # facts key would claim that this index came from base_url.
        if date in release_sha256sums:
            continue

        # Cache in facts for next run — but never cache under "latest"
        facts_key = _release_index_facts_key(date, base_url, build_config)
        new_facts[facts_key] = index

    # Create per-platform, per-runtime-mode interpreter repos and collect
    # toolchain entries. Version and freethreaded target settings determine
    # which entries are eligible.
    toolchain_entries = []

    # Target-pattern registration orders toolchains lexicographically by name,
    # so BUILD declaration order cannot select a default toolchain:
    # https://bazel.build/extending/toolchains#registering-building-toolchains
    for major_minor in sorted(requested_versions):
        version_found = False
        default_mode_found = False
        pre_release_versions = set()  # full_version, rejected by the pre_release gate
        settings = root_settings.get(major_minor, {
            "config_settings": [],
            "exec_compatible_with": [],
            "target_compatible_with": [],
        })
        for mode in modes:
            for platform_triple, platform_info in PLATFORMS.items():
                config = mode["config_for_platform"][platform_triple]
                repo_name = "python_{}_{}".format(
                    sanitize(major_minor),
                    sanitize(platform_triple),
                )
                if mode["repo_suffix"]:
                    repo_name += "_" + sanitize(mode["repo_suffix"])

                # Find the best release for this version/platform/mode
                asset_info = _find_asset(
                    major_minor,
                    platform_triple,
                    mode["name"],
                    release_dates,
                    release_indices,
                )

                unavailable = None
                if not asset_info:
                    unavailable = "No CPython {} '{}' archive for {} in the configured PBS releases ({}).".format(
                        major_minor,
                        config["suffix"],
                        platform_triple,
                        ", ".join(release_dates),
                    )
                elif is_pre_release(asset_info["full_version"]) and major_minor not in allow_pre_release:
                    pre_release_versions.add(asset_info["full_version"])
                    unavailable = "CPython {} for {} is a pre-release ({}) not enabled via interpreters.toolchain(pre_release = True).".format(
                        major_minor,
                        platform_triple,
                        asset_info["full_version"],
                    )

                if unavailable:
                    # No toolchain, but the repo name must still exist so
                    # use_repo() imports stay valid for every build_config.
                    python_interpreter_unavailable(
                        name = repo_name,
                        message = unavailable,
                    )
                    continue

                version_found = True
                if mode["name"] == "default":
                    default_mode_found = True

                url = _asset_url(release_base_urls, asset_info["release_date"], asset_info["filename"])
                python_interpreter(
                    name = repo_name,
                    abi_flags = config["abi_flags"],
                    archive = "@{}_archive//file".format(repo_name),
                    bytecode_compilers = _bytecode_compilers(
                        major_minor,
                        mode["name"],
                        asset_info["full_version"],
                        release_dates,
                        release_indices,
                        release_base_urls,
                    ) if stdlib_bytecode else {},
                    python_version = asset_info["full_version"],
                    platform = platform_triple,
                    url = url,
                    sha256 = asset_info["sha256"],
                    strip_prefix = config["strip_prefix"],
                )

                # The unextracted archive, which a py_pex_binary scie embeds. The
                # repository cache already holds it once the interpreter is fetched.
                http_file(
                    name = repo_name + "_archive",
                    urls = [url],
                    sha256 = asset_info["sha256"],
                    downloaded_file_path = asset_info["filename"],
                )

                toolchain_entries.append(json.encode({
                    "name": repo_name,
                    "repo": repo_name,
                    "python_version": major_minor,
                    "freethreaded": mode["freethreaded"],
                    "compatible_with": platform_info["compatible_with"],
                    "platform_target_settings": platform_info.get("target_settings", {}),
                    "config_settings": settings["config_settings"],
                    "target_compatible_with": settings["target_compatible_with"],
                    "exec_compatible_with": settings["exec_compatible_with"],
                    "register_exec_tools": platform_info["register_exec_tools"],
                }))

        # A version backed only by free-threaded toolchains is unusable in the
        # default runtime mode, so a build_config with no matching platform is
        # an eager failure, not a hub of stubs.
        if not version_found or not default_mode_found:
            sources = version_sources.get(major_minor, ["unknown"])
            if version_found:
                what = "No CPython {} '{}' archives found for any platform in the configured PBS releases. ".format(major_minor, build_config)
            else:
                what = "No CPython {} builds found in any configured PBS release. ".format(major_minor)
            if pre_release_versions:
                hint = (
                    "CPython {} exists only as a pre-release ({}); enable it with ".format(major_minor, ", ".join(sorted(pre_release_versions))) +
                    "interpreters.toolchain(pre_release = True). "
                )
            elif build_config != _DEFAULT_BUILD_CONFIG:
                hint = (
                    "PBS publishes build_config '{}' only for some ".format(build_config) +
                    "version/platform combinations; check the release SHA256SUMS " +
                    "manifests or use 'install_only'. "
                )
            else:
                hint = (
                    "The root module's interpreters.configure(releases = [...]) must include " +
                    "a release that contains this version. "
                )
            fail(
                what +
                "Requested by module(s): {}. ".format(", ".join(sources)) +
                hint +
                "Configured releases: " +
                ", ".join(release_dates),
            )

    # Create the toolchains hub repo
    python_toolchains(
        name = "python_interpreters",
        toolchains = toolchain_entries,
    )

    # Non-reproducible means "latest" was used: signal this to Bazel so it
    # warns the user and doesn't cache the extension evaluation.
    return module_ctx.extension_metadata(
        facts = new_facts,
        reproducible = is_reproducible,
    )

def _find_asset(major_minor, platform, runtime_mode, release_dates, release_indices):
    """Find the best asset across releases, preferring newer releases."""
    for date in release_dates:
        index = release_indices.get(date, {})
        key = "{}/{}/{}".format(major_minor, platform, runtime_mode)
        entry = index.get(key)
        if entry:
            return {
                "release_date": date,
                "sha256": entry["sha256"],
                "filename": entry["filename"],
                "full_version": entry["full_version"],
            }
    return None

def _asset_url(release_base_urls, release_date, filename):
    base_url = release_base_urls.get(release_date, DEFAULT_RELEASE_BASE_URL)
    return "{}/{}/{}".format(base_url, release_date, filename)

def _bytecode_compilers(major_minor, runtime_mode, full_version, release_dates, release_indices, release_base_urls):
    """The `[url, sha256]` of the archive of exactly `full_version` for each platform that has one."""
    compilers = {}
    for platform in PLATFORMS:
        key = "{}/{}/{}".format(major_minor, platform, runtime_mode)
        for date in release_dates:
            entry = release_indices[date].get(key)
            if entry and entry["full_version"] == full_version:
                compilers[platform] = [
                    _asset_url(release_base_urls, date, entry["filename"]),
                    entry["sha256"],
                ]
                break
    return compilers

_configure_tag = tag_class(
    attrs = {
        "build_config": attr.string(
            default = _DEFAULT_BUILD_CONFIG,
            doc = """\
python-build-standalone build configuration for the non-free-threaded
interpreter, hub-wide. This is the archive suffix PBS publishes, and selects
size/optimization/debug tradeoffs for every provisioned version and platform.

Supported values:
  - "install_only" (default): optimized, minimal redistributable (tar.gz).
  - "install_only_stripped": same as install_only with debug symbols removed
    (smallest download).
  - "<opt>[+<opt>...]-full": a full archive, where each component is one of
    debug, noopt, pgo, lto, in that order. Examples: "pgo+lto-full",
    "lto-full", "noopt-full", "debug-full".

Per-platform availability of the "-full" flavors, the "+static" and
"freethreaded" exclusions, and the Py_DEBUG caveat are documented in
docs/interpreter.md under "Build configuration".

Only honored from the root module.
""",
        ),
        "base_url": attr.string(
            default = "",
            doc = """\
Base URL for downloading release assets. Defaults to the official PBS GitHub releases URL.
Override this to fetch from a mirror or fork, e.g.
"https://github.com/my-org/python-build-standalone/releases/download".
The URL should point to the directory containing release date directories,
such that {base_url}/{date}/SHA256SUMS is a valid path.

Only honored from the root module.
""",
        ),
        "sha256sums": attr.string_keyed_label_dict(
            default = {},
            allow_files = True,
            doc = """\
Map of release date to a SHA256SUMS file in the workspace, e.g.
{"20260303": "//third_party/pbs:SHA256SUMS.20260303"}. For these releases the
extension reads the file instead of downloading
{base_url}/{date}/SHA256SUMS, so the interpreter index needs no network
access. The file has the format of the upstream SHA256SUMS. Each key must be a
resolved release date listed in `releases`; when `releases` contains `"latest"`,
the key must be the resolved date (using `"latest"` as a key fails with
`not in releases`).

Only honored from the root module.
""",
        ),
        "releases": attr.string_list(
            mandatory = True,
            doc = """\
List of python-build-standalone release dates to search for interpreters,
e.g. ["20260303", "20241002"]. Newer releases are preferred when multiple
contain the same Python minor version.

The special value "latest" resolves to the newest release via the GitHub
releases API. This makes the extension non-reproducible: Bazel will
re-evaluate it on every invocation rather than caching the result.

See https://github.com/astral-sh/python-build-standalone/releases for
available releases.

Only honored from the root module. Non-root modules may include this tag
without error, but it will be silently ignored.
""",
        ),
        "stdlib_bytecode": attr.bool(
            default = False,
            doc = """\
Compile the standard library when an interpreter is fetched, and keep the
bytecode in the interpreter's repository, where every process reads it. The
fetching host must be able to run an interpreter of the same release. The
repositories leave out the bundled pip. See "Precompiled standard library" in
docs/interpreter.md.

Only honored from the root module.
""",
        ),
    },
    doc = "Configure the set of python-build-standalone releases to search for interpreters.",
)

_toolchain_tag = tag_class(
    attrs = {
        "config_settings": attr.label_list(
            default = [],
            doc = """\
Additional config_setting labels that must match for this toolchain to be selected.
Use this to gate a toolchain on a custom flag, e.g.
["//:use_hermetic_python"]. The settings are added to the toolchain's
target_settings alongside the version and platform constraints.

Only honored from the root module.
""",
        ),
        "exec_compatible_with": attr.label_list(
            default = [],
            doc = """\
Additional exec platform constraints appended to each platform variant's
exec-tools registration. Target runtime and C toolchains do not run on the
execution platform.

Only honored from the root module.
""",
        ),
        "pre_release": attr.bool(
            default = False,
            doc = """\
Allow pre-release versions (alpha, beta, rc) for this toolchain.

By default, only final release versions are provisioned. Set this to True
to allow pre-release versions like 3.15.0a6 or 3.14.0b1. This is useful
for testing against upcoming Python versions that have no stable release yet.

Only honored from the root module.
""",
        ),
        "python_version": attr.string(
            mandatory = True,
            doc = """\
Python major.minor version to request, such as 3.11. The newest available patch
version is provisioned. Set pre_release to allow alpha, beta, or
release-candidate versions.
""",
        ),
        "target_compatible_with": attr.label_list(
            default = [],
            doc = """\
Additional target platform constraints appended to each platform variant's
target_compatible_with list.

Only honored from the root module.
""",
        ),
    },
)

python_interpreters = module_extension(
    implementation = _python_interpreters_impl,
    tag_classes = {
        "configure": _configure_tag,
        "toolchain": _toolchain_tag,
    },
)

# Exposed for unit tests only.
extension_testlib = struct(
    bytecode_compilers = _bytecode_compilers,
    fetch_release_index = _fetch_release_index,
    parse_sha256sums = _parse_sha256sums,
    resolve_modes = _resolve_modes,
)
