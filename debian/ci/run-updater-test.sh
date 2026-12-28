#!/usr/bin/env bash
# The container half of the "Updater test" step in the repository job of
# .github/workflows/build.yml: it runs as root inside debian:trixie with the
# workspace at /work, this repository at /work/packaging, and the packages from the
# build jobs downloaded to /work/out.
#
# It exists so the updater is tested against the archive layout and the keyring that
# the same run produced, rather than against files written for the test. It is a file
# rather than an inlined run block for the reason build-packages.sh gives: a quoted
# script handed to bash -c '...' ends at its first apostrophe.
set -Eeuo pipefail

apt-get update
apt-get install -y --no-install-recommends \
  apt-utils \
  build-essential \
  ca-certificates \
  debhelper \
  devscripts \
  dpkg-dev \
  gnupg \
  xz-utils

cd /work
exec packaging/debian/ci/test-mori-update.sh
