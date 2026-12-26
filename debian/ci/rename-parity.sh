#!/usr/bin/env bash
# Proves that a package rename moved no files.
#
# A rename that changes what a package is called and nothing else is the safe kind,
# and it is also the kind that silently goes wrong: dh installs into a directory
# named after the binary package, so renaming a Package: stanza without renaming its
# .install file, its triggers, its maintainer scripts or its alternatives leaves a
# package that installs, claims to be Mori, and owns no files at all.
#
# The check is the file lists. OLD and NEW are directories of .deb files, one built
# with the old name and one with the new, from the same sources:
#
#   debian/ci/rename-parity.sh old-debs new-debs pairs.txt
#
# pairs.txt holds "<old binary> <new binary>" per line. For every pair, the two
# archives must contain exactly one package each, and their installed file lists must
# be identical. A pair whose old package is missing is an error, not a skip: it means
# the run did not build the thing it claims to compare.
set -Eeuo pipefail

old=${1:?usage: rename-parity.sh OLD-DEBS NEW-DEBS PAIRS}
new=${2:?usage: rename-parity.sh OLD-DEBS NEW-DEBS PAIRS}
pairs=${3:?usage: rename-parity.sh OLD-DEBS NEW-DEBS PAIRS}

[[ -d "$old" && -d "$new" && -s "$pairs" ]] || { echo "need two directories and a non-empty pairs file" >&2; exit 1; }

fail=0

# paths <dir> <package>: every entry of that package's one .deb, unnormalised.
#
# dpkg-deb prints a symlink as "<mode> <owner> <size> <date> ./link -> target", so the last field
# of such a line is the link's other end and not its own path. Reading $NF alone would compare
# only where links point, and an icon theme is mostly links: two archives could then agree while
# every link had moved. The path is the field before " -> ", which only a symlink line has, so
# both halves are kept and a file whose name contains those characters is still read as a path.
paths() {
  local dir=$1 package=$2 deb count
  count=$(find "$dir" -maxdepth 1 -name "${package}_*.deb" | wc -l)
  if (( count != 1 )); then
    echo "expected exactly one ${package}_*.deb in $dir, found $count" >&2
    return 1
  fi
  deb=$(find "$dir" -maxdepth 1 -name "${package}_*.deb")
  dpkg-deb -c "$deb" | awk '{
    prefix = $0; link = ""
    if ($1 ~ /^l/ && match($0, / -> /)) { link = substr($0, RSTART + 4); prefix = substr($0, 1, RSTART - 1) }
    n = split(prefix, field, " ")
    print field[n] (link == "" ? "" : " -> " link)
  }'
}

# normalize <list> <package>: the doc-directory substitution applied to an already-captured list,
# sorted so diff sees a stable order.
#
# One path is allowed to differ, and it is the one a rename cannot avoid: Debian policy names
# the documentation directory after the binary package, so /usr/share/doc/cutefish-qt-plugins
# becomes /usr/share/doc/mori-qt-plugins whether or not anything else moved. Leaving the old
# name there would be worse than the difference - it is the one directory every installed system
# shows to anyone who runs `ls /usr/share/doc`. The substitution is therefore anchored to that
# prefix and to nothing else, so a payload file that moved, changed name or disappeared is still
# a failure, and the doc pair is printed on the ok line rather than assumed away.
normalize() {
  printf '%s\n' "$1" | grep -v '^\./$' \
    | sed "s|^\./usr/share/doc/${2}/|./usr/share/doc/@DOC@/|" | sort
}

# docdir <list> <package>: succeeds when an already-captured list carries the package's own
# documentation directory, which the normalisation above is only ever meant to stand in for.
#
# Grepping here would be a mistake as much as a style point: this script runs under pipefail, and
# grep -q stops reading at its first match, which makes dpkg-deb die of a broken pipe and turns a
# list that does contain the directory into a failed test. The list is passed in, so there is no
# pipeline left to break.
docdir() {
  local line
  while IFS= read -r line; do
    [[ $line == "./usr/share/doc/${2}/" ]] && return 0
  done <<< "$1"
  return 1
}

while read -r oldpkg newpkg; do
  [[ -z "$oldpkg" || "$oldpkg" == \#* ]] && continue
  if ! oldraw=$(paths "$old" "$oldpkg") || ! newraw=$(paths "$new" "$newpkg"); then
    fail=1
    continue
  fi
  if ! oldlist=$(normalize "$oldraw" "$oldpkg") || ! newlist=$(normalize "$newraw" "$newpkg"); then
    fail=1
    continue
  fi
  if [[ -z "$oldlist" ]]; then
    echo "FAIL $oldpkg: installs no files, so there is nothing to compare" >&2
    fail=1
    continue
  fi
  if ! diff -q <(printf '%s\n' "$oldlist") <(printf '%s\n' "$newlist") >/dev/null; then
    echo "FAIL $oldpkg -> $newpkg: the installed file lists differ" >&2
    diff <(printf '%s\n' "$oldlist") <(printf '%s\n' "$newlist") | sed 's/^/    /' >&2
    fail=1
    continue
  fi
  # Without this the normalisation could be comparing an absence with an absence and call it a
  # match: a package that ships no documentation directory at all is a packaging defect of its own.
  if ! docdir "$oldraw" "$oldpkg" || ! docdir "$newraw" "$newpkg"; then
    echo "FAIL $oldpkg -> $newpkg: one of the two ships no /usr/share/doc/$oldpkg or /usr/share/doc/$newpkg" >&2
    fail=1
    continue
  fi
  printf 'ok   %-28s -> %-24s %s files  (doc: /usr/share/doc/%s -> /usr/share/doc/%s)\n' \
    "$oldpkg" "$newpkg" "$(printf '%s\n' "$oldlist" | wc -l)" "$oldpkg" "$newpkg"
done < "$pairs"

exit "$fail"
