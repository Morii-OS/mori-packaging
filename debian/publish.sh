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
while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --sign) SIGN=true ;;
    --add) ADD+=("$(cd "${2:?--add needs a directory}" && pwd)"); shift ;;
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

cd "$ROOT"
ARCHITECTURES=()
while read -r architecture; do
  ARCHITECTURES+=("$architecture")
done < <(find "$pool" -name '*.deb' | sed 's/.*_//; s/\.deb$//' | grep -vx all | sort -u)

indexes=("$dists/main/source/Sources")
for architecture in "${ARCHITECTURES[@]}"; do
  mkdir -p "$dists/main/binary-$architecture"
  apt-ftparchive --arch "$architecture" packages "$pool" > "$dists/main/binary-$architecture/Packages"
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
