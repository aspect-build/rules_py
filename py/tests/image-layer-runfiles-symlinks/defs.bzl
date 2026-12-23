"""Fixtures for runfiles root_symlinks and symlinks in py_image_layer tests."""

def _runfiles_symlinks_fixture_impl(ctx):
    """Build regular files, a tree artifact, and a declared symlink mapped via runfiles."""
    root_file = ctx.actions.declare_file(ctx.label.name + "_root.txt")
    ctx.actions.write(root_file, "from-root-symlink\n")

    sym_file = ctx.actions.declare_file(ctx.label.name + "_sym.txt")
    ctx.actions.write(sym_file, "from-workspace-symlink\n")

    root_tree = ctx.actions.declare_directory(ctx.label.name + "_root_tree")
    sym_tree = ctx.actions.declare_directory(ctx.label.name + "_sym_tree")
    ctx.actions.run_shell(
        outputs = [root_tree, sym_tree],
        arguments = [root_tree.path, sym_tree.path],
        command = 'mkdir -p "$1/nested" "$2" && printf "root-tree-a\\n" > "$1/a.txt" && printf "root-tree-b\\n" > "$1/nested/b.txt" && printf "sym-tree-c\\n" > "$2/c.txt"',
    )

    linked_file = ctx.actions.declare_file(ctx.label.name + "_linked.txt")
    ctx.actions.symlink(output = linked_file, target_file = root_file)

    unresolved_link = ctx.actions.declare_symlink(ctx.label.name + "_unresolved.txt")
    ctx.actions.symlink(output = unresolved_link, target_path = "config.txt")

    root_symlinks = {
        "rs_root/config.txt": root_file,
        "rs_root_dir": root_tree,
        "rs_root/linked.txt": linked_file,
        "rs_root/unresolved.txt": unresolved_link,
    }
    symlinks = {
        "rs_sym/config.txt": sym_file,
        "rs_sym_dir": sym_tree,
    }
    direct_files = []
    if ctx.file.grouped_file != None:
        root_symlinks["rs_grouped/aliased.txt"] = ctx.file.grouped_file
        symlinks[ctx.file.grouped_file.short_path] = ctx.file.grouped_file
    if ctx.file.canonical_file != None:
        direct_files.append(ctx.file.canonical_file)
        symlinks[ctx.file.canonical_file.short_path] = ctx.file.canonical_file

    return [DefaultInfo(
        files = depset(direct_files),
        runfiles = ctx.runfiles(
            files = direct_files + [unresolved_link],
            root_symlinks = root_symlinks,
            symlinks = symlinks,
        ),
    )]

runfiles_symlinks_fixture = rule(
    implementation = _runfiles_symlinks_fixture_impl,
    attrs = {
        "canonical_file": attr.label(allow_single_file = True),
        "grouped_file": attr.label(allow_single_file = True),
    },
    doc = "Exports files, a tree artifact, and a declared symlink via runfiles symlinks/root_symlinks.",
)

def _runfiles_entries_impl(ctx):
    """Map each target's file to a runfiles path; an empty path means its short_path."""
    symlinks, root_symlinks = [
        {path or target.files.to_list()[0].short_path: target.files.to_list()[0] for target, path in attr.items()}
        for attr in (ctx.attr.symlinks, ctx.attr.root_symlinks)
    ]
    return [DefaultInfo(runfiles = ctx.runfiles(symlinks = symlinks, root_symlinks = root_symlinks))]

runfiles_entries = rule(
    implementation = _runfiles_entries_impl,
    attrs = {
        "root_symlinks": attr.label_keyed_string_dict(allow_files = True),
        "symlinks": attr.label_keyed_string_dict(allow_files = True),
    },
    doc = "Exports arbitrary files through runfiles symlinks/root_symlinks.",
)

def _relative_link_impl(ctx):
    """An output that is a relative link on disk, which Bazel sees as a regular file."""
    link = ctx.actions.declare_file(ctx.label.name + "/link.txt")
    real = ctx.actions.declare_file(ctx.label.name + "/real.txt")
    ctx.actions.run_shell(
        outputs = [link, real],
        arguments = [real.path, link.path],
        command = 'echo linked-payload > "$1" && ln -s real.txt "$2"',
    )
    return [DefaultInfo(files = depset([link]))]

relative_link = rule(implementation = _relative_link_impl)
