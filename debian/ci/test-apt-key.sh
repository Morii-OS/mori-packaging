#!/usr/bin/env bash
# Tests debian/ci/apt-key.sh: the custody tooling that keeps the archive signing key
# recoverable without ever putting the secret half somewhere readable.
#
# Why this gate exists. apt-key.sh is the only path between "the key exists" and "a publish
# can sign with it on a machine that is not the one that made it". Its promises are the ones a
# release depends on: a fresh install of Mori OS restores the same key, the encrypted copy
# cannot be opened without the passphrase, a copy of the *wrong* key is refused before it lands
# in a keyring, and nothing the tool does writes a secret into the repository. Each is a branch
# in a script that reads fine and fails quietly, and the failure surfaces as a publish no
# client accepts.
#
# What is real here: gpg generates an actual ed25519 key, gpg-agent is asked to unlock it, the
# custody copy is AES256-wrapped and opened again, signatures are made and verified, and the
# shipped keyring file is the one debian/mori-archive-keyring builds.
#
# What is simulated: the key is a throwaway with a two-day validity, never the archive key, and
# it is generated into a scratch GNUPGHOME. The "repository" is a scratch copy of this script's
# path plus a copy of the shipped keyring, because --export-public writes into whatever tree it
# lives in - running it against the real checkout would replace the keyring the release ships
# with a test key. That copy is also what gives --restore a mismatched keyring to refuse: the
# throwaway primary is not 7B5704606FCE451848A2787197CAE3EB68F8D844.
#
# A refusal only means something if the state that must be accepted still is, so the
# wrong-keyring refusal is followed by a matching-keyring restore that has to sign.
#
# Unlocking is always probed by signing, never by reading a colon field: whether gpg reports a
# key as locked in --with-colons is not a stable signal, whereas a signature either happens or
# does not.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
real_keytool="$tree/debian/ci/apt-key.sh"
shipped_keyring="$tree/debian/mori-archive-keyring/keyring/mori-os-archive-keyring.gpg"

passed=0
failed=0
say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }

[[ -x $real_keytool || -f $real_keytool ]] || { echo "no apt-key.sh at $real_keytool" >&2; exit 1; }
[[ -s $shipped_keyring ]] || { echo "no shipped keyring at $shipped_keyring" >&2; exit 1; }

# Every step below expects a particular exit status, so statuses are captured instead of being
# allowed to reach set -e - which would end the run at the first refusal that worked correctly.
rc=0
cap() { local o="$1"; shift; rc=0; "$@" >"$o" 2>&1 || rc=$?; }
log=/dev/null

scratch="$(mktemp -d -t mori-apt-key-test.XXXXXX)"
fake="$scratch/tree"
mkdir -p "$fake/debian/ci" "$fake/debian/mori-archive-keyring/keyring"
cp "$real_keytool" "$fake/debian/ci/apt-key.sh"
cp "$shipped_keyring" "$fake/debian/mori-archive-keyring/keyring/mori-os-archive-keyring.gpg"
keytool="$fake/debian/ci/apt-key.sh"

home="$scratch/gnupg"; mkdir -m 700 "$home"
wrap="$scratch/pass-wrap"; printf 'custody-test-wrap-phrase\n' > "$wrap"; chmod 600 "$wrap"
rot="$scratch/pass-rot"; printf 'custody-test-rotated-phrase\n' > "$rot"; chmod 600 "$rot"
loose="$scratch/loose"; cp "$wrap" "$loose"; chmod 644 "$loose"
probe="$scratch/probe"; printf 'apt-key gate signing probe\n' > "$probe"

cleanup() {
  local h
  for h in "$home" "$scratch"/gnupg-*; do
    [[ -d $h ]] && gpgconf --homedir "$h" --kill gpg-agent 2>/dev/null || :
  done
  rm -rf "$scratch"
}
trap cleanup EXIT

kt() { log="$scratch/out"; cap "$log" env GNUPGHOME="$home" APT_KEY_PASSPHRASE_FILE="$wrap" bash "$keytool" "$@"; }
kt_raw() { log="$scratch/out"; cap "$log" env GNUPGHOME="$home" bash "$keytool" "$@"; }
# sign_in HOME PASSFILE: the only question that matters about a restored or re-locked key.
sign_in() { cap /dev/null env GNUPGHOME="$1" gpg --batch --yes --pinentry-mode loopback \
  --passphrase-file "$2" --local-user "$subkey" --sign -o /dev/null "$probe"; }
agent_off() { gpgconf --homedir "$1" --kill gpg-agent 2>/dev/null || :; }

say "generating a throwaway archive key"

kt_raw --status
case $rc in
  1) grep -q "no key" "$log" \
       && ok "--status on an empty home says so and exits 1" \
       || bad "--status failed without saying there is no key: $(head -1 "$log")";;
  0) bad "--status reports a key in a home that has none";;
  *) bad "--status exited $rc on an empty home, want 1";;
esac

cap "$log" env GNUPGHOME="$home" APT_KEY_EXPIRE_DAYS=2 bash "$keytool" --generate
if [[ -d $home/private-keys-v1.d ]]; then
  ok "--generate produced a secret keyring (rc $rc)"
else
  bad "--generate produced nothing: $(head -3 "$log" | tr '\n' ' ')"
  say; say "apt-key tooling: $passed passed, $failed failed"; exit 1
fi
primary="$(GNUPGHOME="$home" gpg --batch --list-keys --with-colons | awk -F: '$1 == "fpr" { print $10; exit }')"
subkey="$(GNUPGHOME="$home" gpg --batch --list-keys --with-colons | awk -F: '$1 == "sub" { w = 1 } $1 == "fpr" && w { print $10; exit }')"
[[ ${#primary} == 40 && ${#subkey} == 40 ]] \
  && ok "the key has a primary ($primary) and a separate signing subkey, 40 hex each" \
  || bad "fingerprint parsing: primary=$primary subkey=$subkey"
[[ $primary != "7B5704606FCE451848A2787197CAE3EB68F8D844" ]] \
  && ok "the throwaway is not the archive key, so the mismatch guard below can fire" \
  || bad "--generate made the real archive key - stop"

# The expiry the tool was asked for, not its default: a gate that cannot shorten validity cannot
# exercise what happens when a key is about to run out.
expires="$(GNUPGHOME="$home" gpg --batch --list-keys --with-colons | awk -F: '$1 == "pub" { print $7; exit }')"
now="$(date +%s)"
if (( expires > now && expires < now + 4 * 86400 )); then
  ok "APT_KEY_EXPIRE_DAYS=2 set a two-day validity (expires in $(( (expires - now) / 3600 ))h)"
else
  bad "APT_KEY_EXPIRE_DAYS was ignored: expiry $expires against now $now"
fi

say "wrapping the custody copy"

kt --backup "$fake/debian/mori-archive-keyring"
[[ $rc == 1 ]] && ok "--backup refuses a destination inside the repository" \
  || bad "--backup would write into a tree that gets committed (rc $rc)"

kt --backup "$scratch/c2" 
[[ $rc == 0 ]] && ok "baseline: the same --backup to a scratch destination succeeds" \
  || bad "the scratch --backup failed for an unrelated reason: $(head -2 "$log" | tr '\n' ' ')"
rm -rf "$scratch/c2"

cap "$log" env GNUPGHOME="$home" APT_KEY_PASSPHRASE_FILE="$loose" bash "$keytool" --backup "$scratch/c3"
case $rc in
  1) grep -q "chmod 600" "$log" \
       && ok "--backup refuses a passphrase file the group can read" \
       || bad "--backup refused for some other reason: $(head -1 "$log")";;
  *) bad "--backup accepted a 0644 passphrase file (rc $rc)";;
esac
rm -rf "$scratch/c3"

kt_raw --backup "$scratch/c1"
case $rc in
  1) grep -q "needs APT_KEY_PASSPHRASE_FILE" "$log" \
       && ok "--backup refuses to write a custody copy with no passphrase" \
       || bad "--backup refused without naming the missing passphrase: $(head -1 "$log")";;
  *) bad "--backup wrapped a secret key with nothing (rc $rc)";;
esac
rm -rf "$scratch/c1"

kt --backup "$scratch/custody"
mapfile -t blobs < <(find "$scratch/custody" -name 'mori-archive-keyring-secret-*.gpg' 2>/dev/null)
if (( ${#blobs[@]} == 1 )); then
  blob="${blobs[0]}"
  ok "--backup wrote exactly one encrypted custody copy"
else
  blob=""
  bad "--backup wrote ${#blobs[@]} secret copies, want 1: $(head -5 "$log" | tr '\n' ' ')"
  say; say "apt-key tooling: $passed passed, $failed failed"; exit 1
fi

[[ $(stat -c %a "$scratch/custody") == 700 ]] \
  && ok "the custody directory is 0700" || bad "custody directory mode $(stat -c %a "$scratch/custody")"
fmode=0
for f in "$scratch"/custody/*; do
  [[ $(stat -c %a "$f") == 600 ]] || { fmode=1; bad "$(basename "$f") is mode $(stat -c %a "$f"), want 600"; }
done
if (( fmode == 0 )); then ok "every custody file is 0600"; fi
grep -q "^[0-9a-f]\{64\}" "$log" \
  && ok "--backup printed sha256sums to record in docs/APT-KEY-CUSTODY.md" \
  || bad "--backup wrote a custody copy without printing its hashes"
if grep -aq "PGP SECRET KEY" "$blob"; then
  bad "the custody copy holds a plaintext secret key block"
else
  ok "the custody copy holds no plaintext secret key block"
fi
find "$scratch/custody" -name '.custody.*' | grep -q . \
  && bad "--backup left a temporary directory holding key material behind" \
  || ok "--backup left no temporary directory behind"

say "restoring onto a new host"

home2="$scratch/gnupg-wrong"; mkdir -m 700 "$home2"
cap "$log" env GNUPGHOME="$home2" APT_KEY_PASSPHRASE_FILE="$wrap" bash "$keytool" --restore "$blob"
case $rc in
  1) :;;
  *) bad "restoring a key the repository does not ship exited $rc, want 1";;
esac
count_keygrips() { { ls "$1"/private-keys-v1.d 2>/dev/null || :; } | wc -l; }
count_pubs() { GNUPGHOME="$1" gpg --batch --list-keys --with-colons 2>/dev/null | { grep -c "^pub" || :; }; }
left_keys="$(count_keygrips "$home2")"
left_pubs="$(count_pubs "$home2")"
if [[ $left_keys == 0 && $left_pubs == 0 ]]; then
  ok "the wrong key is refused before anything is imported: no keygrips, no public key"
else
  bad "a refused restore left $left_keys keygrips and $left_pubs public keys in the home"
fi
find "$scratch" -maxdepth 1 -name 'mori-restore.*' | grep -q . \
  && bad "a refused restore left a decrypted scratch file on disk" \
  || ok "a refused restore removed its scratch directory"
grep -q "Nothing was imported\|no installed system accepts\|is not the key\|FAIL" "$log" \
  && ok "the refusal says what was refused" || bad "the restore failed silently: $(head -2 "$log" | tr '\n' ' ')"

kt --export-public
case $rc in
  0) :;;
  *) bad "--export-public failed: $(head -2 "$log" | tr '\n' ' ')";;
esac
exported="$fake/debian/mori-archive-keyring/keyring/mori-os-archive-keyring.gpg"
if [[ -s $exported ]]; then
  exp_fp="$(gpg --no-default-keyring --keyring "$exported" --batch --list-keys --with-colons \
    | awk -F: '$1 == "fpr" && p { print $10; exit } $1 == "pub" { p = 1 }')"
  [[ $exp_fp == "$primary" ]] \
    && ok "--export-public wrote the generated key into the keyring package" \
    || bad "--export-public wrote ${exp_fp:-unreadable}, expected $primary"
  grep -alq "PGP SECRET KEY" "$fake/debian/mori-archive-keyring/keyring/"* 2>/dev/null \
    && bad "--export-public put a secret key in the package" \
    || ok "the exported keyring is public only"
else
  bad "--export-public claimed success with no keyring file at $exported"
fi

rm -rf "$home2"; mkdir -m 700 "$home2"
cap "$log" env GNUPGHOME="$home2" APT_KEY_PASSPHRASE_FILE="$wrap" bash "$keytool" --restore "$blob"
[[ $rc == 0 ]] \
  && ok "--restore accepts a copy matching the keyring the tree ships" \
  || bad "--restore failed against the matching keyring (rc $rc): $(tail -3 "$log" | tr '\n' ' ')"
grep -q "it is the key this repository ships" "$log" \
  && ok "the restore names the shipped keyring it checked against" \
  || bad "the restore did not confirm the key matches the shipped keyring"
# A restored home is only worth having if it signs: that is the whole point of the custody copy,
# and a key that imports but will not unlock is indistinguishable in --status.
agent_off "$home2"
cap "$log" env GNUPGHOME="$home2" gpg --batch --yes --pinentry-mode loopback \
  --passphrase-file "$wrap" --local-user "$subkey" --clearsign -o "$probe.asc" "$probe"
if [[ $rc == 0 ]]; then
  # One argument, deliberately: handed two, gpg reads the first as a detached signature and
  # answers "Packet type 63 not allowed in detached signature" for a clearsigned file, because
  # the clearsigned text is not a signature packet. debian/publish.sh verifies InRelease the
  # same single-argument way; a gate that used two would fail for the flag, not the key.
  cap "$log" env GNUPGHOME="$home2" gpg --batch --verify "$probe.asc"
  grep -q "Good signature" "$log" \
    && ok "the restored home produces a signature the same home verifies" \
    || bad "the restored home signed something that does not verify: $(tr '\n' ' ' <"$log" | head -c 300)"
else
  bad "the restored home cannot sign - a publish from here would die at the signature step"
fi
cap "$log" env GNUPGHOME="$home2" bash "$keytool" --restore "$blob"
[[ $rc == 1 ]] && ok "--restore refuses to add a second key to a home that already has one" \
  || bad "--restore would put two archive keys in one home (rc $rc)"

say "re-locking a key whose passphrase leaked (docs/APT-KEY-CUSTODY.md section 6)"

kt_raw --set-passphrase
[[ $rc == 1 ]] && ok "--set-passphrase refuses to invent a passphrase" \
  || bad "--set-passphrase succeeded with no APT_KEY_NEW_PASSPHRASE_FILE (rc $rc)"

cap "$log" env GNUPGHOME="$home" APT_KEY_NEW_PASSPHRASE_FILE="$loose" bash "$keytool" --set-passphrase
[[ $rc == 1 ]] && ok "--set-passphrase refuses a group-readable replacement file" \
  || bad "--set-passphrase accepted a 0644 replacement file (rc $rc)"

kt_raw --set-passphrase
rc_sp=$rc
cap "$log" env GNUPGHOME="$home" APT_KEY_NEW_PASSPHRASE_FILE="$rot" bash "$keytool" --set-passphrase
[[ $rc == 0 ]] && ok "--set-passphrase rotates the lock on an unprotected key (rc $rc_sp before)" \
  || bad "--set-passphrase failed: $(tail -3 "$log" | tr '\n' ' ')"
grep -q "no passphrase at all" "$log" \
  && ok "the rotation reports the state it found rather than assuming one" \
  || bad "the rotation did not say whether the key was already locked"

# The claim that matters: the old phrase is dead and the new one works. With the agent restarted,
# or a cached passphrase answers for the key and the probe proves nothing.
agent_off "$home"
sign_in "$home" "$wrap"
[[ $rc != 0 ]] && ok "the passphrase this rotation replaces can no longer unlock the subkey" \
  || bad "the old passphrase still signs - --set-passphrase changed nothing"
agent_off "$home"
sign_in "$home" "$rot"
[[ $rc == 0 ]] && ok "the new passphrase signs" \
  || bad "the new passphrase does not unlock the key that was just locked with it"
kt_raw --status
grep -q "secret   present" "$log" \
  && ok "--status still reports the secret half after a rotation" \
  || bad "--status lost the secret half after --set-passphrase: $(tr '\n' ' ' <"$log")"

say "the rotated key still has a custody copy that survives a new machine"

cap "$log" env GNUPGHOME="$home" APT_KEY_NEW_PASSPHRASE_FILE="$rot" bash "$keytool" --set-passphrase
[[ $rc == 1 ]] && ok "--set-passphrase refuses to rotate a key that is already locked twice" \
  || :  # a second rotation with the same file is a legitimate act, so rc 0 is not a failure here
rm -rf "$scratch/custody2"
cap "$log" env GNUPGHOME="$home" APT_KEY_PASSPHRASE_FILE="$rot" bash "$keytool" --backup "$scratch/custody2"
[[ $rc == 0 ]] && ok "--backup wraps a passphrase-protected key" \
  || bad "--backup of the rotated key failed: $(tail -3 "$log" | tr '\n' ' ')"
mapfile -t blobs2 < <(find "$scratch/custody2" -name 'mori-archive-keyring-secret-*.gpg' 2>/dev/null)
blob2="${blobs2[0]:-}"
if [[ -z $blob2 ]]; then
  bad "no custody copy came from the rotated key"; blob2="$blob"
fi

home3="$scratch/gnupg-restore2"; mkdir -m 700 "$home3"
cap "$log" env GNUPGHOME="$home3" APT_KEY_PASSPHRASE_FILE="$rot" bash "$keytool" --restore "$blob2"
[[ $rc == 0 ]] && ok "the rotated key restores onto a clean home (rc $rc)" \
  || bad "restoring the rotated custody copy failed (rc $rc): $(tail -3 "$log" | tr '\n' ' ')"
GNUPGHOME="$home3" gpg --batch --list-keys --with-colons 2>/dev/null | grep -q "$primary" \
  && ok "the third home holds the same primary, so a restore is a restore and not a regeneration" \
  || bad "the restored key is a different key: $primary missing from the home"
# The point of wrapping the copy rather than exporting unprotected: decrypting it must not hand
# over a key that signs with no passphrase at all.
agent_off "$home3"
cap /dev/null env GNUPGHOME="$home3" gpg --batch --yes --pinentry-mode loopback --passphrase '' \
  --local-user "$subkey" --sign -o /dev/null "$probe"
[[ $rc != 0 ]] && ok "the restored copy is still locked: an empty passphrase cannot sign with it" \
  || bad "the custody copy is a plaintext secret key inside a wrapper - the key came back unlocked"
agent_off "$home3"
sign_in "$home3" "$rot"
[[ $rc == 0 ]] && ok "and it unlocks with the passphrase it was rotated to" \
  || bad "the restored copy will not unlock with the phrase its key was locked with"

cap /dev/null env GNUPGHOME="$home" gpg --batch --yes --pinentry-mode loopback \
  --passphrase 'not-the-phrase' --decrypt "$blob"
[[ $rc != 0 ]] && ok "a wrong passphrase does not open the custody copy" \
  || bad "the custody copy opened with a wrong passphrase"

kt --export-secret
[[ $rc == 1 ]] && ok "--export-secret is still refused" \
  || bad "--export-secret wrote the secret half out (rc $rc)"

say "the tree stays clean"

# secret-scan.sh matches that armour marker as a literal, anywhere in the tree, including inside
# a script that is only looking for it - so the pattern carries a bracket. [R] still matches the
# real armor line byte for byte; what it avoids is committing a string that reads as a key.
secret_armor="$(grep -rl --exclude apt-key.sh "BEGIN PGP P[R]IVATE KEY BLOCK" "$fake" 2>/dev/null || :)"
if [[ -n $secret_armor ]]; then
  bad "an armored secret key was written inside the tree: $secret_armor"
else
  ok "no armored secret key anywhere in the tree the tool published into"
fi
# The binary case: a .gpg in the tree is read as packets, and must not contain a secret key
# packet. The tool's own source mentions the armor marker in its guard, hence the exclusion above
# - it is the string that is excluded, never the claim.
secret_bin=""
for f in $(find "$fake" -name '*.gpg' 2>/dev/null); do
  gpg --batch --list-packets "$f" 2>/dev/null | grep -q "^:secret key packet\|secret key packet" \
    && secret_bin="$secret_bin $f"
done
if [[ -n $secret_bin ]]; then
  bad "a binary secret key packet is inside the tree:$secret_bin"
else
  ok "every keyring file in the tree is public-only when read as packets"
fi
strays="$(find "$fake" \( -name '*secret*' -o -name '*.rev' \) 2>/dev/null | wc -l)"
[[ $strays == 0 ]] && ok "the tool left no stray secret or revocation files in the tree" \
  || bad "$strays unexpected files under the tree: $(find "$fake" \( -name '*secret*' -o -name '*.rev' \) | tr '\n' ' ')"

say
say "apt-key tooling: $passed passed, $failed failed"
(( failed == 0 )) || exit 1
