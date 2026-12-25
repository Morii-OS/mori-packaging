#!/usr/bin/env bash
# Resolve which repository a project named in "versions" is built from, and the
# directory its sources live in.
#
# Mori renamed several repositories on the move from cutefishos to Morii-OS, so
# a project is not spelled the same in "versions", on disk and on GitHub. That
# pairing is written down once, in project-map, and this script is how anything
# outside build.sh reads it. The directory name is also the repository name,
# because the workspace clones each Mori repository under its own name.
#
#   debian/project-source.sh settings
#     -> https://github.com/Morii-OS/mori-settings.git    settings
#
# Exit status:
#   0  resolved, prints "<url>\t<directory>"
#   3  nothing to resolve: no Mori source repository, or the project is built
#      without a checkout at all
#   4  the project is not in versions
set -euo pipefail

PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORG="${MORI_ORG:-Morii-OS}"
project="${1:?usage: project-source.sh <project-name>}"

[[ "$project" != *[!A-Za-z0-9._-]* ]] || { echo "invalid project name: $project" >&2; exit 4; }

grep -qs "^$project " "$PACKAGING/versions" \
  || { echo "$project is not in $PACKAGING/versions" >&2; exit 4; }

# A documented gap must be reported, never quietly pointed at upstream.
if [[ -f "$PACKAGING/debian/$project/MISSING.md" ]]; then
  echo "$project has no Mori source repository; see debian/$project/MISSING.md" >&2
  exit 3
fi

# These two are built from the packaging tree or from pinned tarballs.
if [[ -f "$PACKAGING/debian/$project/upstream" ]] \
   || grep -qs native "$PACKAGING/debian/$project/debian/source/format" 2>/dev/null; then
  echo "$project is built without a source checkout" >&2
  exit 3
fi

# An absent map means every directory carries its project's own name, which is
# how an unrenamed upstream workspace looks.
dir="$(awk -v p="$project" '$1 == p { print $2; exit }' "$PACKAGING/project-map" 2>/dev/null || true)"
dir="${dir:-$project}"
printf 'https://github.com/%s/%s.git\t%s\n' "$ORG" "$dir" "$dir"
