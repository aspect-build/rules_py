import csv
import difflib
import hashlib
import importlib.util
import importlib.metadata
import py_compile
import runpy
import shutil
import subprocess
import sys
import tempfile
import zipfile
from base64 import urlsafe_b64encode
from pathlib import Path
from types import ModuleType


def _write_member(archive: zipfile.ZipFile, name: str, data: bytes) -> None:
    info = zipfile.ZipInfo(name)
    info.external_attr = 0o644 << 16
    archive.writestr(info, data)


def _write_wheel(
    path: Path,
    distribution: str,
    members: dict[str, bytes],
    record_overrides: dict[str, tuple[str, str]] | None = None,
    leading_record_rows: tuple[tuple[str, str, str], ...] = (),
) -> None:
    dist_info = f"{distribution}-1.0.dist-info"
    members = dict(members)
    members[f"{dist_info}/METADATA"] = (
        "Metadata-Version: 2.1\n"
        f"Name: {distribution.replace('_', '-')}\n"
        "Version: 1.0\n"
    ).encode()
    members[f"{dist_info}/WHEEL"] = (
        "Wheel-Version: 1.0\n"
        "Generator: rules_py test\n"
        "Root-Is-Purelib: true\n"
        "Tag: py3-none-any\n"
    ).encode()
    record_path = f"{dist_info}/RECORD"
    record = [",".join(row) for row in leading_record_rows]
    record_overrides = record_overrides or {}
    for name, data in sorted(members.items()):
        digest = urlsafe_b64encode(hashlib.sha256(data).digest()).decode().rstrip("=")
        hash_value, size = record_overrides.get(
            name, (f"sha256={digest}", str(len(data)))
        )
        record.append(f"{name},{hash_value},{size}")
    record.append(f"{record_path},,")
    members[record_path] = ("\n".join(record) + "\n").encode()

    with zipfile.ZipFile(path, "w") as archive:
        for name, data in members.items():
            _write_member(archive, name, data)


def _load_unpack(path: Path) -> ModuleType:
    spec = importlib.util.spec_from_file_location("rules_py_unpack_test_module", path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _record_rows(site_packages: Path) -> list[list[str]]:
    record_path = next(site_packages.glob("*.dist-info/RECORD"))
    with record_path.open(newline="", encoding="utf-8") as record:
        return list(csv.reader(record))


def _site_packages(output: Path) -> Path:
    return (
        output
        / "lib"
        / f"python{sys.version_info.major}.{sys.version_info.minor}"
        / "site-packages"
    )


def _assert_record_matches_installed_files(site_packages: Path) -> None:
    seen = set()
    for relative, digest, size in _record_rows(site_packages):
        assert relative not in seen, relative
        seen.add(relative)
        if not digest and not size:
            assert relative.endswith(".dist-info/RECORD"), relative
            continue
        path = site_packages / relative
        expected_digest = urlsafe_b64encode(
            hashlib.sha256(path.read_bytes()).digest()
        ).decode().rstrip("=")
        assert digest == f"sha256={expected_digest}", relative
        assert size == str(path.stat().st_size), relative


def _corrupt_member(path: Path, name: str) -> None:
    with zipfile.ZipFile(path) as archive:
        info = archive.getinfo(name)
    data_offset = (
        info.header_offset
        + 30
        + len(info.filename.encode("utf-8"))
        + len(info.extra)
    )
    with path.open("r+b") as stream:
        stream.seek(data_offset)
        original = stream.read(1)
        assert original
        stream.seek(data_offset)
        stream.write(bytes([original[0] ^ 0xFF]))


def _build_wheel(path: Path, *, legacy_syntax: bool) -> None:
    body = (
        b"raise RuntimeError, None, None\n"
        if legacy_syntax
        else b"def f():\n    return 1\n"
    )
    _write_wheel(
        path,
        "fixture",
        {
            "fixture/__init__.py": b"VALUE = 1\n",
            "fixture/mod.py": body,
            f"fixture/__pycache__/mod.{sys.implementation.cache_tag}.pyc": (
                b"outdated bytecode\n"
            ),
            "fixture-1.0.data/data/share/supplied.pyc": b"uncompiled bytecode\n",
        },
    )


def _run_unpack(
    unpack: Path,
    wheel: Path,
    output: Path,
    python: Path,
    extra_args: tuple[str, ...] = (),
    compile_pyc: bool = True,
) -> subprocess.CompletedProcess:
    command = [
        sys.executable,
        str(unpack),
        "--into",
        str(output),
        "--wheel",
        str(wheel),
        "--python-version",
        f"{sys.version_info.major}.{sys.version_info.minor}",
        *(("--compile-pyc", str(python)) if compile_pyc else ()),
        *extra_args,
    ]
    return subprocess.run(
        command,
        capture_output=True,
        text=True,
    )


def _diff(path: str, before: bytes | None, after: bytes | None) -> str:
    def lines(data: bytes | None) -> list[str]:
        return [] if data is None else data.decode().splitlines(keepends=True)

    name = "/dev/null" if before is None else f"a/{path}"
    renamed = "/dev/null" if after is None else f"b/{path}"
    return "".join(
        line if line.endswith("\n") else f"{line}\n\\ No newline at end of file\n"
        for line in difflib.unified_diff(lines(before), lines(after), name, renamed)
    )


def main() -> None:
    unpack = Path(sys.argv[1])
    sys.path.insert(0, str(unpack.parent.resolve()))
    with tempfile.TemporaryDirectory() as temp_dir:
        root = Path(temp_dir)

        record_wheel = root / "record_fixture-1.0-py3-none-any.whl"
        _write_wheel(
            record_wheel,
            "record_fixture",
            {
                "fixture/__init__.py": b"VALUE = 1\n",
                "fixture/collision.py": b"VALUE = 1\n",
                "record_fixture-1.0.data/purelib/fixture/collision.py": b"VALUE = 2\n",
                "record_fixture-1.0.data/purelib/fixture/pure.py": b"PURE = 1\n",
                "record_fixture-1.0.data/scripts/plain": b"#!/bin/sh\nexit 0\n",
                "record_fixture-1.0.data/scripts/python-script": (
                    b"#!/usr/bin/env python3\nprint('fixture')\n"
                ),
                "record_fixture-1.0.data/data/share/snapshot.dist-info/INSTALLER": b"snapshot\n",
                "record_fixture-1.0.dist-info/entry_points.txt": (
                    b"[console_scripts]\nfixture-cli = fixture:main\n"
                ),
                "record_fixture-1.0.dist-info/INSTALLER": b"wheel-installer\n",
                "record_fixture-1.0.dist-info/REQUESTED": b"wheel-requested\n",
            },
        )
        record_out = root / "record"
        record_site_packages = _site_packages(record_out)
        unpack_module = _load_unpack(unpack)
        original_sha256 = unpack_module._sha256
        hashed_names = set()

        def recording_sha256(path: Path) -> str:
            hashed_names.add(path.name)
            return original_sha256(path)

        setattr(unpack_module, "_sha256", recording_sha256)
        unpack_module.install_wheel(
            f"{sys.version_info.major}.{sys.version_info.minor}",
            record_out,
            record_wheel,
            (),
        )
        assert not {"__init__.py", "collision.py", "pure.py", "plain"} & hashed_names
        assert {"python-script", "fixture-cli", "INSTALLER", "REQUESTED"} <= hashed_names
        assert (record_site_packages / "fixture" / "collision.py").read_bytes() == b"VALUE = 2\n"
        assert (
            record_site_packages / "record_fixture-1.0.dist-info" / "INSTALLER"
        ).read_bytes() == b"rules_py"
        assert (
            record_site_packages / "record_fixture-1.0.dist-info" / "REQUESTED"
        ).read_bytes() == b""
        assert any(
            relative.endswith("snapshot.dist-info/INSTALLER")
            for relative, _, _ in _record_rows(record_site_packages)
        )
        _assert_record_matches_installed_files(record_site_packages)

        for name, digest in [
            ("empty-sha", "sha256="),
            ("invalid-sha", "sha256=not-a-digest"),
            ("noncanonical-sha", "sha256=" + "A" * 42 + "B"),
        ]:
            fallback_wheel = root / f"{name}-1.0-py3-none-any.whl"
            _write_wheel(
                fallback_wheel,
                name,
                {"fixture/__init__.py": b"VALUE = 1\n"},
                {"fixture/__init__.py": (digest, str(len(b"VALUE = 1\n")))},
            )
            fallback_out = root / name
            hashed_names.clear()
            unpack_module.install_wheel(
                f"{sys.version_info.major}.{sys.version_info.minor}",
                fallback_out,
                fallback_wheel,
                (),
            )
            fallback_site_packages = _site_packages(fallback_out)
            assert "__init__.py" in hashed_names, name
            _assert_record_matches_installed_files(fallback_site_packages)

        duplicate_wheel = root / "duplicate-1.0-py3-none-any.whl"
        stale_digest = urlsafe_b64encode(hashlib.sha256(b"stale").digest()).decode().rstrip("=")
        _write_wheel(
            duplicate_wheel,
            "duplicate",
            {"fixture/__init__.py": b"VALUE = 1\n"},
            {"fixture/__init__.py": (f"sha256={stale_digest}", str(len(b"VALUE = 1\n")))},
            (("fixture/__init__.py", "", ""),),
        )
        duplicate_out = root / "duplicate"
        hashed_names.clear()
        unpack_module.install_wheel(
            f"{sys.version_info.major}.{sys.version_info.minor}",
            duplicate_out,
            duplicate_wheel,
            (),
        )
        duplicate_site_packages = _site_packages(duplicate_out)
        assert "__init__.py" in hashed_names
        _assert_record_matches_installed_files(duplicate_site_packages)

        duplicate_member_wheel = root / "duplicate_member-1.0-py3-none-any.whl"
        _write_wheel(
            duplicate_member_wheel,
            "duplicate_member",
            {"fixture/member.py": b"VALUE = 1\n"},
        )
        with zipfile.ZipFile(duplicate_member_wheel, "a") as archive:
            _write_member(archive, "fixture/member.py", b"VALUE = 2\n")
        duplicate_member_out = root / "duplicate_member"
        hashed_names.clear()
        unpack_module.install_wheel(
            f"{sys.version_info.major}.{sys.version_info.minor}",
            duplicate_member_out,
            duplicate_member_wheel,
            (),
        )
        duplicate_member_site_packages = _site_packages(duplicate_member_out)
        assert (duplicate_member_site_packages / "fixture" / "member.py").read_bytes() == (
            b"VALUE = 2\n"
        )
        assert "member.py" in hashed_names
        _assert_record_matches_installed_files(duplicate_member_site_packages)

        # A wheel that compiles cleanly installs successfully (exit 0) and
        # produces bytecode.
        good_wheel = root / "fixture-1.0-py3-none-any.whl"
        _build_wheel(good_wheel, legacy_syntax=False)
        good_out = root / "good"
        hashed_names.clear()
        original_argv = sys.argv
        sys.argv = [
            str(unpack),
            "--into",
            str(good_out),
            "--wheel",
            str(good_wheel),
            "--python-version",
            f"{sys.version_info.major}.{sys.version_info.minor}",
            "--compile-pyc",
            sys.executable,
        ]
        try:
            unpack_module.main()
        finally:
            sys.argv = original_argv
        # Wheels without scripts must not create an empty bin/ directory.
        assert not (good_out / "bin").exists()
        site_packages = (
            good_out
            / "lib"
            / f"python{sys.version_info.major}.{sys.version_info.minor}"
            / "site-packages"
        )
        assert next((site_packages / "fixture" / "__pycache__").glob("*.pyc"))
        supplied_cache = (
            site_packages
            / "fixture"
            / "__pycache__"
            / f"mod.{sys.implementation.cache_tag}.pyc"
        )
        assert supplied_cache.read_bytes() != b"outdated bytecode\n"
        assert hashed_names == {"INSTALLER", "REQUESTED"}
        _assert_record_matches_installed_files(site_packages)
        recorded = {relative for relative, _, _ in _record_rows(site_packages)}
        assert supplied_cache.relative_to(site_packages).as_posix() not in recorded
        assert Path(
            importlib.util.cache_from_source(str(site_packages / "fixture" / "__init__.py"))
        ).relative_to(site_packages).as_posix() not in recorded

        # Members larger than the streaming copy buffer round-trip byte-for-byte.
        large_payload = b"rules_py" * (256 * 1024 + 1)
        assert len(large_payload) > 1024 * 1024
        large_wheel = root / "large_fixture-1.0-py3-none-any.whl"
        _write_wheel(large_wheel, "large_fixture", {"fixture/big.bin": large_payload})
        large_out = root / "large"
        large = _run_unpack(unpack, large_wheel, large_out, Path(sys.executable))
        assert large.returncode == 0, large.stderr
        installed_large = (
            large_out
            / "lib"
            / f"python{sys.version_info.major}.{sys.version_info.minor}"
            / "site-packages"
            / "fixture"
            / "big.bin"
        )
        assert installed_large.read_bytes() == large_payload

        # A .data/scripts member with a Python shebang is rewritten to the
        # relocatable launcher and marked executable.
        script_wheel = root / "script_fixture-1.0-py3-none-any.whl"
        _write_wheel(
            script_wheel,
            "script_fixture",
            {"script_fixture-1.0.data/scripts/tool": b"#!/usr/bin/python\nprint('hi')\n"},
        )
        script_out = root / "script"
        script = _run_unpack(unpack, script_wheel, script_out, Path(sys.executable))
        assert script.returncode == 0, script.stderr
        installed_script = script_out / "bin" / "tool"
        assert installed_script.read_bytes() == (
            "#!/bin/sh\n"
            "'''exec' \"$(dirname -- \"$(realpath -- \"$0\")\")\"/'python3' \"$0\" \"$@\"\n"
            "' '''\n"
            "print('hi')\n"
        ).encode()
        assert installed_script.stat().st_mode & 0o111

        # #1394: a backend may escape the `.dist-info` name differently from the
        # filename. `.data` carries the stem the ARCHIVE shipped, so routing it
        # off the filename would leave every `.data` member unrouted — the
        # prefix file missing and the purelib file installed under a literal
        # `<stem>.data/` top-level.
        mismatch_wheel = root / "MixedCase-1.0-py3-none-any.whl"
        _write_wheel(
            mismatch_wheel,
            "mixedcase",
            {
                "MixedCase/__init__.py": b"VALUE = 1\n",
                "mixedcase-1.0.data/purelib/MixedCase/pure.py": b"PURE = 1\n",
                "mixedcase-1.0.data/scripts/tool": b"#!/bin/sh\nexit 0\n",
                "mixedcase-1.0.data/data/share/asset.txt": b"asset\n",
            },
        )
        mismatch_out = root / "mismatch"
        mismatch = _run_unpack(
            unpack,
            mismatch_wheel,
            mismatch_out,
            Path(sys.executable),
        )
        assert mismatch.returncode == 0, mismatch.stdout + mismatch.stderr
        mismatch_site_packages = _site_packages(mismatch_out)
        assert (mismatch_site_packages / "MixedCase" / "__init__.py").is_file()
        assert (mismatch_site_packages / "MixedCase" / "pure.py").read_bytes() == b"PURE = 1\n"
        assert (mismatch_out / "bin" / "tool").is_file()
        assert (mismatch_out / "share" / "asset.txt").read_bytes() == b"asset\n"
        # No `.data` member survives as a site-packages top-level.
        assert not list(mismatch_site_packages.glob("*.data")), sorted(
            p.name for p in mismatch_site_packages.iterdir()
        )
        _assert_record_matches_installed_files(mismatch_site_packages)

        filtered_bytecode_out = root / "filtered-bytecode"
        filtered_bytecode = _run_unpack(
            unpack,
            good_wheel,
            filtered_bytecode_out,
            Path(sys.executable),
            ("--exclude-glob", "fixture/__pycache__/mod.*.pyc",),
        )
        assert filtered_bytecode.returncode == 0, (
            filtered_bytecode.stdout + filtered_bytecode.stderr
        )
        filtered_bytecode_cache = (
            filtered_bytecode_out
            / site_packages.relative_to(good_out)
            / "fixture"
            / "__pycache__"
        )
        assert next(filtered_bytecode_cache.glob("__init__.*.pyc"))
        assert not list(filtered_bytecode_cache.glob("mod.*.pyc"))
        no_record_wheel = root / "no_record-1.0-py3-none-any.whl"
        with zipfile.ZipFile(no_record_wheel, "w") as archive:
            _write_member(archive, "fixture/__init__.py", b"VALUE = 1\n")
            _write_member(archive, "no_record-1.0.dist-info/METADATA", b"Name: no-record\n")
        no_record_out = root / "no-record"
        no_record = _run_unpack(
            unpack,
            no_record_wheel,
            no_record_out,
            Path(sys.executable),
        )
        assert no_record.returncode == 0, no_record.stdout + no_record.stderr
        assert (no_record_out / site_packages.relative_to(good_out) / "fixture" / "__init__.py").is_file()

        corrupt_wheel = root / "corrupt-1.0-py3-none-any.whl"
        corrupt_member = "corrupt-1.0.data/purelib/fixture/tests/corrupt.py"
        _write_wheel(
            corrupt_wheel,
            "corrupt",
            {
                "fixture/__init__.py": b"VALUE = 1\n",
                corrupt_member: b"raise AssertionError()\n",
            },
        )
        _corrupt_member(corrupt_wheel, corrupt_member)
        with zipfile.ZipFile(corrupt_wheel) as archive:
            assert archive.testzip() == corrupt_member
        corrupt_out = root / "corrupt"
        skipped = _run_unpack(
            unpack,
            corrupt_wheel,
            corrupt_out,
            Path(sys.executable),
            ("--exclude-glob", "fixture/**/tests/**",),
        )
        assert skipped.returncode == 0, skipped.stdout + skipped.stderr
        assert not (
            corrupt_out
            / site_packages.relative_to(good_out)
            / "fixture"
            / "tests"
        ).exists()
        for case, member in [
            ("roottraversal", "../../../../escaped.py"),
            ("rootabsolute", str(root / "escaped.py")),
            ("rootdrive", "C:/escaped.py"),
            ("rootnesteddrive", "fixture/D:/escaped.py"),
            ("rootunc", "//server/share/escaped.py"),
            ("rootbackslash", "fixture\\escaped.py"),
            ("roottrailing", "fixture/.. /escaped.py"),
            ("rootdotdir", "dotdir./escaped.py"),
            ("rootreserved", "fixture/NuL .txt/escaped.py"),
            ("rootconin", "fixture/cOnIn$.txt/escaped.py"),
            ("datatraversal", "datatraversal-1.0.data/data/../escaped.py"),
            ("dataabsolute", "dataabsolute-1.0.data/data//escaped.py"),
            ("datadrive", "datadrive-1.0.data/data/C:/escaped.py"),
            ("datanesteddrive", "datanesteddrive-1.0.data/data/fixture/D:/escaped.py"),
            ("dataunc", "dataunc-1.0.data/data///server/share/escaped.py"),
            ("databackslash", "databackslash-1.0.data/data/fixture\\escaped.py"),
            ("datatrailing", "datatrailing-1.0.data/data/.. ./escaped.py"),
            ("datareserved", "datareserved-1.0.data/data/fixture/lPt9.log/escaped.py"),
            ("dataconout", "dataconout-1.0.data/data/fixture/ConOut$.log/escaped.py"),
        ]:
            traversal_wheel = root / f"{case}-1.0-py3-none-any.whl"
            _write_wheel(traversal_wheel, case, {member: b"escaped\n"})
            rejected = _run_unpack(
                unpack,
                traversal_wheel,
                root / f"{case}-out",
                Path(sys.executable),
            )
            assert rejected.returncode != 0, "{} was accepted\n{}{}".format(
                case,
                rejected.stdout,
                rejected.stderr,
            )
            assert "Invalid wheel member path" in rejected.stderr

        # #1420: pyarrow 14-17 wheels ship a directory entry named `pyarrow./`.
        # Directory entries are never extracted, so names that would be invalid
        # as file paths are skipped rather than rejected.
        dot_dir_wheel = root / "dot_dir-1.0-py3-none-any.whl"
        _write_wheel(
            dot_dir_wheel,
            "dot_dir",
            {"fixture/__init__.py": b"VALUE = 1\n"},
        )
        with zipfile.ZipFile(dot_dir_wheel, "a") as archive:
            for name in ("dotdir./", "../escaped_dir/"):
                info = zipfile.ZipInfo(name)
                info.external_attr = (0o755 << 16) | 0x10
                archive.writestr(info, b"")
        dot_dir_out = root / "dot-dir"
        dot_dir = _run_unpack(unpack, dot_dir_wheel, dot_dir_out, Path(sys.executable))
        assert dot_dir.returncode == 0, dot_dir.stdout + dot_dir.stderr
        dot_dir_site_packages = _site_packages(dot_dir_out)
        assert (dot_dir_site_packages / "fixture" / "__init__.py").is_file()
        assert not (dot_dir_site_packages / "dotdir.").exists()
        assert not (root / "escaped_dir").exists()

        excluded_invalid_wheel = root / "excluded_invalid-1.0-py3-none-any.whl"
        _write_wheel(
            excluded_invalid_wheel,
            "excluded_invalid",
            {"../../../../escaped.py": b"escaped\n"},
        )
        excluded_invalid = _run_unpack(
            unpack,
            excluded_invalid_wheel,
            root / "excluded-invalid-out",
            Path(sys.executable),
            ("--exclude-glob", "**",),
        )
        assert excluded_invalid.returncode != 0, (
            excluded_invalid.stdout + excluded_invalid.stderr
        )
        assert "Invalid wheel member path" in excluded_invalid.stderr

        site_packages_relative = (
            f"lib/python{sys.version_info.major}.{sys.version_info.minor}/site-packages"
        )
        content_patch = root / "content.patch"
        content_patch.write_text(
            f"""\
--- a/fixture/__init__.py
+++ b/fixture/__init__.py
@@ -1 +1 @@
-VALUE = 1
+VALUE = 2
--- /dev/null
+++ b/fixture-1.0.dist-info/__init__.py
@@ -0,0 +1 @@
+# Metadata directories are not import packages.
--- /dev/null
+++ b/fixture/added.py
@@ -0,0 +1 @@
+VALUE = 3
--- /dev/null
+++ b/fixture/__pycache__/added.{sys.implementation.cache_tag}.pyc
@@ -0,0 +1 @@
+outdated bytecode
"""
        )
        content_out = root / "content-edit"
        content_edit = _run_unpack(
            unpack,
            good_wheel,
            content_out,
            Path(sys.executable),
            (
                "--patch",
                str(content_patch),
                "--patch-strip",
                "1",
                "--preserve-path",
                "fixture",
                "--preserve-path",
                "fixture/__init__.py",
                "--preserve-path",
                "fixture-1.0.dist-info",
            ),
        )
        assert content_edit.returncode == 0, content_edit.stdout + content_edit.stderr
        content_site_packages = content_out / site_packages_relative
        assert (content_site_packages / "fixture" / "__init__.py").read_text() == (
            "VALUE = 2\n"
        )
        assert (
            content_site_packages / "fixture-1.0.dist-info" / "__init__.py"
        ).is_file()
        for cache in (
            content_site_packages
            / "fixture"
            / "__pycache__"
            / f"mod.{sys.implementation.cache_tag}.pyc",
            content_site_packages
            / "fixture"
            / "__pycache__"
            / f"added.{sys.implementation.cache_tag}.pyc",
        ):
            assert cache.read_bytes() != b"outdated bytecode\n"
        _assert_record_matches_installed_files(content_site_packages)
        content_recorded = {
            relative for relative, _, _ in _record_rows(content_site_packages)
        }
        assert "../../../share/supplied.pyc" in content_recorded
        # Bytecode a patch adds is dropped with the wheel's own.
        assert not any(
            relative.startswith("fixture/__pycache__/")
            for relative in content_recorded
        )

        namespace_wheel = root / "namespace_fixture-1.0-py3-none-any.whl"
        _write_wheel(
            namespace_wheel,
            "namespace_fixture",
            {"fixture_ns/mod.py": b"VALUE = 1\n"},
        )
        add_init_patch = root / "add-init.patch"
        add_init_patch.write_text(
            f"""\
--- /dev/null
+++ b/fixture_ns/__init__.py
@@ -0,0 +1 @@
+VALUE = 1
"""
        )
        reclassified = _run_unpack(
            unpack,
            namespace_wheel,
            root / "reclassified-layout",
            Path(sys.executable),
            (
                "--patch",
                str(add_init_patch),
                "--patch-strip",
                "1",
                "--preserve-path",
                "fixture_ns",
            ),
        )
        assert reclassified.returncode != 0, reclassified.stdout + reclassified.stderr
        assert "changed observed package classification: fixture_ns" in reclassified.stderr

        native_wheel = root / "native_fixture-1.0-py3-none-any.whl"
        _write_wheel(
            native_wheel,
            "native_fixture",
            {
                "fixture/__init__.py": b"VALUE = 1\n",
                "fixture/native_extension.so": b"native",
            },
        )
        excluded_native = root / "excluded_native.patch"
        excluded_native.write_text(
            _diff("fixture/tests/native_extension.so", None, b"native")
        )
        accepted = _run_unpack(
            unpack,
            good_wheel,
            root / "excluded-native",
            Path(sys.executable),
            (
                "--patch",
                str(excluded_native),
                "--preserve-path",
                "fixture",
                "--exclude-glob", "fixture/**/tests/**",
            ),
        )
        assert accepted.returncode == 0, accepted.stdout + accepted.stderr
        excluded_init = root / "excluded_init.patch"
        excluded_init.write_text(_diff("fixture/__init__.py", b"VALUE = 1\n", None))
        accepted = _run_unpack(
            unpack,
            good_wheel,
            root / "excluded-init",
            Path(sys.executable),
            (
                "--patch",
                str(excluded_init),
                "--preserve-path",
                "fixture",
                "--exclude-glob", "fixture/__init__.py",
            ),
        )
        assert accepted.returncode == 0, accepted.stdout + accepted.stderr

        # Venv assembly projects the prefix tree per-file from analysis metadata
        # (issue #1366), so a patch escaping site-packages may not change its file
        # set. good_wheel ships share/supplied.pyc as its only data file. A patch
        # that REMOVES it is rejected: its projected symlink would dangle.
        remove_data_patch = root / "remove_data.patch"
        remove_data_patch.write_text(_diff("../../../share/supplied.pyc", b"uncompiled bytecode\n", None))
        removed_data = _run_unpack(
            unpack,
            good_wheel,
            root / "removed-data",
            Path(sys.executable),
            (
                "--patch",
                str(remove_data_patch),
            ),
        )
        assert removed_data.returncode != 0, removed_data.stdout + removed_data.stderr
        assert "outside site-packages" in removed_data.stderr
        assert "removed=['share/supplied.pyc']" in removed_data.stderr

        # A patch that ADDS a data file is likewise rejected: venv assembly
        # projects only the pre-patch set, so the new file would be missing from
        # sys.prefix. Fail loudly rather than silently omit it.
        add_data_patch = root / "add_data.patch"
        add_data_patch.write_text(_diff("../../../share/added.bin", None, b"native"))
        added_data = _run_unpack(
            unpack,
            good_wheel,
            root / "added-data",
            Path(sys.executable),
            (
                "--patch",
                str(add_data_patch),
            ),
        )
        assert added_data.returncode != 0, added_data.stdout + added_data.stderr
        assert "outside site-packages" in added_data.stderr
        assert "added=['share/added.bin']" in added_data.stderr

        # A patch that RENAMES a data file (unlink old + write new, two patch
        # files) is rejected on both halves: the old path dangles and the new one
        # is unprojected.
        rename_unlink_patch = root / "rename_unlink.patch"
        rename_unlink_patch.write_text(_diff("../../../share/supplied.pyc", b"uncompiled bytecode\n", None))
        rename_write_patch = root / "rename_write.patch"
        rename_write_patch.write_text(_diff("../../../share/renamed.pyc", None, b"native"))
        renamed_data = _run_unpack(
            unpack,
            good_wheel,
            root / "renamed-data",
            Path(sys.executable),
            (
                "--patch",
                str(rename_unlink_patch),
                "--patch",
                str(rename_write_patch),
            ),
        )
        assert renamed_data.returncode != 0, renamed_data.stdout + renamed_data.stderr
        assert "removed=['share/supplied.pyc']" in renamed_data.stderr
        assert "added=['share/renamed.pyc']" in renamed_data.stderr

        # Editing an existing data file's CONTENTS is accepted: the projected
        # symlink resolves through to the patched bytes, so only the path set is
        # guarded.
        edit_data_patch = root / "edit_data.patch"
        edit_data_patch.write_text(
            _diff("../../../share/supplied.pyc", b"uncompiled bytecode\n", b"patched contents\n")
        )
        edited_data_dir = root / "edited-data"
        edited_data = _run_unpack(
            unpack,
            good_wheel,
            edited_data_dir,
            Path(sys.executable),
            (
                "--patch",
                str(edit_data_patch),
            ),
        )
        assert edited_data.returncode == 0, edited_data.stdout + edited_data.stderr
        assert (
            edited_data_dir / "share" / "supplied.pyc"
        ).read_bytes() == b"patched contents\n"

        # Venv-owned roots (`bin/`, `lib/`, `pyvenv.cfg`) get no special treatment.
        owned_wheel = root / "owned-1.0-py3-none-any.whl"
        _write_wheel(
            owned_wheel,
            "owned",
            {
                "owned/__init__.py": b"VALUE = 1\n",
                "owned-1.0.data/data/bin/tool": b"#!/bin/sh\n",
                "owned-1.0.data/data/lib/libextra.so": b"native\n",
                "owned-1.0.data/data/pyvenv.cfg": b"home = /hijack\n",
                "owned-1.0.data/scripts/script": b"#!/bin/sh\n",
                "owned-1.0.data/headers/owned.h": b"/* header */\n",
                "owned-1.0.data/data/share/kept.txt": b"kept\n",
            },
        )
        remove_cfg_patch = root / "remove_cfg.patch"
        remove_cfg_patch.write_text(_diff("../../../pyvenv.cfg", b"home = /hijack\n", None))
        removed_cfg = _run_unpack(
            unpack,
            owned_wheel,
            root / "owned-removed-cfg",
            Path(sys.executable),
            (
                "--patch",
                str(remove_cfg_patch),
            ),
        )
        assert removed_cfg.returncode != 0, removed_cfg.stdout + removed_cfg.stderr
        assert "removed=['pyvenv.cfg']" in removed_cfg.stderr

        # exclude_glob prunes site-packages only, so the `.data/data/` prefix
        # tree survives exclusions that would otherwise match it. venv assembly
        # projects the unfiltered data set, so this must stay true.
        excluded_data_dir = root / "excluded-data"
        excluded_data = _run_unpack(
            unpack,
            good_wheel,
            excluded_data_dir,
            Path(sys.executable),
            ("--exclude-glob", "**/*.pyc",),
        )
        assert excluded_data.returncode == 0, excluded_data.stdout + excluded_data.stderr
        assert (excluded_data_dir / "share" / "supplied.pyc").is_file()

        functions = runpy.run_path(str(unpack.with_name("exclude_glob.py")))
        vectors = runpy.run_path(str(unpack.with_name("exclude_glob_test_vectors.bzl")))
        parse = functions["parse"]
        excluded = functions["excluded"]
        for path, glob, expected in vectors["EXCLUDE_GLOB_VECTORS"]:
            assert excluded(tuple(path.split("/")), [parse(glob)]) == expected, (path, glob)
        assert not excluded(("..", "..", "..", "bin", "demo"), [parse("**")])
        for path, glob, expected in vectors["RECORD_PATH_EXCLUDE_VECTORS"]:
            assert unpack_module._path_excluded(Path(path), [parse(glob)], True) == expected, (
                path,
                glob,
            )
        for path, expected in vectors["CACHE_SOURCE_VECTORS"]:
            source = unpack_module.cache_source_path(Path(path))
            assert source == (expected and Path(expected)), (path, source)

        filter_wheel = root / "demo-1.0-py3-none-any.whl"
        compiled_source = root / "compiled_source.py"
        compiled_source.write_text("VALUE = 1\n")
        compiled = root / "compiled.pyc"
        py_compile.compile(str(compiled_source), cfile=str(compiled), doraise=True)
        compiled_bytes = compiled.read_bytes()
        dotted_source = root / "test_api.v1.py"
        dotted_source.write_text("VALUE = 1\n")
        dotted = root / "test_api.v1.pyc"
        py_compile.compile(str(dotted_source), cfile=str(dotted), doraise=True)
        dotted_bytes = dotted.read_bytes()
        py_compile.compile(str(dotted_source), cfile=str(dotted), doraise=True, optimize=1)
        optimized_dotted_bytes = dotted.read_bytes()
        _write_wheel(
            filter_wheel,
            "demo",
            {
                "demo/__init__.py": b"VALUE = 1\n",
                "demo/keep.py": b"VALUE = 2\n",
                "demo/tests/test_root.py": b"raise AssertionError()\n",
                "demo/nested/tests/test_nested.py": b"raise AssertionError()\n",
                "demo/file_tests/test_one.py": b"raise AssertionError()\n",
                "demo/file_tests/test_legacy.py": b"raise AssertionError()\n",
                "demo/file_tests/__pycache__/test_one.cpython-311.pyc": b"shipped bytecode\n",
                "demo/file_tests/__pycache__/test_one.cpython-311.opt-1.pyc": b"optimized bytecode\n",
                "demo/file_tests/__pycache__/test_orphan.cpython-311.pyc": b"orphan bytecode\n",
                "demo/file_tests/test_legacy.pyc": b"legacy bytecode\n",
                "demo/__pycache__/keep.cpython-999.pyc": b"retained bytecode\n",
                "demo/keep.pyc": b"retained legacy bytecode\n",
                "demo/sdk-core/bin/tool": b"unused native payload\n",
                "pkg/retained.py": b"VALUE = 1\n",
                "pkg/test_api.v1.py": b"raise AssertionError()\n",
                "pkg/__pycache__/test_api.v1.cpython-311.pyc": dotted_bytes,
                "pkg/__pycache__/test_api.v1.cpython-311.opt-1.pyc": optimized_dotted_bytes,
                "pkg/__pycache__/test_api.v1.cpython-311.opt-é.pyc": optimized_dotted_bytes,
                "pkg/__pycache__/..pyc": dotted_bytes,
                "pkg/.pyc": dotted_bytes,
                "google/api/annotations.proto": b"syntax = 'proto3';\n",
                "google/api/annotations_pb2.py": b"VALUE = 1\n",
                "generated_backend/__init__.py": b"VALUE = 1\n",
                "native_backend/backend.so.1": b"native\n",
                "compiled_only.pyc": compiled_bytes,
                "compiled_package/__init__.pyc": compiled_bytes,
                "data_namespace/config.json": b"{}\n",
                "stub_only.pyi": b"VALUE: int\n",
                "demo-1.0.dist-info/helper.py": b"metadata helper\n",
                "demo-1.0.data/data/share/demo/retained.txt": b"installed data\n",
            },
        )
        filter_patch = root / "filter.patch"
        filter_patch.write_text(
            f"""\
--- a/demo/keep.py
+++ b/demo/keep.py
@@ -1 +1 @@
-VALUE = 2
+VALUE = 3
--- /dev/null
+++ b/demo/tests/from_patch.py
@@ -0,0 +1 @@
+raise AssertionError()
"""
        )
        filtered_out = root / "filtered"
        filtered = _run_unpack(
            unpack,
            filter_wheel,
            filtered_out,
            Path(sys.executable),
            (
                "--patch",
                str(filter_patch),
                "--patch-strip",
                "1",
                "--preserve-path",
                "demo",
                "--preserve-path",
                "demo-1.0.dist-info",
                "--exclude-glob", "demo/**/tests/**",
                "--exclude-glob", "demo/file_tests/test_*.py",
                "--exclude-glob", "demo/sdk-core",
                "--exclude-glob", "pkg/test_*.py",
                "--exclude-glob", "pkg/.py",
                "--exclude-glob", "pkg/..py",
                "--exclude-glob", "google/**/*.proto",
                "--exclude-glob", "demo-1.0.dist-info/helper.py",
            ),
        )
        assert filtered.returncode == 0, filtered.stdout + filtered.stderr
        filtered_site_packages = filtered_out / site_packages_relative
        assert (filtered_site_packages / "demo" / "keep.py").read_text() == "VALUE = 3\n"
        assert not (filtered_site_packages / "demo" / "tests").exists()
        assert not (filtered_site_packages / "demo" / "nested" / "tests").exists()
        assert not list((filtered_site_packages / "demo" / "file_tests").glob("test_*"))
        assert not (filtered_site_packages / "demo" / "file_tests" / "__pycache__").exists()
        assert not (filtered_site_packages / "demo" / "sdk-core").exists()
        assert not (filtered_site_packages / "pkg" / "test_api.v1.py").exists()
        assert not (filtered_site_packages / "pkg" / "__pycache__" / "test_api.v1.cpython-311.pyc").exists()
        assert not (filtered_site_packages / "pkg" / "__pycache__" / "test_api.v1.cpython-311.opt-1.pyc").exists()
        assert not (filtered_site_packages / "pkg" / "__pycache__" / "test_api.v1.cpython-311.opt-é.pyc").exists()
        assert not (filtered_site_packages / "pkg" / ".pyc").exists()
        # Kept by the exclusions, dropped as supplied bytecode.
        assert not (filtered_site_packages / "pkg" / "__pycache__" / "..pyc").exists()
        assert not (filtered_site_packages / "google" / "api" / "annotations.proto").exists()
        assert (filtered_site_packages / "google" / "api" / "annotations_pb2.py").is_file()
        assert next((filtered_site_packages / "demo" / "__pycache__").glob("keep.*.pyc"))
        assert not (filtered_site_packages / "demo" / "__pycache__" / "keep.cpython-999.pyc").exists()
        assert (filtered_site_packages / "demo" / "keep.pyc").is_file()
        assert not list(filtered_site_packages.rglob("test_*.pyc"))
        subprocess.run(
            [sys.executable, "-c", "import compiled_only, compiled_package"],
            check=True,
            env={"PYTHONPATH": str(filtered_site_packages)},
        )

        distribution, = importlib.metadata.distributions(path=[str(filtered_site_packages)])
        assert distribution.files is not None
        recorded = {str(path): path for path in distribution.files}
        assert "demo/keep.py" in recorded
        assert "../../../share/demo/retained.txt" in recorded
        assert "demo/tests/test_root.py" not in recorded
        assert "demo/tests/from_patch.py" not in recorded
        assert "demo/nested/tests/test_nested.py" not in recorded
        assert not any(path.startswith("demo/file_tests/") for path in recorded)
        assert "demo/sdk-core/bin/tool" not in recorded
        assert "pkg/retained.py" in recorded
        assert "pkg/test_api.v1.py" not in recorded
        assert "pkg/__pycache__/test_api.v1.cpython-311.pyc" not in recorded
        assert "pkg/__pycache__/test_api.v1.cpython-311.opt-1.pyc" not in recorded
        assert "pkg/__pycache__/test_api.v1.cpython-311.opt-é.pyc" not in recorded
        assert "pkg/.pyc" not in recorded
        assert "pkg/__pycache__/..pyc" not in recorded
        assert "google/api/annotations.proto" not in recorded
        assert "demo-1.0.dist-info/helper.py" not in recorded
        assert "demo/__pycache__/keep.cpython-999.pyc" not in recorded
        assert "demo/keep.pyc" in recorded
        assert not any(
            path.endswith(".pyc")
            and path not in (
                "demo/keep.pyc",
                "compiled_only.pyc",
                "compiled_package/__init__.pyc",
            )
            for path in recorded
        )
        for name, path in recorded.items():
            installed = filtered_site_packages / name
            assert installed.is_file(), name
            if name.endswith(".dist-info/RECORD"):
                assert path.hash is None and path.size is None
                continue
            assert path.size == installed.stat().st_size
            assert path.hash is not None, name
            assert path.hash.mode == "sha256"
            digest = urlsafe_b64encode(hashlib.sha256(installed.read_bytes()).digest())
            assert path.hash.value == digest.decode().rstrip("=")

        for invalid in ["", "/demo", "demo/", "demo//tests", "../demo", "demo\\tests", "demo/**x", "demo/?.py"]:
            rejected = _run_unpack(
                unpack,
                filter_wheel,
                root / "invalid",
                Path(sys.executable),
                ("--exclude-glob", invalid),
            )
            assert rejected.returncode != 0, invalid
            assert "invalid wheel exclude glob" in rejected.stderr
        for glob, removed in [
            ("demo/**", "demo"),
            ("generated_backend/**", "generated_backend"),
            ("native_backend/**", "native_backend"),
            ("google/**", "google"),
            ("compiled_only.pyc", "compiled_only.pyc"),
            ("compiled_package/**", "compiled_package"),
            ("data_namespace/**", "data_namespace"),
            ("stub_only.pyi", "stub_only.pyi"),
        ]:
            rejected = _run_unpack(
                unpack,
                filter_wheel,
                root / removed,
                Path(sys.executable),
                ("--exclude-glob", glob),
            )
            assert rejected.returncode != 0, glob
            assert f"wheel exclusions removed top-level import roots: {removed}" in rejected.stderr

        for glob in ["demo-1.0.dist-info/RECORD", "demo-1.0.dist-info/**"]:
            rejected = _run_unpack(
                unpack,
                filter_wheel,
                root / "removed-record",
                Path(sys.executable),
                ("--exclude-glob", glob),
            )
            assert rejected.returncode != 0, glob
            assert "expected exactly one installed RECORD, found 0" in rejected.stderr

        removed_metadata = _run_unpack(
            unpack,
            filter_wheel,
            root / "removed-metadata",
            Path(sys.executable),
            ("--exclude-glob", "demo-1.0.dist-info/METADATA",),
        )
        assert removed_metadata.returncode != 0, removed_metadata.stderr
        assert "wheel exclusions removed installed METADATA" in removed_metadata.stderr

        module = b"def f():\n    return 1\n"
        init = b"VALUE = 1\n"
        remove_module = _diff("fixture/mod.py", module, None)
        for name, wheel, patch, preserved_path, expected_error in [
            (
                "removed-file",
                good_wheel,
                remove_module,
                "fixture/mod.py",
                "changed observed wheel file: fixture/mod.py",
            ),
            (
                "file-to-directory",
                good_wheel,
                remove_module + _diff("fixture/mod.py/inner.py", None, init),
                "fixture/mod.py",
                "changed observed wheel file: fixture/mod.py",
            ),
            (
                "regular-to-namespace",
                good_wheel,
                _diff("fixture/__init__.py", init, None),
                "fixture",
                "changed observed package classification: fixture",
            ),
            (
                "directory-to-file",
                good_wheel,
                remove_module
                + _diff("fixture/__init__.py", init, None)
                + _diff("fixture", None, init),
                "fixture",
                "changed observed wheel directory: fixture",
            ),
            (
                "added-native",
                good_wheel,
                _diff("fixture/native_extension.so", None, b"native"),
                "fixture",
                "changed observed native files: fixture",
            ),
            (
                "removed-native",
                native_wheel,
                _diff("fixture/native_extension.so", b"native", None),
                "fixture",
                "changed observed native files: fixture",
            ),
            (
                "added-nested-native",
                native_wheel,
                _diff("fixture/nested/new_extension.so", None, b"native"),
                "fixture",
                "changed observed native files: fixture",
            ),
            (
                "mismatched-context",
                good_wheel,
                _diff("fixture/__init__.py", b"VALUE = 9\n", b"VALUE = 2\n"),
                "fixture",
                "does not match",
            ),
            (
                "escaping-path",
                good_wheel,
                _diff("../../../../escaped.py", None, init),
                "fixture",
                "unusable path",
            ),
            (
                "quoted-path",
                good_wheel,
                '--- /dev/null\n+++ "b/fixture/\\303\\246.py"\n@@ -0,0 +1 @@\n+VALUE = 1\n',
                "fixture",
                "patch quotes a path",
            ),
            (
                "rename",
                good_wheel,
                "diff --git a/fixture/mod.py b/fixture/new.py\nrename from fixture/mod.py\nrename to fixture/new.py\n",
                "fixture",
                "only text diffs are supported",
            ),
        ]:
            mutation = root / f"{name}.patch"
            mutation.write_text(patch)
            rejected = _run_unpack(
                unpack,
                wheel,
                root / name,
                Path(sys.executable),
                (
                    "--patch",
                    str(mutation),
                    "--preserve-path",
                    preserved_path,
                ),
            )
            assert rejected.returncode != 0, rejected.stdout + rejected.stderr
            assert expected_error in rejected.stderr, rejected.stderr

        find_hunk = _load_unpack(unpack)._find_hunk
        repeated = [b"a\n", b"b\n", b"a\n", b"b\n", b"a\n"]
        for expected, floor, position in [
            (2, 0, 2),
            (1, 0, 0),  # Both neighbours match: the earlier one wins.
            (3, 3, 4),
            (19, 0, 4),  # The header names a line past the end of the file.
            (-19, 0, 0),
            (19, 5, None),
        ]:
            assert find_hunk(repeated, [b"a\n"], expected, floor) == position, (expected, floor)
        assert find_hunk(repeated, [b"c\n"], 19, 0) is None
        assert find_hunk([b"a\n"], [b"a\n", b"b\n"], 19, 0) is None

        lines_wheel = root / "lines_fixture-1.0-py3-none-any.whl"
        _write_wheel(
            lines_wheel,
            "lines_fixture",
            {
                "lines/moved.py": b"# one\n# two\nVALUE = 1\n",
                "lines/crlf.py": b"VALUE = 1\r\nKEPT = 1\r\n",
            },
        )
        lines_patch = root / "lines.patch"
        lines_patch.write_bytes(
            (
                _diff("lines/moved.py", b"VALUE = 1\n", b"VALUE = 2\n")
                + _diff("lines/crlf.py", b"VALUE = 1\r\nKEPT = 1\r\n", b"VALUE = 2\r\nKEPT = 1\r\n")
            ).encode()
        )
        lines_out = root / "lines"
        applied = _run_unpack(
            unpack,
            lines_wheel,
            lines_out,
            Path(sys.executable),
            ("--patch", str(lines_patch)),
        )
        assert applied.returncode == 0, applied.stderr
        lines_package = _site_packages(lines_out) / "lines"
        assert (lines_package / "moved.py").read_bytes() == b"# one\n# two\nVALUE = 2\n"
        assert (lines_package / "crlf.py").read_bytes() == b"VALUE = 2\r\nKEPT = 1\r\n"
        assert not list(lines_package.glob("*.orig"))

        # The same patch as Git on Windows checks it out with core.autocrlf.
        crlf_patch = root / "crlf.patch"
        crlf_patch.write_bytes(
            _diff("lines/moved.py", b"VALUE = 1\n", b"VALUE = 2\n").encode().replace(b"\n", b"\r\n")
        )
        crlf_out = root / "crlf"
        applied = _run_unpack(
            unpack,
            lines_wheel,
            crlf_out,
            Path(sys.executable),
            ("--patch", str(crlf_patch)),
        )
        assert applied.returncode == 0, applied.stderr
        assert (_site_packages(crlf_out) / "lines" / "moved.py").read_bytes() == b"# one\n# two\nVALUE = 2\n"

        # Forms of git and diff that name an empty or deleted file differently.
        headers_wheel = root / "headers_fixture-1.0-py3-none-any.whl"
        _write_wheel(
            headers_wheel,
            "headers_fixture",
            {
                "headers/__init__.py": b"",
                "headers/empty.py": b"",
                "headers/dated.py": b"VALUE = 1\n",
                "headers/old/only.py": b"VALUE = 1\n",
            },
        )
        headers_patch = root / "headers.patch"
        headers_patch.write_text(
            """\
diff --git a/headers/added.py b/headers/added.py
new file mode 100644
index 0000000..e69de29
diff --git a/headers/empty.py b/headers/empty.py
deleted file mode 100644
index e69de29..0000000
diff --git a/headers/old/only.py b/headers/old/only.py
deleted file mode 100644
index 1234567..0000000
--- a/headers/old/only.py
+++ /dev/null
@@ -1 +0,0 @@
-VALUE = 1
diff -ruN a/headers/dated.py b/headers/dated.py
--- a/headers/dated.py\t2026-01-01 00:00:00.000000000 +0000
+++ b/headers/dated.py\t1970-01-01 01:00:00.000000000 +0100
@@ -1 +0,0 @@
-VALUE = 1
"""
        )
        headers_out = root / "headers"
        applied = _run_unpack(
            unpack,
            headers_wheel,
            headers_out,
            Path(sys.executable),
            ("--patch", str(headers_patch)),
        )
        assert applied.returncode == 0, applied.stderr
        headers_package = _site_packages(headers_out) / "headers"
        assert sorted(path.name for path in headers_package.glob("*") if path.name != "__pycache__") == [
            "__init__.py",
            "added.py",
        ]
        assert (headers_package / "added.py").read_bytes() == b""

        # Wheels may retain source for older interpreters. Compatible modules
        # still compile, while the incompatible file remains diagnostic.
        legacy_wheel = root / "legacy-1.0-py3-none-any.whl"
        _build_wheel(legacy_wheel, legacy_syntax=True)
        legacy_out = root / "legacy"
        legacy = _run_unpack(
            unpack,
            legacy_wheel,
            legacy_out,
            Path(sys.executable),
        )
        assert legacy.returncode == 0, legacy.stderr
        legacy_site_packages = (
            legacy_out
            / "lib"
            / f"python{sys.version_info.major}.{sys.version_info.minor}"
            / "site-packages"
        )
        assert next(
            (legacy_site_packages / "fixture" / "__pycache__").glob("__init__*.pyc")
        )
        assert "SyntaxError" in legacy.stdout + legacy.stderr
        # Nothing rebuilds the rejected file, so its bytecode stays gone.
        legacy_cache = (
            legacy_site_packages
            / "fixture"
            / "__pycache__"
            / f"mod.{sys.implementation.cache_tag}.pyc"
        )
        assert not legacy_cache.exists()
        assert legacy_cache.relative_to(legacy_site_packages).as_posix() not in {
            relative for relative, _, _ in _record_rows(legacy_site_packages)
        }
        _assert_record_matches_installed_files(legacy_site_packages)

        # Every supplied cache goes, whatever its tag or optimization level.
        supplied_wheel = root / "supplied-1.0-py3-none-any.whl"
        _write_wheel(
            supplied_wheel,
            "supplied",
            {
                "fixture/mod.py": b"VALUE = 1\n",
                f"fixture/__pycache__/mod.{sys.implementation.cache_tag}.pyc": (
                    b"outdated bytecode\n"
                ),
                f"fixture/__pycache__/mod.{sys.implementation.cache_tag}.opt-1.pyc": (
                    b"optimized bytecode\n"
                ),
                "fixture/__pycache__/mod.cpython-000.pyc": b"foreign bytecode\n",
                "fixture/sourceless.pyc": b"sourceless bytecode\n",
                # Neither is bytecode compileall can put back.
                "fixture/__pycache__/notes.txt": b"not bytecode\n",
                "supplied-1.0.data/data/share/app/__pycache__/index.json": b"{}\n",
            },
        )
        supplied_out = root / "supplied"
        supplied = _run_unpack(
            unpack, supplied_wheel, supplied_out, Path(sys.executable)
        )
        assert supplied.returncode == 0, supplied.stderr
        supplied_site_packages = _site_packages(supplied_out)
        supplied_caches = supplied_site_packages / "fixture" / "__pycache__"
        assert (supplied_site_packages / "fixture" / "sourceless.pyc").read_bytes() == (
            b"sourceless bytecode\n"
        )
        assert {path.name for path in supplied_caches.iterdir()} == {
            f"mod.{sys.implementation.cache_tag}.pyc",
            "notes.txt",
        }
        assert (
            supplied_out / "share" / "app" / "__pycache__" / "index.json"
        ).read_bytes() == b"{}\n"
        assert (
            supplied_caches / f"mod.{sys.implementation.cache_tag}.pyc"
        ).read_bytes() != b"outdated bytecode\n"
        _assert_record_matches_installed_files(supplied_site_packages)

        # An unpatched, uncompiled install keeps the wheel intact.
        untouched_out = root / "untouched"
        untouched = _run_unpack(
            unpack,
            supplied_wheel,
            untouched_out,
            Path(sys.executable),
            compile_pyc=False,
        )
        assert untouched.returncode == 0, untouched.stderr
        untouched_site_packages = _site_packages(untouched_out)
        untouched_caches = untouched_site_packages / "fixture" / "__pycache__"
        assert {path.name for path in untouched_caches.iterdir()} == {
            f"mod.{sys.implementation.cache_tag}.pyc",
            f"mod.{sys.implementation.cache_tag}.opt-1.pyc",
            "mod.cpython-000.pyc",
            "notes.txt",
        }
        assert (
            untouched_caches / f"mod.{sys.implementation.cache_tag}.pyc"
        ).read_bytes() == b"outdated bytecode\n"
        _assert_record_matches_installed_files(untouched_site_packages)
        assert f"fixture/__pycache__/mod.{sys.implementation.cache_tag}.pyc" in {
            relative for relative, _, _ in _record_rows(untouched_site_packages)
        }

        false = shutil.which("false")
        assert false is not None, "test host has no false executable"
        failed = _run_unpack(
            unpack,
            good_wheel,
            root / "failed-interpreter",
            Path(false),
        )
        assert failed.returncode != 0, "expected child interpreter failure"
        assert "CalledProcessError" in failed.stderr

        entry_point_wheel = root / "entry_point-1.0-py3-none-any.whl"
        _write_wheel(
            entry_point_wheel,
            "entry_point",
            {
                "fixture/__init__.py": b"class Commands:\n"
                b"    @staticmethod\n"
                b"    def main():\n"
                b"        return 0\n",
                "entry_point-1.0.dist-info/entry_points.txt": (
                    b"[console_scripts]\n"
                    b"Fixture-Cli = fixture:Commands.main [extra]\n"
                    b"COM10 = fixture:Commands.main\n"
                    b"LPT0 = fixture:Commands.main\n"
                    b"NULled = fixture:Commands.main\n"
                ),
            },
        )

        entry_point_out = root / "entry-point"
        entry_point = _run_unpack(
            unpack,
            entry_point_wheel,
            entry_point_out,
            Path(sys.executable),
            ("--exclude-glob", "entry_point-1.0.dist-info/entry_points.txt",),
        )
        assert entry_point.returncode == 0, entry_point.stderr
        assert {entry.name for entry in (entry_point_out / "bin").iterdir()} == {
            "COM10",
            "Fixture-Cli",
            "LPT0",
            "NULled",
        }, "console-script name was not preserved"
        script = entry_point_out / "bin" / "Fixture-Cli"
        site_packages = (
            entry_point_out
            / "lib"
            / f"python{sys.version_info.major}.{sys.version_info.minor}"
            / "site-packages"
        )
        assert not (
            site_packages / "entry_point-1.0.dist-info" / "entry_points.txt"
        ).exists()
        subprocess.run(
            [sys.executable, str(script)],
            check=True,
            env={"PYTHONPATH": str(site_packages)},
        )

        for case, name in [
            ("traversal", "../../entry-point-escaped"),
            ("absolute", "/entry-point-escaped"),
            ("drive", "C:/entry-point-escaped"),
            ("nested-drive", "fixture/D:entry-point-escaped"),
            ("unc", "//server/share/entry-point-escaped"),
            ("backslash", "fixture\\entry-point-escaped"),
            ("nested", "fixture/entry-point-escaped"),
            ("trailing", "entry-point-escaped. "),
            ("reserved", "cOm¹.exe"),
        ]:
            distribution = "entry_point_{}".format(case)
            entry_point_wheel = root / f"{distribution}-1.0-py3-none-any.whl"
            _write_wheel(
                entry_point_wheel,
                distribution,
                {
                    "fixture/__init__.py": b"def main():\n    return 0\n",
                    f"{distribution}-1.0.dist-info/entry_points.txt": (
                        "[console_scripts]\n{} = fixture:main\n".format(name).encode()
                    ),
                },
            )
            rejected_entry_point = _run_unpack(
                unpack,
                entry_point_wheel,
                root / f"entry-point-{case}-out",
                Path(sys.executable),
            )
            assert rejected_entry_point.returncode != 0, (
                "{} was accepted\n{}{}".format(
                    case,
                    rejected_entry_point.stdout,
                    rejected_entry_point.stderr,
                )
            )
            assert "Invalid console script name" in rejected_entry_point.stderr

        # Bytecode must not depend on the output directory, which differs per
        # configuration (bazel-out/<cfg>/bin/...).
        relocatable_wheel = root / "relocatable-1.0-py3-none-any.whl"
        _write_wheel(relocatable_wheel, "relocatable", {"relocatable/__init__.py": b"VALUE = 1\n"})
        relocatable_pyc = f"relocatable/__pycache__/__init__.{sys.implementation.cache_tag}.pyc"
        relocatable_bytes = []
        for cfg in ("k8-fastbuild", "k8-opt"):
            relocatable_out = root / cfg / "bin" / "relocatable.install"
            relocated = _run_unpack(unpack, relocatable_wheel, relocatable_out, Path(sys.executable))
            assert relocated.returncode == 0, relocated.stdout + relocated.stderr
            relocatable_bytes.append((_site_packages(relocatable_out) / relocatable_pyc).read_bytes())
        assert relocatable_bytes[0] == relocatable_bytes[1], "pyc embeds the output directory"


if __name__ == "__main__":
    main()
