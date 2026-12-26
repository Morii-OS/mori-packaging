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
set -Eeuo pipefail

old=${OLD_REPO:-/repo-old}
new=${NEW_REPO:-/repo-new}
signed=${SIGNED:-trusted=yes}
suite=${SUITE:?SUITE is not set}

echo "== step 1: install the desktop under its old names =="
echo "deb [$signed] file:$old $suite main" > /etc/apt/sources.list.d/desktop.list
apt-get update
apt-get install -y cutefish-desktop
dpkg -l cutefish-desktop cutefish-release cutefish-icon-theme 2>/dev/null | grep '^ii' \
  || { echo "the old-name install did not take" >&2; exit 1; }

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

echo "== step 3: assert the transaction moved the names and broke nothing =="
fail=0
check() { if ! eval "$2"; then echo "FAIL $1" >&2; fail=1; else echo "ok   $1"; fi; }

check "mori-desktop is installed"        'dpkg -l mori-desktop 2>/dev/null | grep -q "^ii"'
check "mori-release is installed"        'dpkg -l mori-release 2>/dev/null | grep -q "^ii"'
check "mori-icon-theme is installed"     'dpkg -l mori-icon-theme 2>/dev/null | grep -q "^ii"'
check "mori-wallpapers is installed"     'dpkg -l mori-wallpapers 2>/dev/null | grep -q "^ii"'
check "mori-qt-plugins is installed"     'dpkg -l mori-qt-plugins 2>/dev/null | grep -q "^ii"'
check "cutefish-desktop is gone"         '! dpkg -l cutefish-desktop 2>/dev/null | grep -q "^ii"'
check "cutefish-release is gone"         '! dpkg -l cutefish-release 2>/dev/null | grep -q "^ii"'
check "cutefish-icon-theme is gone"      '! dpkg -l cutefish-icon-theme 2>/dev/null | grep -q "^ii"'
check "nothing is left half-installed"   'test -z "$(dpkg --audit 2>&1)"'
check "apt is satisfied"                 'apt-get check'

# /usr/lib/os-release is a divert, not a file the package simply owns, and it is the
# one place a rename can leave something behind that no later upgrade clears: an orphan
# divert recorded against a package that is no longer installed keeps the path diverted
# forever and nothing is left to remove it.
check "the system still identifies as Mori" 'test "$(sed -n "s/^ID=//p" /usr/lib/os-release)" = mori'
check "os-release is Mori content, not Debian's" 'grep -q "^NAME=\"Mori OS\"" /usr/lib/os-release'
check "the divert survived with exactly one owner" \
      'dpkg-divert --list /usr/lib/os-release | grep -q "by mori-release"'
check "no divert is recorded against the old name" \
      '! dpkg-divert --list | grep -q "by cutefish-release"'

echo "== step 4: a third-party package that still depends on an old name =="
# The other half of why Provides exists: software Mori does not build may name the old
# package. It has to keep resolving, and resolve to the Mori package rather than
# pulling the old name back in beside it.
mkdir -p /tmp/revdeps/mori-only-dep/debian/source
cat > /tmp/revdeps/mori-only-dep/debian/control <<'EOF'
Source: mori-reverse-dep-probe
Section: misc
Priority: optional
Maintainer: Mori OS <devel@morii-os.invalid>
Build-Depends: debhelper-compat (= 13)
Standards-Version: 4.7.2

Package: mori-reverse-dep-probe
Architecture: all
Depends: cutefish-icon-theme
Description: probe
 A package that still names the old icon theme, for the resolution test.
EOF
printf '3.0 (native)\n' > /tmp/revdeps/mori-only-dep/debian/source/format
echo "mori-reverse-dep-probe (1.0) unstable; urgency=low" > /tmp/revdeps/mori-only-dep/debian/changelog
echo "" >> /tmp/revdeps/mori-only-dep/debian/changelog
echo " -- Mori OS <devel@morii-os.invalid>  Thu, 01 Jan 2026 00:00:00 +0000" >> /tmp/revdeps/mori-only-dep/debian/changelog
( cd /tmp/revdeps/mori-only-dep && dpkg-buildpackage -us -uc -b -tc >/dev/null )
deb=$(find /tmp/revdeps -maxdepth 1 -name 'mori-reverse-dep-probe_*.deb' | head -1)
[[ -n "$deb" ]] || { echo "the probe package was not built" >&2; exit 1; }
check "a Depends on the old name still resolves" \
      "apt-get install -y '$deb' 2>&1 | grep -qiE 'mori-icon-theme|already installed'"
check "resolving the old name did not bring it back" \
      '! dpkg -l cutefish-icon-theme 2>/dev/null | grep -q "^ii"'

dpkg -l | awk '$1 ~ /^ii/ && ($2 ~ /^cutefish/ || $2 ~ /^mori/) { print $1, $2, $3 }' | sort

exit "$fail"
