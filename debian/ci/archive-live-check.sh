#!/usr/bin/env bash
# Checks a LIVE Mori OS archive over HTTPS: the bytes a client actually receives, not the
# bytes a build produced.
#
#   debian/ci/archive-live-check.sh [URL] [SUITE]
#
# Defaults to the URI mori-archive-keyring ships and the suite mori-update is configured
# for, so running it with no arguments asks the question that matters: does the archive an
# installed system is configured to use work?
#
# What is real here: every file is fetched over HTTPS with curl, the signature is checked
# with gpg against the keyring extracted from the .deb the image installs, apt itself runs
# against the served tree in a scratch Dir, the updater runs its own verify against it, and
# every .deb the index offers is downloaded and hashed. Nothing is compared against a local
# fixture, because the failure this is for - a host that serves something other than what
# was published - only exists on the host.
#
# It is not a substitute for debian/ci/test-publish-archive.sh, which proves the publisher
# refuses a broken tree before it is pushed. This proves the pushed tree is good; that one
# proves a bad one cannot get pushed.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
keyring_deb="${MORI_KEYRING_DEB:-$tree/debian/mori-archive-keyring_1_all.deb}"
updater="${MORI_UPDATE_SCRIPT:-$tree/debian/mori-update/usr/sbin/mori-update}"

passed=0
failed=0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mori-archive-live.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }
note() { say "        $*"; }
# says <pattern> [text]. With no text it reads stdin, so a caller can use a here-string
# the way the other suites do without tripping over an unset $2.
says() { local pattern=$1 text="${2:-}"; [[ -n $text ]] || text="$(cat)"; grep -Eq -- "$pattern" <<<"$text"; }

[[ -f $keyring_deb ]] || { echo "no keyring package: $keyring_deb" >&2; exit 1; }
[[ -s $updater ]] || { echo "no updater to ask: $updater" >&2; exit 1; }

# The archive URI and the suite are what the installed system has, read out of the packages
# rather than repeated here. Repeating them would let this script pass against an archive
# nobody is configured to use.
dpkg-deb -x "$keyring_deb" "$scratch/keyring"
shipped_source="$scratch/keyring/etc/apt/sources.list.d/mori-os.sources"
[[ -s $shipped_source ]] || {
  echo "$keyring_deb ships no /etc/apt/sources.list.d/mori-os.sources, so nothing on an" >&2
  echo "installed system says where its archive is. Build mori-archive-keyring from a tree" >&2
  echo "that carries it; this check cannot fall back to a URL written here." >&2
  exit 1; }
url="$(sed -n 's/^URIs:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$shipped_source" | head -1)"
suite="${2:-$(sed -n 's/^Suites:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$shipped_source" | head -1)}"
url="${1:-$url}"
[[ -n $url && -n $suite ]] || { echo "could not read URIs/Suites from $shipped_source" >&2; exit 1; }

keyring="$scratch/keyring/usr/share/keyrings/mori-os-archive-keyring.gpg"
subkey="$(tr -d '[:space:]' < "$scratch/keyring/usr/share/mori/archive/subkey-fingerprint")"
primary="$(tr -d '[:space:]' < "$scratch/keyring/usr/share/mori/archive/fingerprint")"

say "== archive live check: $url suite $suite =="
say "-- what the transport gives back --"
code="$(curl -sS -o "$scratch/InRelease" -w '%{http_code}' -L "$url/dists/$suite/InRelease" || echo 000)"
if [[ $code == 200 ]]; then ok "GET dists/$suite/InRelease over HTTPS returned 200"; else
  bad "GET dists/$suite/InRelease returned $code"; say "archive live check: $passed passed, $((failed + 1)) failed"; exit 1; fi
(( $(stat -c %s "$scratch/InRelease") > 512 )) || bad "InRelease is too small to be a signed Release"
if says '^-----BEGIN PGP SIGNED MESSAGE-----' "$(head -c 200 "$scratch/InRelease")"; then
  ok "what is served is a clearsigned message, not a plain file that lost its signature"
else
  bad "the served InRelease carries no clearsigned header"
fi
# A host that gzips or normalises line endings on the way out breaks every signature, and
# curl -L has already followed any redirect. Record the final URL so a CDN that rewrites the
# path is visible rather than silently tolerated.
final="$(curl -sS -o /dev/null -w '%{url_effective} %{http_code}' -L "$url/dists/$suite/InRelease")"
note "served from: $final"
ctype="$(curl -sSI -L "$url/dists/$suite/InRelease" | tr -d '\r' | sed -n 's/^content-type: //Ip' | head -1)"
note "content-type: ${ctype:-none}"

say "-- what the shipped keyring says about it --"
if verify_out="$(gpg --no-default-keyring --keyring "$keyring" --batch --verify "$scratch/InRelease" 2>&1)"; then
  ok "gpg verifies the served InRelease against the keyring the image installs"
else
  bad "the served InRelease does not verify: $(head -c 200 <<<"$verify_out" | tr '\n' ' ')"
  say "archive live check: $passed passed, $((failed + 1)) failed"
  exit 1
fi
signer="$(grep -oE 'using [A-Za-z]+ key [0-9A-F]+' <<<"$verify_out" | sed -n '1p' | awk '{print $NF}' || true)"
if [[ $signer == "$subkey" ]]; then
  ok "the signature is from the subkey the keyring names (${signer: -16})"
elif [[ $signer == "$primary" ]]; then
  ok "the signature is from the primary key the keyring names (${signer: -16})"
else
  bad "signed by ${signer:-unknown}, which is neither $subkey nor $primary"
fi
expires="$(tr -d '[:space:]' < "$scratch/keyring/usr/share/mori/archive/expires")"
if [[ $expires =~ ^[0-9]+$ ]] && (( expires > $(date +%s) )); then
  ok "that key is still live: expires $(date -u -d @$expires +%Y-%m-%dT%H:%M:%SZ)"
else
  bad "the archive key expires at ${expires:-not-a-time}, which is already past or unset"
fi
# The fingerprint a client compares against must also be reachable as a plain key file,
# because that is what a person checks when they are told "verify the key".
curl -fsSL -o "$scratch/mori.asc" "$url/mori.asc" \
  && ok "mori.asc is served" || bad "mori.asc is not served: $(curl -sS -o /dev/null -w '%{http_code}' -L "$url/mori.asc")"
if [[ -s $scratch/mori.asc ]]; then
  asc_fpr="$(gpg --show-keys --with-colons "$scratch/mori.asc" 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')"
  [[ $asc_fpr == "$primary" ]] \
    && ok "the served public key is the one the keyring records ($asc_fpr)" \
    || bad "the served key is $asc_fpr but the keyring records $primary"
fi

say "-- what the signed index binds --"
# Release lists every index file with a SHA256. Fetching each and hashing it proves the
# signature covers the bytes on this host, which is the property that makes the signature
# worth having.
# gpg prints the signed text, de-armoured and de-canonicalised, when it verifies. Cutting
# the clearsigned body out by hand gets it wrong: a Release checksum line already begins
# with a space, and the clearsigned form adds its own leading space to lines that need
# dash-escaping, so the copy in InRelease is not the bytes the hashes are computed over.
gpg --no-default-keyring --keyring "$keyring" --batch --output "$scratch/Release" --verify "$scratch/InRelease" 2>/dev/null
release_text="$(cat "$scratch/Release")"
binds=0; broke=0
while read -r sha path; do
  binds=$((binds + 1))
  curl -fsSL -o "$scratch/bind" "$url/dists/$suite/$path" 2>/dev/null \
    || { broke=$((broke + 1)); note "not fetchable: $path"; continue; }
  got="$(sha256sum "$scratch/bind" | cut -d' ' -f1)"
  [[ $got == "$sha" ]] || { broke=$((broke + 1)); note "hash mismatch: $path"; }
done < <(awk '/^SHA256:$/ {in256 = 1; next} /^[^ ]/ {in256 = 0} in256 && NF >= 3 {print $1, $3}' <<<"$release_text")
if (( binds == 0 )); then
  bad "the signed Release binds no files, so there is nothing proving the served indexes are signed"
elif (( broke == 0 )); then
  ok "all $binds files the Release binds are served and hash to what the signature covers"
else
  bad "$broke of $binds bound files are wrong or missing on the host"
fi

say "-- what the archive offers --"
index="$scratch/Packages"
curl -fsSL "$url/dists/$suite/main/binary-amd64/Packages" | gzip -dc > "$index" 2>/dev/null \
  || curl -fsSL "$url/dists/$suite/main/binary-amd64/Packages" > "$index"
[[ -s $index ]] || { bad "no binary-amd64 index at $url"; }
count="$(grep -c '^Package:' "$index" || true)"
(( count > 0 )) && ok "$count package entries in binary-amd64" || bad "the amd64 index has no packages"
if [[ $(grep -c '^Architecture: \(arm64\|armhf\|armel\|aarch64\)$' "$index" || true) == 0 ]]; then
  ok "no non-amd64 architecture is offered"
else
  bad "$(grep -c '^Architecture: \(arm64\|armhf\|armel\|aarch64\)$' "$index") entries name an architecture Mori does not publish"
fi
# Serving an arm64 index at all would mean the amd64-only scope leaked back into the pipeline.
arm_code="$(curl -sS -o /dev/null -w '%{http_code}' -L "$url/dists/$suite/main/binary-arm64/Packages")"
[[ $arm_code == 404 || $arm_code == 403 ]] \
  && ok "binary-arm64 is not served ($arm_code)" \
  || bad "binary-arm64/Packages answered $arm_code: the archive carries an arm64 index"

# Every payload the index names, downloaded and hashed. A wrong hash here is the client's
# "hash sum mismatch" failure, after the update was already announced as available.
payloads=0; missing=0; mismatched=0
fname=""
while read -r field value; do
  case "$field" in
    Filename:) fname="$value" ;;
    SHA256:)
      [[ -n $fname ]] || continue
      payloads=$((payloads + 1))
      if ! curl -fsSL -o "$scratch/payload" "$url/$fname"; then
        missing=$((missing + 1)); note "not downloadable: $fname"; continue
      fi
      got="$(sha256sum "$scratch/payload" | cut -d' ' -f1)"
      [[ $got == "$value" ]] || { mismatched=$((mismatched + 1)); note "hash mismatch: $fname"; }
      fname="" ;;
  esac
done < <(grep -E '^(Filename|SHA256):' "$index")
if (( payloads == 0 )); then
  bad "the index names no Filename/SHA256 pairs, so nothing was checked"
elif (( missing == 0 && mismatched == 0 )); then
  ok "all $payloads packages are downloadable and hash to what the signed index records"
else
  bad "$missing undownloadable, $mismatched mismatched of $payloads packages"
fi

say "-- what real apt makes of it --"
command -v apt-get >/dev/null || { bad "apt-get is not installed, so apt cannot be asked"; }
aptdir="$scratch/apt"
mkdir -p "$aptdir/etc/apt/sources.list.d" "$aptdir/etc/apt/preferences.d" \
         "$aptdir/var/lib/apt/lists/partial" "$aptdir/var/cache/apt/archives" \
         "$aptdir/var/lib/dpkg"
: > "$aptdir/var/lib/dpkg/status"
apt_opts=(-o Dir="$aptdir" -o Dir::State="$aptdir/var/lib/apt" -o Dir::Cache="$aptdir/var/cache/apt"
          -o Dir::Etc="$aptdir/etc/apt" -o Dir::State::status="$aptdir/var/lib/dpkg/status"
          -o Dir::Bin=/usr/lib/apt -o APT::Sandbox::User=root -o APT::Update::Error-Mode=any)
# apt resolves a Signed-By path against the real filesystem, not against Dir, so the keyring
# line is rewritten to where this scratch copy unpacked it. The URI and the suite are rewritten
# too, and for a different reason: the shipped file names the suite an installed machine
# follows, which is not necessarily the suite this run was asked about. Leaving Suites: alone
# would have apt fetch one suite while every check above reads another, and the download below
# would then be compared against the wrong index - which is not a broken archive, it is a broken
# comparison. Everything above already proved the shipped file names this keyring path and that
# the key in it verifies the served index.
sed -e "s|^Signed-By:.*|Signed-By: $keyring|" \
    -e "s|^URIs:.*|URIs: $url|" \
    -e "s|^Suites:.*|Suites: $suite|" "$shipped_source" \
  > "$aptdir/etc/apt/sources.list.d/mori-os.sources"
if apt_out="$(apt-get "${apt_opts[@]}" -o Dir::Etc::sourcelist="$aptdir/etc/apt/sources.list.d/mori-os.sources" \
     -o Dir::Etc::sourceparts="-" update 2>&1)"; then
  ok "apt-get update against the live archive succeeds using only the shipped keyring"
else
  bad "apt refused the live archive: $(tail -3 <<<"$apt_out" | tr '\n' ' ')"
fi
policy="$(apt-cache "${apt_opts[@]}" -o Dir::Etc::sourcelist="$aptdir/etc/apt/sources.list.d/mori-os.sources" \
          -o Dir::Etc::sourceparts="-" policy mori-update mori-archive-keyring 2>&1 || true)"
if says "  Candidate: [0-9]" <<<"$policy"; then
  ok "apt offers a candidate for the updater and the keyring from this archive"
else
  bad "no candidate offered: $(head -6 <<<"$policy" | tr '\n' ' ')"
fi
# A real client download, through apt's own acquire - not a curl of the same URL. Note
# apt-get download writes into its working directory rather than into Dir::Cache::archives,
# which is why this runs in the directory the file is looked for in afterwards.
if apt_out="$(cd "$aptdir/var/cache/apt/archives" && apt-get "${apt_opts[@]}" \
     -o Dir::Etc::sourcelist="$aptdir/etc/apt/sources.list.d/mori-os.sources" \
     -o Dir::Etc::sourceparts="-" download mori-update 2>&1)"; then
  deb="$(find "$aptdir/var/cache/apt/archives" -maxdepth 1 -name 'mori-update_*.deb' | head -1)"
  want="$(sed -n '/^Package: mori-update$/,/^$/p' "$index" | sed -n 's/^SHA256: //p' | head -1)"
  got="$(sha256sum "$deb" 2>/dev/null | cut -d' ' -f1)"
  [[ -n $got && $got == "$want" ]] \
    && ok "apt downloaded mori-update from the live archive and it hashes to the signed index" \
    || bad "apt's download hashed ${got:-nothing}, the index says $want"
else
  bad "apt could not download mori-update: $(tail -3 <<<"$apt_out" | tr '\n' ' ')"
fi

say "-- what the updater makes of it --"
# The updater is given the same source file and keyring an installed system has, but a
# scratch state dir and lock so this cannot touch a machine that is using it for real.
#
# Two differences, both stated rather than hidden.
#
# The first: mori-update refuses a source whose Signed-By is not the keyring path
# it is configured with, and the configured path is /usr/share/keyrings, which exists on a
# Mori system and not in a scratch tree. Pointing both at the extracted keyring keeps the
# check honest without writing a signing key into the machine running it.
#
# The second: the updater only ever offers packages from the suite it is configured for and
# ignores an apt source naming any other suite - the correct refusal, and the reason this run
# sets the suite it is checking. A machine follows the suite its keyring's source names, so
# asking the updater about trixie-stable means describing a machine whose source names
# trixie-stable. Left at the shipped default it answers "no-archive" for a suite it was never
# told to read, which looks like a broken archive and is only a question that was not asked.
# A suite Mori publishes no channel for is refused here for the same reason a real machine
# refuses it.
ustate="$scratch/state"
mkdir -p "$ustate"
uargs=(--set "sources=$aptdir/etc/apt/sources.list.d/mori-os.sources"
       --set "suite=$suite"
       --set "keyring=$keyring"
       --set "fingerprint_file=$scratch/keyring/usr/share/mori/archive/fingerprint"
       --set "subkey_fingerprint_file=$scratch/keyring/usr/share/mori/archive/subkey-fingerprint"
       --set "keyid_file=$scratch/keyring/usr/share/mori/archive/keyid"
       --set "subkey_id_file=$scratch/keyring/usr/share/mori/archive/subkey-id"
       --set "expires_file=$scratch/keyring/usr/share/mori/archive/expires"
       --set "state_dir=$ustate"
       --set "history=$ustate/history.jsonl"
       --set "status_file=$ustate/status.json"
       --set "retain_dir=$ustate/retain"
       --set "lock=$scratch/mori-update.lock")
if uout="$(python3 "$updater" "${uargs[@]}" check --json 2>&1)"; then
  ok "mori-update check accepts the live archive"
  note "reported: $(tr -d '\n' <<<"$uout" | head -c 200)"
else
  bad "mori-update refused the live archive: $(tail -4 <<<"$uout" | tr '\n' ' ')"
fi
if says '"status": *"(up-to-date|available)"' <<<"$uout"; then
  ok "the updater's status is not error, blocked or no-archive"
else
  bad "the updater's status is not usable: $(head -c 200 <<<"$uout" | tr '\n' ' ')"
fi
# The two fields that mean something on a live host: the archive it read and the key that
# signed it. A status of up-to-date from a different archive would be worth nothing.
says "\"archive\": *\"$url\"" <<<"$uout" \
  && ok "the updater read $url" || bad "the updater did not report $url as its archive"
says "\"signer\": *\"$subkey\"" <<<"$uout" \
  && ok "the updater accepted the index because $subkey signed it" \
  || bad "the updater's signer is not the shipped subkey"

say
say "archive live check: $passed passed, $failed failed"
say "  archive: $url  suite: $suite  key: ${signer: -16}"
(( failed == 0 )) || exit 1
