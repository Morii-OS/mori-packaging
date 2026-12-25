#!/usr/bin/env bash
# The container half of the install job in .github/workflows/build.yml. It runs
# as root inside debian:trixie with the built repository mounted read-only at
# /repo and this repository at /packaging; SIGNED is how apt is told to trust it
# and SUITE the suite inside it.
#
# Installing everything the index offers is the point of this job: a package
# whose dependency Mori does not build fails here rather than on a developer's
# machine. cutefish-desktop is the one left out, because it depends on
# cutefish-plymouth-theme and Mori has no sources for that; see
# debian/plymouth-theme/MISSING.md. Bring it back when the theme exists or the
# dependency goes.
set -Eeuo pipefail

echo "deb [$SIGNED] file:/repo $SUITE main" > /etc/apt/sources.list.d/mori.list
apt-get update

arch="$(dpkg --print-architecture)"
index="/repo/dists/$SUITE/main/binary-$arch/Packages"
if [[ ! -s "$index" ]]; then
  echo "No package index at $index." >&2
  exit 1
fi
packages="$(sed -n "s/^Package: //p" "$index" | grep -vx cutefish-desktop | sort -u | tr "\\n" " ")"
echo "Installing: $packages"
apt-get install -y $packages
dpkg -l | grep cutefish
