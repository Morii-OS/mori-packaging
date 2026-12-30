#!/usr/bin/env bash
# Upgrades a system installed under the old package names into the renamed ones.
#
# This is the case a transitional can silently break and the case the install job does
# not cover: that job starts from a clean Debian and installs the whole index, so
# nothing named cutefish-* is ever present for the Provides, Breaks and Replaces to
# act on. It is also the case that matters, because a person who installed Mori from
# an earlier nightly, or Cutefish from upstream, is the one whose apt transaction has
# to resolve rather than refuse.
#
# Runs as root inside a clean Debian 13 with two repositories mounted read-only:
#
#   /repo-old   an archive that carries the cutefish-* names
#   /repo-new   an archive that carries the mori-* names
#
# SUITE is the suite inside both, and SIGNED how apt is told to trust them.
#
# MORI_RENAME_PAIRS names the pair list. It defaults to the checked-in rename-pairs.txt, and
# migration-test.sh points it at the subset of pairs still pending between the two archives it was
# given: rename-pairs.txt is the whole history of the migration, so a release that performs none of
# the remaining ones has nothing left to compare, and asserting against the history would report a
# rename that happened two releases ago as a defect of this one.
set -Eeuo pipefail

old=${OLD_REPO:-/repo-old}
new=${NEW_REPO:-/repo-new}
signed=${SIGNED:-trusted=yes}
suite=${SUITE:?SUITE is not set}
pairs=${MORI_RENAME_PAIRS:-"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/rename-pairs.txt"}
[[ -s $pairs ]] || { echo "no readable rename pair list at $pairs" >&2; exit 1; }

# payload_of <package>: how many real files that name owns outside its documentation directory.
#
# Which name carries the files is the whole question a rename has to answer, and `dpkg -l` cannot
# answer it: a stand-in that owns nothing and a package that owns the desktop both read as "ii".
# So the count is taken from the file list, skipping directories, which is what makes the
# assertions below about the system rather than about the package database.
payload_of() {
  local n=0 f
  while IFS= read -r f; do
    if [[ -f $f && $f != /usr/share/doc/* ]]; then n=$((n + 1)); fi
  done < <(dpkg -L "$1" 2>/dev/null)
  printf '%s' "$n"
}

# installed <package>: whether that name is configured. Written with dpkg-query rather than
# `dpkg -l | grep -q` because this script runs under pipefail, and a grep that stops at its first
# match kills the writer and turns a true answer into a failed test.
installed() { [[ $(dpkg-query -W -f '${Status}' "$1" 2>/dev/null || true) == "install ok installed" ]]; }

echo "== step 0: a source list this run owns =="
# A rerun of this check inherits whatever the last one mounted. If the renamed archive is still in
# the list while step 1 installs, step 1 installs the stand-in instead of the old package and the
# test measures the rename against itself, so the list is written from scratch. Debian's own source
# lives in /etc/apt/sources.list and is left alone.
rm -f /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources

echo "== step 1: install the desktop under its old names =="
echo "deb [$signed] file:$old $suite main" > /etc/apt/sources.list.d/desktop.list
apt-get update
apt-get install -y cutefish-desktop
dpkg -l cutefish-desktop cutefish-release cutefish-icon-theme 2>/dev/null | grep '^ii' \
  || { echo "the old-name install did not take" >&2; exit 1; }
# The install job above proves the names resolved; this proves something was actually delivered,
# which is the baseline every payload count in step 3 is measured against.
payload_before=$(payload_of cutefish-icon-theme)
echo "before: cutefish-icon-theme owns $payload_before files"
(( payload_before > 0 )) || { echo "step 1 installed an icon theme that owns no files" >&2; exit 1; }

# What the divert looked like before the transaction, so the comparison afterwards is
# about the rename and not about the file.
divert_before=$(dpkg-divert --list /usr/lib/os-release | tr -d ' \n')
osrelease_before=$(sed -n 's/^ID=//p' /usr/lib/os-release)
echo "before: divert=$divert_before id=$osrelease_before"

echo "== step 2: dist-upgrade against the renamed archive, keeping the old one =="
# Both archives stay enabled on purpose. An upgrade that can only resolve when the old
# names have vanished from the index is an upgrade no published archive performs,
# because publishing keeps a suite's history rather than replacing it in place.
echo "deb [$signed] file:$new $suite main" > /etc/apt/sources.list.d/mori.list
apt-get update
apt-get dist-upgrade -y

echo "== step 3: assert the transaction moved the payload and broke nothing =="
fail=0
check() { if ! eval "$2"; then echo "FAIL $1" >&2; fail=1; else echo "ok   $1"; fi; }

# transitional <old> <new>: the old name survived the upgrade and survived it as nothing.
#
# An earlier version of this check asserted the old names were gone afterwards. They are not, and
# they must not be: the point of a transitional is to stay installed so that a package Mori does
# not rebuild can keep naming the old one. What has to be true instead is that the surviving name
# carries no files, is pinned to the Mori package that does, and would leave on its own. Each
# reason is printed, because "FAIL" on its own does not say which of those a rename broke.
transitional() {
  local oldpkg=$1 newpkg=$2 section version dep
  installed "$oldpkg" || { echo "     $oldpkg is not installed, so nothing stands in for it"; return 1; }
  section=$(dpkg-query -W -f '${Section}' "$oldpkg")
  [[ $section == oldlibs ]] || { echo "     $oldpkg is in section '$section', not oldlibs"; return 1; }
  version=$(dpkg-query -W -f '${Version}' "$oldpkg")
  [[ $version == "$(dpkg-query -W -f '${Version}' "$newpkg")" ]] \
    || { echo "     $oldpkg is $version while $newpkg is $(dpkg-query -W -f '${Version}' "$newpkg")"; return 1; }
  dep=$(dpkg-query -W -f '${Depends}' "$oldpkg")
  [[ $dep == *"$newpkg"* ]] || { echo "     $oldpkg does not Depend on $newpkg (Depends: ${dep:-none})"; return 1; }
  [[ $(payload_of "$oldpkg") -eq 0 ]] \
    || { echo "     $oldpkg still owns $(payload_of "$oldpkg") files outside its documentation"; return 1; }
  [[ $(payload_of "$newpkg") -gt 0 ]] \
    || { echo "     $newpkg owns no files, so the payload went nowhere"; return 1; }
  return 0
}

while read -r oldpkg newpkg; do
  [[ -z "$oldpkg" || "$oldpkg" == \#* ]] && continue
  check "$oldpkg -> $newpkg: name survived, payload moved" "transitional '$oldpkg' '$newpkg'"
done < "$pairs"

check "nothing is left half-installed"   'test -z "$(dpkg --audit 2>&1)"'
check "apt is satisfied"                 'apt-get check'

# /usr/lib/os-release is a divert, not a file the package simply owns, and it is the
# one place a rename can leave something behind that no later upgrade clears: an orphan
# divert recorded against a package that is no longer installed keeps the path diverted
# forever and nothing is left to remove it.
check "the system still identifies as Mori" 'test "$(sed -n "s/^ID=//p" /usr/lib/os-release)" = mori'
check "os-release is Mori content, not Debian's" 'grep -q "^NAME=\"Mori OS\"" /usr/lib/os-release'
check "the divert survived with exactly one owner" \
      '[[ $(dpkg-divert --list /usr/lib/os-release) == *"by mori-release"* ]]'
check "no divert is recorded against the old name" \
      '[[ $(dpkg-divert --list /usr/lib/os-release) != *"by cutefish-release"* ]]'

echo "== step 4: a third-party package that still depends on an old name =="
# The other half of why the old names are kept: software Mori does not build may name the old
# package. It has to keep resolving, and resolve to the Mori package rather than pulling the old
# payload back in beside it.
#
# The probe is assembled with dpkg-deb rather than built from a debian/ directory on purpose: this
# is a dependency-resolution question, not a compilation one, and the test system is a plain Debian
# with no build-essential, so a build would fail for the wrong reason and say nothing about renames.
probe=/tmp/revdeps/mori-reverse-dep-probe_1.0_all.deb
mkdir -p /tmp/revdeps/probe/DEBIAN
cat > /tmp/revdeps/probe/DEBIAN/control <<'EOF'
Package: mori-reverse-dep-probe
Version: 1.0
Architecture: all
Maintainer: Mori OS <devel@morii-os.invalid>
Depends: cutefish-icon-theme
Description: probe of a dependency that still names the old package
 Installed by debian/ci/upgrade-check.sh to prove the old name still resolves.
EOF
dpkg-deb --build --root-owner-group /tmp/revdeps/probe "$probe" > /dev/null
check "a Depends on the old name still resolves" \
      "apt-get install -y '$probe' > /tmp/revdeps/probe.log 2>&1 && installed mori-reverse-dep-probe"
check "resolving it did not put the old payload back" \
      '[[ $(payload_of cutefish-icon-theme) -eq 0 ]]'
check "and the Mori package is what carries the files" \
      'installed mori-icon-theme && [[ $(payload_of mori-icon-theme) -gt 0 ]]'

echo "== step 5: the stand-ins leave on their own =="
# A transitional that has to be removed by hand is a transitional nobody removes. apt treats
# section oldlibs as not required, so autoremove should be enough - though only for the names
# nothing still installed happens to name, which is a fact about the rest of the archive rather
# than about the rename: cutefish-wallpapers stays while cutefish-settings is still a 1.0 package
# that Depends on it by name.
removed=$(apt-get -s autoremove | awk '/^Remv /{ print $2 }' | sort | tr '\n' ' ')
echo "     autoremove would remove: ${removed:-nothing}"
apt-get -y autoremove --purge > /tmp/revdeps/autoremove.log 2>&1
check "the stand-ins are automatically removable" 'test -n "$removed"'
check "removing them left nothing half-configured" 'test -z "$(dpkg --audit 2>&1)"'
check "removing them left apt satisfied"           'apt-get check'
check "the icon theme is still on disk afterwards" '[[ $(payload_of mori-icon-theme) -gt 0 ]]'
check "the divert outlived them"                   '[[ $(dpkg-divert --list /usr/lib/os-release) == *"by mori-release"* ]]'

dpkg -l | awk '$1 ~ /^ii/ && ($2 ~ /^cutefish/ || $2 ~ /^mori/) { print $1, $2, $3 }' | sort

exit "$fail"
