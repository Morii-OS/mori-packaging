#!/usr/bin/env bash
# Proves the custody record is true, and that the kill switch actually kills.
#
#   debian/ci/key-custody-check.sh
#
# Two questions, both answered by running them rather than by reading a document:
#
#   Is the key Mori says it holds the key an installed system holds, and the key the
#   archive is signed with? The fingerprint is written down in five places - this
#   repository's custody note, the committed keyring, the built mori-archive-keyring
#   package, the public key served next to the archive, and the signature on the served
#   InRelease. Agreement between them is what makes a replaced keyring detectable, so the
#   check reads all five and compares, along with the hash recorded for each file.
#
#   Does revocation work? Not in theory: measured on gnupg 2.2.27, `gpgv` exits 0 and prints
#   "Good signature" for an archive signed by a revoked key, so a client that reads the exit
#   code keeps installing from a key Mori retired. This script applies the recorded revocation
#   certificate to a scratch copy of the shipped keyring and then asks the two clients that
#   matter - real apt and real mori-update, both against the live published archive - whether
#   they refuse. It never touches the production keyring: the certificate is imported into a
#   temporary keyring in a temporary directory, and the script ends by asserting the
#   production home still reports the key as live.
#
# It needs the signing host: the GnuPG home named by GNUPGHOME, the revocation certificate it
# wrote, and egress to the archive. It is the counterpart of debian/ci/test-publish.sh in being
# a gate nobody can run from a clone, and it is what lets docs/APT-KEY-CUSTODY.md section 6 say
# "revoke immediately" instead of "hope somebody notices".
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
custody="$tree/docs/APT-KEY-CUSTODY.md"
keyring_dir="$tree/debian/mori-archive-keyring/keyring"
# The `|| true` is load-bearing: without it a no-match `ls` fails the assignment under `set -e`
# and the script dies at status 2, never reaching the guard that names the file it wanted.
keyring_deb="${MORI_KEYRING_DEB:-$(ls -1v "$tree"/debian/mori-archive-keyring_*_all.deb 2>/dev/null | tail -1 || true)}"
updater="${MORI_UPDATE_SCRIPT:-$tree/debian/mori-update/usr/sbin/mori-update}"
: "${GNUPGHOME:?GNUPGHOME says where the archive key is kept. See docs/APT-KEY-CUSTODY.md}"
[[ -d $GNUPGHOME ]] || { echo "GNUPGHOME=$GNUPGHOME is not a directory" >&2; exit 1; }
[[ -f $custody ]] || { echo "no custody record at $custody" >&2; exit 1; }
[[ -f $keyring_deb ]] || { echo "no built keyring package at ${keyring_deb:-<none found>}; build mori-archive-keyring or set MORI_KEYRING_DEB" >&2; exit 1; }
[[ -s $updater ]] || { echo "no updater to ask: $updater" >&2; exit 1; }

passed=0
failed=0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mori-custody.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }
note() { say "        $*"; }
# says <pattern> <text>. grep -E, because the patterns here are alternations, and the text
# is an argument rather than stdin so that an empty value is an empty value and not a hang.
says() { grep -Eq -- "$1" <<<"${2:-}"; }

# --- the record -------------------------------------------------------------
# Section 1 of the custody note is the thing an incident depends on, so it is read here
# rather than trusted. A record that names a key nobody holds is worse than no record.
record_primary="$(sed -n 's/^    primary  *\([0-9A-F]\{40\}\).*/\1/p' "$custody" | head -1)"
record_subkey="$(sed -n 's/^    subkey   *\([0-9A-F]\{40\}\).*/\1/p' "$custody" | head -1)"
record_keyid="$(sed -n 's/^    primary  *[0-9A-F]\{40\} *(key id \([0-9A-F]\{16\}\)).*/\1/p' "$custody" | head -1)"
record_expires="$(sed -n 's/^    expires  *\([0-9]\{10\}\) .*/\1/p' "$custody" | head -1)"
record_asc_sha="$(sed -n 's/.*mori-os-archive-keyring.asc  *sha256 \([0-9a-f]\{64\}\).*/\1/p' "$custody" | head -1)"
record_gpg_sha="$(sed -n 's/.*mori-os-archive-keyring.gpg  *sha256 \([0-9a-f]\{64\}\).*/\1/p' "$custody" | head -1)"
record_rev="$(sed -n 's#^ *revoked by \(/[^ ]*\.rev\).*#\1#p' "$custody" | head -1)"
record_rev_sha="$(sed -n 's/^ *sha256 \([0-9a-f]\{64\}\) *$/\1/p' "$custody" | tail -1)"

say "-- the record in docs/APT-KEY-CUSTODY.md --"
if [[ ${#record_primary} == 40 ]]; then ok "it names a primary fingerprint"; else
  bad "no 40-hex primary fingerprint could be read from section 1"; fi
if [[ ${#record_subkey} == 40 ]]; then ok "it names a signing subkey fingerprint"; else
  bad "no 40-hex subkey fingerprint could be read from section 1"; fi
if [[ ${#record_keyid} == 16 ]]; then ok "it names the short key id an installed system displays"; else
  bad "the recorded key id is '${record_keyid:-nothing}'"; fi
if [[ ${#record_expires} == 10 ]]; then ok "it records an expiry date"; else
  bad "no expiry epoch was recorded, so nobody can tell whether the key is still live"; fi
if [[ -n $record_asc_sha && -n $record_gpg_sha ]]; then ok "it records the hash of both shipped keyring files"; else
  bad "the keyring file hashes are missing from section 1"; fi
if [[ -n $record_rev ]]; then ok "it records where the revocation certificate is"; else
  bad "section 1 does not say where the revocation certificate is kept"; fi

# --- the committed keyring --------------------------------------------------
say "-- the keyring this repository ships --"
asc="$keyring_dir/mori-os-archive-keyring.asc"
gpg_file="$keyring_dir/mori-os-archive-keyring.gpg"
if [[ -s $asc && -s $gpg_file ]]; then ok "both keyring files are present"; else
  bad "a keyring file is missing or empty: asc=$asc binary=$gpg_file"; exit 1; fi

# Reads a key file into its own home so that the listing is about that file and nothing
# gpg happens to have cached. Returns the colon listing on stdout.
list_keys() { # list_keys <home> <keyring-file>
  local home=$1 ring=$2
  mkdir -m 700 -p "$home"
  gpg --homedir "$home" --batch --quiet --import "$ring" >/dev/null 2>&1 || true
  gpg --homedir "$home" --batch --list-keys --with-colons 2>/dev/null || true
}
# gpg puts each fingerprint on its own record after the key it belongs to, so position is
# the only thing that separates the primary's from a subkey's.
read_fprs() {
  awk -F: '
    $1 == "pub" { want = 1; print "state " substr($2, 1, 1) " expires " $7 }
    $1 == "sub" { want = 2 }
    $1 == "fpr" && want == 1 { print "primary " $10; want = 0 }
    $1 == "fpr" && want == 2 { print "subkey " $10; want = 0 }'
}
home_committed="$scratch/home-committed"
committed="$(list_keys "$home_committed" "$gpg_file" | read_fprs)"
committed_primary="$(awk '$1 == "primary" { print $2; exit }' <<<"$committed")"
committed_subkey="$(awk '$1 == "subkey" { print $2; exit }' <<<"$committed")"
committed_count="$(gpg --homedir "$home_committed" --batch --list-keys --with-colons 2>/dev/null \
  | grep -c '^pub:' || true)"

if [[ $committed_count == 1 ]]; then ok "the shipped keyring holds exactly one key"; else
  bad "the shipped keyring holds $committed_count keys, so a publish cannot say which one signed"; fi
if [[ $committed_primary == "$record_primary" ]]; then ok "its primary is the recorded one ($committed_primary)"; else
  bad "its primary is ${committed_primary:-nothing}, the record says $record_primary"; fi
if [[ $committed_subkey == "$record_subkey" ]]; then ok "its signing subkey is the recorded one (${committed_subkey: -16})"; else
  bad "its subkey is ${committed_subkey:-nothing}, the record says $record_subkey"; fi
if [[ "$(awk '$1 == "state" { print $2; exit }' <<<"$committed")" != "r" ]]; then ok "the shipped key is not revoked"; else
  bad "the keyring in this repository is REVOKED, so nothing Mori publishes can be trusted by it"; fi

got_asc_sha="$(sha256sum "$asc" | cut -d' ' -f1)"
got_gpg_sha="$(sha256sum "$gpg_file" | cut -d' ' -f1)"
if [[ $got_asc_sha == "$record_asc_sha" ]]; then ok "the armored keyring hashes to the recorded value"; else
  bad "the armored keyring is $got_asc_sha, recorded $record_asc_sha"; fi
if [[ $got_gpg_sha == "$record_gpg_sha" ]]; then ok "the binary keyring hashes to the recorded value"; else
  bad "the binary keyring is $got_gpg_sha, recorded $record_gpg_sha"; fi
# The two files have to be the same key. An image built from the binary one and a host
# configured from the armored one would otherwise disagree with no symptom anyone could see.
armored="$(list_keys "$scratch/home-armored" "$asc" | read_fprs)"
if [[ "$(awk '$1 == "primary" { print $2; exit }' <<<"$armored")" == "$committed_primary" ]]; then
  ok "the armored and binary keyrings name the same key"
else
  bad "the armored keyring names $(awk '$1 == "primary" { print $2; exit }' <<<"$armored"), the binary one $committed_primary"
fi

# --- the built package ------------------------------------------------------
say "-- what an installed system receives --"
dpkg-deb -x "$keyring_deb" "$scratch/deb"
deb_keyring="$scratch/deb/usr/share/keyrings/mori-os-archive-keyring.gpg"
names="$scratch/deb/usr/share/mori/archive"
if [[ -s $deb_keyring ]]; then ok "the package installs a keyring"; else bad "the package ships no keyring file"; fi
if [[ "$(sha256sum "$deb_keyring" | cut -d' ' -f1)" == "$got_gpg_sha" ]]; then
  ok "the installed keyring is byte-identical to the committed one"
else
  bad "the installed keyring differs from the one in this repository"
fi
check_name() { # check_name <file> <expected> <label>
  local got
  got="$(tr -d '[:space:]' < "$names/$1" 2>/dev/null || echo missing)"
  if [[ $got == "$2" ]]; then ok "$3 names the recorded key ($got)"; else
    bad "$3 is '$got', expected $2"; fi
}
check_name fingerprint "$record_primary" "fingerprint"
check_name subkey-fingerprint "$record_subkey" "subkey-fingerprint"
check_name keyid "$record_keyid" "keyid"
check_name subkey-id "${record_subkey: -16}" "subkey-id"
deb_expires="$(tr -d '[:space:]' < "$names/expires" 2>/dev/null || echo missing)"
if [[ $deb_expires == "$record_expires" ]]; then ok "the package records the expiry the note gives ($deb_expires)"; else
  bad "the package says the key expires $deb_expires, the note says $record_expires"; fi
if [[ $record_expires =~ ^[0-9]+$ ]] && (( record_expires > $(date +%s) )); then
  ok "and that expiry is still in the future ($(date -u -d "@$record_expires" +%Y-%m-%dT%H:%M:%SZ))"
else
  bad "the recorded expiry has passed, so every client refuses an archive signed with it now"
fi

# --- the live archive -------------------------------------------------------
say "-- the archive as served --"
installed_source="$scratch/deb/etc/apt/sources.list.d/mori-os.sources"
url="$(sed -n 's/^URIs:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$installed_source" | head -1)"
suite="$(sed -n 's/^Suites:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$installed_source" | head -1)"
if [[ -n $url && -n $suite ]]; then ok "the installed source names a URI and a suite"; else
  bad "the installed source names no URI or suite"; url="${url:-}"; suite="${suite:-}"; fi
live_home="$scratch/home-live"
if curl -fsSL "$url/dists/$suite/InRelease" -o "$scratch/InRelease" 2>/dev/null; then
  list_keys "$live_home" "$gpg_file" >/dev/null
  live_status="$(gpg --homedir "$live_home" --batch --status-fd 1 --verify "$scratch/InRelease" 2>/dev/null \
    | awk '/^\[GNUPG:\] (VALIDSIG|REVKEYSIG|EXPKEYSIG|ERRSIG|NOPUBKEY)/ { print $2; exit }')"
  live_valid="$(gpg --homedir "$live_home" --batch --status-fd 1 --verify "$scratch/InRelease" 2>/dev/null \
    | awk '/^\[GNUPG:\] VALIDSIG/ { print; exit }')"
  if [[ $live_status == VALIDSIG ]]; then ok "the served InRelease verifies as current against that keyring"; else
    bad "verifying the served InRelease reported ${live_status:-no status}"; fi
  # VALIDSIG on the wire is "[GNUPG:] VALIDSIG <subkey fpr> <date> … <primary fpr>", so with
  # the marker counted, field 3 is the key that signed and the last field is its primary.
  # Getting these the other way round would make a subkey rotation look like a replaced
  # keyring, which is the opposite of what this is for.
  if [[ "$(awk '{ print $NF }' <<<"$live_valid")" == "$record_primary" ]]; then
    ok "the signature's primary key is the recorded one"
  else
    bad "the live archive was signed under primary $(awk '{ print $NF }' <<<"$live_valid"), record says $record_primary"
  fi
  if [[ "$(awk '{ print $3 }' <<<"$live_valid")" == "$record_subkey" ]]; then
    ok "and the subkey that signed it is the recorded subkey"
  else
    bad "the live archive is signed by subkey $(awk '{ print $3 }' <<<"$live_valid"), record says $record_subkey"
  fi
  if curl -fsSL "$url/mori.asc" -o "$scratch/served.asc" 2>/dev/null; then
    served_primary="$(awk '$1 == "primary" { print $2; exit }' \
      <(list_keys "$scratch/home-served" "$scratch/served.asc" | read_fprs))"
    if [[ $served_primary == "$record_primary" ]]; then ok "the public key served next to the archive is the recorded key"; else
      bad "$url/mori.asc serves ${served_primary:-nothing}, which is not Mori's recorded key"; fi
  else
    bad "$url/mori.asc is not fetchable, so a new system has no out-of-band way to be told the key"
  fi
else
  bad "could not fetch $url/dists/$suite/InRelease: the archive this key authenticates is not there"
fi

# --- the revocation ceremony ------------------------------------------------
say "-- revocation, run rather than described --"
if [[ ! -s ${record_rev:-/nonexistent} ]]; then
  bad "the certificate recorded in section 1 is not at $record_rev"
else
  rev_sha="$(sha256sum "$record_rev" | cut -d' ' -f1)"
  if [[ $rev_sha == "$record_rev_sha" ]]; then ok "the certificate on disk hashes to the recorded value"; else
    bad "the certificate on disk is $rev_sha; section 1 records $record_rev_sha"; fi
  # GnuPG writes a colon in front of the armor header "to avoid an accidental use of this
  # file", and says so in the prose above it. Importing the file as written fails with
  # "no valid OpenPGP data found", which in the middle of an incident reads like a lost
  # certificate. The strip is part of the procedure, so it is exercised here.
  sed -n '/-----BEGIN PGP PUBLIC KEY BLOCK-----/,/-----END PGP PUBLIC KEY BLOCK-----/p' \
    "$record_rev" | sed '1s/^://' > "$scratch/rev.asc"
  if gpg --batch --list-packets "$scratch/rev.asc" > "$scratch/packets" 2>&1; then
    ok "with the protective colon removed it parses as OpenPGP"
  else
    bad "the certificate does not parse even after the colon is stripped: $(tail -2 "$scratch/packets" | tr '\n' ' ')"; fi
  if says 'sigclass 0x20' "$(cat "$scratch/packets")"; then
    ok "and it is a key revocation (signature class 0x20), not another kind of certification"
  else
    bad "the certificate is not a class 0x20 key revocation"; fi
  issuer="$(sed -n 's/.*issuer fpr v4 \([0-9A-F]\{40\}\).*/\1/p' "$scratch/packets" | head -1)"
  if [[ $issuer == "$record_primary" ]]; then ok "it is signed by the primary key it revokes ($issuer)"; else
    bad "it names issuer ${issuer:-nothing}, not the recorded primary $record_primary"; fi

  revoked_home="$scratch/home-revoked"
  mkdir -m 700 -p "$revoked_home"
  gpg --homedir "$revoked_home" --batch --quiet --import "$gpg_file" >/dev/null 2>&1
  if gpg --homedir "$revoked_home" --batch --yes --import "$scratch/rev.asc" > "$scratch/import.log" 2>&1; then
    ok "importing it into a scratch copy of the shipped keyring succeeds"
  else
    bad "the certificate could not be imported: $(tail -2 "$scratch/import.log" | tr '\n' ' ')"; fi
  revoked_state="$(gpg --homedir "$revoked_home" --batch --list-keys --with-colons 2>/dev/null \
    | awk -F: '$1 == "pub" { print substr($2, 1, 1); exit }')"
  if [[ $revoked_state == r ]]; then ok "and the key is then marked revoked (state r)"; else
    bad "after import the key reads state '${revoked_state:-none}', not revoked"; fi
  gpg --homedir "$revoked_home" --batch --yes --export > "$scratch/revoked.gpg"
  note "revoked fixture keyring: $(wc -c < "$scratch/revoked.gpg") bytes; nothing was published and nothing was imported into $GNUPGHOME"

  # The control that justifies the updater's status parsing. If a future gnupg refuses here,
  # this fails and says so, which is worth knowing rather than quietly relying on.
  if gpgv --keyring "$scratch/revoked.gpg" "$scratch/InRelease" > "$scratch/gpgv.log" 2>&1; then
    ok "gpgv's exit code still says good on the revoked key, which is why neither client below trusts it"
  else
    note "$(tail -2 "$scratch/gpgv.log" | tr '\n' ' ')"
    bad "gpgv now refuses a revoked key by itself; docs/APT-KEY-CUSTODY.md section 6 says it does not and should be updated"
  fi

  # The same verification read as machine output, which is the only channel on which gpgv says
  # the key was revoked at all: its prose says "Good signature" and its exit code is 0. A claim
  # about revocation has to be anchored here rather than in a client's rewording of it.
  if gpgv --keyring "$scratch/revoked.gpg" --status-fd 1 "$scratch/InRelease" \
       > "$scratch/gpgv-status.log" 2>&1; then
    if says '\[GNUPG:\] REVKEYSIG' "$(cat "$scratch/gpgv-status.log")"; then
      ok "gpgv's status stream carries REVKEYSIG, the line a client has to read"
    else
      bad "gpgv accepted the revoked key without saying so on its status fd: $(tr '\n' ' ' <"$scratch/gpgv-status.log" | head -c 220)"
    fi
  else
    note "$(tail -1 "$scratch/gpgv-status.log" | tr '\n' ' ')"
    bad "the status-fd run exited non-zero, which the exit-code check above says gpgv does not do"
  fi

  aptdir="$scratch/apt"
  mkdir -p "$aptdir/etc/apt/sources.list.d" "$aptdir/var/lib/apt/lists/partial" \
           "$aptdir/var/cache/apt/archives/partial" "$aptdir/var/lib/dpkg"
  : > "$aptdir/var/lib/dpkg/status"
  # apt resolves Signed-By against the real filesystem, so the fixture paths are absolute
  # and the source file is rewritten per run rather than mounted.
  apt_run() { # apt_run <keyring> ; output on stdout, apt's exit status as the status
    sed "s|^Signed-By:.*|Signed-By: $1|" "$installed_source" \
      > "$aptdir/etc/apt/sources.list.d/mori-os.sources"
    apt-get -o Dir::Etc::main="$aptdir/etc/apt/sources.list" \
            -o Dir::Etc::parts="$aptdir/etc/apt/apt.conf.d" \
            -o Dir::Etc::sourceparts="$aptdir/etc/apt/sources.list.d" \
            -o Dir::State::lists="$aptdir/var/lib/apt/lists" \
            -o Dir::State::status="$aptdir/var/lib/dpkg/status" \
            -o Dir::Cache::archives="$aptdir/var/cache/apt/archives" \
            -o APT::Get::List-Cleanup=0 update 2>&1
  }
  if apt_revoked="$(apt_run "$scratch/revoked.gpg")"; then
    bad "apt accepted an archive signed by a revoked key"
  else
    # Which wording to expect depends on which verifier apt 2.x/3.x chose. With gpgv the status
    # token leaks through as REVKEYSIG; apt 3.0 on trixie calls /usr/bin/sqv instead and says
    # "Signing key on <fp> is bad: Invalid key: \"certificate is revoked\"". Both name the
    # revocation, and the pairing with the run below - same apt, same tree, shipped keyring,
    # accepted - is what makes the refusal attributable to the revocation rather than to the
    # network. Asserting one literal string would fail on a machine whose apt is merely newer.
    if says 'REVKEYSIG|[Rr]evok' "$apt_revoked"; then
      ok "real apt refuses the live archive when the key is revoked: $(grep -m1 -Ei 'REVKEYSIG|revok' <<<"$apt_revoked" | sed 's/^ *//' | head -c 150)"
    else
      bad "apt refused, but not for the revocation: $(tail -3 <<<"$apt_revoked" | tr '\n' ' ')"
    fi
  fi
  if apt_pristine="$(apt_run "$deb_keyring")"; then
    ok "the same apt run accepts the archive again with the shipped keyring"
  else
    bad "apt refuses the live archive even with the shipped keyring: $(tail -3 <<<"$apt_pristine" | tr '\n' ' ')"
  fi

  uroot="$scratch/ustate"; mkdir -p "$uroot"
  run_updater() { # run_updater <keyring> <sources file>
    "$updater" --set "sources=$2" --set "keyring=$1" \
      --set "fingerprint_file=$names/fingerprint" \
      --set "subkey_fingerprint_file=$names/subkey-fingerprint" \
      --set "keyid_file=$names/keyid" \
      --set "subkey_id_file=$names/subkey-id" \
      --set "expires_file=$names/expires" \
      --set "state_dir=$uroot" --set "history=$uroot/history.jsonl" \
      --set "status_file=$uroot/status.json" --set "retain_dir=$uroot/retain" \
      --set "lock=$scratch/mori-update.lock" check 2>&1
  }
  revoked_sources="$aptdir/etc/apt/sources.list.d/mori-os.sources"
  sed "s|^Signed-By:.*|Signed-By: $scratch/revoked.gpg|" "$installed_source" > "$revoked_sources"
  if uout="$(run_updater "$scratch/revoked.gpg" "$revoked_sources")"; then
    bad "mori-update accepted an archive signed by a revoked key: $(tail -3 <<<"$uout" | tr '\n' ' ')"
  else
    if says 'REVOKED' "$uout"; then
      ok "mori-update refuses the live archive with the revoked keyring, and says why"
    else
      bad "mori-update refused, but not because of the revocation: $(tail -3 <<<"$uout" | tr '\n' ' ')"
    fi
  fi
  pristine_sources="$aptdir/etc/apt/sources.list.d/pristine.sources"
  sed "s|^Signed-By:.*|Signed-By: $deb_keyring|" "$installed_source" > "$pristine_sources"
  if good="$(run_updater "$deb_keyring" "$pristine_sources")"; then
    ok "and it accepts the same archive once the shipped keyring is back in place"
  else
    bad "mori-update refuses the live archive with the shipped keyring too: $(tail -3 <<<"$good" | tr '\n' ' ')"
  fi
fi

# --- nothing here changed anything ------------------------------------------
say "-- the production key is untouched --"
prod_state="$(gpg --batch --list-keys --with-colons 2>/dev/null \
  | awk -F: '$1 == "pub" { print substr($2, 1, 1); exit }')"
# 'u' (ultimately trusted) is what a home that *generated* the key reports. A home that
# restored it from a custody copy reports '-': ownertrust lives in that home's trustdb, not in
# the key file, so it does not travel with an import, and a restore has no business claiming
# it. The state this script could cause is the interesting one, so the assertion is about not
# being revoked - the same shape as the shipped-keyring check above, rather than two different
# rules for one fact.
if [[ -z $prod_state ]]; then
  bad "GNUPGHOME lists no public key at all, so this host could not have signed anything"
elif [[ $prod_state == r ]]; then
  bad "the key in GNUPGHOME reads state 'r' - the revocation test above reached the production home"
elif [[ $prod_state == [ei] ]]; then
  bad "the key in GNUPGHOME reads state '$prod_state' (expired or disabled); no client will believe a signature from it"
else
  ok "GNUPGHOME still reports the key as live (state $prod_state)"; fi
if [[ "$(sha256sum "$gpg_file" | cut -d' ' -f1)" == "$record_gpg_sha" ]]; then
  ok "the committed keyring files are unchanged by this run"
else
  bad "the committed keyring changed while this script ran"
fi
if [[ -d $GNUPGHOME/private-keys-v1.d ]]; then
  ok "the secret halves are still only in $GNUPGHOME, and nothing here exported them"
else
  bad "no secret keys in $GNUPGHOME: this host cannot sign the archive it publishes"
fi

say
say "key custody check: $passed passed, $failed failed"
say "  record  $record_primary / $record_subkey"
say "  archive ${url:-unknown} suite ${suite:-unknown}"
[[ $failed == 0 ]] || exit 1
