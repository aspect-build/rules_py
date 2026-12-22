"""Wheel collision and namespace merge resolution for venv site-packages.

Walks PyWheelsInfo.wheels and produces merge plans that the venv
assembler turns into per-entry symlinks, physical merges, and
console-script wrappers.

Pure Starlark — no external loads, operates solely on wheel struct
fields and ``ctx.label``.
"""

def _within_any(path, roots):
    """True when *path* sits at or below any entry in *roots*."""
    for root in roots:
        if path == root or path.startswith(root + "/"):
            return True
    return False

def _contains_any(root, paths):
    """True when *root* equals or contains any entry in *paths*."""
    for p in paths:
        if p == root or p.startswith(root + "/"):
            return True
    return False

def _shallowest(roots):
    """Minimal cover of *roots*: drop any root nested below another.

    Lexicographic sort puts ancestors before descendants, so a single
    left-to-right pass suffices.
    """
    out = []
    for root in sorted(roots):
        if not _within_any(root, out):
            out.append(root)
    return out

def _coarsest_cover(kept, candidate_dirs, owners):
    """Rewrite a projection so each minimal-cover root replaces the paths below it.

    ``kept`` is the resolved projection: each path venv assembly would
    otherwise declare, mapped to the ``site_packages`` root it symlinks
    into. ``candidate_dirs`` are directories the caller has proven safe
    to bind whole -- exactly one wheel ships content beneath each. How
    that is established differs per caller: `_collapse_data_projection`
    counts owners over the kept paths themselves, while
    `_collapse_entry_projection` counts raw ``ns_dirs`` so excluded and
    ``.pth``-routed claimants still block a bind. ``owners`` maps each
    directory to the ``site_packages`` claiming it and supplies the bind
    target, so it must cover every candidate; a candidate must hold a
    single owner.

    Returns:
      ``kept`` unchanged when no candidate qualifies; otherwise a new
      dict where every path under a `_shallowest` cover root is dropped
      in favour of one entry binding that root to its sole owner.
    """
    roots = _shallowest(candidate_dirs)
    if not roots:
        return kept
    projection = {
        path: sp
        for path, sp in kept.items()
        if not _within_any(path, roots)
    }
    for d in roots:
        projection[d] = owners[d].keys()[0]
    return projection

def _distinct_ordered(keys):
    """Dedup *keys* preserving first-seen order.

    Collision precedence is "last distinct entry wins": the final
    element is the winner, everything before it is a loser.
    """
    if len(keys) < 2:
        return keys
    return list(set(keys))

def _last_per_sp(claimants):
    """Last claim struct per distinct ``site_packages``, in first-claim order.

    Starlark dicts preserve insertion order, and overwriting a key keeps
    its original position.  ``.keys()`` is therefore the distinct-claimant
    precedence chain (last wins) and ``.values()`` the matching structs.
    """
    return {c.site_packages: c for c in claimants}

def _new_state():
    """Mutable accumulator for collision-resolution passes."""
    return struct(
        top_level_to_site_pkgs = {},
        skipped_per_wheel = {},
        merge_groups = [],
        conflicted_roots = set(),
        ns_claimant_sps = set(),
    )

def _skip(state, sp, tl):
    """Route ``(sp, tl)`` to the ``.pth`` fallback."""
    state.skipped_per_wheel.setdefault(sp, set()).add(tl)

def _skip_entryless_and_split(unique_claimants, state, tl):
    """Route entryless claimants to ``.pth`` and return the rest.

    Returns the sublist of claimants that carry ``ns_entries``.
    """
    with_entries = []
    for c in unique_claimants:
        if c.ns_entries:
            with_entries.append(c)
        else:
            _skip(state, c.site_packages, tl)
    return with_entries

def _make_collision_recorder(ctx, collisions):
    """Build a closure recording collisions for ``enforce_collision_policy``.

    ``message`` overrides the default "provided by both A and B" rendering for
    resolutions that are not a takeover — a drop, where nothing else claims the
    name.
    """

    def _complain(what, name, a, b, message = None):
        collisions.append(struct(
            label = str(ctx.label),
            what = what,
            name = name,
            a = a,
            b = b,
            message = message,
        ))

    return _complain

def _complain_chain(complain, what, name, distinct):
    """Report once per takeover along a distinct-claimant chain."""
    for i in range(1, len(distinct)):
        complain(what, name, distinct[i - 1], distinct[i])

def _resolve_entry_owners(claimants, tl, exclude_roots, state, complain):
    """Assign each namespace entry to the last distinct wheel claiming it.

    An earlier wheel shipping the same entry is a genuine collision
    (same subpackage twice) — the perdedor is reported and routed to
    ``.pth``.  Entries under *exclude_roots* are owned by a direct native
    projection or physical merge and are skipped here.
    """
    entry_owner = {}
    for c in claimants:
        for entry in c.ns_entries:
            if exclude_roots and _within_any(entry, exclude_roots):
                continue
            prior = entry_owner.get(entry)
            if prior != None and prior.site_packages != c.site_packages:
                complain("namespace entry", entry, prior.site_packages, c.site_packages)
                _skip(state, prior.site_packages, tl)
            entry_owner[entry] = c
    return entry_owner

def _dedupe_prefix_conflicts(entry_owner, tl, state, complain):
    """Resolve entries whose path is a prefix of another.

    A nested-namespace mismatch (wheel A ships ``google/cloud`` while
    wheel B ships ``google/cloud/bigquery``) produces two declared
    outputs at conflicting paths.  The shallower entry's symlink
    subsumes the deeper region; the deeper wheel is routed to ``.pth``.

    Known limitation: when the shallower entry is a regular package
    (has ``__init__.py``), Python shadows the deeper ``.pth`` entry at
    runtime.  A correct fix needs recursive per-member metadata that is
    not currently emitted.  The conflict is surfaced via
    ``package_collisions`` rather than silently mis-merging.
    """
    for entry in entry_owner.keys():
        segments = entry.split("/")
        for depth in range(2, len(segments)):
            shallower = entry_owner.get("/".join(segments[:depth]))
            if shallower == None:
                continue
            loser = entry_owner.pop(entry)
            if shallower.site_packages != loser.site_packages:
                complain("namespace entry", entry, shallower.site_packages, loser.site_packages)
                _skip(state, loser.site_packages, tl)
            break

def _collapse_entry_projection(entry_owner, claimants, exclude_roots):
    """Collapse per-entry projection to whole directories a single wheel ships.

    An ``__init__.py``-free tree resolves every file to its own entry, one
    declared output each in every consuming venv.

    Ownership counts raw ``ns_dirs``, not the resolved winners: a claimant on
    ``.pth`` still reaches the venv, so binding over it would drop its PEP 420
    ``__path__`` contribution. A directory containing an *exclude_roots* entry
    never binds -- a native projection or merge declares its own output there.

    Candidacy is the inverse restriction: a directory binds only when it is a
    strict ancestor of a surviving entry. A single-owner directory whose every
    entry was excluded or lost projects nothing under the per-entry set, so
    binding it would declare an output the resolution decided against -- under
    an *exclude_roots* merge or native projection that output nests inside
    another action's, failing analysis.

    Returns:
      dict of projection path -> owning ``site_packages``.
    """
    owner_sps = {entry: c.site_packages for entry, c in entry_owner.items()}
    if not owner_sps:
        return owner_sps

    kept_ancestors = {}
    for entry in owner_sps:
        for d in _ancestors(entry):
            kept_ancestors[d] = True

    owners = {}
    for c in claimants:
        for d in c.ns_dirs:
            owners.setdefault(d, {})[c.site_packages] = True

    return _coarsest_cover(
        owner_sps,
        [
            d
            for d in owners
            if len(owners[d]) == 1 and
               d in kept_ancestors and
               not _contains_any(d, exclude_roots)
        ],
        owners,
    )

def _wheel_lookup_sets(wheel_by_sp, sps, field):
    """Index one wheel root field for constant-time membership."""
    return {
        sp: set(getattr(wheel_by_sp[sp], field, ()))
        for sp in sps
    }

def _scan_namespace_conflicts(tl, sps, wheel_by_sp, state):
    """Detect regular-package roots that span multiple namespace wheels.

    Cross-references each wheel's ``regular_roots`` against every other
    claimant's ``namespace_dirs`` and ``regular_roots``.  A match means
    a regular package (with ``__init__.py``) lives in one wheel while
    another wheel installs files below it — Python locks
    ``__path__`` to the first directory found, so neither ``.pth`` nor
    per-entry symlinks can merge it.

    Returns the conflicted roots and records every namespace claimant in
    ``state.ns_claimant_sps``.
    """
    ns_dirs = _wheel_lookup_sets(wheel_by_sp, sps, "namespace_dirs")
    regular_roots = _wheel_lookup_sets(wheel_by_sp, sps, "regular_roots")
    tl_prefix = tl + "/"
    conflicted = set()
    for sp_a in sps:
        state.ns_claimant_sps.add(sp_a)
        w_a = wheel_by_sp[sp_a]
        for root in getattr(w_a, "regular_roots", ()):
            if not root.startswith(tl_prefix):
                continue
            for sp_b in sps:
                if sp_b == sp_a:
                    continue
                if root in ns_dirs[sp_b] or root in regular_roots[sp_b]:
                    conflicted.add(root)
    return conflicted

def _common_path_prefix(a, b):
    """Return the longest common `/`-separated prefix of *a* and *b*."""
    segs_a = a.split("/")
    segs_b = b.split("/")
    shared = []
    for i in range(min(len(segs_a), len(segs_b))):
        if segs_a[i] != segs_b[i]:
            break
        shared.append(segs_a[i])
    return "/".join(shared)

def _is_self_contained_in_top_level(wheel, tl):
    """True when every non-metadata file *wheel* installs lives under *tl*."""
    if getattr(wheel, "data_files", ()):
        return False
    claims = getattr(wheel, "tl_claims", ())
    return len(claims) == 1 and claims[0][0] == tl and claims[0][1].is_dir

def _wheel_overlaps_root(wheel, claim, root, tl):
    """True when a namespace claimant contributes content at or below *root*."""
    if root == tl:
        return True
    ns_dirs = getattr(wheel, "namespace_dirs", ())
    reg_roots = getattr(wheel, "regular_roots", ())
    return (
        root in ns_dirs or
        root in reg_roots or
        _within_any(root, reg_roots) or
        _contains_any(root, claim.ns_entries)
    )

def _wheel_has_native_under_root(wheel, root):
    """True when *wheel* ships native libraries at or below *root*."""
    native_roots = getattr(wheel, "native_roots", ())
    return root in native_roots or _contains_any(root, native_roots)

def _wheel_enclosing_root(wheel, claim, root, tl):
    """Widen *root* toward *tl* until it covers every path *wheel* ships under *tl*."""
    if not claim.ns_entries:
        return tl
    enclosing = root
    tl_prefix = tl + "/"
    for path in claim.ns_entries:
        if not _within_any(path, [enclosing]):
            enclosing = _common_path_prefix(enclosing, path)
    for path in getattr(wheel, "namespace_dirs", ()):
        if path.startswith(tl_prefix) and not _within_any(path, [enclosing]):
            enclosing = _common_path_prefix(enclosing, path)
    for path in getattr(wheel, "regular_roots", ()):
        if path.startswith(tl_prefix) and not _within_any(path, [enclosing]):
            enclosing = _common_path_prefix(enclosing, path)
    return enclosing

def _resolve_self_contained_native_merge_root(root, tl, unique_claimants, wheel_by_sp):
    """Find the narrowest merge root covering *root* that preserves native origins.

    Copying a native wheel into ``PySiteMerge`` only breaks origin-relative
    sibling lookups when the wheel installs files outside the merged directory.
    If every native wheel overlapping *candidate* installs strictly under *tl*,
    widening *candidate* until it encloses every path those native wheels ship
    keeps all intra-wheel relative paths intact; otherwise returns ``None`` so
    the caller falls back to direct projection.
    """
    candidate = root
    for _ in range(len(root.split("/"))):
        widened = None
        for c in unique_claimants:
            wheel = wheel_by_sp[c.site_packages]
            if not _wheel_overlaps_root(wheel, c, candidate, tl):
                continue
            if not c.is_dir:
                return None
            if not _wheel_has_native_under_root(wheel, candidate):
                continue
            if not _is_self_contained_in_top_level(wheel, tl):
                return None
            enclosing = _wheel_enclosing_root(wheel, c, candidate, tl)
            if enclosing != candidate:
                widened = enclosing if widened == None else _common_path_prefix(widened, enclosing)
        if widened == None:
            return candidate
        candidate = widened
    return None

def _select_top_level_merge_sps(
        distinct_sp,
        tl_conflicted_roots,
        wheel_by_sp,
        tl,
        duplicate_metadata_loser_sps):
    """Partition claimants of a widened top-level merge into merged and unconflicted sets.

    Only wheels touching a conflicted root, sharing entries with a merged wheel,
    or carrying losing duplicate metadata need to be copied into ``PySiteMerge``.
    Unconflicted sibling wheels in the same PEP 420 namespace stay on ``.pth``
    fallback so their payloads are not copied per venv.
    """
    merge_sp_set = set()
    for sp, claim in distinct_sp.items():
        wheel = wheel_by_sp[sp]
        if sp in duplicate_metadata_loser_sps or any([
            _wheel_overlaps_root(wheel, claim, root, tl)
            for root in tl_conflicted_roots
        ]):
            merge_sp_set.add(sp)

    merged_entries = set()
    for sp in merge_sp_set:
        merged_entries.update(distinct_sp[sp].ns_entries)

    for _ in range(len(distinct_sp)):
        added = False
        for sp, claim in distinct_sp.items():
            if sp in merge_sp_set:
                continue
            if any([entry in merged_entries for entry in claim.ns_entries]):
                merge_sp_set.add(sp)
                merged_entries.update(claim.ns_entries)
                added = True
        if not added:
            break

    return [sp for sp in distinct_sp.keys() if sp in merge_sp_set]

def _classify_conflicted_roots(conflicted, unique_claimants, wheel_by_sp):
    """Split conflicted roots into native candidates and pure-Python mergeable roots.

    A native root carries ``.so``/``.dylib``/``.pyd``/``.dll`` files and can
    only be merged when its native contributors are self-contained inside the
    merged subtree (``_resolve_self_contained_native_merge_root``); otherwise
    it falls back to direct projection.  Roots that cover a native candidate
    are promoted to avoid declaring both an ancestor and descendant as outputs.
    """
    native_roots = set()
    for c in unique_claimants:
        native_roots.update(getattr(wheel_by_sp[c.site_packages], "native_roots", ()))
    native_candidates = [root for root in conflicted if root in native_roots]
    native_conflicted = _shallowest([
        root
        for root in conflicted
        if _contains_any(root, native_candidates)
    ])
    mergeable = set()
    for root in conflicted:
        if not _within_any(root, native_conflicted):
            mergeable.add(root)
    return native_conflicted, mergeable

def _resolve_native_span(
        native_roots,
        tl_conflicted_roots,
        unique_claimants,
        wheel_by_sp,
        tl,
        state,
        complain,
        ctx,
        duplicate_metadata_loser_sps):
    """Resolve native conflicted roots via direct wheel projection.

    A namespace-only projection cannot own runtime imports while a
    regular claimant exists: Python binds the regular package first and
    hides the namespace graft.  The last regular claimant per native
    root wins as a direct symlink.  Losing wheels stay on ``.pth``
    unless they carry duplicate metadata (their fallback would expose
    an unsuppressible duplicate entry).
    """
    regular_roots = _wheel_lookup_sets(
        wheel_by_sp,
        [c.site_packages for c in unique_claimants],
        "regular_roots",
    )
    native_winner_by_root = {}
    for root in native_roots:
        regulars = [
            c
            for c in unique_claimants
            if root in regular_roots[c.site_packages]
        ]
        if not regulars:
            fail("{}: native conflicted root {} has no regular claimant.".format(ctx.label, root))
        winner_sp = regulars[-1].site_packages
        state.top_level_to_site_pkgs[root] = winner_sp
        native_winner_by_root[root] = winner_sp

    for c in unique_claimants:
        w = wheel_by_sp[c.site_packages]
        ns_dirs = set(getattr(w, "namespace_dirs", ()))
        regs = regular_roots[c.site_packages]
        for root, winner_sp in native_winner_by_root.items():
            if (root in regs or root in ns_dirs or _contains_any(root, c.ns_entries)):
                if (c.site_packages != winner_sp and
                    c.site_packages not in duplicate_metadata_loser_sps):
                    _skip(state, c.site_packages, tl)

    with_entries = _skip_entryless_and_split(unique_claimants, state, tl)
    if with_entries:
        entry_owner = _resolve_entry_owners(with_entries, tl, tl_conflicted_roots, state, complain)
        projection = _collapse_entry_projection(
            entry_owner,
            with_entries,
            tl_conflicted_roots,
        )
        for entry, sp in projection.items():
            state.top_level_to_site_pkgs[entry] = sp

def _resolve_pure_namespace(unique_claimants, tl, state, complain):
    """Resolve a PEP 420 namespace top-level with no regular-span conflict.

    Entry metadata is optional (a hand-written ``py_unpacked_wheel``
    may omit it).  Claimants with entries get concrete per-entry
    symlinks; entryless claimants are routed to ``.pth``.  Only when no
    claimant has entries does the whole group stay on ``.pth``.
    """
    with_entries = _skip_entryless_and_split(unique_claimants, state, tl)
    if not with_entries:
        return
    entry_owner = _resolve_entry_owners(with_entries, tl, (), state, complain)
    _dedupe_prefix_conflicts(entry_owner, tl, state, complain)
    projection = _collapse_entry_projection(entry_owner, with_entries, [])
    for entry, sp in projection.items():
        state.top_level_to_site_pkgs[entry] = sp

def _resolve_directory_collision(
        tl,
        distinct_claimants,
        state,
        complain,
        duplicate_metadata_loser_sps):
    """Resolve a collision where all claimants are directories.

    Without native roots, a physical merge (``PySiteMerge`` action)
    overlays every wheel's subtree — the layout a flat ``pip install``
    produces — and reports under ``package_collisions`` each path the
    wheels ship differently (contents, executable bit, or file versus
    directory).  Wheels that agree on every file they both ship, such as
    two copies of one ``pkgutil`` namespace stub, do not collide.  With
    native roots, the last regular claimant wins as a direct projection
    and the shared name is reported here; losers stay on ``.pth`` unless
    their metadata is duplicated (unsuppressible from another sys.path
    entry).
    """
    sps = [c.site_packages for c in distinct_claimants]
    all_covered = True
    for c in distinct_claimants:
        if c.is_native:
            all_covered = False
            break

    if not all_covered:
        _complain_chain(complain, "top-level", tl, sps)
        winner = [c for c in distinct_claimants if not c.is_ns][-1]
        state.top_level_to_site_pkgs[tl] = winner.site_packages
        for c in distinct_claimants:
            if (c.site_packages != winner.site_packages and
                c.site_packages not in duplicate_metadata_loser_sps):
                _skip(state, c.site_packages, tl)
    else:
        # A claimant not known to be a directory may be a file, which the
        # merge skips, so only a merge of known directories leaves the
        # report to the merge action.
        if not all([c.is_dir for c in distinct_claimants]):
            _complain_chain(complain, "top-level", tl, sps)
        state.merge_groups.append(struct(
            root = tl,
            site_packages_list = sps,
        ))

def _resolve_top_level(
        tl,
        claimants,
        wheel_by_sp,
        state,
        complain,
        ctx,
        duplicate_metadata_loser_sps):
    """Resolve one top-level entry across all claiming wheels."""
    distinct_sp = _last_per_sp(claimants)
    if len(distinct_sp) == 1:
        state.top_level_to_site_pkgs[tl] = claimants[0].site_packages
        return

    if all([c.is_ns for c in claimants]):
        unique_claimants = distinct_sp.values()
        tl_conflicted_roots = _scan_namespace_conflicts(tl, distinct_sp.keys(), wheel_by_sp, state)

        if tl_conflicted_roots:
            native_conflicted, mergeable = _classify_conflicted_roots(
                tl_conflicted_roots,
                unique_claimants,
                wheel_by_sp,
            )
            unresolved_native = []
            whole_tl_candidates = []
            for root in native_conflicted:
                merge_root = _resolve_self_contained_native_merge_root(
                    root,
                    tl,
                    unique_claimants,
                    wheel_by_sp,
                )
                if merge_root == None:
                    unresolved_native.append(root)
                elif merge_root == tl:
                    whole_tl_candidates.append(root)
                else:
                    mergeable.add(merge_root)
                    tl_conflicted_roots.add(merge_root)

            if whole_tl_candidates and not unresolved_native:
                merge_sps = _select_top_level_merge_sps(
                    distinct_sp,
                    tl_conflicted_roots,
                    wheel_by_sp,
                    tl,
                    duplicate_metadata_loser_sps,
                )
                merge_sp_set = set(merge_sps)
                unconflicted_claimants = [
                    c
                    for c in unique_claimants
                    if c.site_packages not in merge_sp_set
                ]
                for c in unconflicted_claimants:
                    _skip(state, c.site_packages, tl)
                unconflicted_with_entries = _skip_entryless_and_split(unconflicted_claimants, state, tl)
                if unconflicted_with_entries:
                    _resolve_entry_owners(unconflicted_with_entries, tl, (), state, complain)
                state.merge_groups.append(struct(
                    root = tl,
                    site_packages_list = merge_sps,
                ))
                return

            unresolved_native.extend(whole_tl_candidates)
            for root in mergeable:
                state.conflicted_roots.add(root)

            _resolve_native_span(
                unresolved_native,
                tl_conflicted_roots,
                unique_claimants,
                wheel_by_sp,
                tl,
                state,
                complain,
                ctx,
                duplicate_metadata_loser_sps,
            )
        else:
            _resolve_pure_namespace(unique_claimants, tl, state, complain)
        return

    any_namespace = any([c.is_ns for c in claimants])
    distinct_claimants = distinct_sp.values()
    all_directories = any_namespace or all([c.is_dir for c in distinct_claimants])

    if all_directories:
        _resolve_directory_collision(
            tl,
            distinct_claimants,
            state,
            complain,
            duplicate_metadata_loser_sps,
        )
        return

    _complain_chain(complain, "top-level", tl, distinct_sp.keys())

    # A loser stays on the `.pth` fallback even though the winner's entry is
    # projected ahead of it: if the winner is a package whose `__init__.py`
    # calls `pkgutil.extend_path`, it grafts same-named directories off
    # sys.path onto `__path__`, and no wheel metadata distinguishes such a
    # package from a plain one. See extend_path_regular_collision_test.
    winner = distinct_claimants[-1]
    for c in distinct_claimants:
        if c.site_packages != winner.site_packages:
            _skip(state, c.site_packages, tl)
    state.top_level_to_site_pkgs[tl] = winner.site_packages

def _fold_merge_groups(wheel_by_sp, state):
    """Fold conflicted roots into ``PySiteMerge`` merge groups.

    A conflicted root nested inside another is covered by the outer
    merge.  Contributors are namespace-claimant wheels whose skeleton or
    regular roots include the path, in wheel traversal order.
    """
    for root in _shallowest(state.conflicted_roots):
        group_sps = [
            sp
            for sp in wheel_by_sp
            if sp in state.ns_claimant_sps and (
                root in getattr(wheel_by_sp[sp], "namespace_dirs", ()) or
                root in getattr(wheel_by_sp[sp], "regular_roots", ())
            )
        ]
        if len(group_sps) >= 2:
            state.merge_groups.append(struct(
                root = root,
                site_packages_list = group_sps,
            ))

def _resolve_console_scripts(cs_claimants, complain):
    """Resolve console-script name collisions (last distinct wheel wins)."""
    console_scripts_map = {}
    for name, claimants in cs_claimants.items():
        winner = claimants[0]
        if len(claimants) > 1:
            distinct_sp = _last_per_sp(claimants)
            _complain_chain(complain, "console script", name, distinct_sp.keys())
            winner = distinct_sp.values()[-1]
        console_scripts_map[name] = struct(module = winner.module, func = winner.func)
    return console_scripts_map

def _ancestors(path):
    """Proper ancestor directories of *path*, shallowest first."""
    segments = path.split("/")
    return ["/".join(segments[:i]) for i in range(1, len(segments))]

# Prefix roots venv assembly reserves for itself. It declares concrete outputs
# at `pyvenv.cfg`, at `bin/{python,<versioned python>,activate,<console
# script>}`, and under `lib/<pyver>/site-packages/`; a data path landing on one
# of those exact names is an action conflict, which fails analysis before any
# `package_collisions` policy can apply.
#
# The whole root is reserved rather than just those names: which names exist
# depends on the venv's toolchain (interpreter version, freethreaded suffix) and
# on its console-script resolution, none of which this pass can see, and a
# per-name rule would make the same wheel project or drop depending on which
# binary consumed it. Reserving the roots keeps the decision a property of the
# wheel. This is stricter than pip, which would install `.data/data/bin/helper`.
VENV_OWNED_ROOTS = {"pyvenv.cfg": True, "bin": True, "lib": True}

def _resolve_data_files(wheels, complain):
    """Resolve wheel data-file (PEP 427 `.data/data/`) prefix paths.

    Ownership is resolved per file, so wheels contributing to a shared prefix
    directory (e.g. `share/jupyter/`) union rather than clobber. Only an
    identical prefix path claimed by more than one distinct wheel is a
    collision; last distinct wheel wins, matching pip's overwrite semantics.
    `_collapse_data_projection` then rewrites the result to the coarsest
    equivalent set of symlinks.

    A data path is dropped rather than projected when it falls in a venv-owned
    root (`VENV_OWNED_ROOTS`) or nests under another projected data file.
    Declaring those would be an action conflict, which fails analysis before
    `package_collisions` can apply any policy.

    Sole owner of the collision policy for data paths, so a hand-written
    `py_unpacked_wheel` and a uv-derived record are held to the same rules.
    Per-path containment is validated once per wheel by `make_wheel_record`
    rather than again here for every consuming venv.
    """
    claimants = {}
    for w in wheels:
        for path in getattr(w, "data_files", ()):
            claimants.setdefault(path, []).append(w.site_packages_rfpath)
    if not claimants:
        return {}

    data_file_to_site_pkgs = {}
    for path, sps in claimants.items():
        distinct = _distinct_ordered(sps)
        if path.split("/")[0] in VENV_OWNED_ROOTS:
            # A drop, not a takeover: the venv declares no output at this path,
            # it owns the whole prefix root. Name every claimant — unlike a
            # takeover chain there is no winner to single out.
            complain(
                "data file",
                path,
                ", ".join(distinct),
                "the virtual environment",
                message = ("data file `{}` from {} is not projected: the virtual " +
                           "environment owns `{}` in the prefix.").format(
                    path,
                    ", ".join(distinct),
                    path.split("/")[0],
                ),
            )
            continue
        _complain_chain(complain, "data file", path, distinct)
        data_file_to_site_pkgs[path] = distinct[-1]

    # Computed once and shared with `_collapse_data_projection`: both passes walk
    # every surviving path's ancestor chain, and a wheel like jupyterlab brings
    # thousands of paths into every consuming venv's analysis.
    ancestors_by_path = {path: _ancestors(path) for path in data_file_to_site_pkgs}

    # Sorted order puts an ancestor before every path nested below it, so one
    # left-to-right pass keeps the shallowest claim of each conflicting chain.
    kept = {}
    dropped = {}
    for path in sorted(data_file_to_site_pkgs.keys()):
        shadower = None
        for d in ancestors_by_path[path]:
            if d in kept:
                shadower = d
                break
        if shadower == None:
            kept[path] = True
        else:
            dropped[path] = True
            complain(
                "data file",
                path,
                data_file_to_site_pkgs[path],
                "data file `{}` from {}".format(shadower, data_file_to_site_pkgs[shadower]),
                message = ("data file `{}` from {} is not projected: it nests under data " +
                           "file `{}` from {}, which the prefix binds first.").format(
                    path,
                    data_file_to_site_pkgs[path],
                    shadower,
                    data_file_to_site_pkgs[shadower],
                ),
            )
    return _collapse_data_projection(
        {
            path: sp
            for path, sp in data_file_to_site_pkgs.items()
            if path not in dropped
        },
        ancestors_by_path,
    )

def _collapse_data_projection(kept, ancestors_by_path):
    """Reduce resolved data paths to the coarsest projection that preserves them.

    A wheel like `jupyterlab` ships thousands of prefix files, and every
    projected entry costs a declared output plus a symlink action in *each*
    consuming venv. Follow `_resolve_top_level`: bind the whole directory when
    one wheel owns it, and descend only where wheels genuinely share one.

    A directory qualifies when every kept path beneath it resolved to the same
    wheel — then a single symlink exposes that wheel's subtree, and
    `_coarsest_cover` binds it. Owners are counted over the kept paths alone: a
    losing claimant's file is dropped, not routed elsewhere as in
    `_collapse_entry_projection`. Paths under a shared directory, and files at
    the prefix root with no directory to collapse into, stay per-file.

    Binding a directory exposes everything the owning wheel installed beneath
    it, which is why `data_files` must enumerate the wheel's prefix tree
    completely (`make_wheel_record`): an undeclared sibling file in a collapsed
    directory is still reachable under `sys.prefix`. For uv-derived records
    RECORD is that enumeration and the install action's manifest guard keeps the
    tree matching it; a hand-written `py_unpacked_wheel` must not under-declare.

    Purely a projection change: every drop and `package_collisions` report has
    already been decided against the per-file set by the caller.
    """
    owners = {}
    for path, sp in kept.items():
        for d in ancestors_by_path[path]:
            owners.setdefault(d, {})[sp] = True

    return _coarsest_cover(
        kept,
        [d for d in owners if len(owners[d]) == 1],
        owners,
    )

def _compute_fully_covered(wheels, state):
    """Determine which wheels have every top-level projected or merged.

    Such wheels are safe to drop from the ``.pth`` fallback entirely.
    Wheels without declared layout metadata (empty ``top_levels``)
    cannot be classified and are excluded.
    """
    fully_covered = set()
    for w in wheels:
        if not w.top_levels:
            continue
        sp = w.site_packages_rfpath
        if sp not in state.skipped_per_wheel or all([
            tl not in state.skipped_per_wheel[sp]
            for tl, _ in w.tl_claims
        ]):
            fully_covered.add(sp)
    return fully_covered

def _resolve_metadata_collisions(metadata_claimants, metadata_duplicates, state, fully_covered, complain, ctx):
    """Resolve duplicate ``.dist-info`` / ``.egg-info`` entries.

    Python's metadata discovery scans every ``sys.path`` entry, so a
    losing wheel remaining on ``.pth`` fallback would expose an
    unsuppressible duplicate.  The explicit ``fail`` precedes
    ``_complain_chain`` so the specific error wins under
    ``package_collisions = "error"``.  The winner is projected only
    when fully covered (fallback gone).
    """
    for tl, winner in metadata_claimants.items():
        if tl in metadata_duplicates:
            distinct = _distinct_ordered(metadata_duplicates[tl])
            winner = distinct[-1]
            for site_packages in distinct[:-1]:
                if site_packages not in fully_covered:
                    fail(("{}: distribution metadata entry `{}` selects {}, but " +
                          "losing claimant {} remains on whole-wheel fallback.").format(
                        ctx.label,
                        tl,
                        winner,
                        site_packages,
                    ))
            _complain_chain(complain, "distribution metadata entry", tl, distinct)
        if winner in fully_covered:
            state.top_level_to_site_pkgs[tl] = winner

def resolve_wheel_collisions(ctx, wheels, console_scripts):
    """Walk ``PyWheelsInfo.wheels`` and produce merge plans for site-packages + bin/.

    Policy-agnostic: collisions are recorded, not reported.  The caller
    must call ``enforce_collision_policy`` to apply error/warning/ignore.

    Args:
      ctx: rule context, for labels in failure messages.
      wheels: list of ``PyWheelsInfo.wheels`` records, in claim order.
      console_scripts: False skips console-script resolution, leaving an
        empty map and recording no console-script collisions.

    Returns:
      struct with:
        top_level_to_site_pkgs: dict — projected entry → owning site-packages.
        fully_covered: set — site-packages whose every top-level is projected
            or merged, so they leave the ``.pth`` fallback.
        known_layout_site_pkgs: set — site-packages left on the ``.pth``
            fallback whose layout is known (they projected some entries).
        wheel_by_sp: dict — site_packages_rfpath → wheel.
        console_scripts_map: dict — console script name → claim.
        merge_groups: list — ``PySiteMerge`` overlay groups.
        data_file_to_site_pkgs: dict — PEP 427 data path → owning site-packages.
        collisions: list — recorded collisions, for ``enforce_collision_policy``.
    """
    collisions = []
    complain = _make_collision_recorder(ctx, collisions)
    state = _new_state()

    tl_claimants = {}
    tl_duplicates = {}
    metadata_claimants = {}
    metadata_duplicates = {}
    cs_claimants = {}
    wheel_by_sp = {}
    for w in wheels:
        wheel_by_sp[w.site_packages_rfpath] = w
        for tl in w.metadata_top_levels:
            if tl in metadata_claimants:
                metadata_duplicates.setdefault(tl, [metadata_claimants[tl]]).append(w.site_packages_rfpath)
            else:
                metadata_claimants[tl] = w.site_packages_rfpath
        for tl, claim in w.tl_claims:
            if tl in tl_claimants:
                tl_duplicates.setdefault(tl, [tl_claimants[tl]]).append(claim)
            else:
                tl_claimants[tl] = claim
        if console_scripts:
            for name, claim in w.cs_claims:
                cs_claimants.setdefault(name, []).append(claim)

    duplicate_metadata_loser_sps = set()
    for claimants in metadata_duplicates.values():
        duplicate_metadata_loser_sps.update(_distinct_ordered(claimants)[:-1])

    for tl, claim in tl_claimants.items():
        if tl not in tl_duplicates:
            state.top_level_to_site_pkgs[tl] = claim.site_packages
            continue
        _resolve_top_level(
            tl,
            tl_duplicates[tl],
            wheel_by_sp,
            state,
            complain,
            ctx,
            duplicate_metadata_loser_sps,
        )

    _fold_merge_groups(wheel_by_sp, state)
    console_scripts_map = _resolve_console_scripts(cs_claimants, complain)
    data_file_to_site_pkgs = _resolve_data_files(wheels, complain)
    fully_covered = _compute_fully_covered(wheels, state)
    known_layout_site_pkgs = set([
        site_packages
        for site_packages in state.skipped_per_wheel
        if site_packages not in fully_covered
    ])
    _resolve_metadata_collisions(metadata_claimants, metadata_duplicates, state, fully_covered, complain, ctx)

    return struct(
        top_level_to_site_pkgs = state.top_level_to_site_pkgs,
        fully_covered = fully_covered,
        known_layout_site_pkgs = known_layout_site_pkgs,
        wheel_by_sp = wheel_by_sp,
        console_scripts_map = console_scripts_map,
        merge_groups = state.merge_groups,
        data_file_to_site_pkgs = data_file_to_site_pkgs,
        collisions = collisions,
    )

def enforce_collision_policy(collisions, package_collisions):
    """Apply error/warning/ignore to a list of recorded collisions."""
    for c in collisions:
        detail = c.message or "{what} `{name}` is provided by both {a} and {b}.".format(
            what = c.what,
            name = c.name,
            a = c.a,
            b = c.b,
        )
        msg = "Package collision in {label}: {detail}".format(label = c.label, detail = detail)
        if package_collisions == "error":
            fail(msg + "\nSet `package_collisions = \"warning\"` or \"ignore\" to downgrade.")
        elif package_collisions == "warning":
            # buildifier: disable=print
            print(msg)
