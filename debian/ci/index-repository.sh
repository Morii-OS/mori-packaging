#!/usr/bin/env bash
# The container half of the Index step in the repository job of
# .github/workflows/build.yml: it runs as root inside debian:trixie with the
# workspace at /work, where the downloaded packages, the packages taken from the
# last publish and the output repository are already laid out by the step.
#
# INPUTS is the argument list the step assembled for publish.sh and SIGNING_KEY
# is the ASCII-armoured key, empty until Mori has a key of its own; without one
# the index is left unsigned rather than signed with someone else's.
set -Eeuo pipefail

apt-get update
apt-get install -y --no-install-recommends \
  apt-utils \
  devscripts \
  gnupg \
  xz-utils

if [[ -n "$SIGNING_KEY" ]]; then
  gpg --batch --import <<< "$SIGNING_KEY"
  packaging/debian/publish.sh --sign $INPUTS
else
  packaging/debian/publish.sh $INPUTS
fi
