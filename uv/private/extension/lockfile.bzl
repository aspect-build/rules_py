"""
Machinery specific to interacting with a uv.lock
"""

load("@bazel_lib//lib:strings.bzl", "ord")
load("//uv/private:normalize_name.bzl", "normalize_name")
load("//uv/private:normalize_version.bzl", "normalize_version")
load("//uv/private:parse_whl_name.bzl", "parse_whl_name")
load("//uv/private/constraints/platform:defs.bzl", "supported_platform")
load("//uv/private/constraints/python:defs.bzl", "supported_python")
load("//uv/private/markers:pep508_evaluate.bzl", "tokenize")
load("//uv/private/whl_install:repository.bzl", "compatible_python_tags")
load(":git_utils.bzl", "parse_git_url", "try_git_to_http_archive")
load(":marker_simplify.bzl", "simplify_extra_marker")

# uv omits `version` for source-tree packages that declare
# `dynamic = ["version"]`; their lock records are keyed by this placeholder.
DYNAMIC_VERSION = "0.0.0+dynamic"

def fnv1a_64(s):
    """FNV-1a 64-bit hash as a 16-character hex string.

    Used only to generate stable, unique-ish suffixes for repository names
    (e.g. for lockfile distributions that lack a `hash` field). It is not
    a security or integrity mechanism, so a fast non-cryptographic hash is
    sufficient; do not "upgrade" this back to a cryptographic hash.

    Args:
     s: str, the input string (typically a distribution URL).

    Returns:
     the 64-bit hash as a zero-padded 16-character lowercase hex string.
    """
    h = 0xcbf29ce484222325
    for c in s.elems():
        h = ((h ^ ord(c)) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    hex_str = "%x" % h
    return "0" * (16 - len(hex_str)) + hex_str

def url_basename(url):
    """Returns the trailing file name of a distribution URL.

    Lockfile wheel and sdist URLs name the distribution file in the last path
    segment, but registries may append a query string (e.g. signed/expiring
    download links) and/or a fragment (e.g. PEP 503 `#sha256=...` hashes).
    Neither is part of the file name, so both are stripped.

    Args:
        url: str, the URL of a distribution file.

    Returns:
        the file name as a string, e.g. "foo-1.0.0-py3-none-any.whl".
    """
    basename = url.split("/")[-1].split("?")[0].split("#")[0]
    if not basename:
        fail("Invalid distribution URL (no file name): " + url)
    return basename

def _dist_identifier(dist):
    """Stable short id for a wheel/sdist repo name.

    Lockfile sources without a `hash` field (e.g. find-links registries)
    fall back to hashing the URL, the only field guaranteed present.
    """
    if "hash" in dist:
        return dist["hash"].split(":")[1][:16]
    return fnv1a_64(dist["url"])

def normalize_deps(lock_id, lock_data):
    """Normalizes dependency specifications in a lockfile.

    This function performs two main normalization steps:
    1.  It computes a "default version" for each package, which is used when a
        dependency specification does not include a version. The default version
        is only computed for packages that have a single version in the lockfile.
    2.  It updates all dependency statements within the lockfile to be
        version-disambiguated, using the default versions where necessary.

    Package records without a `version` get `DYNAMIC_VERSION`.

    Args:
        lock_id: A unique identifier for the lockfile.
        lock_data: The parsed content of the `uv.lock` file.

    Returns:
        A tuple containing:
        - A dictionary mapping package names to their default version dependency
          tuples `(lock_id, package_name, version, "__base__")`.
        - The normalized `lock_data` dictionary.
    """

    package_versions = {}
    for spec in lock_data.get("package", []):
        # spec: RequirementSpec
        spec["name"] = normalize_name(spec["name"])
        if "version" not in spec:
            spec["version"] = DYNAMIC_VERSION

        # Collect all the versions first
        package_versions.setdefault(spec["name"], {})[spec["version"]] = 1

    default_versions = {
        requirement: (lock_id, requirement, list(versions.keys())[0], "__base__")
        for requirement, versions in package_versions.items()
        if len(versions) == 1
    }

    def _fix_version(dep):
        dep["name"] = normalize_name(dep["name"])
        if not "version" in dep:
            # Note that default versions is requirement => (lock_id, name, version, "__base__")
            # So we need to extract the version component here
            dep["version"] = default_versions.get(dep["name"])[2]

    for spec in lock_data.get("package", []):
        # Backfill the sdist URL if the source is a URL file
        if "sdist" in spec and not "url" in spec["sdist"]:
            spec["sdist"]["url"] = spec["source"]["url"]

        for dep in spec.get("dependencies", []):
            _fix_version(dep)

        for extra_deps in spec.get("optional-dependencies", {}).values():
            for dep in extra_deps:
                _fix_version(dep)

    return default_versions, package_versions, lock_data

def _disjoin_markers(markers):
    """Joins non-empty PEP 508 markers into a single disjunction expression."""
    unique = []
    seen = {}
    for marker in markers:
        if marker and marker not in seen:
            seen[marker] = 1
            unique.append(marker)
    if not unique:
        return ""
    if len(unique) == 1:
        return unique[0]
    return " or ".join(["({})".format(marker) for marker in unique])

def conjoin_markers(left, right):
    """Conjoins two PEP 508 marker strings, treating empty as unconditional."""
    if not left:
        return right
    if not right:
        return left
    if left == right or tokenize(left) == tokenize(right):
        return left
    return "({}) and ({})".format(left, right)

def collect_package_resolution_markers(lock_id, lock_data):
    """Computes the effective resolution marker for each locked `(name, version)` package.

    A package record carrying `resolution-markers` is only active in those
    resolution forks. When any record for `(name, version)` omits
    `resolution-markers`, or when the union of its records covers every
    top-level lockfile resolution marker, the package is unconditional and is
    omitted from the returned map.

    Args:
        lock_id: The lockfile identifier used in dependency tuples.
        lock_data: The parsed content of the `uv.lock` file.

    Returns:
        A dictionary mapping `(lock_id, name, version, "__base__")` tuples to
        their effective PEP 508 resolution marker string.
    """
    top_markers = set(lock_data.get("resolution-markers", []))
    unconditional = {}
    grouped = {}
    for spec in lock_data.get("package", []):
        key = (
            lock_id,
            normalize_name(spec["name"]),
            spec.get("version", DYNAMIC_VERSION),
            "__base__",
        )
        markers = spec.get("resolution-markers", [])
        if not markers:
            unconditional[key] = 1
            continue
        grouped.setdefault(key, []).extend(markers)

    result = {}
    for key, markers in grouped.items():
        if key in unconditional:
            continue
        marker_set = set(markers)
        if top_markers and all([marker in marker_set for marker in top_markers]):
            continue
        joined = _disjoin_markers(markers)
        if joined:
            result[key] = joined
    return result

def build_marker_graph(lock_id, lock_data):
    """Builds a dependency graph from a lockfile.

    The graph is represented as a dictionary where the keys are `Dependency`
    tuples `(lock_id, package, version, extra)` and the values are dictionaries
    of their dependencies. The dependency dictionaries are keyed by `Dependency`
    tuples and their values are dictionaries of markers.

    This function also normalizes dependencies on extras. Dependencies without an
    extra are converted to a dependency on the `__base__` extra. Each extra also
    gets a synthetic dependency on the `__base__` package of the same version.

    Args:
        lock_id: A unique identifier for the lockfile.
        lock_data: The parsed content of the `uv.lock` file.

    Returns:
        A dictionary representing the dependency graph.
    """

    top_markers = set(lock_data.get("resolution-markers", []))
    pkg_res_markers = collect_package_resolution_markers(lock_id, lock_data)
    record_counts = {}
    for spec in lock_data.get("package", []):
        k = (lock_id, spec["name"], spec["version"], "__base__")
        record_counts[k] = record_counts.get(k, 0) + 1

    graph = {}
    for spec in lock_data.get("package", []):
        # spec: RequirementSpec
        k = (lock_id, spec["name"], spec["version"], "__base__")
        graph.setdefault(k, {})
        record_rm = ""
        if record_counts[k] > 1:
            spec_markers = spec.get("resolution-markers", [])
            if spec_markers and not (top_markers and all([marker in set(spec_markers) for marker in top_markers])):
                record_rm = _disjoin_markers(spec_markers)

        for dep in spec.get("dependencies", []):
            extras = dep.get("extra", ["__base__"])
            if "__base__" not in extras:
                extras = ["__base__"] + extras

            target_base = (lock_id, dep["name"], dep["version"], "__base__")
            edge_marker = conjoin_markers(
                conjoin_markers(dep.get("marker", ""), record_rm),
                pkg_res_markers.get(target_base, ""),
            )
            for e in extras:
                ek = (lock_id, dep["name"], dep["version"], e)
                graph[k].setdefault(ek, {})
                graph[k][ek][edge_marker] = 1

        for extra_name, optional_deps in spec.get("optional-dependencies", {}).items():
            ek = (lock_id, spec["name"], spec["version"], extra_name)

            graph.setdefault(ek, {})
            for dep in optional_deps:
                marker = simplify_extra_marker(dep.get("marker", ""), extra_name)
                if marker == None:
                    continue

                extras = dep.get("extra", ["__base__"])
                if "__base__" not in extras:
                    extras = ["__base__"] + extras

                target_base = (lock_id, dep["name"], dep["version"], "__base__")
                edge_marker = conjoin_markers(
                    conjoin_markers(marker, record_rm),
                    pkg_res_markers.get(target_base, ""),
                )
                for e in extras:
                    eek = (lock_id, dep["name"], dep["version"], e)
                    graph[ek].setdefault(eek, {})
                    graph[ek][eek][edge_marker] = 1

    return graph

def collect_configurations(lock):
    """Collects all unique platform configurations from the wheels in a lockfile.

    This function identifies all the unique combinations of Python implementation,
    platform, and ABI from the wheel filenames in the lockfile.

    Args:
        lock: The parsed content of the `uv.lock` file.

    Returns:
        A dictionary mapping configuration strings (e.g.,
        "cp39-manylinux_2_17_x86_64-cp39") to a list of `config_setting`
        labels that define the configuration.
    """
    wheel_files = {}

    for package in lock.get("package", []):
        for whl in package.get("wheels", []):
            wheel_files[url_basename(whl["url"])] = 1

    # Configurations depend only on a wheel's trailing tag triple
    # ({python}-{abi}-{platform}.whl); a large lock has thousands of wheel
    # files but only a few dozen distinct triples, so parse and expand one
    # representative wheel per triple.
    tag_triples = {}
    for wheel_name in wheel_files:
        parts = wheel_name.rsplit("-", 3)
        tag_triples["-".join(parts[1:]) if len(parts) == 4 else wheel_name] = wheel_name

    # Platform definitions from groups of configs
    configurations = {}

    for wheel_name in tag_triples.values():
        parsed_wheel = parse_whl_name(wheel_name)
        for python_tag in parsed_wheel.python_tags:
            # Ignore configurations for unsupported interpreters
            if not supported_python(python_tag):
                continue

            for platform_tag in parsed_wheel.platform_tags:
                # Ignore configurations for unsupported platforms
                if not supported_platform(platform_tag):
                    continue

                for abi_tag in parsed_wheel.abi_tags:
                    # Mirror the abi3 expansion `_whl_install_impl` does
                    # via `compatible_python_tags`, so every triple it
                    # references has a matching config_setting here.
                    for cfg_python_tag in compatible_python_tags(python_tag, abi_tag):
                        # Note that we are NOT filtering out
                        # impossible/unsatisfiable python+abi tag
                        # possibilities. It's not aesthetic but it is
                        # simple enough.
                        configuration = "{}-{}-{}".format(cfg_python_tag, platform_tag, abi_tag)

                        configurations[configuration] = [
                            "@rules_py//uv/private/constraints/platform:{}".format(platform_tag),
                            "@rules_py//uv/private/constraints/abi:{}".format(abi_tag),
                            "@rules_py//uv/private/constraints/python:{}".format(cfg_python_tag),
                        ]

    return configurations

def collect_bdists(lock_data):
    """Collects all pre-built wheels (bdists) from a lockfile.

    Args:
        lock_data: The parsed content of the `uv.lock` file.

    Returns:
        A tuple containing:
        - A dictionary mapping repository names for the wheels to their bdist
          specifications.
        - A dictionary mapping the URL of each wheel to its repository label.
    """
    bdist_specs = {}
    bdist_table = {}
    for package in lock_data.get("package", []):
        for bdist in package.get("wheels", []):
            bdist_repo_name = "whl__{}__{}".format(package["name"], _dist_identifier(bdist))
            bdist_specs[bdist_repo_name] = bdist
            bdist_table[bdist["url"]] = "@{}//:whl".format(bdist_repo_name)

    return bdist_specs, bdist_table

def collect_sdists(
        lock_id,
        lock_data):
    """Collects all source distributions (sdists) from a lockfile.

    Args:
        lock_id: A unique identifier for the lockfile.
        lock_data: The parsed content of the `uv.lock` file.

    Returns:
        A tuple containing:
        - A dictionary mapping repository names for the sdists to their
          specifications.
        - A dictionary mapping sdist build keys to their repository labels.
    """
    sdist_specs = {}
    sdist_table = {}
    for package in lock_data.get("package", []):
        k = "sdist_build__{}__{}__{}".format(lock_id, package["name"], normalize_version(package["version"]))
        if "sdist" in package:
            sdist = package["sdist"]

            sdist_repo_name = "sdist__{}__{}".format(package["name"], _dist_identifier(sdist))
            sdist_specs[sdist_repo_name] = {"file": sdist}
            sdist_table[k] = "@{}//file".format(sdist_repo_name)

        elif "git" in package["source"]:
            git_url = package["source"]["git"]
            git_cfg = parse_git_url(git_url)
            sdist_repo_name = "sdist_git__{}__{}".format(package["name"], fnv1a_64(git_url))

            sdist_table[k] = "@{}//file".format(sdist_repo_name)
            sdist_cfg = try_git_to_http_archive(git_cfg)
            if sdist_cfg:
                sdist_specs[sdist_repo_name] = {"file": sdist_cfg}

            else:
                sdist_specs[sdist_repo_name] = {"git": git_cfg}

    return sdist_specs, sdist_table
