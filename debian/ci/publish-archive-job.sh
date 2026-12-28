#!/usr/bin/env bash
# What the Publish job of .github/workflows/build.yml runs, so that the decision to replace
# a public archive lives in a script that can be read and tested rather than in YAML.
#
# Required environment:
#   SUITE                the suite to publish, e.g. trixie-nightly
#   ARCHIVE_REMOTE       git URL of the repository holding the archive branch
#   ARCHIVE_BRANCH       the branch, force-replaced with one orphan commit
#   ARCHIVE_PREFIX       path inside that branch the archive is served under
#   APT_SIGNING_KEY      ASCII-armoured secret half of the archive key
#   ARCHIVE_PUSH_TOKEN   a token allowed to write ARCHIVE_BRANCH of ARCHIVE_REMOTE. A
#                      fine-grained repository token scoped to that one repository with
#                      contents:write is enough, and is what should be used: a classic PAT
#                      with repo:admin can delete the repository it publishes from.
#   REPO_DIR             optional, the downloaded tree (default: repo)
#   MORI_KEYRING_DEB     optional, located in the pool when unset
#   MORI_UPDATE_DEB      optional, located in the pool when unset
#
# Optional:
#   SKIP_LIVE_CHECK      set to 1 to stop after the push (a runner with no egress)
#
# The order is deliberate: the key is proven to be the shipped one before anything is
# checked, the publisher's own test suite runs against the tree that is about to be pushed,
# and the live check runs after, against the host. A publish that cannot be verified over
# HTTPS has not happened.
set -Eeuo pipefail

: "${SUITE:?SUITE is not set}"
: "${ARCHIVE_REMOTE:?ARCHIVE_REMOTE is not set}"
: "${ARCHIVE_BRANCH:?ARCHIVE_BRANCH is not set}"
: "${ARCHIVE_PREFIX:?ARCHIVE_PREFIX is not set}"
: "${APT_SIGNING_KEY:?APT_SIGNING_KEY is not set}"
: "${ARCHIVE_PUSH_TOKEN:?ARCHIVE_PUSH_TOKEN is not set}"

packaging="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
repo="${REPO_DIR:-repo}"
[[ -d $repo ]] || { echo "no repository tree at $repo; download the mori-debian-13 artifact first" >&2; exit 1; }
[[ -s $repo/dists/$SUITE/InRelease ]] || {
  echo "$repo/dists/$SUITE/InRelease is absent or empty." >&2
  echo "An unsigned archive is not publishable: mori-update and apt both refuse it, so" >&2
  echo "publishing one would break every installed system's updates silently." >&2
  exit 1; }

signhome="$(mktemp -d)"; chmod 700 "$signhome"
cleanup() { rm -rf "$signhome" "$cred"; }
cred="$(mktemp)"; chmod 600 "$cred"
trap cleanup EXIT

gpg --homedir "$signhome" --batch --import <<<"$APT_SIGNING_KEY"
secret="$(gpg --homedir "$signhome" --batch --list-secret-keys --with-colons | awk -F: '$1 == "sec" { print $5; exit }')"
[[ -n $secret ]] || { echo "APT_SIGNING_KEY holds no secret key" >&2; exit 1; }

# The same assertion debian/ci/index-repository.sh makes at index time, made again here:
# publishing with a key that is not the one in mori-archive-keyring produces an archive no
# installed system accepts, and the only symptom is an updater that refuses to move.
mapfile -t shipped < <(find "$packaging/debian/mori-archive-keyring/keyring" -maxdepth 1 -name '*.gpg' | sort)
(( ${#shipped[@]} == 1 )) || { echo "expected one keyring in the packaging tree, found ${#shipped[@]}" >&2; exit 1; }
want="$(gpg --homedir "$signhome" --no-default-keyring --keyring "${shipped[0]}" \
  --list-keys --with-colons | awk -F: '$1 == "pub" { print $5; exit }')"
if [[ $secret != "$want" ]]; then
  echo "APT_SIGNING_KEY is key $secret; mori-archive-keyring ships $want." >&2
  echo "Rotate per docs/APT-KEY-CUSTODY.md section 5 rather than publishing one with the other." >&2
  exit 1
fi
echo "==> $SUITE will be published signed by $secret, the key the image ships"

# The publisher's test suite, run against the packages actually in this tree.
find_deb() { find "$repo/pool/$SUITE" -name "$1*_all.deb" | head -1; }
export MORI_KEYRING_DEB="${MORI_KEYRING_DEB:-$(find_deb mori-archive-keyring)}"
export MORI_UPDATE_DEB="${MORI_UPDATE_DEB:-$(find_deb mori-update)}"
[[ -f $MORI_KEYRING_DEB && -f $MORI_UPDATE_DEB ]] || {
  echo "the downloaded tree holds neither mori-archive-keyring nor mori-update:" >&2
  echo "  keyring=${MORI_KEYRING_DEB:-none} updater=${MORI_UPDATE_DEB:-none}" >&2
  echo "Publishing an archive that cannot update itself is not a publish." >&2
  exit 1; }
GNUPGHOME="$signhome" bash "$packaging/debian/ci/test-publish-archive.sh"

# A credential helper, not a token in the URL: a URL with an embedded token ends up in git
# output, in runner logs and in the reflog of whoever debugs the next failed push.
cat > "$cred" <<'EOF'
#!/usr/bin/env bash
# git runs a credential helper with "get" and reads key=value lines back. The token is never
# an argument to git, never in a remote URL, and never printed by this script.
[[ "${1:-}" == get ]] || exit 0
printf 'username=x-access-token\n'
printf 'password=%s\n' "$ARCHIVE_PUSH_TOKEN"
EOF
chmod 700 "$cred"
export ARCHIVE_PUSH_TOKEN
export MORI_ARCHIVE_CRED_HELPER="$cred"
export GNUPGHOME="$signhome"

# The URI this publish writes to has to be the URI mori-archive-keyring ships, because that
# is the only one an installed system will ever ask about. If they differ, the tree is being
# published somewhere nobody looks - which is exactly what a green job would hide.
packaged_url="$(dpkg-deb --fsys-tarfile "$MORI_KEYRING_DEB" \
  | tar -xO ./etc/apt/sources.list.d/mori-os.sources 2>/dev/null \
  | sed -n 's/^URIs:[[:space:]]*\([^[:space:]]*\).*/\1/p' | head -1)"
# tail -1: the publisher reports what it verified on stdout before the URL, and the URL is
# the last line by contract (debian/ci/test-publish-archive.sh depends on it).
published_url="$(bash "$packaging/debian/publish-archive.sh" --print-url-only \
  "$ARCHIVE_REMOTE" "$SUITE" "$repo" | tail -1)"
if [[ -n $packaged_url && $packaged_url != "$published_url" ]]; then
  echo "publishing to $published_url but installed systems read $packaged_url." >&2
  echo "One of the two is wrong; fix it rather than publishing to a location nobody" >&2
  echo "queries, which looks identical to success from inside the job." >&2
  exit 1
fi

bash "$packaging/debian/publish-archive.sh" "$ARCHIVE_REMOTE" "$SUITE" "$repo"

if [[ "${SKIP_LIVE_CHECK:-}" != 1 ]]; then
  # raw.githubusercontent.com serves a branch by name through a CDN that holds a ref for a
  # few minutes. Retry rather than reporting a publish that did happen as one that did not.
  for attempt in 1 2 3 4 5 6; do
    if bash "$packaging/debian/ci/archive-live-check.sh"; then
      echo "==> the live archive verifies over HTTPS"
      exit 0
    fi
    echo "attempt $attempt: the live check did not pass yet" >&2
    sleep 20
  done
  echo "The archive was pushed but the live check never passed. Treat this publish as" >&2
  echo "unconfirmed: docs/ARCHIVE-HOSTING.md section 5 says how to check it by hand." >&2
  exit 1
fi
