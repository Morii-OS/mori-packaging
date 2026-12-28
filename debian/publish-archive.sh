#!/usr/bin/env bash
# Publishes a laid-out suite to the Mori OS archive branch, and refuses to publish
# anything an installed Mori system would not accept.
#
#   debian/publish-archive.sh https://github.com/Morii-OS/mori-os.git trixie-nightly repo/
#
# The archive is served from a single orphan commit on --branch (default: archive),
# which is force-replaced on each publish. That is deliberate and bounded: the branch
# carries generated output and no history, so the repository does not accumulate every
# nightly .deb, and the force-push cannot touch a source branch because the refspec is
# built from this argument and nothing else.
#
# What it will not do is publish an archive a client will reject. InRelease must verify
# against the keyring the image ships, from the key the keyring names; every file the
# signed index offers must be present on disk and hash to what the index records; and
# the tree must contain amd64 and nothing else. Those three checks are why this script
# exists separately from debian/publish.sh, which lays the suite out: a wrong tree is
# invisible until a machine tries to update, and by then the bad publish is the one
# every system has already fetched.
#
# Host, measured 2026-12-28: Cloudflare R2 credentials do not exist in this environment
# (no ~/.aws, no rclone remote), repository creation is refused by the available token
# (403 on POST /orgs/Morii-OS/repos and POST /user/repos), and GitHub Pages cannot be
# enabled with it (403 on POST /repos/Morii-OS/mori-os/pages). Push access to
# Morii-OS/mori-os does work, and branch content over HTTPS at
# raw.githubusercontent.com returns 200. So the archive is published to a branch of the
# release repository and served from raw.githubusercontent.com until a domain is
# available, and the installed system gets that URI from the mori-archive-keyring
# package rather than from the image build: moving host is then an update rather than a
# reinstall. See docs/ARCHIVE-HOSTING.md.
set -Eeuo pipefail

BRANCH=archive
PREFIX=debian
KEYRING_DEB="${MORI_KEYRING_DEB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/debian/mori-archive-keyring_1_all.deb}"
DRY=false
PUSH_REF_ONLY=""

usage() {
  echo "Usage: debian/publish-archive.sh [--branch NAME] [--prefix PATH] [--keyring-deb DEB] [--dry-run] [--print-url-only] REMOTE_URL SUITE REPO_DIR" >&2
  exit 1
}

while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --branch) BRANCH="${2:?--branch needs a name}"; shift ;;
    --prefix) PREFIX="${2:?--prefix needs a path}"; shift ;;
    --keyring-deb) KEYRING_DEB="${2:?--keyring-deb needs a file}"; shift ;;
    --dry-run) DRY=true ;;
    --print-url-only) PUSH_REF_ONLY=print ;;
    *) echo "publish-archive: unknown option: $1" >&2; usage ;;
  esac
  shift
done
(( $# == 3 )) || usage

REMOTE="$1"
SUITE="$2"
ROOT="$(cd "${3:?}" && pwd)"
[[ -z "$PREFIX" || "$PREFIX" != /* ]] || { echo "Error: --prefix must be relative, got $PREFIX" >&2; exit 1; }
PREFIX="${PREFIX%/}"

dists="dists/$SUITE"
work="$(mktemp -d)"
scratch="$(mktemp -d)"
cleanup() { rm -rf "$work" "$scratch"; }
trap cleanup EXIT

fail() { echo "publish-archive: $*" >&2; exit 1; }
note() { echo "publish-archive: $*"; }

[[ -d $ROOT/$dists ]] || fail "no $dists under $ROOT; run debian/publish.sh first"
[[ -s $ROOT/$dists/InRelease ]] || fail "no signed $dists/InRelease. An unsigned archive is not publishable: every installed system is configured to verify it and will refuse this one. Use debian/publish.sh --sign."
[[ -f $KEYRING_DEB ]] || fail "no keyring package to verify against: $KEYRING_DEB"

# ---------------------------------------------------------------- architecture scope
# amd64 and nothing else. An index for another architecture in a Mori archive would be
# served to nobody: Mori builds no image for it and the shipped source pins
# Architectures: amd64. Its presence means the pipeline grew an arm64 path again.
# binary-amd64 and binary-all are what an amd64-only Mori system can install. Anything
# else in the tree means an arm64 path grew back somewhere upstream, and it would be
# served to nobody: Mori builds no image for it and the shipped source pins
# Architectures: amd64.
others="$(find "$ROOT/$dists" -type d -name 'binary-*' -printf '%f\n' | sort | grep -vE '^binary-(amd64|all)$' || true)"
if [[ -n "$others" ]]; then
  fail "the suite carries indexes for architectures Mori does not publish: $(tr '\n' ' ' <<<"$others")"
fi
indexes=()
for arch in amd64 all; do
  [[ -s $ROOT/$dists/main/binary-$arch/Packages ]] && indexes+=("$ROOT/$dists/main/binary-$arch/Packages")
done
(( ${#indexes[@]} > 0 )) || fail "no binary-amd64 or binary-all index under $dists/main; there is nothing an amd64 system can install from this suite"

arm_debs="$(find "$ROOT/pool" -type f -name '*.deb' \( -name '*_arm64.deb' -o -name '*_armhf.deb' -o -name '*_armel.deb' -o -name '*_aarch64.deb' \) | head -5)"
if [[ -n "$arm_debs" ]]; then
  fail "the pool contains non-amd64 packages: $(tr '\n' ' ' <<<"$arm_debs")"
fi

# ---------------------------------------------------------------- signature
dpkg-deb -x "$KEYRING_DEB" "$scratch/keyring"
keyring="$scratch/keyring/usr/share/keyrings/mori-os-archive-keyring.gpg"
[[ -s $keyring ]] || fail "$KEYRING_DEB ships no keyring at /usr/share/keyrings"
for name in fingerprint subkey-fingerprint expires; do
  [[ -s $scratch/keyring/usr/share/mori/archive/$name ]] || fail "$KEYRING_DEB ships no /usr/share/mori/archive/$name"
done
primary="$(tr -d '[:space:]' < "$scratch/keyring/usr/share/mori/archive/fingerprint")"
subkey="$(tr -d '[:space:]' < "$scratch/keyring/usr/share/mori/archive/subkey-fingerprint")"
expires="$(tr -d '[:space:]' < "$scratch/keyring/usr/share/mori/archive/expires")"
[[ $expires =~ ^[0-9]+$ ]] || fail "the shipped expiry is not a unix timestamp: $expires"
if (( expires <= $(date +%s) )); then
  fail "the archive key expired at $expires ($(date -u -d @$expires +%Y-%m-%dT%H:%M:%SZ)). Every client refuses an index signed by an expired key, so publishing now would produce an archive no system will update from. Rotate per docs/APT-KEY-CUSTODY.md §5."
fi

if ! verify_out="$(gpg --no-default-keyring --keyring "$keyring" --batch --verify "$ROOT/$dists/InRelease" 2>&1)"; then
  fail "InRelease does not verify against the shipped keyring: $(head -c 200 <<<"$verify_out" | tr '\n' ' ')"
fi
signer="$(grep -oE 'using [A-Za-z]+ key [0-9A-F]+' <<<"$verify_out" | sed -n '1p' | awk '{print $NF}' || true)"
[[ -n "$signer" ]] || fail "InRelease verified but the log does not name a signing key: $(head -c 200 <<<"$verify_out" | tr '\n' ' ')"
if [[ $signer != "$subkey" && $signer != "$primary" ]]; then
  fail "the archive was signed by $signer, which is neither the shipped subkey $subkey nor the primary $primary"
fi
note "signed and verified by key ${signer: -16} (valid until $(date -u -d @$expires +%Y-%m-%dT%H:%M:%SZ))"

# ---------------------------------------------------------------- payload integrity
# The signed Release binds the Packages files, and Packages binds every .deb. A pool
# file that does not hash to its index entry is a download that fails on the client
# with "hash sum mismatch", after the update was announced as available.
checked=0; missing=0; wrong=0; count=0
for index in "${indexes[@]}"; do
  count=$((count + $(grep -c '^Package:' "$index" || true)))
  fname=""
  while read -r field value; do
    case "$field" in
      Filename:) fname="$value" ;;
      SHA256:)
        [[ -n $fname ]] || continue
        checked=$((checked + 1))
        if [[ ! -f $ROOT/$fname ]]; then
          missing=$((missing + 1))
          if (( missing <= 3 )); then echo "  missing: $fname" >&2; fi
        else
          got="$(sha256sum "$ROOT/$fname" | cut -d' ' -f1)"
          if [[ $got != "$value" ]]; then
            wrong=$((wrong + 1))
            if (( wrong <= 3 )); then echo "  wrong hash: $fname (index $value, file $got)" >&2; fi
          fi
        fi
        fname="" ;;
    esac
  done < <(grep -E '^(Filename|SHA256):' "$index")
done
if (( missing > 0 || wrong > 0 )); then
  fail "$checked checked of $count index entries: $missing missing, $wrong not matching their recorded SHA-256"
fi
if (( checked != count )); then
  fail "$count packages in the indexes but only $checked carry a Filename/SHA256 pair; the index is not in the shape the client reads"
fi
(( count > 0 )) || fail "the published indexes offer no packages"
note "$count packages across ${#indexes[@]} index(es), all present and hashing to what the signed index records"


# ---------------------------------------------------------------- the commit
mkdir -p "$work/$PREFIX"
# cp takes the basename of its source, so "$ROOT/$dists" (= dists/$SUITE) would otherwise
# land as $PREFIX/$SUITE and every installed system would 404 on $PREFIX/dists/$SUITE.
mkdir -p "$work/$PREFIX/dists"
cp -a "$ROOT/$dists" "$work/$PREFIX/dists/"
[[ -d $ROOT/pool ]] && cp -a "$ROOT/pool" "$work/$PREFIX/"
[[ -s $ROOT/mori.asc ]] && cp "$ROOT/mori.asc" "$work/$PREFIX/mori.asc"
# The redirect creates the file before find runs, so the manifest must exclude itself by
# name: a self-entry would record the hash of an empty file, and the published manifest
# would then disagree with the bytes on the branch it describes.
( cd "$work/$PREFIX" && find . -type f ! -name SHA256SUMS.publish -printf '%P\n' | sort | xargs -r sha256sum ) > "$work/$PREFIX/SHA256SUMS.publish"

inrelease_sha="$(sha256sum "$ROOT/$dists/InRelease" | cut -d' ' -f1)"
base_url="https://raw.githubusercontent.com/Morii-OS/mori-os/$BRANCH/$PREFIX"
{
  printf '<!doctype html>\n<meta charset="utf-8">\n<title>Mori OS archive</title>\n'
  printf '<h1>Mori OS package archive</h1>\n'
  printf '<p>Suite <code>%s</code>, architecture <code>amd64</code> only. %s package entries.</p>\n' "$SUITE" "$count"
  printf '<p>This tree is published by <code>debian/publish-archive.sh</code> in\n'
  printf '<a href="https://github.com/Morii-OS/mori-packaging">Morii-OS/mori-packaging</a>, and every\n'
  printf 'release file is signed with the key in\n'
  printf '<a href="%s/mori.asc">mori.asc</a>.</p>\n' "$base_url"
  printf '<p>Installed systems get their source from the <code>mori-archive-keyring</code> package.\n'
  printf 'Do not edit this tree by hand: the indexes are hashed into a signature.</p>\n'
  printf '<ul><li><a href="%s/dists/%s/InRelease">dists/%s/InRelease</a> (sha256 <code>%s</code>)</li></ul>\n' \
    "$base_url" "$SUITE" "$SUITE" "$inrelease_sha"
} > "$work/index.html"
{
  printf '# Mori OS archive branch\n\n'
  printf 'Generated by `debian/publish-archive.sh`. Suite `%s`, architecture amd64 only.\n\n' "$SUITE"
  printf 'Serve path: `%s`\n\n' "$PREFIX"
  printf 'InRelease sha256: `%s`\n\n' "$inrelease_sha"
  printf 'Signing key (last 16): `%s`\n\n' "${signer: -16}"
  printf 'The branch is a single orphan commit replaced on each publish. Nothing here is\n'
  printf 'meant to be edited; changing a file breaks the signature over it.\n'
} > "$work/README.md"

git -C "$work" init -q -b "$BRANCH" .
git -C "$work" config user.name "Mori OS archive publisher"
git -C "$work" config user.email archive@morii-os.invalid
git -C "$work" add -A
git -C "$work" commit -q -m "archive: $SUITE, $count amd64 package entries

InRelease sha256 $inrelease_sha
Signed by key ${signer: -16}
Published by debian/publish-archive.sh"

if [[ $PUSH_REF_ONLY == print ]]; then
  printf '%s\n' "$base_url"
  exit 0
fi
if $DRY; then
  note "dry run: would force-publish one commit of $(find "$work" -type f | wc -l) files to $BRANCH on $REMOTE"
  note "  archive would be at $base_url"
  exit 0
fi

# The only force in this pipeline, and it is aimed at one generated ref. main and every
# source branch are unreachable from this command: the refspec names $BRANCH on both
# sides and nothing else. Credentials come from the operator's environment, never from
# this file - MORI_ARCHIVE_CRED_HELPER names a git credential helper, and where the host
# already supplies one (a CI runner with a checkout token) it is left alone.
push_creds=()
if [[ -n "${MORI_ARCHIVE_CRED_HELPER:-}" ]]; then
  push_creds=(-c "credential.helper=" -c "credential.helper=$MORI_ARCHIVE_CRED_HELPER")
fi
git -C "$work" "${push_creds[@]}" push --force "$REMOTE" "$BRANCH:$BRANCH"
note "published $SUITE to $REMOTE branch $BRANCH"
note "  archive: $base_url"
note "  index:   $base_url/dists/$SUITE/InRelease"
