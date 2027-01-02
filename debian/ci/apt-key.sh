#!/usr/bin/env bash
# The ceremony that makes and handles Mori OS's APT archive signing key.
#
# The archive is only worth signing if the secret half is not sitting where the
# archive is. This script is the whole interface to that key: it can create it,
# print what it made, export the public half into the keyring package, and move the
# secret half in and out of the owner's custody copy - the last two only as an
# encrypted file written outside this repository. It still refuses to write the
# secret half anywhere readable, which is what the --export-secret handler is for.
#
#   debian/ci/apt-key.sh --status
#   debian/ci/apt-key.sh --generate                    # only if there is no key yet
#   debian/ci/apt-key.sh --export-public               # -> the keyring package
#   debian/ci/apt-key.sh --backup DIRECTORY            # encrypted custody copy
#   debian/ci/apt-key.sh --restore FILE                # bring the key to a new host
#   debian/ci/apt-key.sh --set-passphrase              # re-lock a key whose phrase leaked
#   debian/ci/apt-key.sh --rotate                      # a new key, the old one revoked
#
# GNUPGHOME says where the key lives. APT_KEY_PASSPHRASE_FILE, if set, is a file
# holding the passphrase the secret key is locked with (and the one a custody copy was
# wrapped in); without it, --generate makes a key with no passphrase and every later
# operation needs no unlock. Set it for a key that is kept on a person's machine, and
# unset it only where the key is deliberately short-lived and throwaway.
# APT_KEY_NEW_PASSPHRASE_FILE is the replacement for --set-passphrase.
# APT_KEY_EXPIRE_DAYS overrides the validity period. None of these is ever an argument
# on a command line, because argv is readable by anybody on the machine.
#
# docs/APT-KEY-CUSTODY.md is the procedure that goes with it: who holds it, on what,
# how a fresh installation of the OS keeps using the same key, and what to do when it
# leaks.
set -Eeuo pipefail

tree="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
keyring_dir="$tree/debian/mori-archive-keyring/keyring"
out_asc="$keyring_dir/mori-os-archive-keyring.asc"
out_gpg="$keyring_dir/mori-os-archive-keyring.gpg"

: "${GNUPGHOME:?GNUPGHOME says where the archive key is kept. See docs/APT-KEY-CUSTODY.md}"
[[ -d $GNUPGHOME ]] || { echo "GNUPGHOME=$GNUPGHOME is not a directory" >&2; exit 1; }
[[ $GNUPGHOME != "$tree"* ]] || {
  echo "GNUPGHOME is inside the repository. The secret key must not be in a tree" >&2
  echo "that is cloned, packaged or pushed; move it outside $tree." >&2
  exit 1
}

# The identity the shipped key carries. gpg renders a generated uid as
# "name (comment) <email>", which is why the comment is separate: the key committed
# in debian/mori-archive-keyring/keyring/ is
#   Mori OS Archive Signing Key (2026) (Mori OS APT archive) <devel@morii-os.invalid>
# and a regeneration has to produce the same identity, or the fingerprint recorded
# in the custody note would describe a different key.
uid_name="Mori OS Archive Signing Key (2026)"
uid_comment="Mori OS APT archive"
uid_email="devel@morii-os.invalid"
# One year by default. An expiring key is a key that fails loudly rather than quietly: a
# system that cannot verify an index because the key ran out is a visible problem
# that ends in a new mori-archive-keyring, while a key that never expires and is
# lost once is trusted by strangers forever.
#
# APT_KEY_EXPIRE_DAYS overrides it, and the key Mori actually ships sets it to four
# years. The reason is in docs/APT-KEY-CUSTODY.md section 1: the archive is signed on
# the owner's own machine by the same person who installs updates, so a short expiry
# does not protect anybody from a key sitting unattended somewhere - it only guarantees
# that updates stop on a date nobody remembered. Extending a live key
# (gpg --quick-set-expire, then --export-public and a new keyring package) changes no
# fingerprint and re-trusts nothing, so the period is a dial, not a deadline.
expire_days="${APT_KEY_EXPIRE_DAYS:-365}"
[[ $expire_days =~ ^[0-9]+$ ]] || { echo "APT_KEY_EXPIRE_DAYS must be a number of days" >&2; exit 1; }

# Every command that has to unlock the secret half goes through here, so that a
# passphrase-protected key can be generated, backed up and restored without anybody
# typing into a build, and so that the passphrase is never an argument (ps would show
# it) nor an echo (a log would show it). With no passphrase file the behaviour is the
# old one: an unprotected key.
# Every call that can touch the secret half carries these. --pinentry-mode loopback is
# not a convenience: without it a gpg that needs a passphrase opens the desktop pinentry
# window and waits for a person, so a script blocks and a dialog lands over somebody's
# work. Loopback turns that into an exit code.
GNUPG=(--batch --yes --pinentry-mode loopback)

gpg_secret() {
  if [[ -n ${APT_KEY_PASSPHRASE_FILE:-} ]]; then
    assert_passphrase_file "$APT_KEY_PASSPHRASE_FILE"
    gpg "${GNUPG[@]}" --passphrase-file "$APT_KEY_PASSPHRASE_FILE" "$@"
  else
    gpg "${GNUPG[@]}" --passphrase '' "$@"
  fi
}

# A passphrase in a file that any user on the machine can read, or that is sitting in a
# checkout, has stopped being a passphrase. Checked rather than trusted: the file is
# created once and read by every later release, and the mode drifts.
assert_passphrase_file() {
  local f=$1
  [[ -f $f && -r $f ]] || { echo "APT_KEY_PASSPHRASE_FILE=$f is missing or unreadable" >&2; exit 1; }
  [[ $f != "$tree"* ]] || {
    echo "APT_KEY_PASSPHRASE_FILE is inside the repository. It guards the signing key," >&2
    echo "so it is subject to the same rule as the key: never in a tree that is cloned." >&2
    exit 1
  }
  local mode owner
  mode="$(stat -c '%a' "$f")"
  owner="$(stat -c '%U' "$f")"
  [[ $owner == "$(id -un)" || $owner == root ]] || {
    echo "APT_KEY_PASSPHRASE_FILE is owned by $owner, not by $(id -un) or root" >&2; exit 1; }
  # Octal, and read as octal: 8#070 is the group's rwx, 8#007 the world's. Tested as
  # decimal 8 and 7 these would only catch the group's execute bit, and a 0644 file
  # would pass as private. The inner parentheses are needed because in bash arithmetic
  # == binds tighter than &, so "a & b == 0" means "a & (b == 0)".
  (( (8#$mode & 8#070) == 0 )) || {
    echo "APT_KEY_PASSPHRASE_FILE=$f is readable by the group (mode $mode). chmod 600 it." >&2; exit 1; }
  (( (8#$mode & 8#007) == 0 )) || {
    echo "APT_KEY_PASSPHRASE_FILE=$f is readable by others (mode $mode). chmod 600 it." >&2; exit 1; }
}

have_key() {
  # Matched from a variable: grep -q can close the pipe while gpg is still writing, and
  # under pipefail the status of that pipeline is gpg's, not the answer to the question.
  local listing
  listing="$(gpg --batch --list-secret-keys --with-colons 2>/dev/null || true)"
  grep -q '^sec:' <<<"$listing"
}

# The key this home is meant to hold: exactly one, named by fingerprint. Exporting
# by uid would export whichever key happens to match, and a home with two keys would
# produce a keyring package whose contents nobody chose.
primary_fingerprint() {
  gpg --batch --list-keys --with-colons 2>/dev/null \
    | awk -F: '$1 == "pub" { n++; if (n > 1) exit 3 } $1 == "fpr" && n == 1 { print $10; exit }'
}

print_status() {
  local listing
  listing="$(gpg --batch --list-keys --with-colons 2>/dev/null || true)"
  # A home with no key still prints one "tru:" line for its trustdb, so emptiness is
  # tested by looking for a public key record rather than by looking at the length.
  grep -q '^pub:' <<<"$listing" || {
    echo "no key in GNUPGHOME=$GNUPGHOME"; return 1;
  }
  awk -F: '
    $1 == "pub" { keyid = $5; created = $6; expires = $7 }
    $1 == "fpr" && keyid && !fp { fp = $10 }
    $1 == "sub" { below = 1 }
    $1 == "fpr" && below && !subfp { subfp = $10 }
    END {
      printf "primary  %s\n", fp
      printf "keyid    %s\n", keyid
      printf "subkey   %s\n", subfp
      printf "created  %s\n", created
      printf "expires  %s\n", expires
      printf "secret   %s\n", secret
    }' secret="$(have_key && echo present || echo absent)" <<<"$listing"
}

export_public() {
  local fpr count
  count="$(gpg --batch --list-keys --with-colons 2>/dev/null | awk -F: '$1=="pub"' | wc -l)"
  [[ $count == 1 ]] || {
    echo "GNUPGHOME holds $count public keys. The archive home holds exactly one, or" >&2
    echo "the keyring package would carry whichever one this script happened to match." >&2
    exit 1
  }
  fpr="$(primary_fingerprint)" || { echo "no primary key fingerprint" >&2; exit 1; }
  mkdir -p "$keyring_dir"
  gpg --batch --yes --armor --export "$fpr" > "$out_asc"
  gpg --batch --no-armor --export "$fpr" > "$out_gpg"
  echo "==> wrote the public half:"
  sha256sum "$out_asc" "$out_gpg"
  echo "    The secret half stayed in $GNUPGHOME."
}

generate() {
  if have_key; then
    echo "there is already a secret key in $GNUPGHOME; --rotate to replace it" >&2
    exit 1
  fi
  ensure_agent_config
  if [[ -z ${APT_KEY_PASSPHRASE_FILE:-} ]]; then
    echo "==> no APT_KEY_PASSPHRASE_FILE: the secret half will have no passphrase, which"
    echo "    is what a throwaway key looks like. For the key Mori publishes with, see"
    echo "    docs/APT-KEY-CUSTODY.md section 4."
  fi
  gpg_secret --quick-generate-key \
    --default-new-key-algo ed25519 \
    "$uid_name ($uid_comment) <$uid_email>" ed25519 cert "$expire_days"
  local primary
  primary="$(primary_fingerprint)"
  # A separate signing subkey: the primary key stays offline and only certifies, so
  # the key that is exposed to the publish job every day is not the one whose loss
  # would mean re-trusting every system.
  gpg_secret --quick-add-key \
    "$primary" ed25519 sign "$expire_days"
  echo "==> generated the archive key. Record the revocation certificate in"
  echo "    docs/APT-KEY-CUSTODY.md and store it off this machine:"
  ls -1 "$GNUPGHOME"/openpgp-revocs.d/*.rev 2>/dev/null || echo "    (none found)"
  print_status
}

# gpg-agent ignores --pinentry-mode loopback unless its own home says so, and a
# publish that stops halfway through to ask a question nobody is watching is a
# publish that fails with an unsigned index. The cache TTLs are here for the same
# reason: one unlock should cover a whole run.
ensure_agent_config() {
  mkdir -p "$GNUPGHOME"
  chmod 700 "$GNUPGHOME"
  local conf="$GNUPGHOME/gpg-agent.conf"
  touch "$conf"
  grep -q '^allow-loopback-pinentry' "$conf" || echo 'allow-loopback-pinentry' >> "$conf"
  grep -q '^default-cache-ttl' "$conf" || echo 'default-cache-ttl 3600' >> "$conf"
  grep -q '^max-cache-ttl' "$conf" || echo 'max-cache-ttl 28800' >> "$conf"
  gpgconf --reload gpg-agent 2>/dev/null || true
}

# The custody copy. docs/APT-KEY-CUSTODY.md section 4 is the part this cannot do:
# carrying the result to two pieces of media that do not live in the same building.
# What this function guarantees is that what goes onto them is the whole key, that it
# is encrypted, and that nothing readable was written.
backup() {
  local dest=${1:-}
  [[ -n $dest ]] || { echo "usage: --backup DIRECTORY, outside the repository" >&2; exit 1; }
  # Asserted before anything else: a custody copy wrapped with no passphrase is a
  # plaintext secret key with a .gpg ending, and one wrapped with a passphrase anybody in
  # the group can read is the same thing with extra steps.
  [[ -n ${APT_KEY_PASSPHRASE_FILE:-} ]] || {
    echo "--backup needs APT_KEY_PASSPHRASE_FILE, the passphrase to wrap the copy in." >&2; exit 1; }
  assert_passphrase_file "$APT_KEY_PASSPHRASE_FILE"
  have_key || { echo "no secret key in $GNUPGHOME to back up" >&2; exit 1; }
  local primary
  primary="$(primary_fingerprint)" || { echo "no primary key fingerprint" >&2; exit 1; }
  local keyid="${primary: -16}"
  local subkey; subkey="$(subkey_fingerprint)"
  mkdir -p "$dest"
  dest="$(cd "$dest" && pwd)"
  [[ $dest != "$tree"* ]] || {
    echo "$dest is inside this repository. A custody copy of a signing key is never" >&2
    echo "committed, not even encrypted, because §2 of the custody note is about the file" >&2
    echo "being recoverable by the owner and not by whoever reads the tree." >&2
    exit 1
  }
  chmod 700 "$dest"

  # Built in a temporary directory and moved into place only once every file exists and
  # parses. A half-written custody copy is the worst outcome: the file that is there looks
  # like a backup, and the one that is missing is the revocation certificate.
  local tmp="$dest/.custody.$$"
  rm -rf "$tmp"; mkdir -m 700 "$tmp"
  # set -e can leave this function at any command, and a stray .custody.* holding a
  # wrapped secret key is exactly the kind of file that outlives the run that made it.
  trap 'rm -rf "$tmp"' RETURN
  local secret="$tmp/mori-archive-keyring-secret-$keyid.gpg"
  local rev="$tmp/mori-archive-keyring-revocation-$primary.txt"
  local pub="$tmp/mori-archive-keyring-public-$keyid.asc"
  local note="$tmp/CUSTODY.txt"
  abort() { rm -rf "$tmp"; echo "$*" >&2; echo "    nothing was written to $dest" >&2; exit 1; }

  # gpg treats a passphrase offered to an unprotected key as a wrong answer and skips
  # that key, which yields a short export and a successful exit code. So ask the key
  # whether it needs one rather than assuming either way.
  # gpg treats a passphrase offered to an unprotected key as a wrong answer and skips
  # that key, which yields a short export with a successful exit code. So the export is
  # tried the way an unprotected key wants first and only then the way a locked one does,
  # both under loopback so neither can stop and ask a person. The round trip below is what
  # decides whether either of them produced the key at all.
  local -a unlock=("${GNUPG[@]}" --passphrase '')
  gpg "${GNUPG[@]}" --passphrase '' --export-secret-keys "$primary" >/dev/null 2>&1 \
    || unlock=("${GNUPG[@]}" --passphrase-file "$APT_KEY_PASSPHRASE_FILE")
  # Encrypted with a passphrase rather than with the public key: the copy has to survive
  # a machine, an account and GnuPG's keyring format, and a symmetric AES-256 blob needs
  # only the one thing the owner has to keep.
  gpg "${unlock[@]}" --export-secret-keys "$primary" \
    | gpg "${GNUPG[@]}" --passphrase-file "$APT_KEY_PASSPHRASE_FILE" \
          --symmetric --cipher-algo AES256 --output "$secret" - || abort "the secret export failed"

  # GnuPG writes the revocation certificate with a ":" before the armor's first line,
  # which every later consumer has to strip. Stripped here so the copy read in a hurry in
  # an incident is the copy that works the first time.
  local src_rev="$GNUPGHOME/openpgp-revocs.d/$primary.rev"
  [[ -s $src_rev ]] || abort "no revocation certificate at $src_rev"
  sed -n '/-----BEGIN PGP PUBLIC KEY BLOCK-----/,/-----END PGP PUBLIC KEY BLOCK-----/p' \
    "$src_rev" | sed '1s/^://' > "$rev"
  gpg --batch --armor --export "$primary" > "$pub"

  # The guards run on what was actually written. --list-packets cannot read a symmetric
  # blob without the passphrase, so the real proof is the round trip: decrypt the copy in
  # a scratch home that is deleted a moment later, and ask gpg what it holds. A custody
  # copy that cannot be opened, or that opens into the wrong key, is worse than none - it
  # is the reason nobody makes a second one.
  grep -aq 'PGP SECRET KEY' "$secret" \
    && abort "the custody copy carries a plaintext secret key packet"
  local vhome="$tmp/verify"; mkdir -m 700 "$vhome"
  gpg "${GNUPG[@]}" --passphrase-file "$APT_KEY_PASSPHRASE_FILE" --decrypt "$secret" \
    | gpg --homedir "$vhome" --batch --import >/dev/null 2>&1 \
    || abort "the custody copy does not decrypt with the passphrase on file"
  local got_secret
  got_secret="$(gpg --homedir "$vhome" --batch --list-secret-keys --with-colons 2>/dev/null \
    | awk -F: '$1 == "sec" { print $5 }')"
  local got_subkeys
  got_subkeys="$(gpg --homedir "$vhome" --batch --list-secret-keys --with-colons 2>/dev/null \
    | grep -c '^ssb:' || true)"
  rm -rf "$vhome"
  [[ $got_secret == "$keyid" ]] \
    || abort "the custody copy opens as ${got_secret:-nothing}, not as $keyid"
  [[ $got_subkeys -ge 1 ]] \
    || abort "the custody copy holds the primary but no signing subkey, so it cannot sign"
  gpg --list-packets "$rev" 2>&1 | grep -q 'signature packet' \
    || abort "the revocation copy is not a parseable OpenPGP signature"
  # Armored base64 does not contain the key id as text, so the copy is read back as a
  # keyring and asked what it holds. A public file that names another key would make the
  # restore check below compare the wrong two things.
  local pubfp
  # --show-keys reads an armored key file directly. --keyring cannot: it wants a binary
  # keyring, and handed the armor it reports "invalid packet (ctb=2d)" - 0x2d is the first
  # "-" of the armor line - which reads like a corrupt key rather than a wrong flag.
  pubfp="$(gpg --batch --show-keys --with-colons "$pub" | awk -F: '$1 == "fpr" { print $10; exit }')"
  [[ $pubfp == "$primary" ]] || abort "the public copy names ${pubfp:-nothing}, not $primary"

  {
    echo "Mori OS archive signing key, custody copy"
    echo
    echo "  primary   $primary"
    echo "  subkey    $subkey"
    echo "  made      $(date -u +%Y-%m-%dT%H:%M:%SZ) on $(hostname)"
    local epoch; epoch="$(expiry_epoch)"
    echo "  expires   $epoch = $(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ)"
    echo
    echo "mori-archive-keyring-secret-$keyid.gpg  the whole secret key, AES-256 encrypted"
    echo "mori-archive-keyring-revocation-*.txt   revokes this key; whoever holds it can"
    echo "                                        stop every Mori system from updating"
    echo "mori-archive-keyring-public-*.asc       the half every installed system already has"
    echo
    echo "To bring this key to another machine - a reinstalled laptop, a replacement, a"
    echo "host that publishes while this one is away - check out mori-packaging, put the"
    echo "passphrase in a file of its own, and run:"
    echo
    echo "  install -d -m 700 ~/.mori-keys/gnupg"
    echo "  GNUPGHOME=~/.mori-keys/gnupg \\"
    echo "  APT_KEY_PASSPHRASE_FILE=~/.config/mori/apt-key-passphrase \\"
    echo "    bash debian/ci/apt-key.sh --restore mori-archive-keyring-secret-$keyid.gpg"
    echo
    echo "That command compares the key it imports against the keyring this repository"
    echo "ships, so a wrong or damaged copy is refused rather than quietly trusted."
  } > "$note"

  local f
  for f in "$secret" "$rev" "$pub" "$note"; do
    [[ -s $f ]] || abort "the custody copy is incomplete: $(basename "$f") is empty"
    mv -f "$f" "$dest/$(basename "$f")"
    chmod 600 "$dest/$(basename "$f")"
  done
  rmdir "$tmp" || abort "the temporary custody directory did not empty"
  trap - RETURN

  echo "==> custody copy written to $dest"
  ( cd "$dest" && sha256sum "mori-archive-keyring-secret-$keyid.gpg" \
      "mori-archive-keyring-revocation-$primary.txt" "mori-archive-keyring-public-$keyid.asc" \
      CUSTODY.txt )
  echo
  echo "    The passphrase is not in that directory and not in the file. Without it the"
  echo "    encrypted copy is a brick, so record it where the two copies are not - on"
  echo "    paper, in a password manager. docs/APT-KEY-CUSTODY.md section 4 wants two"
  echo "    physical copies stored apart; this makes one directory, not two."
}

restore() {
  local src=${1:-}
  [[ -n $src && -f $src ]] || { echo "usage: --restore FILE, the encrypted custody copy" >&2; exit 1; }
  [[ -z ${APT_KEY_PASSPHRASE_FILE:-} ]] || assert_passphrase_file "$APT_KEY_PASSPHRASE_FILE"
  if have_key; then
    echo "GNUPGHOME=$GNUPGHOME already holds a secret key. --restore will not replace it:" >&2
    echo "two archive keys in one home means a publish signs with whichever one gpg picks." >&2
    echo "Point GNUPGHOME at a new 0700 directory to keep the two apart." >&2
    exit 1
  fi
  ensure_agent_config

  # Open the wrapper in a scratch file and identify the key before importing it. The
  # obvious order - import, then compare with the committed keyring - is wrong: a
  # mismatched custody copy would already have written its secret half into
  # private-keys-v1.d, so the "wrong key" refusal would be the thing that leaks it.
  local tmp; tmp="$(mktemp -d -t mori-restore.XXXXXX)" || exit 1
  chmod 700 "$tmp"
  trap 'rm -rf "$tmp"' RETURN
  local plain="$tmp/key"
  gpg_secret --decrypt "$src" >"$plain" || {
    echo "Nothing was imported. Either this is not a custody copy, or the passphrase in" >&2
    echo "APT_KEY_PASSPHRASE_FILE is not the one it was wrapped with." >&2; exit 1; }
  [[ -s $plain ]] || { echo "the custody copy opened but contained no key data" >&2; exit 1; }

  local have got
  got="$(gpg --batch --show-keys --with-colons "$plain" | awk -F: '$1 == "fpr" { print $10; exit }')"
  [[ -n $got ]] || { echo "the custody copy holds no OpenPGP key - is $src the right file?" >&2; exit 1; }

  # The committed keyring is binary, so --keyring reads it (it refuses armored files).
  if [[ -s $out_gpg ]]; then
    have="$(gpg --no-default-keyring --keyring "$out_gpg" --batch --list-keys --with-colons \
      | awk -F: '$1 == "fpr" && p { print $10; exit } $1 == "pub" { p = 1 }')"
    if [[ -n $have && $have != "$got" ]]; then
      echo "FAIL: this custody copy is $got, but the keyring this repository ships" >&2
      echo "      is $have. Publishing from a home holding the other key produces an archive" >&2
      echo "      no installed system accepts. Nothing was imported into $GNUPGHOME." >&2
      exit 1
    fi
  fi

  gpg --batch --yes --import "$plain" || { echo "the key would not import" >&2; exit 1; }
  rm -f "$plain"

  local probe_pass=""
  [[ -z ${APT_KEY_PASSPHRASE_FILE:-} ]] || probe_pass="$(head -1 "$APT_KEY_PASSPHRASE_FILE")"
  sign_probe "$probe_pass" "$(subkey_fingerprint)" || {
    echo "The signing subkey imported but will not unlock. A restore that cannot sign is" >&2
    echo "not a restore: a publish from here would fail at the signature step, which is" >&2
    echo "after the point where an archive looks ready." >&2; exit 1; }

  local primary
  primary="$(primary_fingerprint)" || { echo "nothing importable in $src" >&2; exit 1; }
  echo "==> imported $primary into $GNUPGHOME"
  print_status
  if [[ -n ${have:-} ]]; then
    ok_or_note "it is the key this repository ships ($have)"
  else
    ok_or_note "no committed keyring at $out_gpg to check the restored key against"
  fi
  trap - RETURN
  rm -rf "$tmp"
}

# Re-keys the lock, not the key. The fingerprint, the certifications and every installed
# system's trust stay exactly as they were, so this is what to run when the passphrase
# itself has been exposed - pasted into a chat, written in a log, typed where somebody
# watched - and the key has not.
#
# gpg --passwd under --command-fd reads one selection line and then the three hidden
# prompts (old, new, repeat) and applies the result to the primary and its secret subkeys
# together. Sending the menu lines for the subkeys as well, which is what an interactive
# session would type, desynchronises the stream: the surplus lines land in the passphrase
# prompts and the rotation half-happens. gpg exits 0 doing that, so the status lines are
# checked and both keys are probed afterwards, because a guard that reports success on a
# key nobody can unlock is worse than no guard.
set_passphrase() {
  have_key || { echo "no secret key in $GNUPGHOME to re-lock" >&2; exit 1; }
  [[ -n ${APT_KEY_NEW_PASSPHRASE_FILE:-} ]] || {
    echo "APT_KEY_NEW_PASSPHRASE_FILE is not set. Point it at a 0600 file holding the new" >&2
    echo "passphrase; --set-passphrase never takes a passphrase as an argument." >&2; exit 1; }
  assert_passphrase_file "$APT_KEY_NEW_PASSPHRASE_FILE"
  [[ -z ${APT_KEY_PASSPHRASE_FILE:-} ]] || assert_passphrase_file "$APT_KEY_PASSPHRASE_FILE"
  local primary status
  primary="$(primary_fingerprint)" || { echo "no primary key fingerprint" >&2; exit 1; }
  ensure_agent_config
  # Which passphrase the key answers to now is asked of the key, not read from an
  # environment variable: the archive key arrived unprotected, and offering gpg a
  # passphrase it does not need makes --passwd report Bad passphrase while leaving the
  # key exactly as unlocked as it was.
  local subkey_now old new
  subkey_now="$(subkey_fingerprint)"
  new="$(head -1 "$APT_KEY_NEW_PASSPHRASE_FILE")"
  if sign_probe '' "$subkey_now"; then
    old=""
  elif [[ -n ${APT_KEY_PASSPHRASE_FILE:-} ]] \
       && sign_probe "$(head -1 "$APT_KEY_PASSPHRASE_FILE")" "$subkey_now"; then
    old="$(head -1 "$APT_KEY_PASSPHRASE_FILE")"
  else
    echo "The key is locked and APT_KEY_PASSPHRASE_FILE does not open it, so there is no" >&2
    echo "way to re-lock it. Find the passphrase it answers to first." >&2; exit 1
  fi
  [[ -n $old ]] && ok_or_note "the key currently unlocks with the passphrase on file" \
    || ok_or_note "the key currently has no passphrase at all"
  # Three lines, in this order: the current passphrase, the new one, the new one again.
  # --passwd under --command-fd offers no key-selection menu, so a leading "1" is read as
  # the current passphrase and the real one falls off the end - which is how a rotation
  # ends up setting the passphrase to empty and reporting success.
  status="$(printf '%s\n%s\n%s\n' "$old" "$new" "$new" \
    | gpg --batch --command-fd 0 --status-fd 1 --pinentry-mode loopback --passwd "$primary" 2>&1)"
  grep -q 'SUCCESS keyedit.passwd' <<<"$status" || {
    echo "gpg did not change the passphrase:" >&2; sed 's/^/    /' <<<"$status" >&2
    echo "    Nothing was published. An empty APT_KEY_PASSPHRASE_FILE means the key is" >&2
    echo "    believed to be unprotected; if that is wrong, supply the current one." >&2
    exit 1
  }
  # The agent may still be holding the old passphrase for these keygrips, which would
  # make the probes below pass for the wrong reason.
  gpgconf --kill gpg-agent 2>/dev/null || true
  local subkey failed=0
  subkey="$(subkey_fingerprint)"
  if sign_probe "$new" "$primary"; then ok_or_note "the primary unlocks with the new passphrase"; else
    echo "FAIL: the primary does not unlock with the new passphrase" >&2; failed=1; fi
  if sign_probe "$new" "$subkey"; then ok_or_note "the signing subkey unlocks with the new passphrase"; else
    echo "FAIL: the signing subkey does not unlock with the new passphrase" >&2; failed=1; fi
  # Only meaningful when there was an old passphrase to burn; an unprotected key has no
  # wrong answer to check, and the two probes above are the whole test.
  if [[ -n $old ]]; then
    if sign_probe "$old" "$subkey"; then
      echo "FAIL: the OLD passphrase still unlocks the subkey, so it was not re-locked" >&2; failed=1
    else
      ok_or_note "the old passphrase no longer unlocks anything"
    fi
  fi
  gpgconf --kill gpg-agent 2>/dev/null || true
  (( failed == 0 )) || {
    echo "The rotation is not confirmed. Treat both passphrases as live and re-run." >&2; exit 1; }
  echo "==> the archive key is re-locked. Make a fresh --backup: the old custody copy is"
  echo "    still wrapped in the passphrase this one replaces."
  print_status
}

# A signature over a throwaway string, made in a scratch directory and deleted. The
# point is not the signature, it is that gpg accepted the unlock without asking.
sign_probe() {
  local pass=$1 who=$2 probe rc pf
  [[ -n $who ]] || return 1
  probe="$(mktemp -d)"; chmod 700 "$probe"
  printf 'probe\n' > "$probe/msg"
  # A file inside the scratch directory rather than --passphrase on the command line:
  # argv is world-readable through ps, which is the reason gpg_secret exists.
  pf="$probe/pass"; printf '%s' "$pass" > "$pf"; chmod 600 "$pf"
  gpg "${GNUPG[@]}" --passphrase-file "$pf" \
      --local-user "$who" --sign -o "$probe/out" "$probe/msg" 2>/dev/null
  rc=$?
  rm -rf "$probe"
  return $rc
}

subkey_fingerprint() {
  gpg --batch --list-keys --with-colons 2>/dev/null \
    | awk -F: '$1 == "sub" { want = 1 } $1 == "fpr" && want { print $10; exit }'
}

expiry_epoch() {
  gpg --batch --list-keys --with-colons 2>/dev/null | awk -F: '$1 == "pub" { print $7; exit }'
}

ok_or_note() { echo "    $*"; }


rotate() {
  echo "Rotation is a two-person operation with a published deadline. Read"
  echo "docs/APT-KEY-CUSTODY.md section 5 before running anything, then:"
  echo "  1. export the old public key and its revocation certificate to the custody record"
  echo "  2. generate into a fresh GNUPGHOME with --generate"
  echo "  3. --export-public, commit mori-archive-keyring, and publish it BEFORE the old key expires"
  echo "  4. revoke the old key only once every supported image can verify the new one"
  echo "This script refuses to do that in one step on purpose." >&2
  exit 1
}

case "${1:---status}" in
  --status) print_status ;;
  # Generation does not publish. The key becomes Mori's key only when its
  # fingerprint and revocation certificate are written into the custody record, which
  # is a step somebody has to take on purpose.
  --generate) generate
    echo
    echo "Next: record the fingerprint and the revocation certificate in"
    echo "docs/APT-KEY-CUSTODY.md, run --export-public to fill in the keyring, and"
    echo "run --backup DIRECTORY so the key outlives this machine." ;;
  --export-public) have_key || { echo "no secret key here to export from" >&2; exit 1; }
                   export_public ;;
  --backup) backup "${2:-}" ;;
  --restore) restore "${2:-}" ;;
  --set-passphrase) set_passphrase ;;
  --rotate) rotate ;;
  --export-secret|--export-sec)
    echo "No. The secret half of the archive key is never written where it can be read:" >&2
    echo "not to a file, a repository, a build log or a workflow artifact. What moves is" >&2
    echo "an encrypted copy, made by --backup, carried by hand, per" >&2
    echo "docs/APT-KEY-CUSTODY.md." >&2
    exit 1 ;;
  *) echo "unknown option $1; see the header of this script" >&2; exit 1 ;;
esac
