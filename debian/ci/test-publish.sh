#!/usr/bin/env bash
# Tests debian/publish.sh: that the directory it lays out is the archive a real
# system can be pointed at, and that every way it could come out wrong is refused
# out loud rather than published quietly.
#
# The updater test (debian/ci/test-mori-update.sh) consumes publish.sh's output and
# proves mori-update believes or refuses it. That leaves publish.sh's own contract
# untested: whether the files it serves still match the hashes in the signed Release,
# whether the keyring shipped by debian/mori-archive-keyring is the key that signed,
# and whether a run that could not sign stops instead of publishing an index nobody
# can install from. Those are the things that fail as a red herring later - the
# symptom shows up on an installed machine, far from the build that caused it.
#
# Real apt is the reader, in a rootdir inside the scratch tree, so nothing is written
# to the machine running this. Every refusal is followed by a state that must be
# accepted again, so a test cannot pass because the fixture broke for a reason
# unrelated to what it claims to check.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
publish="$tree/debian/publish.sh"
keyring_dir="${MORI_LAB_KEYRING:-/root/.mori-keys/gnupg}"
keyring_deb="${MORI_KEYRING_DEB:-$tree/debian/mori-archive-keyring_1_all.deb}"
suite="${SUITE:-trixie-nightly}"
# A channel is a suite said twice, so the fixtures below say the channel of the suite they are
# published under. Hardcoding nightly here would mean that running this file against a stable
# suite - which is what a release publish asks for - spent eight assertions refusing its own
# fixtures and calling that a broken release.
case "$suite" in
  trixie-stable) suite_channel=stable; other_suite=trixie-nightly ;;
  trixie-prerelease) suite_channel=prerelease; other_suite=trixie-stable ;;
  *) suite_channel=nightly; other_suite=trixie-stable ;;
esac
# A channel that is not this suite's, for the refusals that need one.
case "$suite_channel" in
  stable) other_channel=nightly ;;
  *) other_channel=stable ;;
esac
# The version shape this channel may carry. A candidate suite refuses a final version, because
# dpkg only puts a release above the candidate that leads to it when that candidate carries a
# ~ marker; a fixture written as 9.9.9 would be refused there for a reason that has nothing to
# do with what the fixture is there to check.
case "$suite_channel" in
  prerelease) suite_version='9.9.9~rc1' ;;
  *) suite_version='9.9.9' ;;
esac

passed=0
failed=0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mori-publish-lab.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }

# grep -q leaves at the first match, which closes the pipe while the writer before it is
# still running; under pipefail the pipeline status is then the writer's, whatever grep
# decided. Content is captured into a variable and matched from there, so a check cannot
# pass - or fail - because of how quickly a pipe drained.
say_content() { grep -Eq -- "$1" <<<"$2"; }

# expect_fail <label> <pattern> <cmd...>: the command must fail and say this reason.
# Failing quietly is a bad result too, and so is a pattern so loose that any error
# would satisfy it - the reason matched here is the specific one expected.
expect_fail() {
  local label=$1 pattern=$2; shift 2
  local out status=0
  out="$("$@" 2>&1)" || status=$?
  if (( status == 0 )); then
    bad "$label: the run succeeded and printed $(head -c 160 <<<"$out" | tr '\n' ' ')"
  elif grep -Eqi -- "$pattern" <<<"$out"; then
    ok "$label"
  else
    bad "$label: it failed, but said $(head -c 240 <<<"$out" | tr '\n' ' ')"
  fi
  last_output=$out
}

# expect_ok <label> <cmd...>
expect_ok() {
  local label=$1; shift
  local out status=0
  out="$("$@" 2>&1)" || status=$?
  if (( status == 0 )); then
    ok "$label"
  else
    bad "$label (exit $status): $(head -c 240 <<<"$out" | tr '\n' ' ')"
  fi
  last_output=$out
}

# One version of a throwaway source package, as a real .deb with its .changes, the way
# debian/build.sh leaves them in out/debian/. Kept minimal on purpose: this tests the
# archive layout and the signature, not package payloads.
make_pkg() { # make_pkg <source> <version> <outdir>
  local src_name=$1 version=$2 out=$3
  local src="$scratch/$src_name-$version"
  mkdir -p "$src/debian/source" "$src/usr/share/$src_name" "$out"
  printf '3.0 (native)\n' > "$src/debian/source/format"
  cat > "$src/debian/changelog" <<EOF
$src_name ($version) UNRELEASED; urgency=medium

  * Fixture for debian/ci/test-publish.sh.

 -- Mori OS <devel@morii-os.invalid>  Sun, 27 Dec 2026 17:00:00 +0000
EOF
  cat > "$src/debian/control" <<EOF
Source: $src_name
Section: misc
Priority: optional
Maintainer: Mori OS <devel@morii-os.invalid>
Build-Depends: debhelper-compat (= 13)
Rules-Requires-Root: no

Package: $src_name
Architecture: amd64
Depends: \${misc:Depends}
Description: Mori publish test fixture
 A package that does nothing, published so the archive has a real index to check.
EOF
  printf '#!/usr/bin/make -f\n%%:\n\tdh $@\n' > "$src/debian/rules"
  chmod +x "$src/debian/rules"
  echo "$src_name $version amd64" > "$src/usr/share/$src_name/notice.txt"
  (cd "$src" && dpkg-buildpackage -us -uc --no-sign -r -d > "$scratch/build-$src_name-$version.log" 2>&1) \
    || { echo "could not build the $src_name $version fixture" >&2
         tail -20 "$scratch/build-$src_name-$version.log" >&2; exit 1; }
  mv "$scratch"/${src_name}_${version}_* "$scratch"/${src_name}_${version}.* "$out/" \
    || { echo "the $src_name $version build left no package in $scratch" >&2; exit 1; }
  [[ -f $out/${src_name}_${version}_amd64.deb && -f $out/${src_name}_${version}_amd64.changes ]] \
    || { echo "the $src_name $version build left no .deb or .changes" >&2; exit 1; }
}

# A dbgsym package, listed in the .changes the way dpkg-buildpackage lists it, so the
# filter in publish.sh is tested against the record it is meant to read rather than
# against a stray file that was never part of the upload.
make_dbgsym() { # make_dbgsym <version> <outdir>
  local version=$1 out=$2
  local dir="$scratch/dbg-$version" deb="$out/mori-lab-dbgsym_${version}_amd64.deb"
  mkdir -p "$dir/DEBIAN" "$dir/usr/lib/debug/.build-id"
  cat > "$dir/DEBIAN/control" <<EOF
Package: mori-lab-dbgsym
Source: mori-lab
Version: $version
Architecture: amd64
Maintainer: Mori OS <devel@morii-os.invalid>
Priority: optional
Section: debug
Description: debug symbols for mori-lab
EOF
  echo "debug" > "$dir/usr/lib/debug/.build-id/fake.debug"
  dpkg-deb -b --root-owner-group "$dir" "$deb" >/dev/null \
    || { echo "could not build the $version dbgsym" >&2; exit 1; }
  python3 - "$out/mori-lab_${version}_amd64.changes" "$deb" <<'PY'
import hashlib, os, sys
changes, deb = sys.argv[1], sys.argv[2]
name = os.path.basename(deb)
size = os.stat(deb).st_size
raw = open(deb, 'rb').read()
digests = {alg: hashlib.new(alg, raw).hexdigest() for alg in ('md5', 'sha1', 'sha256')}
lines = open(changes).read().splitlines(True)
sections = {'Checksums-Sha1': digests['sha1'], 'Checksums-Sha256': digests['sha256']}
out, i = [], 0
while i < len(lines):
    line = lines[i]
    out.append(line)
    head = line.split(':', 1)[0]
    if head in sections or head == 'Files':
        while i + 1 < len(lines) and lines[i + 1].startswith(' '):
            i += 1
            out.append(lines[i])
        if head == 'Files':
            out.append(' %s %d admin optional %s\n' % (digests['md5'], size, name))
        else:
            out.append(' %s %d %s\n' % (sections[head], size, name))
    i += 1
open(changes, 'w').writelines(out)
PY
  grep -q "mori-lab-dbgsym_${version}_amd64.deb" "$out/mori-lab_${version}_amd64.changes" \
    || { echo "the dbgsym was not added to the .changes; the test would prove nothing" >&2; exit 1; }
}

[[ -x $publish ]] || { echo "publish.sh is missing or not executable" >&2; exit 1; }
[[ -d $keyring_dir/private-keys-v1.d ]] || {
  echo "no signing key in $keyring_dir; run debian/ci/apt-key.sh first" >&2; exit 1; }
[[ -f $keyring_deb ]] || { echo "build mori-archive-keyring first: $keyring_deb is absent" >&2; exit 1; }
command -v apt-ftparchive >/dev/null || { echo "apt-ftparchive is not installed" >&2; exit 1; }
command -v dcmd >/dev/null || { echo "devscripts (dcmd) is not installed" >&2; exit 1; }
command -v gpgv >/dev/null || { echo "gpgv is not installed" >&2; exit 1; }
command -v apt-get >/dev/null || { echo "apt-get is not installed" >&2; exit 1; }
command -v apt-cache >/dev/null || { echo "apt-cache is not installed" >&2; exit 1; }

# The keyring an installed system holds, taken out of the built package rather than
# written here, so what is asserted below is what an image actually ships.
dpkg-deb -x "$keyring_deb" "$scratch/keyring"
shipped_keyring="$scratch/keyring/usr/share/keyrings/mori-os-archive-keyring.gpg"
[[ -s $shipped_keyring ]] || { echo "$keyring_deb ships no keyring" >&2; exit 1; }

say "== step 0: the refusals come before anything is published =="
# Each of these is publish.sh asked to produce a signed archive in a state where it
# cannot. Writing the indexes anyway is the failure this script exists to catch: a
# build log can read "published" for an index no client will accept.
empty_out="$scratch/out-empty"; mkdir -p "$empty_out"
expect_fail "an out directory with no packages is refused" "no packages in" \
  bash "$publish" "$suite" "$scratch/repo-unused" "$empty_out"
expect_fail "no arguments prints the usage" "Usage: debian/publish.sh" \
  bash "$publish"
expect_fail "an unknown option is refused" "unknown option" \
  bash "$publish" --encrypt "$suite" "$scratch/repo-unused" "$empty_out"

make_pkg mori-lab 1 "$scratch/out-1"
make_dbgsym 1 "$scratch/out-1"

# --sign with a home holding only the public half. gpg exits 0 having written no
# InRelease in exactly this state, so publish.sh looks for a secret key first.
pubhome="$scratch/public-only"; mkdir -m 700 -p "$pubhome"
gpg --homedir "$pubhome" --batch --import "$shipped_keyring" >/dev/null 2>&1 \
  || { echo "could not import the shipped keyring into $pubhome" >&2; exit 1; }
if grep -q '^sec:' <(gpg --homedir "$pubhome" --batch --list-secret-keys --with-colons 2>/dev/null); then
  bad "the public-only home unexpectedly holds a secret key, so the refusal below would prove nothing"
else
  ok "the public-only home holds the public half and no secret key"
fi
expect_fail "--sign refuses when GNUPGHOME has no secret key" "no secret key" \
  env GNUPGHOME="$pubhome" bash "$publish" --sign "$suite" "$scratch/repo-nosign" "$scratch/out-1"
if [[ -e "$scratch/repo-nosign/dists/$suite/InRelease" ]]; then
  bad "the refused publish still left an InRelease behind"
else
  ok "the refused publish left no InRelease to be served"
fi

# An empty home: the same refusal, for a secret that arrived empty rather than as a key.
emptyhome="$scratch/home-empty"; mkdir -m 700 -p "$emptyhome"
expect_fail "--sign refuses on an empty GNUPGHOME" "no secret key" \
  env GNUPGHOME="$emptyhome" bash "$publish" --sign "$suite" "$scratch/repo-emptyhome" "$scratch/out-1"

# A suite may not be filled from two sources that both built the same package.
dupe_dir="$scratch/dupe"
mkdir -p "$dupe_dir/pool/$suite/main/mori-lab"
cp "$scratch/out-1/mori-lab_1_amd64.deb" "$dupe_dir/pool/$suite/main/mori-lab/"
expect_fail "--add refuses a source that was built and is also kept" "was built and is also in" \
  bash "$publish" --add "$dupe_dir" "$suite" "$scratch/repo-dupe" "$scratch/out-1"

say "== step 1: a published, signed archive =="
make_pkg mori-lab 2 "$scratch/out-2"
make_dbgsym 2 "$scratch/out-2"
export GNUPGHOME="$keyring_dir"
publish_log="$scratch/publish.log"
if ! bash "$publish" --sign "$suite" "$scratch/repo" "$scratch/out-1" "$scratch/out-2" \
     > "$publish_log" 2>&1; then
  say "publish.sh failed"; cat "$publish_log"; exit 1
fi
ok "two builds were published into one suite"
grep -Eq "signed dists/$suite/InRelease with [0-9A-F]{16,}" "$publish_log" \
  && ok "the log names the key it signed with" \
  || bad "the log does not report a signing key id: $(grep -i signed "$publish_log" | head -1)"
dists="$scratch/repo/dists/$suite"

find "$scratch/repo/pool" -type f -printf '%f\n' | sort > "$scratch/pool.txt"
grep -qx 'mori-lab_1_amd64.deb' "$scratch/pool.txt" && grep -qx 'mori-lab_2_amd64.deb' "$scratch/pool.txt" \
  && ok "both binary packages are in the pool" \
  || bad "the pool is missing a built package: $(tr '\n' ' ' <"$scratch/pool.txt")"
grep -q 'dbgsym' "$scratch/pool.txt" \
  && bad "a dbgsym was published" || ok "debug symbol packages stay out of the archive"
grep -q 'buildinfo' "$scratch/pool.txt" \
  && bad "a .buildinfo was published" || ok "build metadata stays out of the archive"
grep -q '\.changes$' "$scratch/pool.txt" \
  && bad "a .changes was published" || ok "the upload description stays out of the archive"
grep -q '\.dsc$' "$scratch/pool.txt" \
  && ok "the source control file is in the pool" || bad "no .dsc was published, so apt-get source cannot fetch the source"

# Every index apt is offered has to hash to what the signed Release records. This is
# the read-back: publish.sh wrote both, and an archive where they disagree is served
# happily by any web server and refused by every client that checks. Release names its
# files relative to the suite directory, which is what apt-ftparchive was pointed at.
for index in "$dists/main/binary-amd64/Packages" "$dists/main/binary-amd64/Packages.xz" \
             "$dists/main/binary-amd64/Packages.gz" "$dists/main/source/Sources" \
             "$dists/main/source/Sources.xz"; do
  [[ -f $index ]] || { bad "${index#"$dists/"} is missing"; continue; }
  rel="${index#"$dists/"}"
  want="$(awk -v f="$rel" '
    $1 == "SHA256:" { inblock = 1; next }
    inblock && NF == 3 && $3 == f { print $1; exit }
    inblock && NF == 0 { exit }
  ' "$dists/Release")"
  got="$(sha256sum "$index" | cut -d' ' -f1)"
  if [[ -n $want && $want == "$got" ]]; then
    ok "$rel matches the SHA-256 recorded in Release"
  else
    bad "$rel does not match Release (recorded ${want:-nothing}, file $got)"
  fi
done
# The same assertion for the file whose hash is the one the updater compares against,
# read out of the signed clearsigned body rather than out of the plaintext Release.
in_body_hash="$(awk '/^SHA256:/{b=1;next} b&&NF==3&&$3=="main/binary-amd64/Packages"{print $1;exit}' \
  <(sed -n '/^-----BEGIN PGP SIGNED MESSAGE-----$/,/^\-----BEGIN PGP SIGNATURE-----$/p' "$dists/InRelease" \
     | sed '/^-----/d; /^Hash:/d; s/^ //'))"
got_hash="$(sha256sum "$dists/main/binary-amd64/Packages" | cut -d' ' -f1)"
[[ -n $in_body_hash && $in_body_hash == "$got_hash" ]] \
  && ok "the signature's own payload records the served index hash" \
  || bad "the InRelease payload does not record the served index (${in_body_hash:-nothing})"

grep -q '^Architectures: amd64$' "$dists/Release" \
  && ok "Release declares the architecture it indexes" || bad "Release declares no usable architecture"
grep -q "^Suite: $suite$" "$dists/Release" \
  && ok "Release names the suite" || bad "Release does not name the suite"
grep -q '^Origin: Mori OS$' "$dists/Release" \
  && ok "Release states its origin" || bad "Release carries no Origin, which shows an installed system no vendor"
index_body="$(xz -dc "$dists/main/binary-amd64/Packages.xz" || true)"
say_content '^Version: 2$' "$index_body" \
  && ok "the newer of the two builds is what the index offers" || bad "the index does not offer version 2"

say "== step 2: the signature is over the metadata, by the shipped key =="
expect_ok "gpgv accepts InRelease against the shipped keyring" \
  gpgv --keyring "$shipped_keyring" "$dists/InRelease"
expect_ok "gpgv accepts the detached Release.gpg against the shipped keyring" \
  gpgv --keyring "$shipped_keyring" "$dists/Release.gpg" "$dists/Release"
# gpgv's exit code answers "did the signature compute", and measured on gnupg 2.2.27 that is
# yes for a revoked key and for an expired one too. So the two lines above would stay green
# through a publish that signed with a key Mori had already retired, and the revocation bit
# has to be read separately: it is the difference between "Mori's key" and "a Mori-shaped key".
rv_home="$scratch/revocation-home"; mkdir -m 700 -p "$rv_home"
gpg --homedir "$rv_home" --batch --quiet --import "$shipped_keyring" >/dev/null 2>&1 || true
rv_state="$(gpg --homedir "$rv_home" --batch --list-keys --with-colons \
  | awk -F: '$1 == "pub" { print substr($2, 1, 1); exit }')"
if [[ $rv_state == r ]]; then
  bad "the shipped keyring's key is REVOKED: nothing Mori publishes can be trusted by it"
else
  ok "the shipped keyring names a key that is not revoked (state ${rv_state:-none})"
fi
rv_sig="$(gpg --homedir "$rv_home" --batch --status-fd 1 --verify "$dists/InRelease" 2>/dev/null \
  | awk '/^\[GNUPG:\] (REVKEYSIG|EXPKEYSIG|ERRSIG|VALIDSIG)/ { print $2; exit }')"
if [[ $rv_sig == VALIDSIG ]]; then
  ok "the signature verifies as current, not revoked or expired"
else
  bad "verifying InRelease reported ${rv_sig:-no status} instead of VALIDSIG"
fi
verify_home="$scratch/verify-home"; mkdir -m 700 -p "$verify_home"
verify_log="$scratch/verify.log"
gpg --homedir "$verify_home" --no-default-keyring --keyring "$shipped_keyring" \
  --batch --verify "$dists/InRelease" >"$verify_log" 2>&1 || true
signer_key="$(grep -oE 'using [A-Za-z]+ key [0-9A-F]+' "$verify_log" | sed -n '1p' | awk '{print $NF}' || true)"
[[ -n $signer_key ]] && ok "the archive is signed by key $signer_key" \
  || bad "the signing key cannot be read out of the verification output"
grep -q 'Good signature' "$verify_log" \
  && ok "gpg reports a good signature, not merely an armour block" \
  || bad "gpg did not report a good signature against the shipped keyring"
# gpg names the key that made the signature, which here is the signing subkey, so the
# assertion is that the named key belongs to the shipped keyring. Both the fingerprint
# and the short id gpg may print are collected so a format change is not read as a
# stranger key.
keyring_ids="$scratch/keyring-ids"
gpg --homedir "$verify_home" --no-default-keyring --keyring "$shipped_keyring" \
  --list-keys --with-colons | awk -F: '$1 == "fpr" { f = $10; print f; print substr(f, length(f) - 15) }' \
  > "$keyring_ids"
if [[ -n $signer_key ]] && grep -qx "$signer_key" "$keyring_ids"; then
  ok "that key is one of the keys mori-archive-keyring ships"
else
  bad "the archive is signed by $signer_key, which is not in the shipped keyring ($(tr '\n' ' ' <"$keyring_ids"))"
fi

# A signed file that is then edited must not still verify. Without this, the checks
# above would only prove a signature block was present.
cp "$dists/Release" "$scratch/Release.orig"
printf 'Origin: someone else\n' >> "$dists/Release"
expect_fail "editing Release breaks the detached signature" "BAD signature|error" \
  gpgv --keyring "$shipped_keyring" "$dists/Release.gpg" "$dists/Release"
mv "$scratch/Release.orig" "$dists/Release"
expect_ok "the unedited Release verifies again" \
  gpgv --keyring "$shipped_keyring" "$dists/Release.gpg" "$dists/Release"

say "== step 3: real apt reads the archive, and reads a tampered one as broken =="
# A rootdir inside the scratch tree: apt writes its lists here, never to the host's
# /var. Dir::Bin stays on the host so the acquire methods are still found.
aptdir="$scratch/apt"
mkdir -p "$aptdir/etc/apt/sources.list.d" "$aptdir/etc/apt/preferences.d" \
         "$aptdir/var/lib/apt/lists/partial" "$aptdir/var/cache/apt/archives/partial" \
         "$aptdir/var/lib/dpkg"
: > "$aptdir/var/lib/dpkg/status"
mkdir -p "$scratch/keyrings"
cp "$shipped_keyring" "$scratch/keyrings/mori-os-archive-keyring.gpg"
apt_opts=(-o Dir="$aptdir" -o Dir::State="$aptdir/var/lib/apt" -o Dir::Cache="$aptdir/var/cache/apt"
          -o Dir::Etc="$aptdir/etc/apt" -o Dir::State::status="$aptdir/var/lib/dpkg/status"
          -o Dir::Bin=/usr/lib/apt -o APT::Sandbox::User=root -o APT::Update::Error-Mode=any)
apt_update() { apt-get "${apt_opts[@]}" -o Dir::Etc::sourcelist="$1" -o Dir::Etc::sourceparts="-" update; }
apt_policy() { local src=$1; shift; apt-cache "${apt_opts[@]}" -o Dir::Etc::sourcelist="$src" \
  -o Dir::Etc::sourceparts="-" policy "$@"; }
# apt reuses a list file it already holds, so a mutation of the archive is only seen by
# a client that has to fetch again. Cached lists are dropped before each read below,
# which is also what a machine does after the metadata it first saw went stale.
drop_lists() { find "$aptdir/var/lib/apt/lists" -maxdepth 1 -type f -delete; }

cat > "$scratch/apt-auth.sources" <<EOF
Types: deb
URIs: file://$scratch/repo
Suites: $suite
Components: main
Signed-By: $scratch/keyrings/mori-os-archive-keyring.gpg
EOF
drop_lists
expect_ok "apt accepts the signed archive using the shipped keyring" apt_update "$scratch/apt-auth.sources"
lab_policy="$(apt_policy "$scratch/apt-auth.sources" mori-lab || true)"
if grep -Eq '^[[:space:]]+2[[:space:]]+[0-9]+' <<<"$lab_policy"; then
  ok "apt offers version 2 from this archive"
else
  bad "apt updated but does not offer the published version 2: $(head -8 <<<"$lab_policy" | tr '\n' ' ')"
fi

# The archive with the served index changed. apt must refuse it, because the hash in
# the signed Release no longer matches: the man-in-the-middle case the signature
# exists for, judged by apt rather than by mori-update. All three copies of the index
# are changed, because apt fetches whichever it prefers and a test that edited only
# the one it did not fetch would prove nothing.
cp "$dists/main/binary-amd64/Packages" "$scratch/Packages.orig"
cp "$dists/main/binary-amd64/Packages.xz" "$scratch/Packages.xz.orig"
cp "$dists/main/binary-amd64/Packages.gz" "$scratch/Packages.gz.orig"
printf 'Package: not-mori\nArchitecture: amd64\nVersion: 9\n' >> "$dists/main/binary-amd64/Packages"
xz -f -k "$dists/main/binary-amd64/Packages" >/dev/null 2>&1 || true
gzip -f -k -n "$dists/main/binary-amd64/Packages" >/dev/null 2>&1 || true
drop_lists
expect_fail "apt refuses an index that no longer matches the signed Release" "hash sum mismatch" \
  apt_update "$scratch/apt-auth.sources"
tampered_policy="$(apt_policy "$scratch/apt-auth.sources" not-mori || true)"
if ! grep -Eq '^[[:space:]]+9[[:space:]]+[0-9]+' <<<"$tampered_policy"; then
  ok "the tampered package is not offered by apt after the refused update"
else
  bad "apt took a package out of an index whose hash did not match"
fi
# apt keeps the lists it downloaded; the refused index must not be among them. The
# partial directory is excluded because a download that was rejected is allowed to have
# been written there before the hash was checked.
list_hits="$(find "$aptdir/var/lib/apt/lists" -maxdepth 1 -type f -exec grep -l 'not-mori' {} + 2>/dev/null || true)"
if [[ -n $list_hits ]]; then
  bad "the tampered index is sitting in apt's list cache"
else
  ok "the tampered index never reached apt's list cache"
fi
cp "$scratch/Packages.orig" "$dists/main/binary-amd64/Packages"
cp "$scratch/Packages.xz.orig" "$dists/main/binary-amd64/Packages.xz"
cp "$scratch/Packages.gz.orig" "$dists/main/binary-amd64/Packages.gz"
drop_lists
expect_ok "apt accepts the archive again once the index is restored" apt_update "$scratch/apt-auth.sources"

# An archive published without --sign, offered to the same authenticated source. apt
# must not take it: this is why a nightly that could not sign has to go red rather
# than upload.
bash "$publish" "$suite" "$scratch/repo-unsigned" "$scratch/out-1" > "$scratch/publish-unsigned.log" 2>&1 \
  || { say "the unsigned publish failed:"; cat "$scratch/publish-unsigned.log"; exit 1; }
[[ -f "$scratch/repo-unsigned/dists/$suite/Release" ]] \
  && ok "publish.sh without --sign still lays out a Release" || bad "the unsigned publish wrote no Release"
[[ -e "$scratch/repo-unsigned/dists/$suite/InRelease" ]] \
  && bad "an unsigned publish produced an InRelease" || ok "publish.sh without --sign writes no signature at all"
cat > "$scratch/apt-unsigned.sources" <<EOF
Types: deb
URIs: file://$scratch/repo-unsigned
Suites: $suite
Components: main
Signed-By: $scratch/keyrings/mori-os-archive-keyring.gpg
EOF
drop_lists
expect_fail "apt refuses the unsigned archive" "not signed|NO_PUBKEY|unsigned|authentication|Missing InRelease" \
  apt_update "$scratch/apt-unsigned.sources"
say "        note: apt's words for the unsigned archive were: $(head -c 140 <<<"${last_output:-}" | tr '\n' ' ')"

say "== step 4: republishing a suite replaces it, --add keeps history =="
# The pool and dists for a suite are removed first, so a suite rebuilt from one out
# directory offers only that build. Keeping older packages is debian/fetch-published.sh
# feeding --add, which needs a source publish.sh did not build - the dupe case above.
bash "$publish" --sign "$suite" "$scratch/repo" "$scratch/out-1" > "$scratch/republish.log" 2>&1 \
  || { say "the republish failed:"; cat "$scratch/republish.log"; exit 1; }
xz -dc "$dists/main/binary-amd64/Packages.xz" | grep -c '^Package: mori-lab$' > "$scratch/count"
republished_body="$(xz -dc "$dists/main/binary-amd64/Packages.xz" || true)"
if [[ "$(cat "$scratch/count")" == 1 ]] && ! say_content '^Version: 2$' "$republished_body"; then
  ok "republishing from one build leaves the replaced build out of the index"
else
  bad "the republished index still carries the replaced build ($(cat "$scratch/count") records)"
fi
find "$scratch/repo/pool" -name '*.deb' -printf '%f\n' | sort > "$scratch/pool2.txt"
grep -qx 'mori-lab_2_amd64.deb' "$scratch/pool2.txt" \
  && bad "the replaced build is still in the pool" || ok "the replaced build is gone from the pool"
expect_ok "the republished suite still verifies" gpgv --keyring "$shipped_keyring" "$dists/InRelease"

# A second suite stands in for a previously published archive, as fetched by
# debian/fetch-published.sh: same source name would be a conflict, so it is a package
# this run did not build.
make_pkg mori-keep 7 "$scratch/out-keep"
bash "$publish" "$suite" "$scratch/published-repo" "$scratch/out-keep" \
  > "$scratch/publish-keep.log" 2>&1 \
  || { say "the fixture archive for --add could not be published:"; cat "$scratch/publish-keep.log"; exit 1; }
ok "a stand-in published archive was made from a package this run does not rebuild"
bash "$publish" --sign --add "$scratch/published-repo" "$suite" "$scratch/repo" "$scratch/out-1" \
  > "$scratch/add.log" 2>&1 || { say "the --add publish failed:"; cat "$scratch/add.log"; exit 1; }
add_body="$(xz -dc "$dists/main/binary-amd64/Packages.xz" || true)"
say_content '^Package: mori-keep$' "$add_body" \
  && ok "--add keeps the previously published package in the index" \
  || bad "--add dropped the previously published package: $(grep '^Package:' <<<"$add_body" | tr '\n' ' ')"
find "$scratch/repo/pool" -name '*.deb' -printf '%f\n' | sort > "$scratch/pool3.txt"
grep -qx 'mori-keep_7_amd64.deb' "$scratch/pool3.txt" \
  && ok "--add copied the kept package into the pool" || bad "--add left the kept package out of the pool ($(tr '\n' ' ' <"$scratch/pool3.txt"))"
expect_ok "the archive with kept packages still verifies" \
  gpgv --keyring "$shipped_keyring" "$dists/InRelease"
drop_lists
expect_ok "apt still accepts the archive with kept packages" apt_update "$scratch/apt-auth.sources"

say "== step 5: what a republish of the same input does, and does not, reproduce =="
# docs/ARCHIVE-HOSTING.md claims the downloaded tree plus the signed .changes files are
# enough to republish, which is a sentence worth having tested rather than believed. It
# is measured here from two runs of this script's own publisher on one input, and the
# answer is narrower than the claim: what a republish reproduces is the archive's
# content - the .deb files and the package and source indexes, which is what every
# client hashes - while the index date and the two signatures cannot be reproduced,
# because apt-ftparchive writes the clock into Date: whatever the environment says and
# a GnuPG signature packet carries the time it was made.
republish_epoch=1700000000
for side in a b; do
  if ! env SOURCE_DATE_EPOCH="$republish_epoch" bash "$publish" --sign "$suite" \
       "$scratch/republish-$side" "$scratch/out-1" "$scratch/out-2" \
       > "$scratch/republish-$side.log" 2>&1; then
    say "the $side republish failed:"; cat "$scratch/republish-$side.log"; exit 1
  fi
  # Two publishes inside the same second agree on every byte, because RSA signs the
  # same way twice and the index date has no sub-second resolution. Waiting makes this
  # measure what a real republish - hours or days later - does rather than what a
  # coincidence does.
  sleep 2
done
ok "the same input was published twice"

# Every file but the ones that carry a timestamp has to match, or the claim that a
# publish is checkable against its inputs is false. The "|| true" wrappers are because
# diff and grep exit non-zero when they find, or do not find, what this step is looking
# for, which under pipefail would end the run before the assertion is reached.
if ! diff -rq "$scratch/republish-a/pool" "$scratch/republish-b/pool" > "$scratch/pool.diff" 2>&1; then
  bad "two publishes of one input put different bytes in the pool"
  sed 's/^/        /' "$scratch/pool.diff" | head -5
else
  ok "the .deb files in the pool are byte-identical across a republish"
fi
for index in main/binary-amd64/Packages main/binary-amd64/Packages.gz \
             main/binary-amd64/Packages.xz main/source/Sources main/source/Sources.xz; do
  if ! cmp -s "$scratch/republish-a/dists/$suite/$index" "$scratch/republish-b/dists/$suite/$index"; then
    bad "$index differs between two publishes of one input"
  else
    ok "$index is byte-identical across a republish"
  fi
done

changed="$(cd "$scratch" && { diff -rq republish-a republish-b || true; } \
            | sed -E "s|^Files republish-a/dists/$suite/(.*) and republish-b/.* differ$|\1|" \
            | sort | tr '\n' ' ')"
if [[ "$changed" == "InRelease Release Release.gpg " ]]; then
  ok "only the dated index and its two signatures differ"
else
  bad "unexpected files changed between publishes: [$changed]"
fi
release_diff="$( { diff "$scratch/republish-a/dists/$suite/Release" \
                    "$scratch/republish-b/dists/$suite/Release" || true; } )"
date_lines="$(grep -c '^[<>]' <<<"$release_diff" || true)"
if [[ "$date_lines" == 2 ]] && grep -q '^< Date: ' <<<"$release_diff"; then
  ok "the difference in Release is the Date line and nothing else"
else
  bad "Release differs by $date_lines lines that are not just its date"
fi
published_date="$(grep -m1 '^Date:' "$scratch/republish-a/dists/$suite/Release" || true)"
epoch_date="Date: $(date -u -d "@$republish_epoch" '+%a, %d %b %Y %H:%M:%S +0000')"
if [[ "$published_date" == "$epoch_date" ]]; then
  bad "apt-ftparchive took its Date from SOURCE_DATE_EPOCH, so this control no longer measures what it says it does"
else
  ok "the index is dated by the clock, not by SOURCE_DATE_EPOCH ($(apt-ftparchive --version | sed -n '1p'))"
fi
expect_ok "both signatures verify, so a republish is still an archive clients accept" \
  gpgv --keyring "$shipped_keyring" "$scratch/republish-a/dists/$suite/InRelease"
expect_ok "and so does the second one" \
  gpgv --keyring "$shipped_keyring" "$scratch/republish-b/dists/$suite/InRelease"

say "== step 6: what a release says about itself, and what publish refuses to say =="
# The update page tells a person what is in a release out of these fields, so the numbering a
# reader walks is a published contract rather than an implementation detail. The refusals are
# the other half: prose that cannot fit on the page has to stop a publish rather than arrive as
# a truncated sentence on somebody's screen.
prose="$scratch/prose-info"
cat > "$prose" <<EOF
suite: $suite
version: $suite_version
name: Mori OS 9.9.9 Prose
channel: $suite_channel
notes: https://github.com/Morii-OS/mori-os/releases/tag/morios-9.9.9
date: 2026-12-29
intro: The release that describes itself.
feature: The dock sets its icon size and its background size apart from each other.
feature: The About page shows the Mori Bloom.

improvement: The update page says which release it is offering.
fix: Changing one dock size no longer overwrites the other.
EOF
prose_release="$scratch/repo-prose/dists/$suite/Release"
expect_ok "a release with prose publishes" \
  bash "$publish" --release-info "$prose" "$suite" "$scratch/repo-prose" "$scratch/out-1"
while IFS= read -r field; do
  if grep -Fqx -- "$field" "$prose_release"; then
    ok "stamped [$field]"
  else
    bad "the published index is missing [$field] ($(grep -c '^Mori-Release-' "$prose_release" || true) Mori-Release- lines)"
  fi
done <<'FIELDS'
Mori-Release-Intro: The release that describes itself.
Mori-Release-Feature-1: The dock sets its icon size and its background size apart from each other.
Mori-Release-Feature-2: The About page shows the Mori Bloom.
Mori-Release-Improvement-1: The update page says which release it is offering.
Mori-Release-Fix-1: Changing one dock size no longer overwrites the other.
FIELDS
# The blank line between the two features is dropped rather than numbered: the reader stops at
# the first number it cannot find, so a hole would hide every line after it.
if grep -q '^Mori-Release-Feature-3:' "$prose_release"; then
  bad "a blank release-info line was stamped as a feature, leaving a hole in the numbering"
else
  ok "a blank line is not stamped, so the numbers a reader walks stay unbroken"
fi
if grep -q '^Mori-Release-Fix-2:' "$prose_release"; then
  bad "a second fix was stamped where release-info named one"
else
  ok "the numbering stops where the release stops"
fi

# Too many lines, too long a line, too long an intro. Each has to be said out loud, because
# each would otherwise publish as a release note the page cannot show.
other_release_info() {  # <file> <extra lines...>
  { printf 'suite: %s\nversion: %s\nname: Mori OS 9.9.9 Fixture\n' "$suite" "$suite_version"
    printf 'notes: https://github.com/Morii-OS/mori-os/releases/tag/morios-9.9.9\n'
    printf 'date: 2026-12-29\n'; shift; printf '%s\n' "$@"; } > "$1"
}
too_many="$(for n in $(seq 1 13); do printf 'feature: line %d\n' "$n"; done)"
other_release_info "$scratch/too-many" "$too_many"
expect_fail "13 features in one section is refused" "12 at the most" \
  bash "$publish" --release-info "$scratch/too-many" "$suite" "$scratch/repo-toomany" "$scratch/out-1"

long_line="$(printf 'y%.0s' $(seq 1 201))"
other_release_info "$scratch/too-long" "fix: $long_line"
expect_fail "a 201-character release line is refused" "characters" \
  bash "$publish" --release-info "$scratch/too-long" "$suite" "$scratch/repo-toolong" "$scratch/out-1"

long_intro="$(printf 'x%.0s' $(seq 1 321))"
other_release_info "$scratch/long-intro" "intro: $long_intro"
expect_fail "a 321-character intro is refused" "intro" \
  bash "$publish" --release-info "$scratch/long-intro" "$suite" "$scratch/repo-longintro" "$scratch/out-1"
for refused in repo-toomany repo-toolong repo-longintro; do
  if [[ -e "$scratch/$refused/dists/$suite/InRelease" ]]; then
    bad "$refused: the refused publish left an InRelease to be served"
  else
    ok "$refused: nothing was signed, so nothing was published"
  fi
done

# A release-info staged for another suite stamps no identity at all, and that includes the
# prose: a line written for trixie-stable must not be attached to the archive beside it.
other_release_info "$scratch/other-suite" "feature: A line that belongs to another suite"
sed -i "s|^suite: .*|suite: $other_suite|" "$scratch/other-suite"
expect_ok "a release-info for another suite still publishes" \
  bash "$publish" --release-info "$scratch/other-suite" "$suite" "$scratch/repo-elsewhere" "$scratch/out-1"
stamped="$(grep -c '^Mori-' "$scratch/repo-elsewhere/dists/$suite/Release" || true)"
if [[ "$stamped" != 0 ]]; then
  bad "another suite's release identity reached $suite: $(grep '^Mori-' "$scratch/repo-elsewhere/dists/$suite/Release" | tr '\n' ' ')"
else
  ok "an identity staged for another suite stamps neither its version nor its prose"
fi

# A channel is a suite said twice, and the publish is the last moment where both halves are
# still editable. An index that names a channel other than its suite's is not a cosmetic
# problem: mori-update compares them and refuses, so the mistake here is an archive every
# machine on that suite declines to install. Each refusal is checked twice, once for the exit
# status and once for the InRelease being absent, because a publish that complains and signs
# anyway is the worst of the three outcomes.
for wrong in "channel: $other_channel suite: $suite" "channel: weekly suite: $suite"; do
  key="${wrong%% *}"
  bad_value="${wrong#channel: }"
  bad_value="${bad_value%% suite:*}"
  other_release_info "$scratch/bad-$key" "channel: $bad_value"
  expect_fail "channel $bad_value published to $suite is refused" "channel" \
    bash "$publish" --release-info "$scratch/bad-$key" "$suite" \
                    "$scratch/repo-bad-$key" "$scratch/out-1"
  if [[ -e "$scratch/repo-bad-$key/dists/$suite/InRelease" ]]; then
    bad "channel $bad_value: the refused publish still left an InRelease to be served"
  else
    ok "channel $bad_value: nothing was signed, so nothing was published"
  fi
done

# The version has to be the shape the channel carries, because dpkg's ordering is what makes a
# candidate superseded by its release rather than left behind by it.
other_release_info "$scratch/rc-on-stable" "channel: stable"
sed -i "s|^suite: .*|suite: trixie-stable|" "$scratch/rc-on-stable"
sed -i "s/^version: .*\$/version: 9.9.9~rc1/" "$scratch/rc-on-stable"
expect_fail "a pre-release version is refused on the stable channel" "pre-release" \
  bash "$publish" --release-info "$scratch/rc-on-stable" trixie-stable \
                  "$scratch/repo-rc-stable" "$scratch/out-1"
other_release_info "$scratch/plain-on-prerelease" "channel: prerelease"
sed -i "s|^suite: .*|suite: trixie-prerelease|" "$scratch/plain-on-prerelease"
sed -i "s/^version: .*\$/version: 9.9.9/" "$scratch/plain-on-prerelease"
expect_fail "a final version is refused on the prerelease channel" "pre-release" \
  bash "$publish" --release-info "$scratch/plain-on-prerelease" trixie-prerelease \
                  "$scratch/repo-plain-pre" "$scratch/out-1"
other_release_info "$scratch/rc-on-prerelease" "channel: prerelease"
sed -i "s|^suite: .*|suite: trixie-prerelease|" "$scratch/rc-on-prerelease"
sed -i "s/^version: .*\$/version: 9.9.9~rc1/" "$scratch/rc-on-prerelease"
expect_ok "a ~ candidate is the right shape for the prerelease channel" \
  bash "$publish" --release-info "$scratch/rc-on-prerelease" trixie-prerelease \
                  "$scratch/repo-rc-pre" "$scratch/out-1"
expect_ok "and the channel reaches the index it is signed into" \
  grep -Fxq "Mori-Channel: prerelease" "$scratch/repo-rc-pre/dists/trixie-prerelease/Release"

# The file a release really publishes from, not a fixture written above. debian/release-info is
# the only place the release identity and its prose live, and the prose is what an installed
# system reads back out of the signature on the Software Update page; check-versions.sh reads
# that file as text, while this publishes it, so what the shipped mori-update would be handed is
# checked against what was staged rather than against a copy of the same words typed twice.
#
# The suite it is published into comes out of the staged file and not out of this test's
# fixture suite, because a release identity belongs to the suite it is released into and the
# two are not the same thing from 1.4.1 onwards: the tree stages its identity for
# trixie-stable while the automatic builds publish trixie-nightly. Reading the suite from the
# file is also the command a release actually runs, which is the thing worth proving.
staged_info="$tree/debian/release-info"
staged_suite="$(sed -n 's/^suite:[[:space:]]*//p' "$staged_info" | head -1)"
staged_version="$(sed -n 's/^version:[[:space:]]*//p' "$staged_info" | head -1)"
if [[ -z "$staged_suite" ]]; then
  bad "debian/release-info names the suite it is staged for"
  staged_suite="$suite"
else
  ok "debian/release-info names the suite it is staged for ($staged_suite)"
fi
staged_repo="$scratch/repo-staged/dists/$staged_suite/Release"
expect_ok "the release identity staged in debian/release-info publishes to $staged_suite" \
  bash "$publish" --release-info "$staged_info" "$staged_suite" "$scratch/repo-staged" "$scratch/out-1"
if [[ -n "$staged_version" ]] && grep -Fxq -- "Mori-Version: $staged_version" "$staged_repo"; then
  ok "the published index names the staged release ($staged_version)"
else
  bad "the index does not name the release staged in debian/release-info ($staged_version)"
fi
for pair in "name:Mori-Release-Name" "channel:Mori-Channel" "notes:Mori-Release-Notes" \
            "date:Mori-Release-Date" "intro:Mori-Release-Intro"; do
  key="${pair%%:*}"
  want="$(sed -n "s/^${key}:[[:space:]]*//p" "$staged_info" | head -1)"
  [[ -n "$want" ]] || continue
  if grep -Fxq -- "${pair#*:}: $want" "$staged_repo"; then
    ok "staged ${key} is in the index"
  else
    bad "debian/release-info's ${key} did not reach the index as [${pair#*:}]"
  fi
done
for key in Feature Improvement Fix; do
  lower="$(tr 'A-Z' 'a-z' <<<"$key")"
  row=0
  while IFS= read -r line; do
    row=$((row + 1))
    if grep -Fxq -- "Mori-Release-${key}-${row}: $line" "$staged_repo"; then
      ok "staged ${lower} ${row} is in the index"
    else
      bad "debian/release-info's ${lower} ${row} did not reach the index: $(head -c 120 <<<"$line")"
    fi
  done < <(sed -n "s/^${lower}:[[:space:]]*//p" "$staged_info" | grep -v '^[[:space:]]*$')
  # A numbered list a reader walks must stop at the row the file did not write, which is the
  # same contract the fixture above checks - here it is checked against what is being released.
  if grep -q "^Mori-Release-${key}-$((row + 1)):" "$staged_repo"; then
    bad "the index numbered a ${lower} line debian/release-info does not hold"
  fi
done

# The same real file, published beside the suite it was not staged for, must stamp nothing -
# the refusal the fixture above proves, proven against the identity a release would actually
# move. This is the case that exists from 1.4.1: debian/release-info describes trixie-stable
# while the nightly builds publish beside it, and an index for nightly carrying stable's
# channel is an index every nightly machine then refuses to install from.
if [[ "$staged_suite" != "$suite" ]]; then
  expect_ok "publishing the staged identity beside $suite is not refused for that reason" \
    bash "$publish" --release-info "$staged_info" "$suite" "$scratch/repo-staged-beside" "$scratch/out-1"
  beside="$scratch/repo-staged-beside/dists/$suite/Release"
  stamped="$(grep -c '^Mori-' "$beside" 2>/dev/null || true)"
  if [[ "${stamped:-0}" != 0 ]]; then
    bad "$suite carries $stamped Mori- lines from a release staged for $staged_suite:" \
        "$(grep '^Mori-' "$beside" | tr '\n' ' ' | head -c 200)"
  else
    ok "the identity staged for $staged_suite stamped nothing on $suite"
  fi
  if [[ -s "$beside" ]]; then
    ok "$suite still got its own index, without another suite's release in it"
  else
    bad "$suite: publishing beside the staged release left no index to serve"
  fi
else
  ok "the staged release is staged for $suite, so there is no other suite to keep it out of"
fi

say
say "publish.sh: $passed passed, $failed failed"
(( failed == 0 )) || exit 1
