import os
import sys
import tarfile


def read_members(path: str) -> list[str]:
    with tarfile.open(path, "r:*") as tf:
        return tf.getnames()


def main() -> None:
    by_basename = {os.path.basename(p): read_members(p) for p in sys.argv[1:]}
    assert by_basename, "no layer tars passed"

    solo = [m for k, m in by_basename.items() if "_pip_layer_tar." in k]
    merged = [m for k, m in by_basename.items() if "merged_bc." in k]
    squashed = [m for k, m in by_basename.items() if "_squashed." in k]
    default = [m for k, m in by_basename.items() if "_default." in k]

    assert solo, f"missing solo pip tar in {sorted(by_basename)}"
    assert merged, f"missing merged pip tar in {sorted(by_basename)}"
    assert squashed, f"missing squashed pip tar in {sorted(by_basename)}"
    assert default, f"missing default source tar in {sorted(by_basename)}"

    solo_members = [x for ms in solo for x in ms]
    merged_members = [x for ms in merged for x in ms]
    squashed_members = [x for ms in squashed for x in ms]
    default_members = [x for ms in default for x in ms]

    # Solo layer contains only pkg_a (not its transitive dep pkg_d).
    assert any(x.endswith("pkg_a/__init__.py") for x in solo_members), solo_members
    assert not any("pkg_d" in x for x in solo_members), (
        f"transitive dep leaked into solo layer: {solo_members}"
    )

    # Multi-member merged layer contains both pkg_b and pkg_c.
    assert any(x.endswith("pkg_b/__init__.py") for x in merged_members), merged_members
    assert any(x.endswith("pkg_c/__init__.py") for x in merged_members), merged_members

    # Ungrouped transitive wheel lands in squashed packages layer.
    assert any(x.endswith("pkg_d/__init__.py") for x in squashed_members), (
        squashed_members
    )

    # Source layer contains main.py and non-label-actual dep, with zero wheel install trees.
    assert any(x.endswith("main.py") for x in default_members), default_members
    assert any(x.endswith("string_actual_dep_mod.py") for x in default_members), (
        default_members
    )
    leaked = [x for x in default_members if ".install/" in x]
    assert not leaked, f"wheel install trees leaked into default source layer: {leaked}"


if __name__ == "__main__":
    main()
