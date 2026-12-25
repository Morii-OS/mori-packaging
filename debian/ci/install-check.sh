#!/usr/bin/env bash
# The container half of the install job in .github/workflows/build.yml. It runs
# as root inside debian:trixie with the built repository mounted read-only at
# /repo and this repository at /packaging; SIGNED is how apt is told to trust it
# and SUITE the suite inside it.
#
# Installing everything the index offers is the point of this job: a package
# whose dependency Mori does not build fails here rather than on a developer's
# machine. That includes cutefish-desktop, which it did not use to. The
# metapackage hard-depends on a Plymouth theme and Mori had none, so the job
# skipped it and the desktop was never proven installable. mori-plymouth-theme
# closed that gap; if this job starts failing on the metapackage again, the
# answer is a package Mori does not build, not another line of grep.
set -Eeuo pipefail

echo "deb [$SIGNED] file:/repo $SUITE main" > /etc/apt/sources.list.d/mori.list
apt-get update

arch="$(dpkg --print-architecture)"
index="/repo/dists/$SUITE/main/binary-$arch/Packages"
if [[ ! -s "$index" ]]; then
  echo "No package index at $index." >&2
  exit 1
fi
packages="$(sed -n "s/^Package: //p" "$index" | sort -u | tr "\\n" " ")"
echo "Installing: $packages"
apt-get install -y $packages
dpkg -l | grep -E 'cutefish|mori' || true
# The metapackage is only really installed if apt is left with nothing broken
# behind it, which is the state that killed run 51797410437. dpkg --audit exits
# non-zero when it finds something, so its status cannot be the branch here.
if ! broken="$(dpkg --audit 2>&1)"; then
  echo "dpkg --audit failed:" >&2
  printf '%s\n' "$broken" >&2
  exit 1
fi
if [[ -n "$broken" ]]; then
  echo "dpkg --audit reports broken packages:" >&2
  printf '%s\n' "$broken" >&2
  exit 1
fi
apt-get check
