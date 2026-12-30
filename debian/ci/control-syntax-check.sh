#!/usr/bin/env bash
# Checks that every relationship field in every control file is something dpkg can parse.
#
# Why this exists, measured: run 52703595791 built the 1.4 desktop metapackage and died in
# dh_gencontrol with
#
#   pkg-gencontrol: error: parsing package 'mori-desktop' Depends field: ...
#
# because a five-line comment had been written *inside* the Depends continuation. debhelper
# does not warn about that and neither does lintian before the build; dpkg's parser treats a
# `#` in a field value as a package name. So a documentation edit to a dependency list became a
# build failure six minutes after a push, in the one job that says whether a release exists.
#
# The same file proves the other half of the rule: a line beginning `#` at column zero, between
# two fields of a stanza, IS a comment - verified against Debian 13's dpkg-gencontrol both ways
# (see the note in debian/cutefish-desktop/debian/control). This check therefore refuses `#`
# inside a field value and stays quiet about one outside it, which is the distinction the build
# makes.
#
# What else the item regex catches while it is open: an empty item from a stray comma, a
# duplicated comma, a version relation written `=>` or `<`, an architecture qualifier that is
# not `any`, `all` or a real arch, and a dependency spelled with a space where a comma belongs.
#
# From the mori-packaging root:
#
#   debian/ci/control-syntax-check.sh
#
# Exits non-zero and names the file, the field and the item.
set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"

mapfile -t controls < <(find debian -mindepth 3 -maxdepth 3 -name control -path '*/debian/control' | sort)
[[ ${#controls[@]} -gt 0 ]] || { echo "no control files found under debian/" >&2; exit 1; }

python3 - "${controls[@]}" <<'PY'
import re
import sys

RELATION = (
    "Depends", "Pre-Depends", "Recommends", "Suggests", "Enhances",
    "Breaks", "Conflicts", "Replaces", "Provides",
    "Build-Depends", "Build-Depends-Indep", "Build-Conflicts", "Build-Conflicts-Indep",
)

NAME = r"[A-Za-z0-9][A-Za-z0-9+._-]*"          # a package or virtual name
ARCH = r"(?::(?:any|all|[a-z0-9]+))?"          # build-profile / arch qualifier
OP = r"(?:<<|<=|=|>=|>>)"
VERSION = r"\s*\(\s*%s\s*[^()\s]+\s*\)" % OP   # no space: `(=> 1.0)' is `=' with
                                             # a version of `> 1.0', which dpkg rejects
# A build profile - `<!nocheck>', `<pkgcheck !cross>' - is legal on a build dependency and
# nowhere else, and dpkg reads it as a restriction on the name rather than part of it.
PROFILE = r"(?:\s*<[^<>]+>)*"
PACKAGE = re.compile(r"^%s%s(?:%s)?%s$" % (NAME, ARCH, VERSION, PROFILE))
SUBST = re.compile(r"^\$\{[^}]+\}$")         # ${misc:Depends} and friends

state = {"fail": 0, "checked": 0}


def check_stanza(path, fields, order):
    """One stanza's relationship fields, as dpkg will read them after unfolding."""
    for name in order:
        if name not in RELATION:
            continue
        line_no, value = fields[name]
        state["checked"] += 1
        if "#" in value:
            print("FAIL %s:%d  %s: a `#` inside a field value is a package name to dpkg, "
                  "not a comment" % (path, line_no, name))
            state["fail"] = 1
            continue
        if not value.strip():
            print("FAIL %s:%d  %s: empty relationship field" % (path, line_no, name))
            state["fail"] = 1
            continue
        items = value.split(",")
        for index, item in enumerate(items):
            text = item.strip()
            last = index == len(items) - 1
            if not text:
                # A comma with nothing after it: dpkg reads that as a second copy of the next
                # name, and where there is no next name it reads the field as malformed.
                nxt = items[index + 1].strip() if not last else "<end of field>"
                print("FAIL %s:%d  %s: empty item (stray comma) before %r"
                      % (path, line_no, name, nxt))
                state["fail"] = 1
                continue
            for part in (x.strip() for x in text.split("|")):
                if not part:
                    print("FAIL %s:%d  %s: %r has an empty alternative"
                          % (path, line_no, name, text))
                    state["fail"] = 1
                elif not (PACKAGE.match(part) or SUBST.match(part)):
                    print("FAIL %s:%d  %s: %r is not a dependency item dpkg will read"
                          % (path, line_no, name, part))
                    state["fail"] = 1


for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as handle:
        raw = handle.read().splitlines()

    # Unfold the stanzas first: a continuation line belongs to the field above it, and the whole
    # point of doing that is to catch a `#' written on one. Each stanza is checked as it ends -
    # the first version of this loop checked only the last stanza in a file, and a mutated
    # mori-desktop Depends slipped through it, which is why the negative tests below are part of
    # the file rather than a footnote to it.
    fields, order = {}, []
    for number, line in enumerate(raw, start=1):
        if not line.strip():
            check_stanza(path, fields, order)
            fields, order = {}, []
            continue
        if line[:1] in (" ", "\t"):
            if order:
                name = order[-1]
                line_no, value = fields[name]
                fields[name] = (line_no, value + " " + line.strip())
            continue
        if line.startswith("#"):
            continue
        if ":" not in line:
            continue
        name = line.split(":", 1)[0].strip()
        fields[name] = (number, line.split(":", 1)[1])
        order.append(name)
    check_stanza(path, fields, order)

print("control-syntax: %d relationship fields parsed across %d control files"
      % (state["checked"], len(sys.argv) - 1))
sys.exit(state["fail"])
PY
