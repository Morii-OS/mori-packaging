#!/usr/bin/env python3
"""Apply the wave-1 binary package rename, idempotently.

Run from the mori-packaging root. It renames five binary packages - the four level-0
ones with no dependants inside the desktop, plus the identity layer - and nothing else:
source package names and the `versions` keys stay, because renaming a source name would
mean an apt user cannot upgrade to it at all.

The rename moves no files. A Mori package installs exactly what the Cutefish one did, so
`rename-parity.sh` can compare the two archives' file lists and require them identical.

What a rename does have to get right is the upgrade, and that needs two stanzas per
package, not one:

  mori-x        the real package, with Provides/Breaks/Replaces for the old name so the
                files can move and a third-party `Depends: cutefish-x` still resolves;
  cutefish-x    a fileless transitional whose only job is to depend on mori-x.

The second one is the part that is easy to omit and impossible to notice: apt looks for
an upgrade only of packages it already considers installed, and on an existing system
that is cutefish-x. Without a stanza answering under that name, dist-upgrade finds
nothing to do and the old name stays on disk for good, holding files mori-x has no
record of. `upgrade-check.sh` is the test for exactly this, and it fails on the
one-stanza version of the plan.

Both stanzas are uploaded at 1.1, which is why the relation bounds read 1.0.9. Every
published build so far is a snapshot - `1.0~git<stamp>` - and dpkg sorts a tilde below
nothing, so those versions are below plain 1.0; a new snapshot is `1.1~git<stamp>`,
below plain 1.1. A bound of `<< 1.1` would therefore break the transitional against
itself and make the whole transaction uninstallable. 1.0.9 is a version nothing has ever
been published at: above every old snapshot, below every new one, and it leaves rollback
to the old names resolvable in a single transaction, which an unbounded Breaks does not.

Explanatory comments are kept outside the stanzas. debhelper parses control as a paragraph
of `Field: value` lines, so a stanza is only ever as long as its fields and its
description, and prose belongs above the Package: line rather than among them.
"""
import pathlib
import re
import sys

# old binary -> (new binary, the packaging directory that declares it, architecture of
# the transitional, which follows the real package's)
RENAMED = {
    "cutefish-icon-theme": ("mori-icon-theme", "debian/icons/debian/control", "all"),
    "cutefish-wallpapers": ("mori-wallpapers", "debian/wallpapers/debian/control", "all"),
    "cutefish-qt-plugins": ("mori-qt-plugins", "debian/qt-plugins/debian/control", "any"),
    "cutefish-desktop": ("mori-desktop", "debian/cutefish-desktop/debian/control", "all"),
    "cutefish-release": ("mori-release", "debian/cutefish-desktop/debian/control", "all"),
}

# The bound every relation field uses. See the module docstring.
BOUND = "1.0.9"

# Appended to the renamed package's own stanza, ahead of its Description.
FIELDS = """\
Provides: {old} (= ${{binary:Version}}), ${{misc:Provides}}
Breaks: {old} (<< {bound})
Replaces: {old} (<< {bound})
"""

# A whole stanza, appended at the end of the file, with the reason for its existence
# written above it rather than inside it.
TRANSITIONAL = """
# The entry point of the migration. apt offers an upgrade only of a package it
# already considers installed, and on an existing system that package is {old}, not
# {new}: with nothing answering under the old name, dist-upgrade finds nothing to do
# and {old} stays on disk holding files {new} has no record of. That is the case
# debian/ci/upgrade-check.sh tests. This owns no files - the rename moves none - so it
# installs at zero size and declares only that {new} must be present at the same
# version. Once the archive holds no {old} older than this, the stanza can go.
Package: {old}
Section: oldlibs
Priority: optional
Architecture: {arch}
Depends: {new} (= ${{binary:Version}}), ${{misc:Depends}}
Provides: {old} (= ${{binary:Version}})
Breaks: {old} (<< {bound})
Replaces: {old} (<< {bound})
Description: Mori OS transitional package
 The package was renamed to {new}. This one pulls {new} in and owns no files of
 its own, so an existing system migrates on its next upgrade instead of keeping the
 old name. It can be removed once the migration is done.
"""


def split_stanzas(text):
    return re.split(r"(?m)^(?=Package: )", text)


def owners():
    return {owner for _old, (_new, owner, _arch) in RENAMED.items()}


# 1. Rename the Package: lines in the files that declare them, and retarget every whole
#    name reference elsewhere. A dependency on a package outside this wave is left
#    alone, so nothing silently gains a name that does not exist yet.
for control in sorted(pathlib.Path("debian").glob("*/debian/control")):
    text = original = control.read_text()
    for old, (new, owner, _arch) in RENAMED.items():
        if control.as_posix() == owner:
            text = re.sub(rf"(?m)^Package: {old}$", f"Package: {new}", text)
        text = re.sub(rf"(?m)(^[\s,]*){old}(?=\s*(?:,|$))", rf"\1{new}", text)
    if text != original:
        control.write_text(text)
        print(f"names: {control}")

# 2. Relation fields before each renamed package's Description, and one transitional per
#    renamed binary at the end of the file that declares it. Both steps are idempotent:
#    a stanza that already carries them is skipped.
for owner in sorted(owners()):
    path = pathlib.Path(owner)
    parts = split_stanzas(path.read_text())
    for i, stanza in enumerate(parts):
        match = re.match(r"(?m)^Package: (\S+)\n", stanza)
        if not match:
            continue
        new = match.group(1)
        entry = next(((o, a) for o, (n, _o, a) in RENAMED.items() if n == new), None)
        if entry is None or re.search(r"(?m)^Provides: cutefish-", stanza):
            continue
        old, _arch = entry
        desc = re.search(r"(?m)^Description: ", stanza)
        if not desc:
            sys.exit(f"{owner}: {new} has no Description to insert before")
        parts[i] = (
            stanza[: desc.start()]
            + FIELDS.format(old=old, bound=BOUND)
            + stanza[desc.start():]
        )
    text = "".join(parts).rstrip("\n") + "\n"
    for old, (new, _owner, arch) in RENAMED.items():
        if _owner != owner or re.search(rf"(?m)^Package: {re.escape(old)}\n", text):
            continue
        text += TRANSITIONAL.format(old=old, new=new, arch=arch, bound=BOUND)
    path.write_text(text)
    print(f"rename metadata: {owner}")

# 3. versions: the renamed binaries are uploaded at 1.1, so their four source packages
#    move with them - build.sh refuses a changelog that disagrees with this file. The
#    changelogs themselves are updated by the caller, which has to write a real entry.
versions = pathlib.Path("versions")
moved = {"icons", "wallpapers", "qt-plugins", "cutefish-desktop"}
lines = versions.read_text().splitlines(keepends=True)
for i, line in enumerate(lines):
    fields = line.split()
    if len(fields) == 2 and fields[0] in moved and fields[1] == "1.0":
        lines[i] = f"{fields[0]} 1.1\n"
        print(f"versions: {fields[0]} 1.0 -> 1.1")
versions.write_text("".join(lines))
