#!/usr/bin/env bash
# The container half of the build job in .github/workflows/build.yml: it runs as
# root inside debian:trixie, with the workspace mounted at /work and this
# repository at /work/packaging, so build.sh finds the projects beside it.
#
# It is a file rather than a quoted script in the workflow because a run block
# written as bash -c '...' ends at the first apostrophe inside it — including one
# in a comment — and the rest of the script then runs on the runner host instead
# of in the container. Needs BUILD, PROJECTS, REUSE, SUITE and PUBLISHED.
set -Eeuo pipefail

apt-get update
apt-get install -y --no-install-recommends \
  build-essential \
  ca-certificates \
  curl \
  devscripts \
  equivs \
  git \
  minisign \
  xz-utils

# cutefish-ghostty-vt builds with a pinned Zig, which Debian does not package.
export PATH="$(packaging/debian/cutefish-ghostty-vt/fetch-zig.sh /opt):$PATH"

# Build dependencies that are not built here come from the last Mori publish.
# Upstream's archive is never used for this: apt sources pointing at it would
# build Mori packages against cutefishos ones and hide which code went in.
if [[ -n "$REUSE" ]]; then
  if [[ -z "$PUBLISHED" ]]; then
    echo "The run wants packages from an earlier publish, but no Mori archive is configured." >&2
    exit 1
  fi
  curl -fsSL -o /usr/share/keyrings/mori-archive.asc "$PUBLISHED/cutefish.asc"
  echo "deb [signed-by=/usr/share/keyrings/mori-archive.asc] $PUBLISHED $SUITE main" \
    > /etc/apt/sources.list.d/mori.list
  apt-get update
fi

git config --global --add safe.directory "*"
packaging/debian/build.sh --install --snapshot --build "$BUILD" $PROJECTS
