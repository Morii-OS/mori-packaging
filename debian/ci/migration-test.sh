#!/usr/bin/env bash
# Runs the two checks a package rename needs and that no single build can run.
#
# rename-static-check.sh reads metadata. These two read behaviour, and each needs the
# archive as it was before the rename next to the archive as it is after:
#
#   rename-parity.sh  the old package and the new one must install identical file lists.
#                     A rename that moves a file, or that loses the .install beside a
#                     renamed Package: line and installs nothing, is a publishing defect
#                     that no amount of reading control files reliably catches.
#   upgrade-check.sh  a system that already has the old names must reach the new ones by
#                     apt-get dist-upgrade, with the /usr/lib/os-release divert handed to
#                     its new owner and nothing left half-configured. This is the case the
#                     install job cannot cover: it starts from a clean Debian, so no
#                     cutefish-* package is ever present for Provides, Breaks and Replaces
#                     to act on.
#
# So this takes two directories of .debs built from the same sources, indexes each into a
# real apt archive, runs the parity comparison, and runs the upgrade inside a Debian 13
# with both archives mounted read-only.
#
#   debian/ci/migration-test.sh OLD-DEBS NEW-DEBS [WORKDIR]
#
# Environment:
#   SUITE        suite to index both archives under       (default trixie-nightly)
#   RUNNER       command that executes a script in a Debian 13 environment, with this
#                repository and WORKDIR reachable at the same paths. Uses docker when no
#                RUNNER is set and a daemon exists; exits 2 rather than reporting a
#                migration nobody ran.
set -Eeuo pipefail

old_debs=${1:?usage: migration-test.sh OLD-DEBS NEW-DEBS [WORKDIR]}
new_debs=${2:?usage: migration-test.sh OLD-DEBS NEW-DEBS [WORKDIR]}
work=${3:-$(mktemp -d /tmp/mori-migration.XXXXXX)}
suite=${SUITE:-trixie-nightly}
packaging=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

[[ -d $old_debs && -d $new_debs ]] || { echo "both argument must be directories of .deb files" >&2; exit 1; }
[[ -s $packaging/debian/ci/rename-pairs.txt ]] || { echo "no rename-pairs.txt" >&2; exit 1; }
mkdir -p "$work"

echo "== indexing the two archives =="
# apt-ftparchive is in apt-utils, which the build chroot does not carry and which cannot be
# installed while a build holds the dpkg lock. dpkg-scanpackages is in the base image and
# produces the same Packages index; the Release file is written here because apt verifies
# every index against the checksums in it, and a suite without a Release is not a suite.
write_release() {
  command -v md5sum > /dev/null && command -v sha256sum > /dev/null \
    || { echo "need md5sum and sha256sum to write a Release file" >&2; return 1; }
  local repo=$1 suite=$2 dist="$repo/dists/$suite" line
  {
    echo "Origin: Mori migration test"
    echo "Label: Mori migration test"
    echo "Suite: $suite"
    echo "Codename: $suite"
    echo "Date: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S UTC')"
    echo "Architectures: amd64"
    echo "Components: main"
    echo "Description: Two archives built from the same sources, one under each name"
    for algo in MD5 SHA1 SHA256; do
      local field=${algo}sums; [[ $algo == MD5 ]] && field=MD5sum
      echo "$field:"
      for f in main/binary-amd64/Packages main/binary-amd64/Packages.gz; do
        [[ -f "$dist/$f" ]] || continue
        local size; size=$(wc -c < "$dist/$f"); size=${size// /}
        case $algo in
          MD5)   line=$(md5sum   "$dist/$f" | cut -d' ' -f1) ;;
          SHA1)  line=$(sha1sum  "$dist/$f" | cut -d' ' -f1) ;;
          SHA256) line=$(sha256sum "$dist/$f" | cut -d' ' -f1) ;;
        esac
        printf ' %s %s %s\n' "$line" "$size" "$f"
      done
    done
  } > "$dist/Release"
}

for side in old new; do
  src=$old_debs; [[ $side == new ]] && src=$new_debs
  repo="$work/repo-$side"
  rm -rf "$repo"; mkdir -p "$repo/pool/$suite/main" "$repo/dists/$suite/main/binary-amd64"
  # Only the binaries an archive is meant to carry: a build directory also holds dbgsym
  # packages and source artifacts, and indexing those names packages that cannot resolve.
  find "$src" -maxdepth 1 -name '*.deb' ! -name '*-dbgsym_*' -exec cp -t "$repo/pool/$suite/main" {} +
  ( cd "$repo" && dpkg-scanpackages --multiversion "pool/$suite/main" > "dists/$suite/main/binary-amd64/Packages" )
  gzip -9nc "$repo/dists/$suite/main/binary-amd64/Packages" \
    > "$repo/dists/$suite/main/binary-amd64/Packages.gz"
  write_release "$repo" "$suite"
  printf '     %-4s %s packages\n' "$side" "$(find "$repo/pool/$suite/main" -name '*.deb' | wc -l)"
done

echo "== rename parity =="
"$packaging/debian/ci/rename-parity.sh" "$old_debs" "$new_debs" "$packaging/debian/ci/rename-pairs.txt"

echo "== upgrade from the old names =="
# Two ways to reach a Debian 13 userland. CI has a container daemon; a host without one
# supplies RUNNER, a command that runs the given script inside a Debian 13 where this
# repository and the work directory are reachable at the paths given. A chroot qualifies by
# binding both in, which is what /root/bin/p4-chroot.sh does here.
if [[ -n ${RUNNER:-} ]]; then
  # $RUNNER is a command, so it is split on whitespace and the mounts become its arguments;
  # the script path is passed to it rather than sourced here, or the upgrade would run
  # against the host instead of against a clean system.
  read -r -a runner <<< "$RUNNER"
  "${runner[@]}" "$packaging/debian/ci/upgrade-check.sh"
elif command -v docker > /dev/null; then
  docker run --rm \
    -v "$work/repo-old:/repo-old:ro" \
    -v "$work/repo-new:/repo-new:ro" \
    -v "$packaging:/packaging:ro" \
    -e SUITE="$suite" -e SIGNED=trusted=yes -e DEBIAN_FRONTEND=noninteractive \
    debian:trixie bash -euo pipefail /packaging/debian/ci/upgrade-check.sh
else
  echo "neither docker nor RUNNER is available, so the upgrade cannot be tested." >&2
  echo "Refusing to report the migration as verified." >&2
  exit 2
fi

echo "== done: archives under $work =="
