#!/usr/bin/env bash
# Lays out the packages in out/debian/ as one suite of an APT repository and
# writes its indexes. Each suite keeps its own pool, so a suite can be
# replaced on the server without touching the others. Further output
# directories, from builds on other architectures, add only their
# architecture's binary packages; the sources and the Architecture: all
# packages come from the first. Packages kept from an earlier publish, which
# debian/fetch-published.sh downloads laid out as its pool, are added as they
# are:
#
#   debian/publish.sh trixie-nightly repo/          # repo/dists/trixie-nightly
#                                                   # repo/pool/trixie-nightly
#   debian/publish.sh --sign trixie-nightly repo/   # signed with the default
#                                                   # GnuPG secret key
#   debian/publish.sh trixie-nightly repo/ out/amd64
#   debian/publish.sh --add published/ trixie-nightly repo/ out/amd64
#
# Mori OS ships AMD64 only, so one architecture directory is the whole command.
# A directory carrying another architecture is refused by publish-archive.sh.
set -Eeuo pipefail

PACKAGING="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$PACKAGING/out/debian"

SIGN=false
ADD=()
# Mori's own release metadata, staged in the packaging repository and stamped into
# the signed index by this script. They are files rather than arguments so a publish
# is reproducible from the commit that ran it, and so an installed system reads the
# release name out of something it already verified instead of out of a build log it
# has no way to check.
RELEASE_INFO="${RELEASE_INFO:-$PACKAGING/debian/release-info}"
SECURITY_FLAGS="${SECURITY_FLAGS:-$PACKAGING/debian/security-flags}"
while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --sign) SIGN=true ;;
    --add) ADD+=("$(cd "${2:?--add needs a directory}" && pwd)"); shift ;;
    --release-info) RELEASE_INFO="$(cd "$(dirname "${2:?--release-info needs a file}")" && pwd)/$(basename "${2:?}")"; shift ;;
    --security-flags) SECURITY_FLAGS="$(cd "$(dirname "${2:?--security-flags needs a file}")" && pwd)/$(basename "${2:?}")"; shift ;;
    *) echo "Error: unknown option $1" >&2; exit 1 ;;
  esac
  shift
done

if (( $# < 2 )); then
  echo "Usage: debian/publish.sh [--sign] [--add DIRECTORY]... SUITE DIRECTORY [OUT...]" >&2
  exit 1
fi
SUITE="$1"
mkdir -p "$2"
ROOT="$(cd "$2" && pwd)"
shift 2
OUTS=("$@")
if (( ${#OUTS[@]} == 0 && ${#ADD[@]} == 0 )); then
  OUTS=("$OUT")
fi

pool="pool/$SUITE/main"
dists="dists/$SUITE"
rm -rf "${ROOT:?}/pool/$SUITE" "${ROOT:?}/$dists"
mkdir -p "$ROOT/$pool" "$ROOT/$dists/main/source"

shopt -s nullglob
first=true
for out in "${OUTS[@]}"; do
  changes=("$out"/*.changes)
  if (( ${#changes[@]} == 0 )); then
    echo "Error: no packages in $out; run debian/build.sh first" >&2
    exit 1
  fi

  for file in "${changes[@]}"; do
    source="$(sed -n 's/^Source: //p' "$file")"
    mkdir -p "$ROOT/$pool/$source"
    while read -r path; do
      # Debug symbols stay out of the repository.
      [[ "$path" == *-dbgsym_* ]] && continue
      if [[ "$first" == false ]] && [[ "$path" != *.deb || "$path" == *_all.deb ]]; then
        continue
      fi
      cp "$path" "$ROOT/$pool/$source/"
    done < <(dcmd --no-changes --no-buildinfo "$file")
  done
  first=false
done

for add in "${ADD[@]}"; do
  for directory in "$add/$pool"/*; do
    source="${directory##*/}"
    if [[ -e "$ROOT/$pool/$source" ]]; then
      echo "Error: $source was built and is also in $add" >&2
      exit 1
    fi
    cp -a "$directory" "$ROOT/$pool/"
  done
done

# stamp_security <index>: adds XB-Mori-Security to the stanzas debian/security-flags
# names, before the index is compressed and before Release records its hash.
#
# The field is what lets a desktop say "3 of these are security fixes" from Mori's own
# signed index rather than from a guess about package names. It is asserted here, at the
# point where the release is made, because that is the moment somebody who knows is
# present - and a flag naming a version that is not in this index aborts the publish
# rather than sitting in the file, so the list cannot quietly rot into a claim about
# packages nobody is shipping.
stamp_security() {
  local index="$1"
  [[ -f "$SECURITY_FLAGS" ]] || return 0
  awk -v flags="$SECURITY_FLAGS" -v indexname="$index" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    BEGIN {
      nf = 0; bad = 0
      while ((getline line < flags) > 0) {
        line = trim(line)
        if (line == "" || line ~ /^#/) continue
        if (split(line, a, /[ \t]+/) < 3) {
          printf "Error: %s names a flag with no reason: %s\n", flags, line > "/dev/stderr"
          bad = 1; continue
        }
        reason = trim(substr(line, index2(line, a[1], a[2]) ))
        nf++
        key = a[1] SUBSEP a[2]
        why[key] = reason
        seen[key] = 0
      }
      close(flags)
      if (bad) exit 1
    }
    # Position past the package name and the version, i.e. where the reason starts.
    function index2(line, pkg, ver,   p) {
      p = index(line, pkg); p = p + length(pkg)
      p = index(substr(line, p), ver) + p - 1
      return p + length(ver) + 1
    }
    function matches(flag, version) {
      # Exact, on purpose. Mori versions carry a build stamp that only exists
      # after the build, so a flag naming a whole stamped version is a claim about
      # one artifact rather than about a number several builds share. A flag that
      # matches nothing aborts the publish below; a prefix would silently match an
      # older build still sitting in the pool and label it fixed.
      return version == flag
    }
    /^[A-Za-z0-9][A-Za-z0-9.+-]*:/ {
      split($0, kv, /:/)
      field = kv[1]; value = trim(substr($0, length(field) + 2))
      if (field == "Package") pkg = value
      else if (field == "Version") ver = value
      else if (field == "XB-Mori-Security") already = 1
      print
      next
    }
    /^$/ {
      if (pkg != "" && ver != "") {
        for (k in why) {
          split(k, parts, SUBSEP)
          if (parts[1] == pkg && matches(parts[2], ver)) {
            # The package already states its own flag in its control record, which
            # beats what the flags file claims: leave the shipped answer alone and
            # count the claim as satisfied rather than duplicating the field.
            seen[k] = seen[k] + 1
            if (already != 1) printf "XB-Mori-Security: %s\n", why[k]
          }
        }
      }
      pkg = ""; ver = ""; already = 0
      print
      next
    }
    { print }
    END {
      missing = ""
      for (k in why) if (seen[k] == 0) {
        split(k, parts, SUBSEP)
        missing = missing sprintf("       %s %s\n", parts[1], parts[2])
      }
      if (missing != "") {
        printf "Error: %s flags packages this index does not publish:\n%s", flags, missing > "/dev/stderr"
        printf "       A security flag has to name a version that is being shipped,\n" > "/dev/stderr"
        printf "       or the signed index asserts something nobody can see.\n" > "/dev/stderr"
        exit 1
      }
      if (nf > 0)
        printf "==> %s: %d security flag(s) applied\n", indexname, nf > "/dev/stderr"
    }
  ' "$index" > "$index.flagged" || { rm -f "$index.flagged"; exit 1; }
  mv "$index.flagged" "$index"
}

# stamp_prose <release-info key> <field name>: the Mori-Release-<Field>-N lines for one
# repeatable release-info key, numbered from 1 and written to stdout. A release-info line
# that is empty after its key is dropped rather than numbered, so a stray blank line cannot
# make the tenth fix read as the third.
stamp_prose() {
  local key="$1" field="$2" item
  local -a items=()
  while IFS= read -r item; do
    [[ -n "$item" ]] && items+=("$item")
  done < <(sed -n "s/^${key}:[[:space:]]*//p" "$RELEASE_INFO")
  # Twelve lines is already more than anybody reads before pressing Install, and a
  # release that cannot say itself in twelve lines belongs in the notes page.
  if (( ${#items[@]} > 12 )); then
    echo "Error: $RELEASE_INFO lists ${#items[@]} '$key' lines; a release names 12 at the most." >&2
    echo "       The rest belong in https://github.com/Morii-OS/mori-os/releases/." >&2
    exit 1
  fi
  local n=0
  for item in "${items[@]}"; do
    # One sentence per line: the update page sets these under a heading, and a paragraph
    # of them is the wall of text that page is meant to avoid.
    if (( ${#item} > 200 )); then
      echo "Error: $RELEASE_INFO has a '$key' line of ${#item} characters." >&2
      echo "       It reads: ${item:0:80}..." >&2
      exit 1
    fi
    n=$((n + 1))
    printf 'Mori-Release-%s-%d: %s\n' "$field" "$n" "$item"
  done
}

# stamp_release <release-file>: Mori's release identity, written into the index before
# it is signed. apt-ftparchive emits only the fields it knows about (Origin, Label,
# Suite, Codename, Version, Description, Architectures, Components, Date, NotAutomatic,
# ButAutomaticUpgrades, Acquire-By-Hash), so the Mori- lines are appended here and end
# up inside the signature exactly like the rest. apt ignores Release fields it does not
# use; mori-update and the Settings page are the readers that do.
#
# stamp_prose writes the parts of a release a person reads: what it adds, what it makes
# better, what it repairs. Each is numbered rather than repeated, because the index reader
# in mori-update keeps only the first value of a repeated field name, and a release note
# that lost every line but the first would be worse than one that was never published.
stamp_release() {
  local release="$1"
  [[ -f "$RELEASE_INFO" ]] || return 0
  local suite version name channel notes date intro
  suite="$(sed -n 's/^suite:[[:space:]]*//p' "$RELEASE_INFO" | head -1)"
  if [[ "$suite" != "$SUITE" ]]; then
    echo "==> $RELEASE_INFO is staged for suite '${suite:-unset}', not $SUITE; no release identity stamped"
    return 0
  fi
  version="$(sed -n 's/^version:[[:space:]]*//p' "$RELEASE_INFO" | head -1)"
  name="$(sed -n 's/^name:[[:space:]]*//p' "$RELEASE_INFO" | head -1)"
  channel="$(sed -n 's/^channel:[[:space:]]*//p' "$RELEASE_INFO" | head -1)"
  notes="$(sed -n 's/^notes:[[:space:]]*//p' "$RELEASE_INFO" | head -1)"
  date="$(sed -n 's/^date:[[:space:]]*//p' "$RELEASE_INFO" | head -1)"
  intro="$(sed -n 's/^intro:[[:space:]]*//p' "$RELEASE_INFO" | head -1)"
  if (( ${#intro} > 320 )); then
    echo "Error: $RELEASE_INFO has an intro of ${#intro} characters." >&2
    echo "       The update page shows it as the sentence under the release title; 320 is the limit." >&2
    exit 1
  fi
  if [[ -z "$version" ]]; then
    echo "Error: $RELEASE_INFO is for $SUITE but names no version." >&2
    exit 1
  fi
  # The channel has to be the one this suite is, and the version has to be the kind that
  # channel carries. Both are refusals rather than warnings because everything downstream
  # trusts the pair: an installed machine reads the suite from its own apt source and the
  # channel from this index, and the updater now stops when the two disagree - so a
  # mislabelled publish here is not a cosmetic slip, it is an archive that every machine on
  # that suite refuses to update from. The version shape matters for the same reason in dpkg's
  # own terms: 1.4.0~rc1 sorts below 1.4.0 and a candidate is superseded by its release on its
  # own, while 1.4.0-rc1 sorts *above* it and every candidate machine is left to be downgraded
  # by hand.
  case "$channel" in
    '') ;;
    nightly|prerelease|stable)
      case "$channel" in
        nightly) want=trixie-nightly ;;
        prerelease) want=trixie-prerelease ;;
        stable) want=trixie-stable ;;
      esac
      if [[ "$SUITE" != "$want" ]]; then
        echo "Error: $RELEASE_INFO says channel $channel, which Mori publishes as suite $want," >&2
        echo "       and this publish is for suite $SUITE." >&2
        echo "       Either publish it under $want or name the channel $SUITE belongs to." >&2
        exit 1
      fi
      ;;
    *)
      echo "Error: $RELEASE_INFO says channel $channel, which is not one Mori publishes." >&2
      echo "       The channels are nightly, prerelease and stable." >&2
      exit 1
      ;;
  esac
  if [[ -n "$channel" ]]; then
    # The markers are the ones debian/ci/check-versions.sh compares against PRERELEASE_MARKERS
    # in debian/mori-update/usr/sbin/mori-update, because this list and the updater's rule are
    # the same rule seen from two ends: what is refused here must never be what an installed
    # machine then refuses to read.
    case "$version" in
      *~rc*|*~pre*|*~beta*|*~alpha*) pre=yes ;;
      *) pre=no ;;
    esac
    if [[ "$channel" == stable && "$pre" == yes ]]; then
      echo "Error: the stable channel cannot carry version $version, which is a pre-release." >&2
      echo "       Publish it on prerelease, or release $version without the ~ marker." >&2
      exit 1
    fi
    if [[ "$channel" == prerelease && "$pre" == no ]]; then
      echo "Error: the prerelease channel cannot carry version $version, which is not a" >&2
      echo "       pre-release. dpkg puts a final version above the candidate that leads to it" >&2
      echo "       only when that candidate carries a ~ marker, so a plain version here leaves" >&2
      echo "       every candidate machine behind with nothing that supersedes it." >&2
      echo "       Publish $version~rc1 on prerelease, or publish $version on stable." >&2
      exit 1
    fi
  fi
  # The notes URL is the one field an installed desktop is asked to open. Refusing a
  # value that is not Mori's own release page here is cheaper than publishing a signed
  # index whose link every client then has to drop on the floor.
  if [[ -n "$notes" ]] &&
     ! grep -Eq '^https://github\.com/Morii-OS/mori-os/releases/(tag|download)/[A-Za-z0-9._/-]+$' <<<"$notes"; then
    echo "Error: $RELEASE_INFO has notes=$notes," >&2
    echo "       which is not a Mori OS release page under https://github.com/Morii-OS/mori-os/releases/." >&2
    exit 1
  fi
  local tmp="$release.moritmp"
  {
    cat "$release"
    [[ -n "$version" ]] && printf 'Mori-Version: %s\n' "$version"
    [[ -n "$name" ]] && printf 'Mori-Release-Name: %s\n' "$name"
    [[ -n "$channel" ]] && printf 'Mori-Channel: %s\n' "$channel"
    [[ -n "$notes" ]] && printf 'Mori-Release-Notes: %s\n' "$notes"
    [[ -n "$date" ]] && printf 'Mori-Release-Date: %s\n' "$date"
    [[ -n "$intro" ]] && printf 'Mori-Release-Intro: %s\n' "$intro"
    stamp_prose feature Feature
    stamp_prose improvement Improvement
    stamp_prose fix Fix
  } > "$tmp"
  mv "$tmp" "$release"
  echo "==> $SUITE release identity: $version${name:+ ($name)}${channel:+ via $channel}"
}

cd "$ROOT"
ARCHITECTURES=()
while read -r architecture; do
  ARCHITECTURES+=("$architecture")
done < <(find "$pool" -name '*.deb' | sed 's/.*_//; s/\.deb$//' | grep -vx all | sort -u)

indexes=("$dists/main/source/Sources")
for architecture in "${ARCHITECTURES[@]}"; do
  mkdir -p "$dists/main/binary-$architecture"
  apt-ftparchive --arch "$architecture" packages "$pool" > "$dists/main/binary-$architecture/Packages"
  stamp_security "$dists/main/binary-$architecture/Packages"
  indexes+=("$dists/main/binary-$architecture/Packages")
done
apt-ftparchive sources "$pool" > "$dists/main/source/Sources"
for index in "${indexes[@]}"; do
  xz -k -f "$index"
  gzip -k -f -n "$index"
done

apt-ftparchive \
  -o APT::FTPArchive::Release::Origin="Mori OS" \
  -o APT::FTPArchive::Release::Label="Mori OS" \
  -o APT::FTPArchive::Release::Suite="$SUITE" \
  -o APT::FTPArchive::Release::Codename="$SUITE" \
  -o APT::FTPArchive::Release::Architectures="${ARCHITECTURES[*]}" \
  -o APT::FTPArchive::Release::Components=main \
  -o APT::FTPArchive::Release::Acquire-By-Hash=no \
  release "$dists" > "$ROOT/Release.tmp"
mv "$ROOT/Release.tmp" "$dists/Release"
stamp_release "$dists/Release"

if [[ "$SIGN" == true ]]; then
  # Signing is asked for, so an archive that comes out unsigned is a failure of this
  # script rather than a state of the world. gpg would exit 0 having written nothing
  # if the secret key were missing while its public half was still in the ring, and
  # the result would look published: an index no installed system accepts.
  if ! grep -q '^sec:' <<<"$(gpg --batch --list-secret-keys --with-colons 2>/dev/null)"; then
    echo "Error: --sign was asked for and GNUPGHOME has no secret key." >&2
    echo "       Publish without --sign only for an archive nobody installs from." >&2
    exit 1
  fi
  gpg --batch --yes --clearsign -o "$dists/InRelease" "$dists/Release"
  gpg --batch --yes --armor --detach-sign -o "$dists/Release.gpg" "$dists/Release"
  gpg --batch --yes --armor --export -o "$ROOT/mori.asc"
  grep -q '^-----BEGIN PGP SI' "$dists/InRelease" || {
    echo "Error: $dists/InRelease was written but carries no signature." >&2; exit 1; }
  grep -q '^-----BEGIN PGP SIGNATURE-----' "$dists/Release.gpg" || {
    echo "Error: $dists/Release.gpg was written but carries no signature." >&2; exit 1; }
  # Read into a variable first: piping gpg straight into head means the pipe closes
  # while gpg is still writing, and under pipefail that reads as a failed signature.
  # InRelease is clearsigned, so it is verified with one argument - naming a second
  # file asks gpg for a detached signature and it refuses before looking at the key.
  if ! verify_output="$(gpg --batch --verify "$dists/InRelease" 2>&1)"; then
    echo "Error: $dists/InRelease was signed but does not verify with the same keyring:" >&2
    sed 's/^/     /' <<<"$verify_output" >&2
    exit 1
  fi
  signer="$(grep -oE 'using [A-Za-z]+ key [0-9A-F]+' <<<"$verify_output" | sed -n '1p' | awk '{print $NF}' || true)"
  echo "==> signed $dists/InRelease with ${signer:-an unnamed key}"
fi

echo "==> $SUITE (${ARCHITECTURES[*]}): $(find "$pool" -name '*.deb' | wc -l) packages in $ROOT"
