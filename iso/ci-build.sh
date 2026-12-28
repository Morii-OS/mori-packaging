#!/usr/bin/env bash
# The container half of the build job in .github/workflows/iso.yml. It runs as
# root inside debian:trixie with the checkout mounted at /work and the working
# directory at /work/iso, so live-build reads the configuration here and writes
# the image back into the same directory the step chowns afterwards. NAME is the
# file name the job settled on.
#
# A file rather than a quoted script in the workflow for the reason given in
# debian/ci/build-packages.sh.
set -Euxo pipefail

apt-get update
apt-get install -y --no-install-recommends \
  apt-utils \
  ca-certificates \
  curl \
  live-build

./build.sh "$NAME"
