#!/usr/bin/env bash
# The container half of the Index step in the repository job of
# .github/workflows/build.yml: it runs as root inside debian:trixie with the
# workspace at /work, where the downloaded packages, the packages taken from the
# last publish and the output repository are already laid out by the step.
#
# SIGNING_KEY is the ASCII-armoured secret half of the archive key. INPUTS is the
# argument list the step assembled for publish.sh.
#
# Two things are asserted here that were not before, and both are about the failure
# mode where nobody notices:
#
#   The key in the secret has to be the key in mori-archive-keyring. A different one
#   publishes an archive no installed system will accept, and the only symptom is a
#   silent updater on every machine.
#
#   An unsigned archive is not published as if it were signed. Without a key this job
#   used to write indexes and carry on; mori-update refuses them, so the pipeline was
#   producing something its own client cannot use. ALLOW_UNSIGNED=1 says out loud that
#   this archive is a scratch one, and nothing else.
set -Eeuo pipefail

apt-get update
apt-get install -y --no-install-recommends \
  apt-utils \
  devscripts \
  gnupg \
  xz-utils

: "${INPUTS:?INPUTS is not set}"
signhome="$(mktemp -d)"
chmod 700 "$signhome"
keyring_dir=/work/packaging/debian/mori-archive-keyring/keyring

# The public half that ships in the package. One file, one key: the same assumption
# debian/ci/apt-key.sh makes about the signing home.
mapfile -t shipped < <(find "$keyring_dir" -maxdepth 1 -name '*.gpg' | sort)
if (( ${#shipped[@]} != 1 )); then
  echo "Error: $keyring_dir should hold exactly one keyring, found ${#shipped[@]}." >&2
  exit 1
fi
want="$(gpg --homedir "$signhome" --no-default-keyring --keyring "${shipped[0]}" \
  --list-keys --with-colons | awk -F: '$1 == "pub" { print $5; exit }')"
[[ -n $want ]] || { echo "Error: ${shipped[0]} lists no key" >&2; exit 1; }
echo "==> mori-archive-keyring ships key $want"

if [[ -n "${SIGNING_KEY:-}" ]]; then
  gpg --homedir "$signhome" --batch --import <<<"$SIGNING_KEY"
  got="$(gpg --homedir "$signhome" --batch --list-secret-keys --with-colons \
    | awk -F: '$1 == "sec" { print $5; exit }')"
  if [[ -z $got ]]; then
    echo "Error: APT_SIGNING_KEY holds no secret key." >&2
    exit 1
  fi
  if [[ $got != "$want" ]]; then
    echo "Error: APT_SIGNING_KEY is key $got; mori-archive-keyring ships $want." >&2
    echo "       Publishing with it would produce an archive no installed system" >&2
    echo "       verifies. Rotate per docs/APT-KEY-CUSTODY.md section 5." >&2
    exit 1
  fi
  echo "==> the signing secret matches the shipped keyring"
  GNUPGHOME="$signhome" packaging/debian/publish.sh --sign $INPUTS
elif [[ "${ALLOW_UNSIGNED:-}" == 1 ]]; then
  echo "WARNING: ALLOW_UNSIGNED=1, so this archive is published without a signature." >&2
  echo "WARNING: mori-update will refuse it. This is for a scratch archive only." >&2
  packaging/debian/publish.sh $INPUTS
else
  echo "Error: no APT_SIGNING_KEY, and an unsigned archive is not something a Mori" >&2
  echo "       system can install from, so it is not published." >&2
  echo "       Set the secret (docs/APT-KEY-CUSTODY.md), or pass ALLOW_UNSIGNED=1 to" >&2
  echo "       say on purpose that this run is a scratch archive." >&2
  exit 1
fi

# The result is read back rather than trusted. If the suite has no InRelease, or an
# InRelease without a signature block, the step fails before the artifact is uploaded.
suite_dir="repo/dists/${SUITE:?SUITE is not set}"
if [[ -f "$suite_dir/InRelease" ]]; then
  grep -q '^-----BEGIN PGP SIGNATURE-----' "$suite_dir/InRelease" \
    || { echo "Error: $suite_dir/InRelease is not signed" >&2; exit 1; }
  # Read into a variable first: piping gpg straight into head closes the pipe while
  # gpg is still writing, and under pipefail that reads as a failed signature.
  # The verification status is the check itself - a run that only looked for armour
  # lines would still pass on a signature made by some other key.
  if ! verify_output="$(gpg --homedir "$signhome" --no-default-keyring \
    --keyring "${shipped[0]}" --batch --verify "$suite_dir/InRelease" 2>&1)"; then
    echo "Error: $suite_dir/InRelease does not verify against the shipped keyring" >&2
    sed 's/^/     /' <<<"$verify_output" >&2
    exit 1
  fi
  signer="$(grep -oE 'using [A-Za-z]+ key [0-9A-F]+' <<<"$verify_output" | sed -n '1p' | awk '{print $NF}' || true)"
  echo "==> $suite_dir/InRelease verifies against the shipped keyring (signer ${signer:-unnamed})"
elif [[ "${ALLOW_UNSIGNED:-}" == 1 ]]; then
  echo "==> $suite_dir has no InRelease, as expected for an unsigned scratch archive"
else
  echo "Error: $suite_dir/InRelease is missing" >&2
  exit 1
fi
