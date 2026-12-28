#!/usr/bin/env bash
# Runs the Mori release gates in a clean Debian 13, as root, from a clone.
#
# This is the container half of the "Release gates" job in
# .github/workflows/build.yml, and it is also what to run on your own machine:
#
#   docker run --rm -v "$PWD/../.." -w /work debian:trixie \
#     bash -euo pipefail /work/packaging/debian/ci/run-release-gates.sh
#
# Why a container and not the runner: every gate here is a claim about Debian 13, the
# distribution Mori ships. apt, apt-ftparchive, gpgv, dpkg and dbus are what an installed
# Mori has, and a run on the runner host would be a run against Ubuntu's versions of them.
#
# Why the two packages are built first: test-publish-archive.sh and test-iso-archive.sh
# publish and install real .deb files. Without them those two gates silently measure
# nothing, and they are the two that stand between a broken index and a machine that
# cannot boot. debian/build.sh is used rather than a hand-rolled dpkg-buildpackage call,
# so the version stamps in the artifact are the ones a publish would carry.
#
# A missing dependency is a failure, not a skip: an unrun gate must not be able to look
# like a passed one.
set -Eeuo pipefail

work="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$work"

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
  apt-utils \
  ca-certificates \
  curl \
  dbus \
  devscripts \
  dpkg-dev \
  equivs \
  git \
  gnupg \
  python3 \
  python3-dasbus \
  python3-gi \
  xz-utils

# The same list the build job installs, plus the tools the suites shell out to.
command -v apt-ftparchive > /dev/null || { echo "apt-ftparchive is missing: apt-utils did not install" >&2; exit 1; }
command -v gpgv > /dev/null || { echo "gpgv is missing: gnupg did not install" >&2; exit 1; }
command -v dbus-daemon > /dev/null || { echo "dbus-daemon is missing: the D-Bus gate cannot run" >&2; exit 1; }
python3 -c 'import dasbus, gi' \
  || { echo "python3-dasbus or python3-gi is missing: the D-Bus gate cannot run" >&2; exit 1; }

if [[ -z "${GITHUB_ACTIONS:-}" ]]; then
  # A container has no git identity, and dpkg-buildpackage wants one for the changelog.
  git config --global --add safe.directory "*"
  git config --global user.name "${GIT_AUTHOR_NAME:-Mori OS Engineering}" 2>/dev/null || true
  git config --global user.email "${GIT_AUTHOR_EMAIL:-engineering@mori-os.dev}" 2>/dev/null || true
fi

# Native packages, so no source checkout is needed. --install resolves their build
# dependencies from this container's apt, which is the apt an installed Mori uses.
bash ./debian/build.sh --install mori-update mori-archive-keyring

built=0
for deb in out/debian/mori-update_*_all.deb out/debian/mori-archive-keyring_*_all.deb; do
  if [[ -f "$deb" ]]; then
    # debian/ci/test-publish-archive.sh looks for these beside the packaging, which is
    # where a release host would have put them too. They are gitignored, so a clone never
    # carries one; nothing here pretends a copied artifact is a committed one.
    cp -f "$deb" debian/
    built=$((built + 1))
    echo "  artifact  $deb"
  fi
done
if (( built < 2 )); then
  echo "Error: built $built of the 2 packages the archive gates publish." >&2
  exit 1
fi

# --ci, because a clone has neither the archive secret key nor a second archive to upgrade
# from, and this job must not pretend otherwise. The same script under --release is what
# the signing host runs before a publish; docs/APT-KEY-CUSTODY.md is where that is written.
bash debian/ci/release-gates.sh --ci
