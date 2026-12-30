#!/usr/bin/env bash
# Runs the migration checks no single build can run, and picks the one this release needs.
#
# rename-static-check.sh reads metadata. The checks here read behaviour, and the rename
# ones need the archive as it was before the rename next to the archive as it is after:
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
# The second shape is the one a release that renames nothing needs, and it is the shape 1.4 is:
#
#   upgrade-same-names.sh  a system already on the previous version must reach this one under the
#                          same names. The gate decides which half applies from the archives it was
#                          given rather than from a flag, so a release cannot skip it by leaving a
#                          variable unset: with no pending rename the same-name upgrade must run,
#                          and running it needs a seed and a target version, without which the gate
#                          exits 2.
#
# Environment:
#   SUITE                  suite to index both archives under  (default trixie-nightly)
#   SIGNED                 how apt is told to trust them       (default trusted=yes)
#   RUNNER                 command that executes a script in a Debian 13 environment, with this
#                          repository and WORKDIR reachable at the same paths. Uses docker when no
#                          RUNNER is set and a daemon exists; exits 2 rather than reporting a
#                          migration nobody ran.
#   MORI_UPGRADE_SEED      packages to start the same-name upgrade from (required when no rename is
#                          pending)
#   MORI_EXPECT_VERSION_ID version /usr/lib/os-release must report afterwards (same condition)
#
# Both halves fail loudly. What they must never do is report a migration nobody ran.
set -Eeuo pipefail

old_debs=${1:?usage: migration-test.sh OLD-DEBS NEW-DEBS [WORKDIR]}
new_debs=${2:?usage: migration-test.sh OLD-DEBS NEW-DEBS [WORKDIR]}
work=${3:-$(mktemp -d /tmp/mori-migration.XXXXXX)}
suite=${SUITE:-trixie-nightly}
signed=${SIGNED:-trusted=yes}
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
    # The field names are Debian's, not "<ALGO>sums": apt reads MD5Sum:, SHA1: and SHA256:, and a
    # section named SHA256sums: is simply absent, which leaves a suite whose only checksum is MD5 -
    # something apt warns about ("No Hash entry ... considered strong enough") and installs anyway.
    for algo in MD5 SHA1 SHA256; do
      local field
      case $algo in
        MD5)    field=MD5Sum ;;
        SHA1)   field=SHA1 ;;
        SHA256) field=SHA256 ;;
      esac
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

echo "== which of the recorded renames are pending between these archives =="
# rename-pairs.txt is the migration's history, not this release's diff. A pair is pending only
# where the old name in the old archive still carries files: once a rename has been published, the
# old name survives as an oldlibs stand-in owning nothing, and comparing that stand-in against the
# new package would report a rename Mori completed in an earlier release as a defect of this one.
# That is exactly what happened when this was first run against 1.3 beside 1.4: 1.4 renames nothing,
# and the parity comparison "failed" with 2464 files added and none removed, because it was reading
# a 1.3 stand-in as if it were the pre-rename package.
pending="$work/rename-pairs-pending.txt"
: > "$pending"

# payload_entries <dir> <package>: the real files that one .deb would lay down, excluding
# directories and the documentation directory policy names after the binary package. Same
# path extraction rename-parity.sh uses, so the two cannot disagree about what a file is.
payload_entries() {
  local dir=$1 package=$2 deb
  deb=$(find "$dir" -maxdepth 1 -name "${package}_*.deb" -print -quit)
  [[ -n $deb ]] || return 1
  dpkg-deb -c "$deb" | awk '{
    prefix = $0; link = ""
    if ($1 ~ /^l/ && match($0, / -> /)) { link = substr($0, RSTART + 4); prefix = substr($0, 1, RSTART - 1) }
    n = split(prefix, field, " ")
    path = field[n]
    if ($1 !~ /^d/ && path !~ /^\.?\/usr\/share\/doc\// && path !~ /^usr\/share\/doc\//) print path
  }'
}

while read -r oldpkg newpkg; do
  [[ -z "$oldpkg" || "$oldpkg" == \#* ]] && continue
  old_n=$(payload_entries "$old_debs" "$oldpkg" | wc -l) || old_n=0
  new_n=$(payload_entries "$new_debs" "$newpkg" | wc -l) || new_n=0
  # The old side alone decides. A pair whose old name still carries files is one this release has
  # to be checked on even if the new name is missing from the build, because that is the defect
  # rename-parity.sh exists to catch - a renamed Package: line whose .install was left behind, so
  # the new package installs and owns nothing. Skipping it for want of a new package would let the
  # very failure this gate guards against read as "no rename is pending".
  if [[ ${old_n:-0} -gt 0 ]]; then
    printf '%s %s\n' "$oldpkg" "$newpkg" >> "$pending"
    printf '     pending   %-24s %s files -> %-24s %s\n' "$oldpkg" "$old_n" "$newpkg" \
      "$([[ $(find "$new_debs" -maxdepth 1 -name "${newpkg}_*.deb" -print -quit) ]] && printf '%s files' "$new_n" || printf absent)"
  else
    # "absent" and "0 files" are different answers and say different things: a name the old archive
    # never carried is not a rename Mori settled, it is a pair these archives do not describe.
    old_seen=$(find "$old_debs" -maxdepth 1 -name "${oldpkg}_*.deb" -print -quit); new_seen=$(find "$new_debs" -maxdepth 1 -name "${newpkg}_*.deb" -print -quit)
    printf '     %-13s %-24s %s, %-24s %s\n' \
      "$([[ -n $old_seen ]] && printf settled || printf not-described)" "$oldpkg" \
      "$([[ -n $old_seen ]] && printf '0 files' || printf absent)" \
      "$newpkg" "$([[ -n $new_seen ]] && printf '%s files' "$new_n" || printf absent)"
  fi
done < "$packaging/debian/ci/rename-pairs.txt"

if [[ -s $pending ]]; then
  echo "== rename parity =="
  "$packaging/debian/ci/rename-parity.sh" "$old_debs" "$new_debs" "$pending"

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
    SUITE="$suite" SIGNED="$signed" MORI_RENAME_PAIRS="$pending" "${runner[@]}" "$packaging/debian/ci/upgrade-check.sh"
  elif command -v docker > /dev/null; then
    docker run --rm \
      -v "$work/repo-old:/repo-old:ro" \
      -v "$work/repo-new:/repo-new:ro" \
      -v "$packaging:/packaging:ro" \
      -v "$pending:/pending.txt:ro" \
      -e SUITE="$suite" -e SIGNED=trusted=yes -e MORI_RENAME_PAIRS=/pending.txt -e DEBIAN_FRONTEND=noninteractive \
      debian:trixie bash -euo pipefail /packaging/debian/ci/upgrade-check.sh
  else
    echo "neither docker nor RUNNER is available, so the upgrade cannot be tested." >&2
    echo "Refusing to report the migration as verified." >&2
    exit 2
  fi
else
  # Nothing is pending, so this release renames no package and rename parity has no input. That is
  # a finding about the release, not a reason to skip the migration gate: what such a release can
  # still break is a machine already on the previous version, which is a different transaction from
  # the rename and needs its own assertions. They are not run here without a seed and a target
  # version, because a migration check that installed nothing would read as a pass.
  echo "== no rename is pending between these archives =="
  echo "   rename parity does not apply: every pair in rename-pairs.txt is already published, with"
  echo "   the old name left behind as a stand-in owning no files. The pairs Mori has performed stay"
  echo "   listed there so the same-name upgrade below can assert each stand-in still stands in."
  if [[ -z ${MORI_UPGRADE_SEED:-} || -z ${MORI_EXPECT_VERSION_ID:-} ]]; then
    echo "with no pending rename, the gate has to run the same-name upgrade instead, and that needs" >&2
    echo "MORI_UPGRADE_SEED (the packages to start from) and MORI_EXPECT_VERSION_ID (the version the" >&2
    echo "upgraded system must report). Refusing to report a migration nobody ran." >&2
    exit 2
  fi
  echo "== upgrade to the new version on the same names =="
  if [[ -n ${RUNNER:-} ]]; then
    read -r -a runner <<< "$RUNNER"
    SUITE="$suite" SIGNED="$signed" MORI_UPGRADE_SEED="$MORI_UPGRADE_SEED" \
      MORI_EXPECT_VERSION_ID="$MORI_EXPECT_VERSION_ID" \
      "${runner[@]}" "$packaging/debian/ci/upgrade-same-names.sh"
  elif command -v docker > /dev/null; then
    docker run --rm \
      -v "$work/repo-old:/repo-old:ro" \
      -v "$work/repo-new:/repo-new:ro" \
      -v "$packaging:/packaging:ro" \
      -e SUITE="$suite" -e SIGNED=trusted=yes -e DEBIAN_FRONTEND=noninteractive \
      -e MORI_UPGRADE_SEED="$MORI_UPGRADE_SEED" -e MORI_EXPECT_VERSION_ID="$MORI_EXPECT_VERSION_ID" \
      debian:trixie bash -euo pipefail /packaging/debian/ci/upgrade-same-names.sh
  else
    echo "neither docker nor RUNNER is available, so the upgrade cannot be tested." >&2
    echo "Refusing to report the migration as verified." >&2
    exit 2
  fi
fi

echo "== done: archives under $work =="
