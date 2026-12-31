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
# Replacing the commit is not the same as emptying the archive. The branch holds every
# suite Mori publishes, and a publish carries the suites it is not publishing forward from
# the branch it is about to replace - indexes byte for byte, pool files as those indexes
# name them - because a machine follows one suite and must not lose it because another
# channel was published. --replace-all drops them and says so.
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
# The branch carries every suite Mori publishes, not only the one being published now.
PRESERVE=true

usage() {
  echo "Usage: debian/publish-archive.sh [--branch NAME] [--prefix PATH] [--keyring-deb DEB] [--dry-run] [--print-url-only] [--replace-all] REMOTE_URL SUITE REPO_DIR" >&2
  exit 1
}

while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --branch) BRANCH="${2:?--branch needs a name}"; shift ;;
    --prefix) PREFIX="${2:?--prefix needs a path}"; shift ;;
    --keyring-deb) KEYRING_DEB="${2:?--keyring-deb needs a file}"; shift ;;
    --dry-run) DRY=true ;;
    --print-url-only) PUSH_REF_ONLY=print ;;
    --replace-all) PRESERVE=false ;;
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

# Credentials come from the operator's environment, never from this file -
# MORI_ARCHIVE_CRED_HELPER names a git credential helper, and where the host already
# supplies one (a CI runner with a checkout token) it is left alone. The same helper is
# used for reading the branch back, because carrying another suite forward means reading
# it, and a private repository answers an unauthenticated clone with a prompt.
push_creds=()
if [[ -n "${MORI_ARCHIVE_CRED_HELPER:-}" ]]; then
  push_creds=(-c "credential.helper=" -c "credential.helper=$MORI_ARCHIVE_CRED_HELPER")
fi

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
#
# It is a function because the tree being published is not only the suite being
# published now (see the carry-forward below): a suite carried over is as answerable for
# its hashes as the one just signed, and a publish that broke another suite's pool files
# would be a red update on a machine that did nothing wrong.
verify_payload() { # verify_payload <root> <suite> <label> -> echoes the package count
  local root=$1 suite=$2 label=$3
  local checked=0 missing=0 wrong=0 count=0 indexes=() index fname got
  for arch in amd64 all; do
    [[ -s $root/dists/$suite/main/binary-$arch/Packages ]] && indexes+=("$root/dists/$suite/main/binary-$arch/Packages")
  done
  (( ${#indexes[@]} > 0 )) || fail "no binary-amd64 or binary-all index under $label; there is nothing an amd64 system can install from it"
  for index in "${indexes[@]}"; do
    count=$((count + $(grep -c '^Package:' "$index" || true)))
    fname=""
    while read -r field value; do
      case "$field" in
        Filename:) fname="$value" ;;
        SHA256:)
          [[ -n $fname ]] || continue
          checked=$((checked + 1))
          if [[ ! -f $root/$fname ]]; then
            missing=$((missing + 1))
            if (( missing <= 3 )); then echo "  missing: $fname ($label)" >&2; fi
          else
            got="$(sha256sum "$root/$fname" | cut -d' ' -f1)"
            if [[ $got != "$value" ]]; then
              wrong=$((wrong + 1))
              if (( wrong <= 3 )); then echo "  wrong hash: $fname ($label, index $value, file $got)" >&2; fi
            fi
          fi
          fname="" ;;
      esac
    done < <(grep -E '^(Filename|SHA256):' "$index")
  done
  if (( missing > 0 || wrong > 0 )); then
    fail "$label: $checked checked of $count index entries: $missing missing, $wrong not matching their recorded SHA-256"
  fi
  if (( checked != count )); then
    fail "$label: $count packages in the indexes but only $checked carry a Filename/SHA256 pair; the index is not in the shape the client reads"
  fi
  (( count > 0 )) || fail "$label offers no packages"
  # The count is the return value, so the report goes to stderr rather than being eaten
  # by the command substitution that reads it.
  note "$label: $count packages across ${#indexes[@]} index(es), all present and hashing to what the signed index records" >&2
  printf '%s\n' "$count"
}

count="$(verify_payload "$ROOT" "$SUITE" "suite $SUITE")"

# ---------------------------------------------------------------- the commit
mkdir -p "$work/$PREFIX"
# cp takes the basename of its source, so "$ROOT/$dists" (= dists/$SUITE) would otherwise
# land as $PREFIX/$SUITE and every installed system would 404 on $PREFIX/dists/$SUITE.
mkdir -p "$work/$PREFIX/dists"
cp -a "$ROOT/$dists" "$work/$PREFIX/dists/"
[[ -d $ROOT/pool ]] && cp -a "$ROOT/pool" "$work/$PREFIX/"
[[ -s $ROOT/mori.asc ]] && cp "$ROOT/mori.asc" "$work/$PREFIX/mori.asc"

# ---------------------------------------------------------------- other suites
# The branch is one generated tree that every installed Mori system reads, and it holds
# more than the suite being published now. A machine follows one suite - that is what its
# apt source says and what mori-update matches its channel against - so the suite a
# machine follows has to still be there tomorrow. Replacing the whole tree to publish
# trixie-stable would delete trixie-nightly from under every machine that has nothing else
# to read, which is every machine carrying 1.4.0~rc1 until a stable release exists. So the
# branch is read back and its other suites are carried forward: their dists/ trees byte
# for byte, and exactly the pool files their own signed indexes name.
#
# Carried suites are verified rather than copied on trust. Each one's InRelease has to
# verify against the keyring this very image ships, and each one's Packages has to hash
# against the pool now being published - because the pool is shared, and a publish that
# quietly replaced a file another suite points at is a "hash sum mismatch" on a machine
# that did nothing wrong. --replace-all says otherwise, out loud.
carried=()
if $PRESERVE; then
  remote_tree="$scratch/remote"
  # Whether the branch is absent and whether the remote could not be read have to be told
  # apart, because both look like a failed command and they call for opposite answers.
  # Absent means this publish creates the tree. Unreadable means the tree is there and this
  # publish would replace it with a copy of itself minus every suite it did not carry -
  # exactly the stranding the step below exists to prevent, arriving through a network
  # blip. So: ask for the ref, and treat any answer other than "there" or "not there" as
  # the failure it is. GIT_TERMINAL_PROMPT=0 because a private repository answers an
  # unauthenticated read with a username prompt, and a publisher that waits for a password
  # in a pipeline is a hung job rather than a failed one.
  read_rc=0
  GIT_TERMINAL_PROMPT=0 git "${push_creds[@]}" ls-remote --exit-code --heads "$REMOTE" "$BRANCH" \
    >/dev/null 2>&1 || read_rc=$?
  case "$read_rc" in
    0) ;;                                       # the branch is there, read it back
    2) remote_tree="" ;;                        # no branch yet: this publish starts the tree
    *) fail "cannot read branch $BRANCH from $REMOTE (git exit $read_rc). Refusing to publish a tree that would replace whatever is on that branch with only this suite; if the branch really is empty or unwanted, say so with --replace-all." ;;
  esac
  if [[ -n "$remote_tree" ]]; then
    # The branch exists, so a clone that fails now is an error, not a licence to drop the
    # suites it holds.
    GIT_TERMINAL_PROMPT=0 git "${push_creds[@]}" -c gc.auto=0 -c advice.detachedHead=false \
      clone --quiet --depth 1 --single-branch --branch "$BRANCH" "$REMOTE" "$remote_tree" >/dev/null 2>&1 \
      || fail "branch $BRANCH is on $REMOTE but could not be cloned, so its other suites cannot be carried forward. Refusing rather than publishing over them."
  else
    note "no branch $BRANCH on $REMOTE yet: this publish creates the tree rather than extending it"
  fi
  if [[ -n "$remote_tree" && ! -d $remote_tree/$PREFIX/dists ]]; then
    note "branch $BRANCH holds no $PREFIX/dists; nothing to carry forward"
    remote_tree=""
  fi
  if [[ -n "$remote_tree" ]]; then
    for other in "$remote_tree/$PREFIX"/dists/*/; do
      [[ -d $other ]] || continue
      name="$(basename "$other")"
      [[ $name == "$SUITE" ]] && continue
      [[ -s $other/InRelease ]] || fail "the branch holds suite $name with no signed InRelease; refusing to publish a tree whose other suite cannot be verified"
      gpg --no-default-keyring --keyring "$keyring" --batch --verify "$other/InRelease" >/dev/null 2>&1 \
        || fail "the branch holds suite $name whose InRelease does not verify against the shipped keyring"
      bad_arch="$(find "$other" -type d -name 'binary-*' -printf '%f\n' | sort | grep -vE '^binary-(amd64|all)$' || true)"
      [[ -z $bad_arch ]] || fail "the branch holds suite $name with indexes for architectures Mori does not publish: $(tr '\n' ' ' <<<"$bad_arch")"
      cp -a "$other" "$work/$PREFIX/dists/"
      # Sources is copied with the binary indexes, so its pool files are carried with the
      # binary pool files. The shipped source asks for Types: deb and no client of this
      # archive fetches Sources today, but the index is on the branch naming them, and a
      # served index pointing at pool files that were dropped is a broken archive whether
      # or not anybody is reading it today.
      for index in "$work/$PREFIX/dists/$name"/main/binary-amd64/Packages \
                   "$work/$PREFIX/dists/$name"/main/binary-all/Packages \
                   "$work/$PREFIX/dists/$name"/main/source/Sources; do
        [[ -s $index ]] || continue
        must_have=yes
        [[ $index == */main/source/Sources ]] && must_have=no
        while read -r field value; do
          [[ $field == Filename: ]] || continue
          if [[ ! -f $remote_tree/$PREFIX/$value ]]; then
            # A binary index is what an installed machine fetches, so a file it names that
            # the branch no longer serves is a 404 or a hash failure on every machine
            # following that suite: stop here. Sources names the same pool under a different
            # index, and the shipped source is Types: deb, so no Mori client reads it - it is
            # carried where the files are still on the branch and left short where they are
            # not, rather than failing the publish over an index nobody fetches or deleting
            # a suite's index tree to make the count agree.
            [[ $must_have == yes ]] && fail "suite $name names $value in its signed index, but the branch does not hold that file"
            continue
          fi
          mkdir -p "$work/$PREFIX/$(dirname "$value")"
          if [[ -f $work/$PREFIX/$value ]]; then
            from="$(sha256sum "$remote_tree/$PREFIX/$value" | cut -d' ' -f1)"
            here="$(sha256sum "$work/$PREFIX/$value" | cut -d' ' -f1)"
            [[ $from == "$here" ]] || fail "$value is published by suite $SUITE with different bytes than suite $name indexes; one pool cannot hold two files under one name"
          else
            cp -a "$remote_tree/$PREFIX/$value" "$work/$PREFIX/$value"
          fi
        done < <(grep -E '^Filename:' "$index")
      done
      carried_count="$(verify_payload "$work/$PREFIX" "$name" "carried suite $name")"
      carried+=("$name")
      note "  carried $name: $carried_count package entries, indexes taken from the branch byte for byte" >&2
    done
    if (( ${#carried[@]} > 0 )); then
      note "carried forward: $(tr '\n' ' ' <<<"${carried[*]}")"
    fi
  fi
else
  note "--replace-all: every other suite on branch $BRANCH is dropped by this publish"
fi

# The redirect creates the file before find runs, so the manifest must exclude itself by
# name: a self-entry would record the hash of an empty file, and the published manifest
# would then disagree with the bytes on the branch it describes.
( cd "$work/$PREFIX" && find . -type f ! -name SHA256SUMS.publish -printf '%P\n' | sort | xargs -r sha256sum ) > "$work/$PREFIX/SHA256SUMS.publish"

inrelease_sha="$(sha256sum "$ROOT/$dists/InRelease" | cut -d' ' -f1)"
base_url="https://raw.githubusercontent.com/Morii-OS/mori-os/$BRANCH/$PREFIX"
suites="$SUITE"
(( ${#carried[@]} > 0 )) && suites="$SUITE ${carried[*]}"
{
  printf '<!doctype html>\n<meta charset="utf-8">\n<title>Mori OS archive</title>\n'
  printf '<h1>Mori OS package archive</h1>\n'
  printf '<p>Suites <code>%s</code>, architecture <code>amd64</code> only. %s package entries in the suite published now.</p>\n' "$suites" "$count"
  printf '<p>This tree is published by <code>debian/publish-archive.sh</code> in\n'
  printf '<a href="https://github.com/Morii-OS/mori-packaging">Morii-OS/mori-packaging</a>, and every\n'
  printf 'release file is signed with the key in\n'
  printf '<a href="%s/mori.asc">mori.asc</a>.</p>\n' "$base_url"
  printf '<p>Installed systems get their source from the <code>mori-archive-keyring</code> package.\n'
  printf 'Do not edit this tree by hand: the indexes are hashed into a signature.</p>\n'
  printf '<ul><li><a href="%s/dists/%s/InRelease">dists/%s/InRelease</a> (sha256 <code>%s</code>)</li>' \
    "$base_url" "$SUITE" "$SUITE" "$inrelease_sha"
  for name in "${carried[@]}"; do
    printf '<li><a href="%s/dists/%s/InRelease">dists/%s/InRelease</a> (carried from the previous publish)</li>' \
      "$base_url" "$name" "$name"
  done
  printf '</ul>\n'
} > "$work/index.html"
{
  printf '# Mori OS archive branch\n\n'
  printf 'Generated by `debian/publish-archive.sh`. Suites `%s`, architecture amd64 only.\n\n' "$suites"
  printf 'Serve path: `%s`\n\n' "$PREFIX"
  printf 'InRelease sha256 of the suite published now: `%s`\n\n' "$inrelease_sha"
  printf 'Signing key (last 16): `%s`\n\n' "${signer: -16}"
  printf 'The branch is a single orphan commit replaced on each publish. Suites other than\n'
  printf 'the one published are carried forward from the previous publish, with the pool\n'
  printf 'files their own signed indexes name, so publishing one channel never removes\n'
  printf 'another from under a machine that follows it. Nothing here is meant to be edited;\n'
  printf 'changing a file breaks the signature over it.\n'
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
# sides and nothing else.
git -C "$work" "${push_creds[@]}" push --force "$REMOTE" "$BRANCH:$BRANCH"
note "published $SUITE to $REMOTE branch $BRANCH"
note "  archive: $base_url"
note "  index:   $base_url/dists/$SUITE/InRelease"
