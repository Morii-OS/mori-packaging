#!/usr/bin/env bash
# Tests debian/publish-archive.sh: that it publishes a tree an installed Mori system
# accepts, and that every way the tree could be wrong stops the publish instead of
# becoming a red update failure on somebody's laptop a week later.
#
# What is real here: the suite is laid out and signed by debian/publish.sh with the
# archive key, the keyring is the one debian/mori-archive-keyring builds, the signature
# check runs through gpg, the payload check runs through sha256sum against the hashes
# the signed index records, and the push goes to a real git repository. What is
# simulated: the remote is a bare repository in the scratch tree rather than
# Morii-OS/mori-os, because publishing to the real archive from a test would replace
# what every installed system fetches. The URL the installed system uses, and the
# served bytes, are checked separately by debian/ci/archive-live-check.sh.
#
# Each refusal is followed by a state that must still be accepted, so a check cannot
# pass because the fixture broke for a reason unrelated to what it claims to test.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
publisher="$tree/debian/publish-archive.sh"
keyring_deb="${MORI_KEYRING_DEB:-$(ls -1v "$tree"/debian/mori-archive-keyring_*_all.deb 2>/dev/null | tail -1)}"
update_deb="${MORI_UPDATE_DEB:-$(ls -1v "$tree"/debian/mori-update_*_all.deb 2>/dev/null | tail -1)}"
: "${keyring_deb:?no built mori-archive-keyring .deb to publish with}"
: "${update_deb:?no built mori-update .deb to publish with}"
suite="${SUITE:-trixie-nightly}"
dists="dists/$suite"

passed=0
failed=0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mori-archive-lab.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }

# grep -q leaves at the first match and closes the pipe under its writer, which makes
# the pipeline status the writer's under pipefail. Capture content, match from there.
says() { grep -Eq -- "$1" <<<"$2"; }

expect_fail() { # expect_fail <label> <pattern> <cmd...>
  local label=$1 pattern=$2; shift 2
  local out status=0
  out="$("$@" 2>&1)" || status=$?
  if (( status == 0 )); then
    bad "$label: the publish went ahead and said $(head -c 160 <<<"$out" | tr '\n' ' ')"
  elif says "$pattern" "$out"; then
    ok "$label"
  else
    bad "$label: it stopped, but said $(head -c 220 <<<"$out" | tr '\n' ' ')"
  fi
}

expect_ok() { # expect_ok <label> <cmd...>
  local label=$1; shift
  local out status=0
  out="$("$@" 2>&1)" || status=$?
  if (( status == 0 )); then
    ok "$label"
  else
    bad "$label: $(head -c 220 <<<"$out" | tr '\n' ' ')"
  fi
  last_output=$out
}

[[ -x $publisher ]] || { echo "not executable: $publisher" >&2; exit 1; }
[[ -f $keyring_deb ]] || { echo "build mori-archive-keyring first: $keyring_deb" >&2; exit 1; }
[[ -f $update_deb ]] || { echo "build mori-update first: $update_deb" >&2; exit 1; }
command -v gpg >/dev/null || { echo "no gpg" >&2; exit 1; }
command -v dpkg-deb >/dev/null || { echo "no dpkg-deb" >&2; exit 1; }

say "== step 1: a real signed suite, laid out and signed by the shipped tooling =="

# A Mori archive is never arch-independent alone: an amd64 system's index is
# binary-amd64, and apt-ftparchive only writes one when the pool holds an amd64
# package. Both Mori packages are Architecture: all, so the fixture needs a real
# amd64 package too, or the suite under test looks like an archive no installed
# system could install anything from.
mkdeb() { # mkdeb <name> <architecture> -> echoes the .deb path
  local pkg=$1 arch=$2
  local d="$scratch/build/$pkg"
  rm -rf "$d"
  mkdir -p "$d/DEBIAN" "$d/usr/share/doc/$pkg"
  printf 'Package: %s\nVersion: 1\nArchitecture: %s\nMaintainer: Mori OS <devel@morii-os.invalid>\nDescription: fixture\n test package for the archive publisher\n' "$pkg" "$arch" > "$d/DEBIAN/control"
  printf 'fixture\n' > "$d/usr/share/doc/$pkg/README"
  dpkg-deb --build --root-owner-group "$d" "$scratch/changes/${pkg}_1_${arch}.deb" >/dev/null
  printf '%s\n' "$scratch/changes/${pkg}_1_${arch}.deb"
}

mkdir -p "$scratch/changes"
cp -p "$keyring_deb" "$update_deb" "$scratch/changes/"
fixture_amd64="$(mkdeb mori-fixture-amd64 amd64)"
for deb in "$keyring_deb" "$update_deb" "$fixture_amd64"; do
  name="$(basename "$deb")"
  pkg="$(dpkg-deb -f "$deb" Package)"
  ver="$(dpkg-deb -f "$deb" Version)"
  arch="$(dpkg-deb -f "$deb" Architecture)"
  # dcmd takes the filename out of Files: with a regex that requires the 32-hex md5
  # dpkg itself writes, then the component and priority fields. A sha256 there does not
  # match, and publish.sh silently ends up with a suite of zero packages.
  md5="$(md5sum "$deb" | cut -d' ' -f1)"
  size="$(stat -c %s "$deb")"
  cat > "$scratch/changes/${pkg}_${ver}_${arch/\//_}.changes" <<EOF
Format: 1.8
Date: Mon, 28 Dec 2026 00:00:00 +0000
Source: $pkg
Binary: $pkg
Architecture: $arch
Version: $ver
Distribution: $suite
Urgency: medium
Changed-By: Mori OS archive test <ci@morii-os.invalid>
Files:
 $md5 $size admin optional $name
EOF
done

# publish.sh needs the signing key; the test uses the same key the archive is signed with
# so that the signature check under test is the real one. MORI_LAB_KEYRING is the name the
# other two archive gates already use for the same home, and it comes first: a host that
# keeps the published key somewhere other than GNUPGHOME currently runs those two against
# that key and this one against GNUPGHOME, which is how a suite gets tested against a key
# no client of it was built to trust.
signhome="${MORI_LAB_KEYRING:-${GNUPGHOME:-/root/.mori-keys/gnupg}}"
[[ -d $signhome/private-keys-v1.d ]] || {
  echo "no signing key in $signhome; publish.sh --sign cannot produce the fixture" >&2; exit 1; }

good=""
make_suite() { # make_suite <name> -> echoes the suite directory
  local d="$scratch/$1"
  rm -rf "$d"
  ( cd "$tree" && GNUPGHOME="$signhome" bash debian/publish.sh --sign "$suite" "$d" "$scratch/changes" ) \
    > "$scratch/$1.log" 2>&1 || { echo "FAILED to build the fixture suite: $(tail -3 "$scratch/$1.log" | tr '\n' ' ')"; return 1; }
  printf '%s\n' "$d"
}
if good="$(make_suite good)"; then
  ok "publish.sh produced a signed suite for the tests to publish"
else
  bad "no signed fixture: $good"
  say "archive publisher: $passed passed, $((failed + 1)) failed"
  exit 1
fi
if says 'signed dists' "$(cat "$scratch/good.log")"; then
  ok "the fixture is signed (InRelease exists)"
else
  bad "the fixture suite is not signed: $(tail -3 "$scratch/good.log" | tr '\n' ' ')"
fi
[[ -s $good/$dists/InRelease ]] || { bad "no InRelease in the fixture"; }

shipped_keyid="$(dpkg-deb -f "$keyring_deb" Package >/dev/null && \
  dpkg-deb --fsys-tarfile "$keyring_deb" | tar -xO ./usr/share/mori/archive/subkey-fingerprint 2>/dev/null | tr -d '\n')"
[[ ${#shipped_keyid} -eq 40 ]] \
  && ok "the keyring names the 40-character signing fingerprint the publisher must match" \
  || bad "could not read subkey-fingerprint out of $keyring_deb (got '${shipped_keyid:-nothing}')"

remote="$scratch/remote.git"
git init -q --bare "$remote"
seed="$scratch/seed"
mkdir -p "$seed" && cd "$seed" && git init -q -b main . && git config user.name t && git config user.email t@t
printf 'source\n' > README.md && git add -A && git commit -q -m "seed" && git push -q "$remote" main:main && git branch other && git push -q "$remote" other:other
cd "$tree"
main_before="$(git ls-remote "$remote" refs/heads/main | cut -f1)"
other_before="$(git ls-remote "$remote" refs/heads/other | cut -f1)"
[[ -n $main_before && -n $other_before ]] \
  && ok "the test remote has main and other branches to protect" \
  || bad "the test remote was not seeded"

publish() { # publish <name> <suite-dir> [extra options]
  local label=$1 dir=$2; shift 2
  bash "$publisher" --branch archive "$@" https://invalid.example/does-not-matter.git "$suite" "$dir"
}

# env VAR=x fn is not a thing - env can only exec a program - so the cases that swap the
# keyring package go through this instead of through env.
publish_with_keyring() { # publish_with_keyring <deb> <name> <suite-dir> [options]
  local deb=$1; shift
  MORI_KEYRING_DEB="$deb" publish "$@"
}

say "== step 2: what it publishes =="
out="$(publish dry "$good" --dry-run 2>&1)" || { bad "a correct suite was refused: $(head -c 220 <<<"$out" | tr '\n' ' ')"; }
if says 'signed and verified by key' "$out" && says 'all present and hashing' "$out"; then
  ok "the signature and the payload are both checked before anything is written"
else
  bad "the correct suite did not report both checks: $(head -c 220 <<<"$out" | tr '\n' ' ')"
fi
if says 'dry run: would force-publish' "$out"; then
  ok "--dry-run stops before the push"
else
  bad "--dry-run did not report stopping: $(head -c 160 <<<"$out" | tr '\n' ' ')"
fi
url="$(publish urlonly "$good" --print-url-only 2>/dev/null | tail -1)"
if [[ $url == https://raw.githubusercontent.com/Morii-OS/mori-os/archive/debian ]]; then
  ok "the published URI is the one the keyring's source file points at"
else
  bad "unexpected archive URI: $url"
fi

# The real push, against the local bare repository.
out="$(bash "$publisher" --branch archive "$remote" "$suite" "$good" 2>&1)" || {
  bad "the push failed: $(head -c 220 <<<"$out" | tr '\n' ' ')"; }
if says 'published' "$out"; then
  ok "publish-archive.sh pushed the suite to the archive branch"
fi
archive_ref="$(git ls-remote "$remote" refs/heads/archive | cut -f1)"
main_after="$(git ls-remote "$remote" refs/heads/main | cut -f1)"
other_after="$(git ls-remote "$remote" refs/heads/other | cut -f1)"
[[ -n $archive_ref ]] && ok "the archive branch exists on the remote" || bad "no archive branch was created"
[[ $main_after == "$main_before" ]] \
  && ok "the force-push left main exactly where it was" \
  || bad "main moved: $main_before -> $main_after"
[[ $other_after == "$other_before" ]] \
  && ok "the force-push left the other branch alone" \
  || bad "the other branch moved: $other_before -> $other_after"
clone="$scratch/clone"
git clone -q --branch archive --single-branch "$remote" "$clone"
commits="$(git -C "$clone" rev-list --count HEAD)"
if [[ $commits == 1 ]]; then
  ok "the published branch is one orphan commit, so nightly republishing cannot grow history"
else
  bad "the archive branch carries $commits commits, not one"
fi
for want in index.html README.md debian/$dists/InRelease debian/$dists/main/binary-amd64/Packages debian/pool/$suite/main/mori-update/$(basename "$update_deb") debian/mori.asc debian/SHA256SUMS.publish; do
  [[ -f "$clone/$want" ]] && ok "published: ${want#debian/}" || bad "not published: $want"
done
if says '^Package: mori-update$' "$(cat "$clone/debian/$dists/main/binary-amd64/Packages")" \
   && says '^Package: mori-archive-keyring$' "$(cat "$clone/debian/$dists/main/binary-amd64/Packages")"; then
  ok "the index offers both Mori packages"
else
  bad "the published index does not offer the Mori packages: $(grep -c '^Package:' "$clone/debian/$dists/main/binary-amd64/Packages") entries"
fi
# Every file the branch carries must hash to what SHA256SUMS.publish recorded, or the
# manifest the release notes quote is a lie.
sums_bad=0
while read -r sha path; do
  got="$(sha256sum "$clone/debian/$path" 2>/dev/null | cut -d' ' -f1)"
  [[ $got == "$sha" ]] || { sums_bad=$((sums_bad + 1)); echo "  $path: $sha != ${got:-absent}" >&2; }
done < "$clone/debian/SHA256SUMS.publish"
if (( sums_bad == 0 )); then
  ok "every published file matches the manifest written with it"
else
  bad "$sums_bad published files do not match SHA256SUMS.publish"
fi
# The manifest is what the release notes and the live check quote. An entry for the file
# itself records the hash of an empty file - the redirect creates it before find runs -
# and a manifest that quietly omits a published file proves nothing about it.
if says 'SHA256SUMS.publish' "$(cat "$clone/debian/SHA256SUMS.publish")"; then
  bad "SHA256SUMS.publish lists itself, so its own entry is the hash of an empty file"
else
  ok "the manifest does not list itself"
fi
listed="$(awk '{print $2}' "$clone/debian/SHA256SUMS.publish" | sed 's|^|debian/|' | sort)"
carried="$(git -C "$clone" ls-files | grep '^debian/' | grep -vx 'debian/SHA256SUMS.publish' | sort)"
if [[ $listed == "$carried" ]]; then
  ok "the manifest names every file on the branch and nothing else ($(wc -l < "$clone/debian/SHA256SUMS.publish") files)"
else
  bad "manifest and branch disagree: $(comm -3 <(printf '%s\n' "$listed") <(printf '%s\n' "$carried") | tr '\n' ' ')"
fi
if says 'binary-arm64' "$(git -C "$clone" ls-files)"; then
  bad "an arm64 path was published"
else
  ok "no arm64 path in the published tree"
fi

say "== step 3: what it refuses =="
# An unsigned suite: the indexes exist, InRelease does not.
nosign="$(make_suite nosign)" && rm -f "$nosign/$dists/InRelease" "$nosign/$dists/Release.gpg"
expect_fail "an unsigned archive is refused" "not publishable|no signed" publish x "$nosign" --dry-run
expect_ok "the same tree publishes once it is signed again" publish again "$(make_suite resign)" --dry-run

# Signed, but not by the shipped key.
otherhome="$scratch/otherkey"
mkdir -p "$otherhome"; chmod 700 "$otherhome"
cat > "$scratch/other.key" <<'EOF'
%no-protection
Key-Type: eddsa
Key-Curve: ed25519
Subkey-Type: eddsa
Subkey-Curve: ed25519
Key-Usage: sign
Name-Real: Wrong Key
Name-Email: wrong@morii-os.invalid
Expire-Date: 0
%commit
EOF
GNUPGHOME="$otherhome" gpg --batch --quiet --generate-key "$scratch/other.key" >/dev/null 2>&1
wrong="$(make_suite wrongsig)"
# Signed for real, by a key the image does not ship. gpg has to be handed a genuine
# clearsigned message: assembling the armor by hand produces text gpg refuses to parse,
# and the publish would then be stopped for a reason unrelated to the key.
GNUPGHOME="$otherhome" gpg --batch --yes --quiet --clearsign -o "$wrong/$dists/InRelease" "$wrong/$dists/Release" >/dev/null 2>&1
expect_fail "an archive signed by a key the image does not ship is refused" "does not verify against the shipped keyring" publish x "$wrong" --dry-run

# The mirror-image defect: a signature that verifies, from a key the keyring does not
# name. That is a keyring built for one key and an archive signed with another, and an
# installed system authenticates against the name, so the two have to agree.
claimed="$scratch/claimed-keyring.deb"
dpkg-deb -R "$keyring_deb" "$scratch/claimed"
printf '0123456789ABCDEF0123456789ABCDEF01234567\n' > "$scratch/claimed/usr/share/mori/archive/subkey-fingerprint"
rm -f "$scratch/claimed/DEBIAN/md5sums"
chmod -R u+rwX "$scratch/claimed/DEBIAN"
dpkg-deb -b -Zgzip --root-owner-group "$scratch/claimed" "$claimed" >/dev/null
expect_fail "an index signed by a key the shipped keyring does not name is refused" "neither the shipped subkey" publish_with_keyring "$claimed" x "$good" --dry-run
expect_ok "the unmodified keyring publishes again" publish x "$good" --dry-run

# The shipped key, expired.
past="$(date -d '2020-01-01' +%s)"
oldring="$scratch/keyring"
dpkg-deb -R "$keyring_deb" "$oldring"
printf '%s\n' "$past" > "$oldring/usr/share/mori/archive/expires"
rm -f "$oldring/DEBIAN/md5sums"   # the fixture is edited, so its old checksums are stale
chmod -R u+rwX "$oldring/DEBIAN"
dpkg-deb -b -Zgzip --root-owner-group "$oldring" "$scratch/expired-keyring.deb" >/dev/null
expect_fail "a key past its expiry is refused before it can strand an archive" "expired at" publish_with_keyring "$scratch/expired-keyring.deb" x "$good" --dry-run
expect_ok "the unmodified keyring publishes again" publish x "$good" --dry-run

# A payload that does not match the signed index.
missing="$(make_suite missing)"
# `|| true` because under set -e and pipefail a grep that finds nothing would end the run
# at this line with no message at all, and the reader would see a status and no explanation.
victim="$(grep -m1 '^Filename: ' "$missing/$dists/main/binary-amd64/Packages" | cut -d' ' -f2 || true)"
if [[ -z $victim ]]; then
  echo "the fixture index names no Filename field, so there is nothing here to remove and" >&2
  echo "the step below would pass for the wrong reason." >&2
  exit 1
fi
rm -f "$missing/$victim"
expect_fail "a package the index names but the tree does not have is refused" "missing" publish x "$missing" --dry-run
tampered="$(make_suite tampered)"
victim="$(grep -m1 '^Filename: ' "$tampered/$dists/main/binary-amd64/Packages" | cut -d' ' -f2 || true)"
if [[ -z $victim ]]; then
  echo "the tampered fixture names no Filename field, so nothing could be appended to it." >&2
  exit 1
fi
printf 'x' >> "$tampered/$victim"
expect_fail "a .deb that no longer hashes to its index entry is refused" "not matching their recorded SHA-256" publish x "$tampered" --dry-run
expect_ok "an intact tree publishes again" publish x "$good" --dry-run

# Architecture scope.
armdir="$(make_suite armdir)"
mkdir -p "$armdir/$dists/main/binary-arm64"
printf 'Package: anything\n' > "$armdir/$dists/main/binary-arm64/Packages"
expect_fail "an arm64 index in the suite is refused" "architectures Mori does not publish" publish x "$armdir" --dry-run
armdir="$(make_suite armdeb)"
mkdir -p "$armdir/pool/$suite/main/mori-update"
printf 'not really a package\n' > "$armdir/pool/$suite/main/mori-update/mori-update_1_arm64.deb"
expect_fail "an arm64 .deb in the pool is refused" "non-amd64 packages" publish x "$armdir" --dry-run
expect_ok "the amd64-only tree publishes again" publish x "$good" --dry-run

# An index the client cannot read: entries with no Filename/SHA256 pair.
odd="$(make_suite odd)"
sed -i '/^SHA256:/d' "$odd/$dists/main/binary-amd64/Packages"
expect_fail "an index whose entries lost their SHA256 is refused" "shape the client reads" publish x "$odd" --dry-run

# Arguments and the keyring itself.
expect_fail "no keyring package means no verification, so no publish" "no keyring package" publish_with_keyring "$scratch/absent.deb" x "$good" --dry-run
expect_fail "an absolute --prefix is refused" "must be relative" publish x "$good" --prefix /etc --dry-run
expect_fail "an unknown option is refused rather than ignored" "unknown option" publish x "$good" --frobnicate
expect_fail "too few arguments is refused" "Usage:" bash "$publisher" --dry-run "$remote" "$suite"

# The empty suite: an archive with no packages is not an archive.
empty="$(make_suite empty)"
printf 'Origin: Mori\nSuite: %s\n' "$suite" > "$empty/$dists/main/binary-amd64/Packages"
expect_fail "an index with no packages is refused" "no packages" publish x "$empty" --dry-run

say
say "archive publisher: $passed passed, $failed failed"
(( failed == 0 )) || exit 1
