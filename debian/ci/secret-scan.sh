#!/usr/bin/env bash
# Fails the build if a secret OpenPGP key, or any other private credential, is in
# the tree.
#
# docs/APT-KEY-CUSTODY.md says the archive signing key's secret half never goes into a
# repository. That sentence is only worth as much as the thing that enforces it, and
# this repository is where the key's public half lives, in the same checkout a person
# would export a secret key into by reflex. So the rule is checked on every push.
#
# What it looks for:
#
#   secret key armour      the armour line GnuPG writes for an exported secret key:
#                          "BEGIN PGP" followed by "PRIVATE KEY BLOCK". The pattern
#                          below carries a bracket so this file cannot match itself,
#                          because excluding the scanner from its own scan would be a
#                          hole somebody could hide a key behind;
#   a keyring that holds a secret key
#                          every key file in the tree (--keyring-style .gpg, .kbx and
#                          .asc) is opened with gpg --list-packets, because that is
#                          the one way to tell a secret keyring from a public one
#                          without guessing at bytes. The repository ships a public
#                          keyring, so this is the check that says so;
#   long-form tokens       a GitHub token shape, since these workflows are driven by
#                          them and one pasted into a test fixture stays secret only
#                          until the repository is made public.
#
# It does not look for public keys: those belong here. Neither does it pretend to find
# an obfuscated key. The point is to catch the accident, cheaply, before it is pushed.
#
# From the mori-packaging root:
#
#   debian/ci/secret-scan.sh
set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"

# The sentinel below is deliberately inert: it is a shape a GitHub token has, and it is
# not a credential. It exists so this script can be shown to fire. Step 4 plants it,
# step 5 removes it, and if either fails the script fails rather than reporting a
# clean tree, because a scanner that quietly stopped matching is worse than none.
sentinel='ghp_MoriSecretScanSelfTest0123456789abcdef'

fail=0
say() { printf '%s\n' "$*"; }

say "== secret-scan: private key armour =="
# --binary-files=text so an armour block pasted inside a binary file is still read.
if matches="$(grep -rIn --binary-files=text \
    -e 'BEGIN PGP PRI[V]ATE KEY BLOCK' -e 'BEGIN OPENPGP PRI[V]ATE KEY BLOCK' \
    --exclude-dir=.git . 2>/dev/null)"; then
  say "  FAIL  secret key armour found:"
  printf '        %s\n' "$matches"
  fail=1
else
  say "  ok    no secret key armour in the tree"
fi

say "== secret-scan: key files in the tree =="
# debian/mori-archive-keyring/keyring/ is meant to hold a public keyring. This opens
# every key-shaped file it can find and asks gpg what is inside, so the difference
# between the file that belongs here and the file that must never be here is read
# rather than assumed.
keyfiles=()
while IFS= read -r -d '' file; do keyfiles+=("$file"); done < <(
  find . -path ./.git -prune -o -type f \
    \( -name '*.gpg' -o -name '*.kbx' -o -name '*.asc' -o -name '*.key' -o -name '*.rev' \) -print0)
if (( ${#keyfiles[@]} == 0 )); then
  say "  FAIL  no key file was found to inspect, so this check inspected nothing"
  fail=1
fi
leaked=0
for file in "${keyfiles[@]}"; do
  if packets="$(gpg --list-packets "$file" 2>/dev/null)"; then
    if grep -qE 'secret (sub )?key packet' <<<"$packets"; then
      say "  FAIL  $file is a SECRET key ring"
      leaked=1
      fail=1
    fi
  else
    # Not a key file at all (a .asc signature, a text note). Said, not skipped.
    say "        $file is not an OpenPGP key; not inspected as one"
  fi
done
if (( ${#keyfiles[@]} > 0 && leaked == 0 )); then
  say "  ok    ${#keyfiles[@]} key-shaped file(s) read; none holds a secret key"
fi

say "== secret-scan: token-shaped strings =="
if matches="$(grep -rInI -E 'ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}' \
    --exclude-dir=.git --exclude=secret-scan.sh . 2>/dev/null)"; then
  say "  FAIL  a token-shaped string is in the tree:"
  printf '        %s\n' "$matches"
  fail=1
else
  say "  ok    no token-shaped strings"
fi

say "== secret-scan: does this script actually fire? =="
# A scanner that silently stopped matching would report a clean tree forever, which is
# the worst possible failure for a check like this one. So a known-bad string is
# planted, the scan must catch it, and the plant must then be removed and re-scanned.
plant="$root/.secret-scan-selftest.txt"
printf '%s\n' "$sentinel" > "$plant"
planted_hits="$(grep -rIlI -E 'ghp_[A-Za-z0-9]{20,}' --exclude-dir=.git "$root" || true)"
if grep -q 'secret-scan-selftest' <<<"$planted_hits"; then
  say "  ok    a planted token was found"
else
  say "  FAIL  a planted token was NOT found: this scan does not work"
  fail=1
fi
rm -f "$plant"
after_hits="$(grep -rIlI -E 'ghp_[A-Za-z0-9]{20,}' --exclude-dir=.git "$root" || true)"
if grep -q 'secret-scan-selftest' <<<"$after_hits"; then
  say "  FAIL  the planted file survived its removal"
  fail=1
else
  say "  ok    the plant is gone, so the result above describes the real tree"
fi

say
if (( fail )); then
  say "secret-scan: failed. Nothing that looks like a private key may be committed."
  say "If a public key is being misread here, say so in the commit message and extend"
  say "this script deliberately rather than passing --no-verify."
  exit 1
fi
say "secret-scan: the tree holds no secret key material."
