#!/usr/bin/env bash
# Indexes the packages this run built into a **scratch** APT repository, so that the
# install job can test what a system does with them on a run that has no signing key.
#
# It runs as root inside debian:trixie with the workspace at /work: the downloaded
# packages under /work/out, this repository at /work/packaging, and the tree written to
# /work/repo. SUITE is the suite inside it.
#
# This is deliberately not the publish path. `--sign` is absent because the secret does
# not exist here, and nothing in this script can reach a bucket: the Publish job is gated
# on a dispatch with the publish box ticked, and it runs after the install job, which is
# the only job that uses this tree. So an unsigned archive stays exactly what index-repository.sh
# says it is - a scratch one that mori-update refuses - and the install test stops being
# something that can only happen on a host with the key.
#
# What that buys is the point. Until now the whole index of a release branch was installed
# by no one unless a person with the archive key ran a job: dependency closure, file
# ownership, a package that owns no files at all, and a system that forgets every password
# it was told to save were all invisible on an ordinary run.
set -Eeuo pipefail

: "${SUITE:?SUITE is not set}"

apt-get update
apt-get install -y --no-install-recommends apt-utils devscripts xz-utils

if [[ ! -d /work/repo ]]; then
  echo "/work/repo is not there; the step should have made it before starting the container." >&2
  exit 1
fi

# Mori ships AMD64 only, so there is one input directory and no loop over architectures.
# The same test is applied here as in the repository job: a directory of .deb files with no
# .changes beside them makes publish.sh copy nothing at all.
input="/work/out/packages-amd64"
if ! compgen -G "$input/*.changes" > /dev/null; then
  echo "No .changes under $input, so there is nothing to index." >&2
  ls -1 /work/out 2>&1 | sed 's/^/  /' >&2
  exit 1
fi

/work/packaging/debian/publish.sh "$SUITE" /work/repo "$input"

# Read back what came out, rather than trusting the exit status: an index that lists no
# package installs nothing, and the test after this one would pass on an empty desktop.
index="/work/repo/dists/$SUITE/main/binary-amd64/Packages"
if [[ ! -s $index ]]; then
  echo "publish.sh wrote no binary index at $index." >&2
  exit 1
fi
count="$(sed -n 's/^Package: //p' "$index" | sort -u | wc -l)"
if (( count == 0 )); then
  echo "$index names no package." >&2
  exit 1
fi
echo "==> indexed $count packages into $SUITE"

if [[ -f "/work/repo/dists/$SUITE/InRelease" ]]; then
  echo "Error: a scratch repository came out signed, which is not what this script is for." >&2
  exit 1
fi
echo "==> unsigned on purpose: install-check.sh asserts that mori-update refuses this tree"

for name in mori-desktop mori-update mori-archive-keyring; do
  if ! grep -qx "Package: $name" "$index"; then
    echo "Error: the scratch index does not offer $name, so the install test would prove nothing." >&2
    exit 1
  fi
done
echo "==> mori-desktop, mori-update and mori-archive-keyring are all in it"
