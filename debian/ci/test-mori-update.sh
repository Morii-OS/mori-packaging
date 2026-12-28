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
publish_log="$scratch/publish.log"
if ! bash "$tree/debian/publish.sh" --sign "$suite" "$scratch/repo" \
        "$scratch/out-1" "$scratch/out-2" > "$publish_log" 2>&1; then
  say "publish.sh failed"; cat "$publish_log"; exit 1
fi
ok "the archive was published and signed"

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

sed -i 's/^Status: install ok unpacked$/Status: deinstall config-files/' \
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

say
say "mori-update: $passed passed, $failed failed"
say "scratch tree removed; nothing was installed on this system."
(( failed == 0 ))
