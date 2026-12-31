#!/usr/bin/env bash
# Tests mori-update against a real signed archive, built and published here.
#
# The updater's whole job is deciding whether an archive may be believed, so a test
# that hands it a fixture the test itself invented only proves the test agrees with
# the code. This publishes with debian/publish.sh, signs with the same ceremony the
# archive uses, installs the keyring that debian/mori-archive-keyring ships, and
# then lets mori-update read the result the way an installed system does: a deb822
# source, a keyring, and an index whose hash has to match a signed value.
#
# After that, each way the archive could have been tampered with is carried out
# against the tree on disk, and the run must refuse. Those refusals are the point of
# the script, and each one also checks the reason it printed: a mutation that made
# the updater crash would exit non-zero too, and passing on that would be worse than
# having no test. Step 0 therefore asserts the fixture is what the later steps assume.
#
# Nothing here installs anything. dpkg is asked to compare versions and to read a
# copied database (the admindir setting); apt is not called at all, so the machine
# running the test keeps the packages it had.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
program="$tree/debian/mori-update/usr/sbin/mori-update"
keyring_dir="${MORI_LAB_KEYRING:-/root/.mori-keys/gnupg}"
keyring_deb="${MORI_KEYRING_DEB:-$tree/debian/mori-archive-keyring_1_all.deb}"
suite="${SUITE:-trixie-nightly}"

passed=0
failed=0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mori-update-lab.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

# A CI runner has the key as an armoured secret and nothing on disk, so it is imported
# into a home inside the scratch tree, which the trap above already removes. Locally
# MORI_LAB_KEYRING names the custody home and no import happens.
if [[ -n ${SIGNING_KEY:-} ]]; then
  keyring_dir="$scratch/signing"
  mkdir -m 700 -p "$keyring_dir"
  if ! gpg --homedir "$keyring_dir" --batch --import <<<"$SIGNING_KEY" \
       > "$scratch/import.log" 2>&1; then
    echo "SIGNING_KEY did not import as a key:"; cat "$scratch/import.log"; exit 1
  fi
fi

say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }

# expect_run <want-status> <label> <args...>: runs the updater and checks the exit
# status, where 0 is ok, 1 a failure and 2 blocked. The status is what the timer and
# Mori Settings read, so it is what the contract is written against.
expect_run() {
  local want=$1 label=$2; shift 2
  local out status=0
  out="$("$@" 2>&1)" || status=$?
  if [[ $status -eq $want ]]; then
    ok "$label"
  else
    bad "$label (exit $status, wanted $want)"
    printf '%s\n' "$out" | sed 's/^/        | /' | head -8
  fi
  last_output=$out
}

# expect_says <label> <pattern>: the previous run must have printed this reason.
expect_says() {
  local label=$1 pattern=$2
  if grep -Eqi -- "$pattern" <<<"$last_output"; then
    ok "$label"
  else
    bad "$label: the run said $(head -c 200 <<<"$last_output" | tr '\n' ' ')"
  fi
}

# Builds one version of a throwaway package, as an amd64 deb plus its .changes, so
# publish.sh has a real archive to lay out. It ships one text file and no scripts:
# the test is about the index and the signature, not about payloads.
make_deb() { # make_deb <version> <outdir>
  local version=$1 out=$2
  local src="$scratch/src-$version"
  mkdir -p "$src/debian/source" "$src/usr/share/mori-lab" "$out"
  printf '3.0 (native)\n' > "$src/debian/source/format"
  cat > "$src/debian/changelog" <<EOF
mori-lab ($version) UNRELEASED; urgency=medium

  * Fixture for debian/ci/test-mori-update.sh.

 -- Mori OS <devel@morii-os.invalid>  Sun, 27 Dec 2026 17:00:00 +0000
EOF
  cat > "$src/debian/control" <<'EOF'
Source: mori-lab
Section: misc
Priority: optional
Maintainer: Mori OS <devel@morii-os.invalid>
Build-Depends: debhelper-compat (= 13)
Rules-Requires-Root: no

Package: mori-lab
Architecture: amd64
Depends: ${misc:Depends}
Description: Mori updater test fixture
 A package that does nothing, published so the updater has a real signed index to
 read and an older installed version to be newer than.
EOF
  printf '#!/usr/bin/make -f\n%%:\n\tdh $@\n' > "$src/debian/rules"
  chmod +x "$src/debian/rules"
  echo "mori-lab $version amd64" > "$src/usr/share/mori-lab/notice.txt"
  (cd "$src" && dpkg-buildpackage -us -uc --no-sign -r -d > "$scratch/build-$version.log" 2>&1) \
    || { echo "could not build the $version fixture package" >&2
         tail -20 "$scratch/build-$version.log" >&2; exit 1; }
  # The .changes, the .deb, the .dsc and its tarball all have to sit together:
  # publish.sh reads the file list out of the .changes and indexes sources from the
  # .dsc, and a .changes with a missing entry fails the publish rather the copy.
  mv "$scratch"/mori-lab_${version}_* "$scratch"/mori-lab_${version}.* "$out/" \
    || { echo "the $version build left no package in $scratch" >&2; exit 1; }
  [[ -f $out/mori-lab_${version}_amd64.deb && -f $out/mori-lab_${version}_amd64.changes ]] \
    || { echo "the $version build left no .deb or .changes" >&2; exit 1; }
}

[[ -x $program ]] || { echo "no updater at $program" >&2; exit 1; }
[[ -d $keyring_dir/private-keys-v1.d ]] || {
  echo "no signing key in $keyring_dir; run debian/ci/apt-key.sh first" >&2; exit 1; }
# In CI the keyring arrives as a built artifact rather than a file in the tree, so
# both places are looked in before saying it is missing.
if [[ ! -f $keyring_deb ]]; then
  for candidate in "$tree"/out/packages-*/mori-archive-keyring_*_all.deb \
                   "$tree"/../out/packages-*/mori-archive-keyring_*_all.deb; do
    [[ -f $candidate ]] && { keyring_deb=$candidate; break; }
  done
fi
[[ -f $keyring_deb ]] || {
  echo "build mori-archive-keyring first: $keyring_deb is absent" >&2; exit 1; }
command -v apt-ftparchive >/dev/null || { echo "apt-ftparchive is not installed" >&2; exit 1; }
command -v dcmd >/dev/null || { echo "devscripts (dcmd) is not installed" >&2; exit 1; }

say "== step 0: build a Mori archive =="
export GNUPGHOME="$keyring_dir"
make_deb 1 "$scratch/out-1"
make_deb 2 "$scratch/out-2"
# The release identity and the security flags are Mori's, staged in files the publish
# step reads. Both have to reach the updater through the signature, so the fixture
# publishes with them rather than letting the code be tested against an index that has
# never carried either.
cat > "$scratch/release-info" <<EOF
suite: $suite
version: 1.2.0
name: Mori OS 1.2.0 Validation
channel: nightly
notes: https://github.com/Morii-OS/mori-os/releases/tag/morios-1.2.0
date: 2026-12-28
intro: The fixture release, described by the index rather than by the application.
feature: The updater reads a release prose list out of the signed index.
feature: The update page can say what is in a release.
improvement: An archive that says nothing is shown as saying nothing.
fix: The release notes link is checked before it is offered.
EOF
cat > "$scratch/security-flags" <<EOF
# The fixture's newer version is flagged as a security fix, the way a release would
# flag a package that closes a named finding.
mori-lab 2 CVE-2026-0002 fixture security fix
EOF
publish_log="$scratch/publish.log"
if ! bash "$tree/debian/publish.sh" --sign \
        --release-info "$scratch/release-info" \
        --security-flags "$scratch/security-flags" \
        "$suite" "$scratch/repo" \
        "$scratch/out-1" "$scratch/out-2" > "$publish_log" 2>&1; then
  say "publish.sh failed"; cat "$publish_log"; exit 1
fi
ok "the archive was published and signed"
grep -q '^Mori-Version: 1.2.0$' "$scratch/repo/dists/$suite/Release" \
  && ok "the unsigned Release carries the staged version" \
  || bad "publish.sh stamped no release identity into $suite"

inrelease="$scratch/repo/dists/$suite/InRelease"
packages="$scratch/repo/dists/$suite/main/binary-amd64/Packages.xz"
grep -q '^-----BEGIN PGP SIGNED MESSAGE-----' "$inrelease" \
  && ok "InRelease is a clearsigned message" || { bad "InRelease is not clearsigned"; exit 1; }
grep -q '^-----BEGIN PGP SIGNATURE-----' "$inrelease" \
  && ok "InRelease carries a signature block" || { bad "InRelease has no signature"; exit 1; }
[[ -s $packages ]] && ok "the amd64 index exists" || { bad "no amd64 index"; exit 1; }
# Matched from a variable rather than a pipe: grep -q leaves at the first match, which
# closes the pipe under the reader, and under pipefail the pipeline status is then the
# reader's rather than the answer to the question.
index_body="$(xz -dc "$packages" || true)"
grep -q '^Package: mori-lab$' <<<"$index_body" \
  && ok "the index offers the fixture package" || { bad "the index does not list mori-lab"; exit 1; }
grep -q '^Version: 2$' <<<"$index_body" \
  && ok "the index offers version 2, newer than the fixture system" \
  || bad "version 2 is not in the index"

say "== step 1: a system that knows this archive =="
root="$scratch/root"
mkdir -p "$root/etc/apt/sources.list.d" "$root/usr/share/keyrings" \
         "$root/usr/share/mori/archive" "$root/var/lib/mori-update" "$root/run/lock"
# The keyring and the files naming its key come out of the built
# mori-archive-keyring package rather than being written here, so what is tested is
# what an image ships.
dpkg-deb -x "$keyring_deb" "$scratch/keyring-extract"
cp "$scratch/keyring-extract/usr/share/keyrings/mori-os-archive-keyring.gpg" "$root/usr/share/keyrings/"
cp "$scratch/keyring-extract"/usr/share/mori/archive/{fingerprint,keyid,subkey-fingerprint,subkey-id,created,expires} \
   "$root/usr/share/mori/archive/"
cat > "$root/etc/apt/sources.list.d/mori-os.sources" <<EOF
Types: deb
URIs: file://$scratch/repo
Suites: $suite
Components: main
Architectures: amd64
Signed-By: $root/usr/share/keyrings/mori-os-archive-keyring.gpg
EOF
# The installed side of the comparison: a dpkg database holding mori-lab 1, so
# version 2 in the index is an update rather than a package nobody has ever had.
mkdir -p "$root/var/lib/dpkg"
cat > "$root/var/lib/dpkg/status" <<'EOF'
Package: mori-lab
Status: install ok installed
Priority: optional
Section: misc
Maintainer: Mori OS <devel@morii-os.invalid>
Architecture: amd64
Version: 1
Description: Mori updater test fixture
 Installed at the old version so the index has something to be newer than.

EOF
cp -a "$inrelease" "$scratch/pristine-InRelease"
cp -a "$packages" "$scratch/pristine-Packages.xz"
cp -a "$root/etc/apt/sources.list.d/mori-os.sources" "$scratch/pristine-sources"
subkey="$(cat "$root/usr/share/mori/archive/subkey-fingerprint")"

args=("$program" --config "$scratch/no-such-config.json"
      --set "sources=$root/etc/apt/sources.list.d/mori-os.sources"
      --set "keyring=$root/usr/share/keyrings/mori-os-archive-keyring.gpg"
      --set "fingerprint_file=$root/usr/share/mori/archive/fingerprint"
      --set "subkey_fingerprint_file=$root/usr/share/mori/archive/subkey-fingerprint"
      --set "keyid_file=$root/usr/share/mori/archive/keyid"
      --set "subkey_id_file=$root/usr/share/mori/archive/subkey-id"
      --set "expires_file=$root/usr/share/mori/archive/expires"
      --set "state_dir=$root/var/lib/mori-update"
      --set "history=$root/var/lib/mori-update/history.jsonl"
      --set "status_file=$root/var/lib/mori-update/status.json"
      --set "retain_dir=$root/var/lib/mori-update/retain"
      --set "lock=$root/run/lock/mori-update.lock"
      --set "admindir=$root/var/lib/dpkg"
      --set "cache_archives=$root/var/cache/apt/archives")

installed_body="$(dpkg-query --admindir="$root/var/lib/dpkg" -W -f '${Package} ${Version}\n' mori-lab || true)"
if grep -q '^mori-lab 1$' <<<"$installed_body"; then
  ok "the copied dpkg database reports mori-lab 1"
else
  bad "the fixture dpkg database does not read as installed"; exit 1
fi

say "== step 2: the honest archive verifies =="
if ! expect_run 0 "check reports the pending update" "${args[@]}" check --json; then
  say "the updater refused a good archive:"; printf '%s\n' "$last_output"; exit 1
fi
json="$scratch/check.json"
"${args[@]}" check --json > "$json" 2>&1 || true
python3 - "$json" "$subkey" <<'PYTHON' && ok "the JSON names 1 -> 2, the subkey and amd64" \
  || { bad "the JSON said something else: $(head -c 300 "$json")"; failed=$((failed + 1)); }
import json, sys
payload = json.load(open(sys.argv[1]))
want = sys.argv[2]
rows = [p for p in payload['pending'] if p['package'] == 'mori-lab']
assert payload['status'] == 'available', payload['status']
assert rows and rows[0]['from'] == '1' and rows[0]['to'] == '2', rows
assert payload['signer'] == want, (payload['signer'], want)
assert payload['architecture'] == 'amd64', payload['architecture']
PYTHON

expect_run 0 "verify walks the chain" "${args[@]}" verify
printf '%s\n' "$last_output"
expect_says "verify names the shipped signing subkey" "signed by    $subkey"
index_sha="$(sha256sum "$scratch/pristine-Packages.xz" | cut -d' ' -f1 | tr 'a-f' 'A-F')"
expect_says "verify reports the published index hash" "$index_sha"
# The one check that would otherwise pass for the wrong reason: an index the updater
# reads but cannot parse offers nothing, and "nothing pending" is a passing exit
# status. So the number of packages it saw is asserted before any refusal is tested.
expect_says "the index was parsed, not just hashed" "packages     [1-9][0-9]* offered"

say "== step 3: an unsigned archive is refused =="
# The file apt would read, replaced by its own text with the armour stripped: the
# bytes are the real Release, only nobody signed them.
python3 - "$inrelease" <<'PYTHON'
import sys
text = open(sys.argv[1]).read()
body = text[text.index('-----BEGIN PGP SIGNED MESSAGE-----'):]
start = body.index('\n\n') + 2
end = body.index('-----BEGIN PGP SIGNATURE-----')
open(sys.argv[1], 'w').write(body[start:end].rstrip('\n') + '\n')
PYTHON
expect_run 2 "an unsigned InRelease is refused" "${args[@]}" check
expect_says "the refusal says the reason is the signature" "not signed|gpgv"
cp -a "$scratch/pristine-InRelease" "$inrelease"

say "== step 4: another publisher's key is refused =="
foreign="$scratch/foreign"
mkdir -p "$foreign"
chmod 700 "$foreign"
# --gen-key with %no-protection rather than --quick-generate-key: the quick form
# still asks for a passphrase, and in batch mode asking is the error.
GNUPGHOME="$foreign" gpg --batch --gen-key > "$scratch/foreign-key.log" 2>&1 <<'GPG'
%no-protection
Key-Type: eddsa
Key-Curve: ed25519
Key-Usage: sign
Subkey-Type: eddsa
Subkey-Curve: ed25519
Subkey-Usage: sign
Name-Real: Mori Copy
Name-Email: copy@example.invalid
Expire-Date: never
%commit
GPG
if ! grep -q '^sec:' <<<"$(GNUPGHOME="$foreign" gpg --batch --list-secret-keys --with-colons 2>/dev/null || true)"; then
  say "could not make the foreign key"; cat "$scratch/foreign-key.log"; exit 1
fi
GNUPGHOME="$foreign" gpg --batch --yes --export > "$foreign/key.gpg"
GNUPGHOME="$foreign" gpg --batch --yes --clearsign --output "$inrelease" \
  "$scratch/repo/dists/$suite/Release"
expect_run 2 "a foreign signature is refused" "${args[@]}" check
expect_says "the refusal is gpgv's verdict on the foreign key" "no public key|not signed|gpgv"

# The mirror case: the keyring file is swapped for the foreign key, whose signature
# is then valid and gpgv says good. Only the fingerprint the keyring package shipped
# can notice, which is why that check exists.
cp "$foreign/key.gpg" "$root/usr/share/keyrings/mori-os-archive-keyring.gpg"
expect_run 2 "a replaced keyring is refused by the shipped fingerprint" "${args[@]}" check
expect_says "the refusal names the key rather than the signature" \
  "is not the key this system ships|names no key"
cp "$scratch/keyring-extract/usr/share/keyrings/mori-os-archive-keyring.gpg" \
   "$root/usr/share/keyrings/mori-os-archive-keyring.gpg"
cp -a "$scratch/pristine-InRelease" "$inrelease"
expect_run 0 "the good archive verifies again once the fixture is restored" "${args[@]}" check

say "== step 4b: a revoked key is refused, even though gpgv says good =="
# The incident case from docs/APT-KEY-CUSTODY.md section 6: the key Mori retired after a
# compromise, still signing an archive that is byte-for-byte valid. Measured on gnupg
# 2.2.27, `gpgv` exits 0 and prints "Good signature" for a revoked key and for an expired
# one, and names the revocation only in its [GNUPG:] status lines - so a client that reads
# the exit code would keep installing. apt reads the statuses and refuses; this step is the
# proof that the updater agrees with apt rather than with gpgv's exit code.
#
# The fixture is the foreign key from step 4, revoked, and shipped as this system's own:
# keyring file, fingerprint, keyid and both subkey names all point at it. Nothing else can
# be what stops this archive.
revoked="$scratch/revoked"
mkdir -p "$revoked"
chmod 700 "$revoked"
# The certificate gpg wrote when the fixture key was made, with the protective colon
# removed exactly as docs/APT-KEY-CUSTODY.md section 6 tells an operator to do. gpg refuses
# --gen-revoke in batch mode, so this is also the only way to revoke without a human.
foreign_primary="$(GNUPGHOME="$foreign" gpg --batch --list-keys --with-colons \
  | awk -F: '$1 == "pub" { want = 1 } $1 == "fpr" && want { print $10; exit }')"
if [ ! -s "$foreign/openpgp-revocs.d/$foreign_primary.rev" ]; then
  say "no revocation certificate was written for the fixture key"; exit 1
fi
sed -n '/-----BEGIN PGP PUBLIC KEY BLOCK-----/,/-----END PGP PUBLIC KEY BLOCK-----/p' \
  "$foreign/openpgp-revocs.d/$foreign_primary.rev" | sed '1s/^://' > "$revoked/rev.asc"
GNUPGHOME="$revoked" gpg --batch --quiet --import "$foreign/key.gpg" >/dev/null 2>&1
if ! GNUPGHOME="$revoked" gpg --batch --yes --import "$revoked/rev.asc" > "$revoked/import.log" 2>&1; then
  say "could not apply the revocation certificate"; cat "$revoked/import.log"; exit 1
fi
if [ "$(GNUPGHOME="$revoked" gpg --batch --list-keys --with-colons \
        | awk -F: '$1 == "pub" { print $2; exit }')" != "r" ]; then
  say "the fixture key is not marked revoked"; exit 1
fi
GNUPGHOME="$revoked" gpg --batch --yes --export > "$root/usr/share/keyrings/mori-os-archive-keyring.gpg"
# The names an installed keyring package would have shipped for this key: primary in
# fingerprint and keyid, signing subkey in subkey-fingerprint and subkey-id.
GNUPGHOME="$revoked" gpg --batch --list-keys --with-colons \
  | awk -F: -v dir="$revoked" '
      $1 == "pub"  { want = 1 } $1 == "sub" { want = 2 }
      $1 == "fpr" && want == 1 { print $10 > dir "/primary"; print substr($10, 25) > dir "/primary-id"; want = 0 }
      $1 == "fpr" && want == 2 { print $10 > dir "/subkey"; print substr($10, 25) > dir "/subkey-id"; want = 0 }'
cp "$revoked/primary" "$root/usr/share/mori/archive/fingerprint"
cp "$revoked/primary-id" "$root/usr/share/mori/archive/keyid"
cp "$revoked/subkey" "$root/usr/share/mori/archive/subkey-fingerprint"
cp "$revoked/subkey-id" "$root/usr/share/mori/archive/subkey-id"
GNUPGHOME="$foreign" gpg --batch --yes --clearsign --output "$inrelease" \
  "$scratch/repo/dists/$suite/Release"
expect_run 2 "an archive signed by a revoked key is refused" "${args[@]}" check
expect_says "the refusal says the key was revoked" "REVOKE"
expect_says "the refusal does not blame the signature" "revoked archive key"

# Restore the shipped trust anchor and its names, and prove the same archive the revoked
# fixture refused is accepted again: the refusal above came from the revocation, not from
# the fixture's other changes.
cp "$scratch/keyring-extract/usr/share/keyrings/mori-os-archive-keyring.gpg" \
   "$root/usr/share/keyrings/mori-os-archive-keyring.gpg"
cp "$scratch/keyring-extract"/usr/share/mori/archive/{fingerprint,keyid,subkey-fingerprint,subkey-id} \
   "$root/usr/share/mori/archive/"
cp -a "$scratch/pristine-InRelease" "$inrelease"
expect_run 0 "a key that is not revoked is accepted again" "${args[@]}" check

say "== step 5: a tampered package index is refused =="
# One line changed inside the index: a version nobody published. The signature above
# is still valid, so only the hash written in the signed Release can notice.
xz -dc "$packages" | sed 's/^Version: 2$/Version: 9.9/' | xz -z - > "$packages.tampered"
mv "$packages.tampered" "$packages"
expect_run 2 "a rewritten index is refused" "${args[@]}" check
expect_says "the refusal gives both hashes" "hashes to|signed index says"
cp -a "$scratch/pristine-Packages.xz" "$packages"
expect_run 0 "the index verifies again once it is restored" "${args[@]}" check

say "== step 6: an index for another architecture is refused =="
# Mori ships amd64 only. A source restricted to another architecture must not be
# used as an update for this system, and must say so rather than fall silent.
sed -i 's/^Architectures: amd64$/Architectures: arm64/' \
  "$root/etc/apt/sources.list.d/mori-os.sources"
expect_run 2 "an arm64-only source is not offered to an amd64 system" "${args[@]}" check
expect_says "the refusal names the architecture it rejected" "arm64"
cp -a "$scratch/pristine-sources" "$root/etc/apt/sources.list.d/mori-os.sources"

say "== step 7: an expired key is refused =="
# The expiry is what the keyring package records. An updater that carries it without
# acting on it would keep trusting a key Mori retired years earlier.
cp "$root/usr/share/mori/archive/expires" "$scratch/pristine-expires"
printf '%s\n' 1000000000 > "$root/usr/share/mori/archive/expires"
expect_run 2 "an expired archive key stops the updater" "${args[@]}" check
expect_says "the refusal says the key expired" "expired"
cp -a "$scratch/pristine-expires" "$root/usr/share/mori/archive/expires"
expect_run 0 "a key that has not expired is accepted" "${args[@]}" check

say "== step 8: no keyring and no archive are reported, not guessed =="
mv "$root/usr/share/keyrings/mori-os-archive-keyring.gpg" "$scratch/keyring-set-aside"
expect_run 2 "a missing keyring blocks the updater" "${args[@]}" check
expect_says "the refusal says which keyring is missing" "mori-archive-keyring"
mv "$scratch/keyring-set-aside" "$root/usr/share/keyrings/mori-os-archive-keyring.gpg"
mv "$root/etc/apt/sources.list.d/mori-os.sources" "$scratch/sources-set-aside"
expect_run 2 "no Mori source at all blocks the updater" "${args[@]}" status
expect_says "a system with no archive is called no-archive, not up-to-date" \
  "no apt source for suite"
mv "$scratch/sources-set-aside" "$root/etc/apt/sources.list.d/mori-os.sources"
expect_run 0 "the source is read again once it is back" "${args[@]}" status

say "== step 9: nothing is installed without being asked =="
expect_run 2 "apply refuses until --yes" "${args[@]}" apply
expect_says "apply says what it needs" '\-\-yes'
expect_run 2 "rollback refuses until --yes" "${args[@]}" rollback nonexistent
expect_run 1 "an unknown history id is an error, not a no-op" "${args[@]}" rollback nonexistent --yes
expect_says "the unknown id is reported as unknown" "no history record"

say "== step 10: the timer run records what it saw =="
expect_run 0 "run completes against the fixture" "${args[@]}" run
[[ -s $root/var/lib/mori-update/history.jsonl ]] \
  && ok "run appended a history record" || bad "no history file was written"
[[ -s $root/var/lib/mori-update/status.json ]] \
  && ok "run wrote the status file Mori Settings reads" || bad "no status file"
python3 - "$root/var/lib/mori-update/history.jsonl" "$subkey" <<'PYTHON' \
  && ok "the record names the action, the key and the pending count" \
  || bad "the history record is wrong: $(tail -1 "$root/var/lib/mori-update/history.jsonl")"
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
assert rows, 'the history is empty'
row = rows[-1]
assert row['action'] == 'check', row
assert row['key_id'] == sys.argv[2], row['key_id']
assert row['pending'] == 1, row
assert row['status'] == 'available', row
PYTHON
expect_run 0 "history lists it" "${args[@]}" history
expect_says "the listing prints the pending count, not an empty package list" \
  "1 pending"

say "== step 11: a torn history line is skipped, not hidden =="
cp "$root/var/lib/mori-update/history.jsonl" "$scratch/pristine-history"
printf '%s\n' '{"id": "torn", "trunc' >> "$root/var/lib/mori-update/history.jsonl"
expect_run 0 "a torn history still reads" "${args[@]}" history
expect_says "the torn line is reported" "is not JSON and is skipped, not rewritten"
grep -q '"id": "torn"' "$root/var/lib/mori-update/history.jsonl" \
  && ok "the file was left as it was rather than rewritten" \
  || bad "history rewrote a file it was only asked to read"
cp -a "$scratch/pristine-history" "$root/var/lib/mori-update/history.jsonl"

say "== step 12: the recovery guard names what it protects =="
python3 - "$program" <<'PYTHON' && ok "the running kernel's package and the updater itself are guarded" \
  || bad "protected_removals did not return the guarded names"
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
config = module.Config(None, {'never_remove': ['mori-update']})
running = module.running_kernel()
guard = module.protected_removals(['mori-update', 'nano', 'linux-image-%s' % running], config)
assert guard == sorted(['mori-update', 'linux-image-%s' % running]), guard
assert 'nano' not in guard
PYTHON
boot="$("${args[@]}" boot --json 2>&1)"
python3 -c '
import json, os, sys
report = json.loads(sys.stdin.read())
assert report["running_kernel"] == os.uname().release, report
assert isinstance(report["entries"], list) and "kernel_fallback" in report, report
' <<<"$boot" && ok "boot reports the running kernel and the GRUB entries it can read" \
  || bad "the boot report is unusable: $(head -c 200 <<<"$boot")"

say "== step 13: the build check notices a package that cannot serve the page =="
# debian/rules runs tools/check-shipped.py before dh_install, and the D-Bus files ship
# for the first time in this version. A control that only ever sees the good case
# proves nothing, so each agreement the check is supposed to enforce is broken in a
# copy of the package tree - the check derives every path from where it is stored, so
# the copy is the only way to damage it without damaging what is being built.
pkg="$scratch/ship/mori-update"
mkdir -p "$scratch/ship"
cp -a "$tree/debian/mori-update" "$pkg"
if (cd "$pkg" && python3 tools/check-shipped.py) > "$scratch/ship/good.log" 2>&1; then
  ok "the package as committed passes its own build check"
else
  bad "the package as committed fails its own build check: $(cat "$scratch/ship/good.log")"
fi

# refuses <label> <damage> <phrase the failure must explain>
refuses() {
  local label=$1 damage=$2 want=$3
  rm -rf "$scratch/ship/broken"
  cp -a "$pkg" "$scratch/ship/broken"
  ( cd "$scratch/ship/broken" && eval "$damage" )
  local log="$scratch/ship/broken.log"
  if ( cd "$scratch/ship/broken" && python3 tools/check-shipped.py ) >"$log" 2>&1; then
    bad "$label"
    say "        the build check accepted it"
  elif ! grep -qi -- "$want" "$log"; then
    bad "$label"
    say "        it failed, but for a different reason: $(head -c 200 "$log")"
  else
    ok "$label"
  fi
}

refuses "a service left out of the install list is not shipped" \
        "sed -i '/usr\/lib\/mori-update/d' debian/mori-update.install" \
        "does not list"
refuses "a service that lost its executable bit cannot be activated" \
        "chmod 644 usr/lib/mori-update/mori-update-service" \
        "not executable"
refuses "a bus name the activation file does not know leaves the page with nothing to call" \
        "sed -i \"s/^BUS_NAME = 'org.mori.Services'/BUS_NAME = 'org.mori.Other'/\" usr/lib/mori-update/mori-update-service" \
        "does not activate the bus name"
refuses "an action polkit is never told about cannot be answered" \
        "sed -i '/id=\"org.mori.services.softwareupdate.install\"/d' usr/share/polkit-1/actions/org.mori.services.softwareupdate.policy" \
        "does not define"

say "== step 14: a package that is on disk but unconfigured is still installed =="
# Measured on the installed validation system: dpkg refused a downgrade and left a
# desktop package half-configured, and the updater answered that the archive offered
# nothing while apt listed that same package upgradable. The files are on the machine
# at that version, so an update has to replace them; only a package that is not there
# ('rc ', 'un ') may be ignored. The dpkg database is a fixture here, so this changes
# the state and asks the same signed index the same question.
sed -i 's/^Status: install ok installed$/Status: install ok unpacked/' \
    "$root/var/lib/dpkg/status"
# last_output holds the JSON the previous run printed; assert on it rather than
# re-running, so the assertion is about the same answer that was graded.
if expect_run 0 "check runs with the package unpacked" "${args[@]}" check --json; then
  if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
rows = [p for p in payload["pending"] if p["package"] == "mori-lab"]
assert payload["status"] == "available", payload["status"]
assert rows and rows[0]["from"] == "1" and rows[0]["to"] == "2", rows
' "$last_output"; then
    ok "an unpacked package is offered 1 -> 2, as apt offers it"
  else
    bad "the unpacked package was not in the pending set: $(head -c 200 <<<"$last_output")"
  fi
fi

sed -i 's/^Status: install ok unpacked$/Status: deinstall ok config-files/' \
    "$root/var/lib/dpkg/status"
if expect_run 0 "check runs with the package removed but its configuration left behind" \
        "${args[@]}" check --json; then
  if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
assert payload["status"] == "up-to-date", payload["status"]
assert not [p for p in payload["pending"] if p["package"] == "mori-lab"], payload["pending"]
' "$last_output"; then
    ok "a package that is not on disk is not offered an update"
  else
    bad "an absent package was treated as installed: $(head -c 200 <<<"$last_output")"
  fi
fi

# A database dpkg refuses to read must not answer "up to date". The failure was here
# once: run() merges stderr into stdout, so a refusal looked like output, the record
# count came out zero, and zero installed packages means nothing pending means the
# updater exits 0. Two words in the Status triple is enough to cause it.
sed -i 's/^Status: deinstall ok config-files$/Status: deinstall config-files/' \
    "$root/var/lib/dpkg/status"
if expect_run 2 "an unreadable package database is an error, not an empty system" \
        "${args[@]}" check --json; then
  expect_says "the error names dpkg's own complaint" "could not read|parsing file"
  if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
assert payload["status"] == "error", payload["status"]
assert payload["archive"] == "", payload
' "$last_output"; then
    ok "the answer is an error with no archive claimed, not up-to-date"
  else
    bad "an unreadable database answered as though the system were known: $(head -c 200 <<<"$last_output")"
  fi
fi
sed -i 's/^Status: deinstall config-files$/Status: install ok installed/' \
    "$root/var/lib/dpkg/status"
expect_run 0 "the same archive reads again once the database is well-formed" \
        "${args[@]}" check --json

say "== step 15: apply makes apt's lists agree with the signed index =="
# Measured on the installed system: the archive gained a version while apt's lists still
# held the older one, apt answered "already the newest version", downloaded nothing, and
# apply reported only that the .deb was not left in the cache. apt must not be run here -
# the suite installs nothing and must not touch the machine's real lists - so the program
# is loaded as a module and its command runner is replaced. That also proves apt_candidate
# reads the version out of `apt-cache policy` rather than guessing it.
python3 - "$program" <<'PYTHON' && ok "apt's candidate is read from apt-cache policy" \
  || bad "apt_candidate did not parse apt-cache policy"
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
calls = []


class Done:
    def __init__(self, out='', code=0):
        self.stdout, self.returncode = out, code


def fake_run(argv, env=None):
    calls.append(list(argv))
    return Done('mori-lab:\n  Installed: 1\n  Candidate: 2\n')


module.run = fake_run
assert module.apt_candidate('mori-lab') == '2', calls
assert calls == [['apt-cache', 'policy', 'mori-lab']], calls
PYTHON
python3 - "$program" <<'PYTHON' && ok "no refresh when apt already offers the index version" \
  || bad "apply asked apt for something it did not need"
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
calls = []


class Done:
    def __init__(self, out='', code=0):
        self.stdout, self.returncode = out, code


def fake_run(argv, env=None):
    calls.append(list(argv))
    if argv[:2] == ['apt-cache', 'policy']:
        return Done('Candidate: 2\n')
    return Done()


module.run = fake_run
module.ensure_apt_offers(module.Config(None, {}), ['mori-lab'],
                         {'mori-lab': {'version': '2'}})
assert [c[:2] for c in calls] == [['apt-cache', 'policy']], calls
PYTHON
python3 - "$program" <<'PYTHON' && ok "a stale apt list is refreshed once, then the install can go on" \
  || bad "the refresh did not resolve the mismatch"
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
calls, state = [], {'candidate': '1'}


class Done:
    def __init__(self, out='', code=0):
        self.stdout, self.returncode = out, code


def fake_run(argv, env=None):
    calls.append(list(argv))
    if argv[:2] == ['apt-cache', 'policy']:
        return Done('Candidate: %s\n' % state['candidate'])
    if argv[:2] == ['apt-get', 'update']:
        state['candidate'] = '2'
        return Done('Hit:1 file:/repo InRelease\n')
    return Done()


module.run = fake_run
module.ensure_apt_offers(module.Config(None, {}), ['mori-lab'],
                         {'mori-lab': {'version': '2'}})
assert [c[:2] for c in calls] == [['apt-cache', 'policy'], ['apt-get', 'update'],
                                  ['apt-cache', 'policy']], calls
PYTHON
python3 - "$program" <<'PYTHON' && ok "when apt still disagrees the reason names both versions" \
  || bad "the refusal did not say which version is which"
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)


class Done:
    def __init__(self, out='', code=0):
        self.stdout, self.returncode = out, code


def fake_run(argv, env=None):
    if argv[:2] == ['apt-cache', 'policy']:
        return Done('Candidate: 1\n')
    return Done('Hit:1 file:/repo InRelease\n')


module.run = fake_run
try:
    module.ensure_apt_offers(module.Config(None, {}), ['mori-lab'],
                             {'mori-lab': {'version': '2'}})
except module.Blocked as error:
    assert 'the signed index offers 2 but apt offers 1' in str(error), error
    assert 'Nothing was installed' in str(error), error
else:
    raise AssertionError('a stale apt list that stayed stale was accepted')
PYTHON
python3 - "$program" <<'PYTHON' && ok "a failing apt-get update is refused as blocked, not as a download error" \
  || bad "the failing refresh was not reported as blocked"
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)


class Done:
    def __init__(self, out='', code=0):
        self.stdout, self.returncode = out, code


def fake_run(argv, env=None):
    if argv[:2] == ['apt-cache', 'policy']:
        return Done('Candidate: 1\n')
    return Done('E: Some index files failed to download.', 100)


module.run = fake_run
try:
    module.ensure_apt_offers(module.Config(None, {}), ['mori-lab'],
                             {'mori-lab': {'version': '2'}})
except module.Blocked as error:
    assert 'apt-get update failed' in str(error), error
else:
    raise AssertionError('a failing apt-get update was accepted')
PYTHON

say "== step 16: the release identity and the security flag reach a reader =="
# The page and the command line both have to say which Mori release the archive is,
# which of the pending packages close a finding, and what is installed ahead of the
# archive. All three come out of the signed index published in step 0, so this is the
# question "did the signature carry it through to a person", not "can the code parse a
# fixture the test wrote".
if expect_run 0 "check reads the release identity out of the signed index" \
        "${args[@]}" check --json; then
  if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
release = payload["release"]
assert release["version"] == "1.2.0", release
assert release["name"] == "Mori OS 1.2.0 Validation", release
assert release["channel"] == "nightly", release
assert release["notes"] == ("https://github.com/Morii-OS/mori-os/releases/tag/"
                            "morios-1.2.0"), release
assert "notes_rejected" not in release, release
# The prose the update page shows. Each list arrives as the lines publish.sh numbered, in
# the order the index carried them, and nothing here invented a line the archive did not
# publish: an application that could not say what a release holds says so instead.
assert release["intro"] == ("The fixture release, described by the index rather than "
                            "by the application."), release
assert release["features"].splitlines() == [
    "The updater reads a release prose list out of the signed index.",
    "The update page can say what is in a release."], release
assert release["improvements"] == "An archive that says nothing is shown as saying nothing.", release
assert release["fixes"] == "The release notes link is checked before it is offered.", release
rows = [p for p in payload["pending"] if p["package"] == "mori-lab"]
assert rows and rows[0]["security"] is True, rows
assert rows[0]["security_note"].startswith("CVE-2026-0002"), rows
assert rows[0]["summary"] == "Mori updater test fixture", rows
assert payload["security"] == 1, payload["security"]
assert payload["broken"] == [], payload["broken"]
assert payload["behind"] == [], payload["behind"]
' "$last_output"; then
    ok "version, name, channel, notes, the release prose, the CVE reason and the summary all arrive"
  else
    bad "the release or security fields did not arrive: $(head -c 300 <<<"$last_output")"
  fi
fi
expect_run 0 "verify names the release it verified" "${args[@]}" verify
expect_says "verify prints the staged version" "release +1\.2\.0"
expect_run 0 "status prints the pending summary line" "${args[@]}" status
printf '%s\n' "$last_output" | sed -n '/security/,+2p'
expect_says "status shows the security line with its reason" "security.*CVE-2026-0002"

# Installed ahead of the archive: not an update, and the updater has to say so rather
# than answer "nothing to do" about a system it cannot downgrade.
sed -i 's/^Version: 1$/Version: 3/' "$root/var/lib/dpkg/status"
if expect_run 0 "a system ahead of the archive still reads as up to date" \
        "${args[@]}" check --json; then
  if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
assert payload["status"] == "up-to-date", payload["status"]
assert not payload["pending"], payload["pending"]
behind = payload["behind"]
assert [b["package"] for b in behind] == ["mori-lab"], behind
assert behind[0]["installed"] == "3" and behind[0]["archive"] == "2", behind
assert any("does not downgrade" in n for n in payload["notes"]), payload["notes"]
' "$last_output"; then
    ok "the behind set names mori-lab 3 installed against 2 published"
  else
    bad "being ahead of the archive was not reported: $(head -c 300 <<<"$last_output")"
  fi
fi
sed -i 's/^Version: 3$/Version: 1/' "$root/var/lib/dpkg/status"

# Half-configured: dpkg's own status triple, which is what an apt run then acts on. The
# refusal itself - apply must not go near apt in that state - is step 18, because nothing
# in this script is allowed to run apt against the machine it runs on.
sed -i 's/^Status: install ok installed$/Status: install ok half-configured/' \
    "$root/var/lib/dpkg/status"
if expect_run 0 "a half-configured package is still offered its update" \
        "${args[@]}" check --json; then
  if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
assert payload["broken"] == ["mori-lab"], payload["broken"]
assert any("apt-get -f install" in n for n in payload["notes"]), payload["notes"]
assert any("not fully configured" in n for n in payload["notes"]), payload["notes"]
' "$last_output"; then
    ok "the broken set names it and the note says how to repair"
  else
    bad "the half-configured package was not detected: $(head -c 300 <<<"$last_output")"
  fi
fi
expect_run 0 "status prints the broken list to a person, not only to JSON" \
        "${args[@]}" status
expect_says "the printed state names the broken package" "broken: +mori-lab"
expect_says "and tells the reader how to repair it" "apt-get -f install"
sed -i 's/^Status: install ok half-configured$/Status: install ok installed/' \
    "$root/var/lib/dpkg/status"
expect_run 0 "check is clean again once dpkg considers it configured" \
        "${args[@]}" check --json
if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
assert payload["broken"] == [], payload["broken"]
assert not any("not fully configured" in n for n in payload["notes"]), payload["notes"]
' "$last_output"; then
    ok "the broken set and its note both go away with the repair"
  else
    bad "the broken set survived the repair: $(head -c 300 <<<"$last_output")"
  fi

say "== step 17: a signed index pointing elsewhere is not given out as a link =="
# The notes field is the one value a desktop is asked to hand to a browser. Re-signing
# an index with a foreign notes URL is what an older publisher, or a key used from a
# machine that has been talked into something, would produce; the reader has to drop
# the value instead of rendering it.
cp -a "$scratch/repo" "$scratch/repo-notes"
python3 - "$scratch/repo-notes/dists/$suite/Release" <<'PYTHON'
import sys
path = sys.argv[1]
text = open(path).read().rstrip('\n')
text = '\n'.join(line for line in text.splitlines()
                 if not line.startswith('Mori-Release-Notes:'))
open(path, 'w').write(text + '\nMori-Release-Notes: https://example.com/phishing/mori\n')
PYTHON
gpg --batch --yes --clearsign --output "$scratch/InRelease-notes" \
    "$scratch/repo-notes/dists/$suite/Release"
mv "$scratch/InRelease-notes" "$scratch/repo-notes/dists/$suite/InRelease"
if gpg --batch --verify "$scratch/repo-notes/dists/$suite/InRelease" \
      >"$scratch/verify-notes.log" 2>&1; then
  ok "the rewritten index still verifies, which is the point of the test"
else
  bad "the fixture index this step needs is not a valid signature: $(head -c 200 "$scratch/verify-notes.log")"
fi
cat > "$root/etc/apt/sources.list.d/mori-notes.sources" <<EOF
Types: deb
URIs: file://$scratch/repo-notes
Suites: $suite
Components: main
Architectures: amd64
Signed-By: $root/usr/share/keyrings/mori-os-archive-keyring.gpg
EOF
notes_args=("${args[@]}" --set "sources=$root/etc/apt/sources.list.d/mori-notes.sources")
if expect_run 0 "check runs against the index carrying the foreign notes URL" \
        "${notes_args[@]}" check --json; then
  if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
release = payload["release"]
assert "notes" not in release, release
assert release["notes_rejected"] == "https://example.com/phishing/mori", release
assert release["version"] == "1.2.0", release
' "$last_output"; then
    ok "the URL is dropped and named as rejected, while the version still shows"
  else
    bad "a foreign notes URL was passed through: $(head -c 300 <<<"$last_output")"
  fi
fi
expect_run 0 "status refuses to print it as a link" "${notes_args[@]}" status
expect_says "status says what was refused and why" "refused: https://example.com/phishing/mori"

say "== step 17b: an index that says nothing about its release is read as saying nothing =="
# Mori published archives before it stamped a release identity into them, and will publish
# one again from a tree whose release-info is staged for another suite. A desktop reading
# such an archive has to be able to tell "this index names no release" from "this release
# has no notes", because the first is a thing to fix in the archive and the second is a
# thing to say on the page. The test is the strip-everything case: an index whose signature
# is valid and whose prose is absent must yield no version, no name and no lists at all -
# not empty ones, which a page would have to guess the meaning of.
cp -a "$scratch/repo" "$scratch/repo-silent"
python3 - "$scratch/repo-silent/dists/$suite/Release" <<'PYTHON'
import sys
path = sys.argv[1]
text = open(path).read()
open(path, 'w').write('\n'.join(line for line in text.splitlines()
                                if not line.startswith('Mori-')) + '\n')
PYTHON
gpg --batch --yes --clearsign --output "$scratch/InRelease-silent" \
    "$scratch/repo-silent/dists/$suite/Release"
mv "$scratch/InRelease-silent" "$scratch/repo-silent/dists/$suite/InRelease"
if gpg --batch --verify "$scratch/repo-silent/dists/$suite/InRelease" \
      >"$scratch/verify-silent.log" 2>&1; then
  ok "the stripped index still verifies, so the updater is reading a signed archive"
else
  bad "the stripped index is not a valid signature: $(head -c 200 "$scratch/verify-silent.log")"
fi
cat > "$root/etc/apt/sources.list.d/mori-silent.sources" <<EOF
Types: deb
URIs: file://$scratch/repo-silent
Suites: $suite
Components: main
Architectures: amd64
Signed-By: $root/usr/share/keyrings/mori-os-archive-keyring.gpg
EOF
silent_args=("${args[@]}" --set "sources=$root/etc/apt/sources.list.d/mori-silent.sources")
if expect_run 0 "check runs against an index with no release identity" \
        "${silent_args[@]}" check --json; then
  if python3 -c '
import json, sys
release = json.loads(sys.argv[1])["release"]
for key in ("version", "name", "channel", "notes", "date", "intro",
            "features", "improvements", "fixes"):
    assert key not in release, (key, release)
assert release.get("suite"), release
' "$last_output"; then
    ok "nothing is invented: the archive's own fields arrive and the release's do not"
  else
    bad "a release identity was reported for an index that carries none: $(head -c 300 <<<"$last_output")"
  fi
fi

say "== step 18: an interrupted apply is recorded, and says how to get out =="
# The apply paths below would run apt against this machine, so the stage functions are
# driven with run() replaced and the record written into a scratch history. What is
# asserted is the contract: nothing is asked of apt when dpkg says the set is broken, an
# interrupt during the download says the system is untouched, an interrupt during the
# install says what dpkg left behind and how to repair it, and neither message claims a
# whole-system rollback that this program cannot perform.
python3 - "$program" "$scratch" <<'PYTHON' && ok "apply refuses to install over a half-configured package, before touching apt" \
  || bad "the broken-set guard or the interrupt records did not hold"
import contextlib
import importlib.machinery, importlib.util, json, os, sys, types

loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
root = sys.argv[2]
for directory in ('hist', 'retain', 'archives/partial'):
    os.makedirs(os.path.join(root, directory), exist_ok=True)
open(os.path.join(root, 'archives', 'partial', 'mori-lab_2_amd64.deb.part'), 'w').write('x')

calls = []


class Done:
    def __init__(self, out='', code=0):
        self.stdout, self.returncode = out, code


def fake_run(argv, env=None):
    calls.append(list(argv))
    if argv[:2] == ['apt-cache', 'policy']:
        return Done('Candidate: 2\n')
    return Done('')


module.run = fake_run


class Source:
    url = 'file:///repo'
    suite = 'trixie-nightly'


class Meta:
    source = Source()
    signer = 'DEADBEEF'
    packages_sha = 'A' * 64
    # apply checks the channel the index names against the one this machine follows, so a
    # stand-in index has to say what it is: an empty here means "names nothing", which is
    # the state that cannot contradict a channel.
    release_info = {}


ROW = {'package': 'mori-lab', 'version': '2', 'installed': '1', 'size': 100,
       'sha256': 'A' * 64, 'summary': 'fixture', 'security': True,
       'security_note': 'CVE-2026-0002', 'architecture': 'amd64',
       'filename': 'pool/main/m/mori-lab/mori-lab_2_amd64.deb'}
module.plan_upgrade = lambda config: (Meta(), [dict(ROW)], {'mori-lab': '1'}, [])
module.simulate = lambda config, full=False: ([], ['mori-lab'], [])
module.protected_removals = lambda names, config: []
module.ensure_apt_offers = lambda *args: None


@contextlib.contextmanager
def noop_lock(path):
    yield None


module.exclusive_lock = noop_lock
config = module.Config(None, {
    'history': os.path.join(root, 'hist', 'history.jsonl'),
    'status_file': os.path.join(root, 'hist', 'status.json'),
    'retain_dir': os.path.join(root, 'retain'),
    'cache_archives': os.path.join(root, 'archives'),
    'lock': os.path.join(root, 'hist', 'lock'),
    'fingerprint_file': os.path.join(root, 'hist', 'fingerprint'),
})
args = types.SimpleNamespace(yes=True, only=None, full=False)

# 1. Broken set intersects the chosen set: a refusal, and no apt call at all.
module.broken_packages = lambda config: ['mori-lab']
try:
    module.command_apply(config, args)
except module.Blocked as error:
    assert 'Nothing was downloaded or installed' in str(error), error
    assert 'apt-get -f install' in str(error), error
else:
    raise AssertionError('apply installed over a half-configured package')
assert not [c for c in calls if c[0] == 'apt-get'], calls

# 2. An interrupt while downloading leaves the system untouched, and says so.
module.broken_packages = lambda config: []
assert module.clear_partial(config) == 1, 'the partial fragment was not cleared'
text = module.carry_apply_interrupt(config, 'download', 'D1', 'ts', Meta(),
                                    {'mori-lab': ROW}, ['mori-lab'], [])
assert 'Nothing was installed' in text, text
assert 'Re-run "mori-update apply --yes"' in text, text
records = [json.loads(line) for line in open(config['history'])]
assert records[-1]['status'] == 'interrupted', records[-1]
assert records[-1]['stage'] == 'download', records[-1]
assert records[-1]['id'] == 'D1', records[-1]
assert records[-1]['packages'][0]['to'] == '2', records[-1]
try:
    module.command_rollback(config, types.SimpleNamespace(yes=True, identifier='D1'))
except module.Blocked as error:
    assert 'installed nothing' in str(error), error
else:
    assert False, 'rollback offered to undo a run that changed nothing'

# 3. An interrupt while installing names what dpkg left behind, and separates package
#    recovery from anything the program cannot do.
module.broken_packages = lambda config: ['mori-lab']
text = module.carry_apply_interrupt(config, 'install', 'I1', 'ts', Meta(),
                                    {'mori-lab': ROW}, ['mori-lab'], [])
assert 'mori-lab' in text and 'apt-get -f install' in text, text
assert 'mori-update rollback I1' in text, text
assert 'packages only' in text, text
records = [json.loads(line) for line in open(config['history'])]
assert records[-1]['stage'] == 'install', records[-1]
assert records[-1]['interrupted_broken'] == ['mori-lab'], records[-1]

# 4. A clean interrupt still does not claim more than package recovery.
module.broken_packages = lambda config: []
text = module.carry_apply_interrupt(config, 'install', 'I2', 'ts', Meta(),
                                    {'mori-lab': ROW}, ['mori-lab'], [])
assert 'nothing left' in text and 'not the whole system state' in text, text
PYTHON

python3 - "$program" <<'PYTHON' && ok "an apply that fails records what dpkg left unconfigured" \
  || bad "the failed-apply record did not carry the broken set"
import contextlib
import importlib.machinery, importlib.util, json, os, sys, tempfile, types

loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)


class Done:
    def __init__(self, out='', code=0):
        self.stdout, self.returncode = out, code


class Source:
    url = 'file:///repo'
    suite = 'trixie-nightly'


class Meta:
    source = Source()
    signer = 'DEADBEEF'
    packages_sha = 'A' * 64
    # apply checks the channel the index names against the one this machine follows, so a
    # stand-in index has to say what it is: an empty here means "names nothing", which is
    # the state that cannot contradict a channel.
    release_info = {}


ROW = {'package': 'mori-lab', 'version': '2', 'installed': '1', 'size': 100,
       'sha256': 'A' * 64, 'summary': 'fixture', 'security': True,
       'security_note': 'CVE-2026-0002', 'architecture': 'amd64',
       'filename': 'pool/main/m/mori-lab/mori-lab_2_amd64.deb'}
module.plan_upgrade = lambda config: (Meta(), [dict(ROW)], {'mori-lab': '1'}, [])
module.simulate = lambda config, full=False: ([], ['mori-lab'], [])
module.protected_removals = lambda names, config: []
module.ensure_apt_offers = lambda *args: None
# The pre-flight question is answered "nothing is broken", the question asked after the
# failed install is answered with a half-configured package: that is the difference
# between a clean refusal and a run that left damage behind.
states = [[], ['mori-lab']]
module.broken_packages = lambda config: states.pop(0) if states else []
module.retain = lambda *args: {}
module.sha256_file = lambda path: ROW['sha256']

root = tempfile.mkdtemp()
os.makedirs(os.path.join(root, 'archives'), exist_ok=True)
open(os.path.join(root, 'archives', 'mori-lab_2_amd64.deb'), 'w').write('deb')


@contextlib.contextmanager
def noop_lock(path):
    yield None

module.exclusive_lock = noop_lock


def fake_run(argv, env=None):
    if argv[:2] == ['apt-cache', 'policy']:
        return Done('Candidate: 2\n')
    if '--download-only' in argv:
        return Done('Fetched 100 B in 1s (100 B/s)\n')
    return Done('E: dpkg returned an error code (1)', 100)


module.run = fake_run
config = module.Config(None, {'history': os.path.join(root, 'history.jsonl'),
                              'status_file': os.path.join(root, 'status.json'),
                              'retain_dir': os.path.join(root, 'retain'),
                              'cache_archives': os.path.join(root, 'archives'),
                              'lock': os.path.join(root, 'lock'),
                              'fingerprint_file': os.path.join(root, 'fingerprint')})
try:
    module.command_apply(config, types.SimpleNamespace(yes=True, only=None, full=False))
except module.Failure as error:
    assert 'apt-get -f install' in str(error), error
    assert 'packages only' in str(error), error
    assert 'left mori-lab not fully configured' in str(error), error
else:
    raise AssertionError('a failing apt install was reported as success')
record = [json.loads(line) for line in open(config['history'])][-1]
assert record['status'] == 'failed', record
assert record['failed_broken'] == ['mori-lab'], record
PYTHON

say "== step 19: the channel is a rule, not a label =="
# Mori publishes three channels and a machine follows one of them. Until now the channel was
# read out of the signed index and printed: nothing connected it to the suite the machine was
# configured to read, so a nightly index served to a stable machine was simply called nightly
# on the screen and installed. These are the rules that connect them, run against the program
# as a module so a wrong answer is a name and not an exit code.
python3 - "$program" <<'PYTHON' && ok "the channel rules hold" \
  || bad "the channel rules do not hold"
import atexit
import importlib.machinery, importlib.util, io, json, os, shutil, sys, tempfile, types

loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)

# Every suite Mori publishes names exactly one channel and every channel names one suite,
# or the check that compares them compares nothing.
for channel in ('nightly', 'prerelease', 'stable'):
    suite = module.CHANNELS[channel]
    assert module.channel_of_suite(suite) == channel, (channel, suite)
    assert module.suite_of_channel(channel) == suite, (channel, suite)
assert module.channel_of_suite('trixie') == '', 'a suite Mori does not use names a channel'
assert module.channel_of_suite('') == ''
assert set(module.CHANNEL_ORDER) == set(module.CHANNELS), 'a channel with no suite'

# dpkg's ordering is what the version shape is chosen for, and the claim is only worth
# making if dpkg actually orders it that way. Where dpkg is absent this says nothing rather
# than asserting a rule the test cannot check.
if os.system('command -v dpkg >/dev/null 2>&1') == 0:
    def older(left, right):
        return os.system("dpkg --compare-versions '%s' lt '%s'" % (left, right)) == 0
    assert older('1.4.0~rc1', '1.4.0'), 'a ~ candidate does not sort below its release'
    assert older('1.4.0~rc1', '1.4.0~rc2'), 'candidates do not sort among themselves'
    assert not older('1.4.0-rc1', '1.4.0'), \
        'the dash spelling would be superseded by its own release, which is the trap'

assert module.version_kind('1.4.0~rc1') == 'prerelease'
assert module.version_kind('1.4.0') == 'release'

# A nightly git snapshot is not a prerelease. It carries no `~rc`/`~pre`/`~beta`/`~alpha`
# marker, so the shape rule says 'release', and that is right: nothing about a snapshot
# promises a following version, so there is nothing to contradict on the nightly channel.
assert module.version_kind('1.0~git20261226.e67e0f0-1') == 'release'
assert module.channel_refusal('nightly', '1.0~git20261226.e67e0f0-1') == ''
assert module.channel_refusal('stable', '1.4.0~rc1'), 'a candidate on stable is accepted'
assert module.channel_refusal('prerelease', '1.4.0'), 'a final release on prerelease is accepted'
assert module.channel_refusal('nightly', '1.4.0~rc1') == ''
assert module.channel_refusal('nightly', '1.4.0') == ''
assert module.channel_refusal('stable', '1.4.0') == ''
assert module.channel_refusal('prerelease', '1.4.0~rc2') == ''

# The config: derived from the suite, and refused when it contradicts it.
assert module.Config(None, {'suite': 'trixie-stable'})['channel'] == 'stable'
assert module.Config(None, {'suite': 'trixie-nightly'})['channel'] == 'nightly'
assert module.Config(None, {'suite': 'trixie'})['channel'] == '', \
    'a suite outside the channels invented one'
assert module.Config(None, {'suite': 'trixie-prerelease',
                           'channel': 'prerelease'})['channel'] == 'prerelease'
for bad_pair in ({'suite': 'trixie-nightly', 'channel': 'stable'},
                 {'suite': 'trixie-stable', 'channel': 'nightly'},
                 {'suite': 'trixie', 'channel': 'stable'},
                 {'suite': 'trixie-nightly', 'channel': 'weekly'}):
    try:
        module.Config(None, dict(bad_pair))
    except module.Failure as error:
        assert 'channel' in str(error), error
    else:
        raise AssertionError('a config that contradicts itself was accepted: %s' % bad_pair)

# The suite is a fact about the installed machine, not about the build of this program. A
# machine whose apt source says trixie-stable is on stable whatever mori-update was built
# with; the built-in default is what a fresh image follows, and it used to win, so a stable
# machine was told "no apt source for suite trixie-nightly" and Settings showed the suite of
# a channel the machine had left. These are the rules for reading the machine instead.
def sources_fixture(files):
    """A scratch apt config: `files' is {name: contents}, keyring at the known path."""
    root = tempfile.mkdtemp(prefix='mori-sources-')
    atexit.register(shutil.rmtree, root, ignore_errors=True)
    directory = os.path.join(root, 'sources.list.d')
    os.makedirs(directory)
    keyring = os.path.join(root, 'mori.gpg')
    open(keyring, 'w').close()
    for name, contents in files.items():
        with open(os.path.join(directory, name), 'w') as handle:
            handle.write(contents)
    return root, os.path.join(directory, 'mori-os.sources'), keyring


def stanza(uri, suite, signed_by=None):
    text = 'Types: deb\nURIs: %s\nSuites: %s\nComponents: main\n' % (uri, suite)
    return text + ('Signed-By: %s\n' % signed_by if signed_by else '')


# The machine was moved to stable: that is the suite, and the channel follows it.
root, sources, keyring = sources_fixture({})
with open(sources, 'w') as handle:
    handle.write(stanza('https://example.invalid/mori', 'trixie-stable', keyring))
config = module.Config(None, {'sources': sources, 'keyring': keyring})
assert config['suite'] == 'trixie-stable', config['suite']
assert config['channel'] == 'stable', config['channel']
assert config.suite_source == 'apt', config.suite_source

# An explicit suite still wins, because that is how a test aims the updater at a scratch
# archive and how an admin pins a machine; the derivation must not quietly override it.
root, sources, keyring = sources_fixture({})
pinned = module.Config(None, {'sources': sources, 'keyring': keyring,
                              'suite': 'trixie-nightly'})
assert pinned['suite'] == 'trixie-nightly' and pinned.suite_source == 'config'

# Nothing on the machine names a Mori archive: the default is kept, and it is labelled as
# the default rather than presented as the machine's own choice.
root, sources, keyring = sources_fixture({})
bare = module.Config(None, {'sources': sources, 'keyring': keyring})
assert bare['suite'] == module.CHANNELS['nightly'] and bare.suite_source == 'default'
assert 'no Mori source' in module.no_source_message(bare), module.no_source_message(bare)

# Debian's own source lives in the same directory and names a suite Mori publishes no
# channel for. It is not Mori's channel, and reading it as one would move machines onto a
# suite that does not exist.
root, sources, keyring = sources_fixture({'debian.sources': stanza('http://deb.debian.org/debian',
                                                                  'trixie')})
debian = module.Config(None, {'sources': sources, 'keyring': keyring})
assert module.configured_suites(debian) == [], module.configured_suites(debian)
assert debian.suite_source == 'default', debian.suite_source

# A source signed by some other key is not Mori's either, whatever suite it names.
root, sources, keyring = sources_fixture({
    'other.sources': stanza('https://example.invalid/other', 'trixie-prerelease',
                            os.path.join(root, 'someone-else.gpg'))})
other = module.Config(None, {'sources': sources, 'keyring': keyring})
assert module.configured_suites(other) == [], module.configured_suites(other)

# Mori's archive in a second file still counts: the suite a machine follows is what apt is
# configured with, not what one particular filename happens to hold.
root, sources, keyring = sources_fixture({})
with open(os.path.join(os.path.dirname(sources), 'mori-second.sources'), 'w') as handle:
    handle.write(stanza('https://example.invalid/mori', 'trixie-prerelease', keyring))
second = module.Config(None, {'sources': sources, 'keyring': keyring})
assert second['suite'] == 'trixie-prerelease', second['suite']
assert second['channel'] == 'prerelease', second['channel']

# Where a refusal has to be printed, it names what the machine actually has rather than
# only the suite it went looking for.
root, sources, keyring = sources_fixture({})
with open(sources, 'w') as handle:
    handle.write(stanza('https://example.invalid/mori', 'trixie-prerelease', keyring))
mismatched = module.Config(None, {'sources': sources, 'keyring': keyring,
                                  'suite': 'trixie-nightly'})
message = module.no_source_message(mismatched)
assert message.startswith('no apt source for suite trixie-nightly'), message
assert 'trixie-prerelease' in message, message

# A status file is what the desktop reads, so the channel has to be in it and the refusal
# has to arrive as a blocked status with a sentence that says which two names disagreed.
class Source:
    url = 'file:///repo'
    suite = 'trixie-stable'


class Meta:
    source = Source()
    signer = 'DEADBEEF'
    packages_sha = 'A' * 64
    release_info = {}


def status_for(release_info, config_values):
    meta = Meta()
    meta.release_info = release_info
    row = {'package': 'mori-lab', 'version': '2', 'installed': '1', 'size': 100,
           'sha256': 'A' * 64, 'summary': 'fixture', 'security': False,
           'security_note': '', 'architecture': 'amd64',
           'filename': 'pool/main/m/mori-lab/mori-lab_2_amd64.deb'}
    module.plan_upgrade = lambda config, sources=None: (meta, [dict(row)], {'mori-lab': '1'}, [])
    module.behind_set = lambda metadata, have: []
    module.broken_packages = lambda config: []
    module.read_name = lambda path: ''
    module.read_expiry = lambda path: ''
    module.sources_from = lambda path, config: [meta.source]
    config = module.Config(None, dict(config_values))
    return module.status_payload(config), config


NIGHTLY = {'Mori-Version': '1.2.0', 'Mori-Channel': 'nightly'}
payload, _ = status_for(NIGHTLY, {'suite': 'trixie-nightly'})
assert payload['channel'] == 'nightly', payload['channel']
assert payload['status'] == 'available', (payload['status'], payload['notes'])
assert not any('channel' in note for note in payload['notes']), payload['notes']

payload, _ = status_for({'Mori-Version': '1.2.0', 'Mori-Channel': 'stable'},
                        {'suite': 'trixie-nightly'})
assert payload['status'] == 'blocked', payload
assert any('follows the nightly channel' in note and 'publishes stable' in note
           for note in payload['notes']), payload['notes']

payload, _ = status_for({'Mori-Version': '1.4.0~rc1', 'Mori-Channel': 'stable'},
                        {'suite': 'trixie-stable'})
assert payload['status'] == 'blocked', payload
assert any('pre-release' in note for note in payload['notes']), payload['notes']

# An index that says nothing about its channel is the shipped archive of 1.2 and 1.3: it
# still updates, and the machine says it cannot confirm rather than claiming a match.
payload, _ = status_for({'Mori-Version': '1.2.0'}, {'suite': 'trixie-nightly'})
assert payload['status'] == 'available', payload
assert any('names no channel' in note for note in payload['notes']), payload['notes']
assert not any('cannot confirm' in note and payload['status'] == 'blocked'
               for note in payload['notes'])

# And a machine on a suite Mori publishes no channel for is not silently told it is on one.
payload, _ = status_for({}, {'suite': 'trixie'})
assert payload['channel'] == '', payload['channel']
assert payload['status'] == 'available', payload['notes']
PYTHON

say "== step 19b: the channel reaches a person, and stops an install =="
# Through the command line, against the archive this suite published: what `channels' says
# about the machine, and what an index whose signature is valid but whose channel is the
# wrong one for the suite it lives in is answered with.
expect_run 0 "channels prints the channel this machine follows" "${args[@]}" channels
printf '%s\n' "$last_output"
expect_says "named nightly, because the fixture publishes to trixie-nightly" '^this machine +nightly'
expect_says "and lists the other two channels" 'prerelease'
expect_says "with the suite each one publishes to" 'trixie-stable'
expect_run 0 "a suite outside the channels is said as none rather than guessed" \
  bash -c "${args[*]} --set suite=trixie channels | grep -q 'no channel'"

# The mislabelled archive. Re-stamping a published index and signing it again is exactly what
# debian/publish.sh now refuses to do, and it is also the only state in which this check can
# fire on a real machine - an archive published before the rule existed, or one published
# from a tree that did not carry it. The signature is Mori's and still verifies; what the
# index calls itself is not the channel of the suite it sits in, and the machine has to stop
# rather than install an index that describes itself as something else.
cp -a "$scratch/repo" "$scratch/repo-mischannel"
python3 - "$scratch/repo-mischannel/dists/$suite/Release" <<'PYTHON'
import sys
path = sys.argv[1]
lines = open(path).read().splitlines()
assert any(line == 'Mori-Channel: nightly' for line in lines), lines
open(path, 'w').write('\n'.join(
    'Mori-Channel: stable' if line == 'Mori-Channel: nightly' else line
    for line in lines) + '\n')
PYTHON
gpg --batch --yes --clearsign --output "$scratch/InRelease-mischannel" \
    "$scratch/repo-mischannel/dists/$suite/Release"
mv "$scratch/InRelease-mischannel" "$scratch/repo-mischannel/dists/$suite/InRelease"
if gpg --batch --verify "$scratch/repo-mischannel/dists/$suite/InRelease" \
      >"$scratch/verify-mischannel.log" 2>&1; then
  ok "the re-stamped index still carries a valid Mori signature, so this is not a trust test"
else
  bad "the re-stamped index is not a valid signature: $(head -c 200 "$scratch/verify-mischannel.log")"
fi
cat > "$root/etc/apt/sources.list.d/mori-mischannel.sources" <<EOF
Types: deb
URIs: file://$scratch/repo-mischannel
Suites: $suite
Components: main
Architectures: amd64
Signed-By: $root/usr/share/keyrings/mori-os-archive-keyring.gpg
EOF
mischannel_args=("${args[@]}"
                 --set "sources=$root/etc/apt/sources.list.d/mori-mischannel.sources")
expect_run 2 "a signed nightly index that calls itself stable is refused" \
  "${mischannel_args[@]}" check
expect_says "the refusal says which channel this machine follows" 'follows the nightly channel'
expect_says "and which channel the archive says it is" 'publishes stable'
expect_run 2 "and the same refusal reaches the status the desktop reads" \
  "${mischannel_args[@]}" check --json
if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
assert payload["status"] == "blocked", payload["status"]
assert payload["channel"] == "nightly", payload["channel"]
assert payload["release"]["channel"] == "stable", payload["release"]
assert any("follows the nightly channel" in note for note in payload["notes"]), payload["notes"]
' "$last_output"; then
  ok "the JSON says blocked, names both channels and carries the reason"
else
  bad "the blocked channel was not reported through the JSON: $(head -c 300 <<<"$last_output")"
fi

# The same refusal has to stop the command that changes the system, not only the status a
# desktop reads. `apply --yes' is what a timer, the Settings page and a person at a terminal
# all run; a channel check that only reported would block the page and install anyway. apt
# is still not run - this suite installs nothing and must not touch the machine's real lists,
# and the CLI apply would ask the host's apt about a package only this fixture has - so the
# program is loaded as a module with apt's own commands intercepted and everything else
# (gpg, dpkg) left real, so the refusal is reached through the same verified index.
python3 - "$program" "$root" <<'PYTHON' && ok "apply refuses a mismatched channel, before touching apt" \
  || bad "apply did not refuse a mismatched channel before touching apt"
import importlib.machinery, importlib.util, os, sys, types

loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
root = sys.argv[2]

real_run = module.run
apt_calls = []


class Done:
    def __init__(self, out='', code=0):
        self.stdout, self.stderr, self.returncode = out, '', code


def watched(argv, env=None):
    # Any apt invocation is recorded and answered as though apt had done nothing, so the
    # test fails on the call rather than by changing the machine.
    if argv and os.path.basename(argv[0]) in ('apt', 'apt-get', 'apt-cache'):
        apt_calls.append(list(argv))
        return Done()
    return real_run(argv, env)


module.run = watched
config = module.Config(None, {
    'sources': os.path.join(root, 'etc/apt/sources.list.d/mori-mischannel.sources'),
    'keyring': os.path.join(root, 'usr/share/keyrings/mori-os-archive-keyring.gpg'),
    'fingerprint_file': os.path.join(root, 'usr/share/mori/archive/fingerprint'),
    'subkey_fingerprint_file': os.path.join(root, 'usr/share/mori/archive/subkey-fingerprint'),
    'keyid_file': os.path.join(root, 'usr/share/mori/archive/keyid'),
    'subkey_id_file': os.path.join(root, 'usr/share/mori/archive/subkey-id'),
    'expires_file': os.path.join(root, 'usr/share/mori/archive/expires'),
    'admindir': os.path.join(root, 'var/lib/dpkg'),
    'state_dir': os.path.join(root, 'var/lib/mori-update'),
    'history': os.path.join(root, 'var/lib/mori-update/history.jsonl'),
    'status_file': os.path.join(root, 'var/lib/mori-update/status.json'),
    'retain_dir': os.path.join(root, 'var/lib/mori-update/retain'),
    'lock': os.path.join(root, 'run/lock/mori-update.lock'),
})
assert config['channel'] == 'nightly', config['channel']
try:
    module.command_apply(config, types.SimpleNamespace(yes=True, only=None, full=False))
except module.Blocked as error:
    assert 'follows the nightly channel' in str(error), error
    assert 'publishes stable' in str(error), error
    assert 'Nothing was downloaded or installed' in str(error), error
else:
    raise AssertionError('apply installed from an index naming another channel')
assert not apt_calls, apt_calls


class Index:
    """A verified index, as far as the channel rule can see it."""
    class source:
        url = 'file:///repo'

    def __init__(self, channel, version):
        self.release_info = {'Mori-Channel': channel, 'Mori-Version': version}


# The rule is two-sided, and a one-sided test would pass on a guard that refused everything.
assert module.channel_conflict(config, Index('nightly', '1.4.0')) == '', \
    'the channel this machine follows was refused'
assert module.channel_conflict(config, Index('nightly', '1.4.0~rc1')) == '', \
    'nightly carries every shape of version, which is the point of it'
assert 'publishes stable' in module.channel_conflict(config, Index('stable', '1.4.0')), \
    'a nightly machine reading a stable index passed the rule'
assert 'Publish it on prerelease' not in module.channel_conflict(config,
                                                        Index('nightly', '1.4.0~rc1')), \
    'nightly was told a candidate belongs somewhere else'

# A prerelease machine is the other half of the rule: it must take a candidate and refuse a
# final release, which is the publish that would leave every candidate machine stranded on a
# version nothing supersedes.
candidate = config.as_dict()
candidate['channel'] = 'prerelease'
assert module.channel_conflict(candidate, Index('prerelease', '1.4.0~rc2')) == '', \
    'a candidate on the prerelease channel was refused'
assert 'no pre-release marker' in module.channel_conflict(candidate,
                                                           Index('prerelease', '1.4.0')), \
    'a final release on prerelease passed the rule'
assert module.channel_conflict(config, Index('', '')) == '', \
    'an index naming no channel contradicted nothing, which it cannot'
PYTHON

say "== step 20: there has to be room for what an update writes =="
# An update writes the download, a second copy kept for rollback, and the unpacked files, and
# on a Mori system all three want the same free space. A disk that runs out during dpkg's run
# leaves a package half-configured, which is the one failure this program cannot walk back - so
# the room is asked for before the first byte, and a status page says so before anyone presses
# a button. These are the rules, against the real filesystems of this machine.
python3 - "$program" "$root" <<'PYTHON' && ok "the room an update needs is measured, not assumed" \
  || bad "the free-space rule did not hold"
import importlib.machinery, importlib.util, os, sys, types

loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
spec = importlib.util.spec_from_loader('m', loader)
module = importlib.util.module_from_spec(spec)
loader.exec_module(module)
root = sys.argv[2]

# The filesystem under the scratch tree has real free space, so this is not a fixture asserting
# against itself.
room = module.filesystem_room(root)
assert room is not None, 'statvfs could not be read for %s' % root
key, free = room
assert free > 0, free

# A path that does not exist yet is measured on its nearest existing parent, which is the state
# a first run is actually in: apt has not created its download directory and nothing has been
# retained yet.
missing = os.path.join(root, 'no-such-directory', 'nor-this-one')
assert module.filesystem_room(missing) == room, (module.filesystem_room(missing), room)


def config_for(cache, retain):
    return {'cache_archives': cache, 'retain_dir': retain, 'suite': 'trixie-nightly'}


# Two rows of the same size: the download and the retained copy are both real writes.
rows = [{'size': 10 << 20, 'installed_size': 40 << 20},
        {'size': 5 << 20, 'installed_size': 8 << 20}]
config = config_for(os.path.join(root, 'var/cache/apt/archives'),
                    os.path.join(root, 'var/lib/mori-update/retain'))

# Roomy: nothing to say.
refusal, notes = module.space_check(config, rows)
assert refusal == '', refusal
assert notes == [], notes
assert module.space_check(config, [])[0] == '', 'an empty set was refused'

# A set no filesystem holds: the refusal has to name the space it wanted and the space there is.
huge = [{'size': 4 << 40, 'installed_size': 4 << 40}]
refusal, notes = module.space_check(config, huge)
assert 'not enough free space' in refusal, refusal
assert 'needs ' in refusal and 'is free' in refusal, refusal
assert 'Nothing was downloaded or installed' in refusal, refusal
assert '--only' in refusal, 'the refusal offered no way round it'

# And the arithmetic is per filesystem, not per directory: two writes onto one filesystem are
# one bill, which is why a check of each directory alone would pass while the pair did not fit.
free_now = module.filesystem_room(root)[1]
tight = [{'size': (free_now - module.SPACE_MARGIN) // 2, 'installed_size': 0}]
refusal, _ = module.space_check(config, tight)
assert refusal == '', 'a set that fits was refused: %s' % refusal
twice = [{'size': (free_now - module.SPACE_MARGIN) // 2 + 1, 'installed_size': 0}]
refusal, _ = module.space_check(config, twice)
assert 'not enough free space' in refusal, \
    'the download and its retained copy were counted once each on one filesystem'

# A filesystem that cannot be read is said, not silently passed - and it does not stop an
# update on its own, because the machine's real blocker is the write that fails.
def blind(path):
    return None


real_room = module.filesystem_room
module.filesystem_room = blind
try:
    refusal, notes = module.space_check(config, rows)
    assert refusal == '', 'an unreadable filesystem refused an update by itself: %s' % refusal
    assert notes and 'could not be read' in notes[0], notes
finally:
    module.filesystem_room = real_room
assert module.filesystem_room is real_room

# The two numbers come from the index, so a package whose Installed-Size is missing is counted as
# zero unpacked rather than crashing a status run - and the download still counts.
partial = [{'size': 10 << 20}]
refusal, notes = module.space_check(config, partial)
assert refusal == '', refusal
PYTHON
expect_run 0 "a status run on this machine reports room, not a refusal" \
  "${args[@]}" check --json
if python3 -c '
import json, sys
payload = json.loads(sys.argv[1])
assert payload["status"] != "blocked", payload["notes"]
' "$last_output"; then
  ok "the honest archive still reads as an update, so the check is not a blanket refusal"
else
  bad "the free-space check blocked a set that fits: $(head -c 300 <<<"$last_output")"
fi

say
say "mori-update: $passed passed, $failed failed"
say "scratch tree removed; nothing was installed on this system."
(( failed == 0 ))
