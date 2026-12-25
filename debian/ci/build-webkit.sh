#!/usr/bin/env bash
# The container half of the WebKit job in .github/workflows/build.yml, run as
# root inside debian:trixie with the workspace at /work and this repository at
# /work/packaging. WebKit is its own job because it takes hours, and its build
# dependencies are installed by the container rather than by the runner. The same
# reason as debian/ci/build-packages.sh, and BUILD, SUITE and PUBLISHED.
set -Eeuo pipefail

apt-get update
apt-get install -y --no-install-recommends \
  build-essential \
  ca-certificates \
  devscripts \
  equivs \
  git \
  xz-utils

git config --global --add safe.directory "*"
packaging/debian/build.sh --install --snapshot --build "$BUILD" cutefish-webkit
