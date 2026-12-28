#!/usr/bin/env bash
# The ceremony that makes and handles Mori OS's APT archive signing key.
#
# The archive is only worth signing if the secret half is not sitting where the
# archive is. This script is the whole interface to that key: it can create it,
# print what it made, and export the public half, and it refuses to write anything
# else. The point of putting the operations in one script rather than in prose is
# that the refusal is executable — see the --export-secret handler.
#
#   debian/ci/apt-key.sh --status
#   debian/ci/apt-key.sh --generate                    # only if there is no key yet
#   debian/ci/apt-key.sh --export-public               # -> the keyring package
#   debian/ci/apt-key.sh --rotate                      # a new key, the old one revoked
#
# GNUPGHOME says where the key lives. docs/APT-KEY-CUSTODY.md is the procedure that
# goes with it: who holds it, on what, and what to do when it leaks.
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
# One year. An expiring key is a key that fails loudly rather than quietly: a
# system that cannot verify an index because the key ran out is a visible problem
# that ends in a new mori-archive-keyring, while a key that never expires and is
# lost once is trusted by strangers forever.
expire_days=365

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
  gpg --batch --yes --pinentry-mode loopback --passphrase '' --quick-generate-key \
    --default-new-key-algo ed25519 \
    "$uid_name ($uid_comment) <$uid_email>" ed25519 cert "$expire_days"
  local primary
  primary="$(primary_fingerprint)"
  # A separate signing subkey: the primary key stays offline and only certifies, so
  # the key that is exposed to the publish job every day is not the one whose loss
  # would mean re-trusting every system.
  gpg --batch --yes --pinentry-mode loopback --passphrase '' --quick-add-key \
    "$primary" ed25519 sign "$expire_days"
  echo "==> generated the archive key. Record the revocation certificate in"
  echo "    docs/APT-KEY-CUSTODY.md and store it off this machine:"
  ls -1 "$GNUPGHOME"/openpgp-revocs.d/*.rev 2>/dev/null || echo "    (none found)"
  print_status
}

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
    echo "docs/APT-KEY-CUSTODY.md, then run --export-public to fill in the keyring." ;;
  --export-public) have_key || { echo "no secret key here to export from" >&2; exit 1; }
                   export_public ;;
  --rotate) rotate ;;
  --export-secret|--export-sec)
    echo "No. The secret half of the archive key is never exported to a file, a" >&2
    echo "repository, a build log or a workflow artifact. If it has to move, it moves" >&2
    echo "on media, by hand, per docs/APT-KEY-CUSTODY.md." >&2
    exit 1 ;;
  *) echo "unknown option $1; see the header of this script" >&2; exit 1 ;;
esac
