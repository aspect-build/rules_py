"""Verify runfiles root_symlinks and symlinks survive py_image_layer packaging."""

import argparse
import glob
import os
import subprocess
import tarfile
import tempfile


def _find_tar(paths: list[str], suffix: str) -> str:
    matches = [p for p in paths if p.endswith(suffix)]
    if len(matches) != 1:
        raise AssertionError("expected 1 archive ending in {!r}, found {}".format(suffix, sorted(matches)))
    return matches[0]


def _read_tar_members(path: str) -> list[tarfile.TarInfo]:
    with tarfile.open(path, "r:*") as archive:
        return archive.getmembers()


def _assert_file(archive: tarfile.TarFile, members: list[tarfile.TarInfo], name: str, expected: bytes) -> None:
    hits = [m for m in members if m.name == name]
    if len(hits) != 1:
        raise AssertionError("expected 1 entry for {!r}, found {}".format(name, len(hits)))
    member = hits[0]
    if not member.isfile():
        raise AssertionError("expected regular file at {!r}".format(name))
    if (member.mode & 0o777) != 0o755:
        raise AssertionError("expected mode 0755 at {!r}, got {:o}".format(name, member.mode & 0o777))
    handle = archive.extractfile(member)
    if handle is None:
        raise AssertionError("could not extract {!r}".format(name))
    actual = handle.read()
    if actual != expected:
        raise AssertionError("unexpected bytes at {!r}: {!r} != {!r}".format(name, actual, expected))


def _assert_symlink(members: list[tarfile.TarInfo], name: str, target: str) -> None:
    hits = [m for m in members if m.name == name]
    if len(hits) != 1:
        raise AssertionError("expected 1 symlink entry for {!r}, found {}".format(name, len(hits)))
    member = hits[0]
    if not member.issym():
        raise AssertionError("expected symlink at {!r}".format(name))
    if member.linkname != target:
        raise AssertionError("expected link target {!r} at {!r}, got {!r}".format(target, name, member.linkname))


def _assert_symlink_or_copy(
    archive: tarfile.TarFile,
    members: list[tarfile.TarInfo],
    name: str,
    target: str,
    expected: bytes,
) -> None:
    """Accept a link to `target`, or a file with its bytes.

    Remote executors may stage a `ctx.actions.symlink(target_file = ...)` output
    as a regular file, so the layer has no link left to preserve.
    """
    if any(m.name == name and m.isfile() for m in members):
        _assert_file(archive, members, name, expected)
    else:
        _assert_symlink(members, name, target)


def _check_single(paths: list[str]) -> None:
    default_tar = _find_tar(paths, "_default.tar")
    grouped_tar = _find_tar(paths, "_grouped.tar")
    with tarfile.open(default_tar, "r:*") as archive:
        members = archive.getmembers()
        _assert_file(archive, members, "./app.runfiles/rs_root/config.txt", b"from-root-symlink\n")
        _assert_file(archive, members, "./app.runfiles/_main/rs_sym/config.txt", b"from-workspace-symlink\n")
        _assert_file(archive, members, "./app.runfiles/rs_root_dir/a.txt", b"root-tree-a\n")
        _assert_file(archive, members, "./app.runfiles/rs_root_dir/nested/b.txt", b"root-tree-b\n")
        _assert_file(archive, members, "./app.runfiles/_main/rs_sym_dir/c.txt", b"sym-tree-c\n")
        _assert_file(archive, members, "./app.runfiles/rs_grouped/aliased.txt", b"grouped-payload\n")
        _assert_file(
            archive,
            members,
            "./app.runfiles/_main/py/tests/image-layer-runfiles-symlinks/dup.txt",
            b"canonical-payload\n",
        )
        _assert_symlink(members, "./app.runfiles/rs_root/unresolved.txt", "config.txt")
        _assert_symlink_or_copy(archive, members, "./app.runfiles/rs_root/linked.txt", "config.txt", b"from-root-symlink\n")

        grouped_canonical = "./app.runfiles/_main/py/tests/image-layer-runfiles-symlinks/grouped.txt"
        if any(m.name == grouped_canonical for m in members):
            raise AssertionError("canonical grouped entry leaked into default layer: {!r}".format(grouped_canonical))

        bash_rf = "./app.runfiles/bazel_tools/tools/bash/runfiles/runfiles.bash"
        if sum(1 for m in members if m.name == bash_rf) != 1:
            raise AssertionError("expected 1 entry for {!r} in default layer".format(bash_rf))

    grouped_members = _read_tar_members(grouped_tar)
    grouped_canonical = "./app.runfiles/_main/py/tests/image-layer-runfiles-symlinks/grouped.txt"
    if sum(1 for m in grouped_members if m.name == grouped_canonical) != 1:
        raise AssertionError("expected 1 entry for {!r} in grouped layer".format(grouped_canonical))

    with tempfile.TemporaryDirectory() as tmpdir:
        for archive_path in sorted(paths):
            with tarfile.open(archive_path, "r:*") as archive:
                archive.extractall(tmpdir)
        helper = os.path.join(
            tmpdir,
            "app.runfiles",
            "_main",
            "py",
            "tests",
            "image-layer-runfiles-symlinks",
            "helper",
        )
        env = {k: v for k, v in os.environ.items() if not k.startswith("RUNFILES")}
        env["RUNFILES_DIR"] = os.path.join(tmpdir, "app.runfiles")
        result = subprocess.run([helper], env=env, capture_output=True, text=True, check=False)
        if result.returncode != 0:
            raise AssertionError("helper failed ({}):\nstdout: {}\nstderr: {}".format(result.returncode, result.stdout, result.stderr))
        expected_out = "root=from-root-symlink\nsym=from-workspace-symlink\n"
        if result.stdout != expected_out:
            raise AssertionError("unexpected helper output: {!r} != {!r}".format(result.stdout, expected_out))


def _check_multi(paths: list[str]) -> None:
    default_tar = _find_tar(paths, "_default.tar")
    members = _read_tar_members(default_tar)
    for expected in (
        "./app.runfiles/rs_root/config.txt",
        "./app.runfiles/_main/rs_sym/config.txt",
        "./app.runfiles/rs_root_dir/a.txt",
        "./app.runfiles/_main/rs_sym_dir/c.txt",
        "./app.runfiles/bazel_tools/tools/bash/runfiles/runfiles.bash",
    ):
        count = sum(1 for m in members if m.name == expected)
        if count != 1:
            raise AssertionError("expected 1 entry for {!r} in multi-binary default layer, found {}".format(expected, count))


def _extract(paths: list[str], dest: str) -> None:
    """Apply every layer; `$(rootpaths)` does not keep the rule's order."""
    for path in paths:
        with tarfile.open(path, "r:*") as archive:
            for member in archive.getmembers():
                if ".." in member.name.split("/"):
                    raise AssertionError("layer path escapes its parent: {!r}".format(member.name))
            archive.extractall(dest)


def _assert_contents(root: str, expected: dict[str, str]) -> None:
    for name, content in expected.items():
        with open(os.path.join(root, name)) as fh:
            actual = fh.read().strip()
        if actual != content:
            raise AssertionError("unexpected bytes at {!r}: {!r} != {!r}".format(name, actual, content))


def _assert_tool_runs(runfiles: str) -> None:
    tool = os.path.join(runfiles, "_main/py/tests/image-layer-runfiles-symlinks/tool.sh")
    output = subprocess.check_output([tool], text=True)
    if output != "tool-ran\n":
        raise AssertionError("unexpected tool output: {!r}".format(output))


def _check_grouped_tool(paths: list[str]) -> None:
    """A grouped file that is also an entry passes validation and stays executable."""
    with tempfile.TemporaryDirectory() as tmpdir:
        _extract(paths, tmpdir)
        _assert_tool_runs(os.path.join(tmpdir, "app.runfiles"))


def _check_overlap(paths: list[str]) -> None:
    """Overlaps resolve as in Bazel's runfiles tree: root_symlinks, files, symlinks."""
    package = "_main/py/tests/image-layer-runfiles-symlinks/"
    with tempfile.TemporaryDirectory() as tmpdir:
        _extract(paths, tmpdir)
        runfiles = os.path.join(tmpdir, "app.runfiles")
        _assert_contents(
            runfiles,
            {
                package + "a_ordinary.txt": "ordinary",
                package + "dup.txt": "canonical-payload",
                package + "grouped.txt": "from-root-symlinks",
                "_main/overlap.txt": "from-root-symlinks",
                "aliases/link.txt": "linked-payload",
            },
        )
        if os.path.exists(os.path.join(runfiles, package + "overlap_app")):
            raise AssertionError("a symlinks entry replaced the launcher")
        if not glob.glob(os.path.join(runfiles, "*bazel_skylib*", "LICENSE")):
            raise AssertionError("external entry missing from the runfiles root")
        _assert_tool_runs(runfiles)


def _check_stripped(paths: list[str]) -> None:
    """An entry keeps its runfiles path when strip_prefix moves the file itself."""
    with tempfile.TemporaryDirectory() as tmpdir:
        _extract(paths, tmpdir)
        _assert_contents(
            tmpdir,
            {
                "app/lib.py": "X = 1",
                "app.runfiles/_main/py/tests/image-layer-runfiles-symlinks/lib.py": "X = 1",
            },
        )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", choices=["single", "multi", "grouped_tool", "overlap", "stripped"], required=True)
    parser.add_argument("archives", nargs="+")
    args = parser.parse_args()
    tar_paths = [p for p in args.archives if ".tar" in p and not p.endswith(".mtree")]
    if args.mode == "single":
        _check_single(tar_paths)
    elif args.mode == "grouped_tool":
        _check_grouped_tool(tar_paths)
    elif args.mode == "overlap":
        _check_overlap(tar_paths)
    elif args.mode == "stripped":
        _check_stripped(tar_paths)
    else:
        _check_multi(tar_paths)


if __name__ == "__main__":
    main()
