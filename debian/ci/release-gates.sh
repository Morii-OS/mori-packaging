#!/usr/bin/env bash
# One command that answers "is this release safe to publish", and says what it did not ask.
#
#   debian/ci/release-gates.sh            # what a clone can prove
#   debian/ci/release-gates.sh --ci       # the same, formatted for a CI job
#   debian/ci/release-gates.sh --release  # everything, or nothing
#   debian/ci/release-gates.sh --list     # the map, without running it
#
# WHY THIS FILE EXISTS
#
# The suites in this directory are the release security gate named in Phase 2: APT
# signature verification, checksum and metadata validation, key trust and rotation, suite
# and architecture restriction, downgrade prevention, dependency and conflict validation,
# privileged updater handling, polkit and D-Bus boundaries, systemd hardening, ownership
# and permissions, no secrets, no insecure fallback, error, interruption and recovery
# handling, accurate installed, available and pending state, broken or half-configured
# detection, clear update logs.
#
# They were reachable only by knowing their names. A suite of these run by hand is how a
# gate gets skipped: a person runs the three they remember, sees green, and publishes. So
# each requirement is bound here to the script that proves it, the run is one command, and
# the command prints what it did not run and why.
#
# MODES, AND WHY SKIPPING IS LOUD
#
# In --ci mode the gates that need something a clone does not have - the archive signing
# key, a second archive to upgrade from, a Debian 13 to install into - are reported as
# skipped. CI is not where a release is signed, so a skip there is honest.
#
# In --release mode a skipped gate is a failed gate. The release host is the one place that
# has the key, the published archive and the artifacts, so "could not run it here" is not an
# acceptable answer before packages go public. That is the difference between a checklist
# and a gate, and it is the reason this script refuses rather than warns.
#
# A gate that cannot be found at all fails in every mode: a renamed or deleted suite must
# not read as a pass, and must not read as a skip either.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"

mode=ci
list_only=false
case "${1:-}" in
  "") mode=ci ;;
  --ci) mode=ci ;;
  --release) mode=release ;;
  --list) list_only=true ;;
  *) echo "usage: release-gates.sh [--ci | --release | --list]" >&2; exit 2 ;;
esac

# id | where | what it proves | command
#
# where is one of:
#   clone         runs from a checkout with bash, python3, gnupg and apt-utils
#   debs          needs the built .deb files: debian/build.sh mori-update mori-archive-keyring
#   built         needs a built component package, not just the packaging tree
#   network       needs egress to the published archive
#   signing-host  needs GNUPGHOME with the secret half and the recorded revocation certificate
#   container     needs a Debian 13 to install into (RUNNER, or docker)
#   job           proven by a CI job of its own, listed so the map stays complete
gates=(
  "secrets|clone|no secret key or credential anywhere in the tree|debian/ci/secret-scan.sh"
  "identity|clone|no build or publish path fetches from or writes to Cutefish infrastructure|debian/ci/identity-scan.sh"
  "workflow-artifacts|clone|every artifact a workflow uploads or downloads is named with an expression that expands in the job that uses it|debian/ci/workflow-artifact-names.sh"
  "rename-metadata|clone|renamed packages still own the files their .install files name|debian/ci/rename-static-check.sh"
  "control-fields|clone|every relationship field in every control file is something dpkg can parse|debian/ci/control-syntax-check.sh"
  "release-identity|clone|versions, changelogs, release metadata and the AMD64-only architecture rule|debian/ci/check-versions.sh"
  "security-config|clone|polkit, D-Bus, systemd and file-ownership configuration as shipped|debian/ci/security-config-check.sh"
  "updater-files|clone|the updater package installs the files it claims, at the modes it claims|debian/mori-update/tools/check-shipped.py"
  "updater|clone|APT signature verification, checksum and metadata validation, downgrade prevention, broken and half-configured detection, installed and pending truth, interruption and recovery, refusal of unauthenticated packages, the release channel the suite and the signed index both name, and enough free space to finish what is downloaded|debian/ci/test-mori-update.sh"
  "dbus|clone|the privileged updater, its polkit and D-Bus boundaries, and the state and refusal reasons Mori Settings reads|debian/ci/test-mori-update-dbus.sh"
  "settings-page|built|the Settings package a system installs is the one whose update page asks the Mori updater|debian/ci/settings-update-page-check.sh"
  "publish|clone|index generation, the signed Release file, the security flags and the release identity inside the signature|debian/ci/test-publish.sh"
  "publish-archive|debs|a tree an installed Mori system accepts, and every broken tree refused before the push|debian/ci/test-publish-archive.sh"
  "iso-archive|debs|an installed image finds the archive, the keyring and the updater|debian/ci/test-iso-archive.sh"
  "live-archive|network|the bytes a client actually receives over HTTPS verify, and are retrievable anonymously|debian/ci/archive-live-check.sh"
  "key-tooling|clone|the custody tooling restores the same key onto a new host, refuses a wrong or
    unencrypted copy, re-locks a leaked passphrase, and never writes a secret into the tree|debian/ci/test-apt-key.sh"
  "key-custody|signing-host|the recorded fingerprint is the key on every client and on the archive, and revocation is refused|debian/ci/key-custody-check.sh"
  "migration|container|whichever upgrade this release performs: file-list parity plus the old-name upgrade when a rename is pending, or the same-name upgrade from the previous release when none is|debian/ci/migration-test.sh"
  "install|job|the whole index installs clean into a fresh Debian 13, dependency and conflict closure, an unsigned tree refused by the installed updater, and a credential store a session can reach|debian/ci/install-check.sh"
)

say() { printf '%s\n' "$*"; }

if $list_only; then
  say "gate              where         proves"
  say "----------------  ------------  --------------------------------------------------"
  for row in "${gates[@]}"; do
    IFS='|' read -r id where what cmd <<<"$row"
    printf '%-16s  %-12s  %s\n' "$id" "$where" "$what"
    printf '%-16s  %-12s  %s\n' "" "" "$cmd"
  done
  exit 0
fi

# What each "where" needs, and how it is detected rather than assumed.
have_gnupg_home=false
if [[ -n "${GNUPGHOME:-}" && -d "${GNUPGHOME:-}" ]] \
   && gpg --homedir "$GNUPGHOME" --batch --list-secret-keys --with-colons 2>/dev/null | grep -q '^sec:'; then
  have_gnupg_home=true
fi
have_debs=false
if [[ -n "$(ls -1v "$tree"/debian/mori-update_*_all.deb 2>/dev/null | tail -1)" ]] \
   && [[ -n "$(ls -1v "$tree"/debian/mori-archive-keyring_*_all.deb 2>/dev/null | tail -1)" ]]; then
  have_debs=true
fi
have_runner=false
if [[ -n "${RUNNER:-}" ]]; then
  have_runner=true
elif command -v docker > /dev/null 2>&1 && docker info > /dev/null 2>&1; then
  have_runner=true
fi
# The migration gate needs two archives, not just the tools to run one: the package set a system
# is already on beside the one it is being upgraded to. Nothing can invent the first from a clone.
# Which of the two checks those archives need is decided from the archives themselves, in
# migration-test.sh: a pending rename means parity plus the old-name upgrade, no pending rename
# means the same-name upgrade. Either way the gate runs, and a release cannot answer it by
# leaving the input out.
have_two_archives=false
if $have_runner && [[ -n "${MORI_OLD_DEBS:-}" && -d "${MORI_OLD_DEBS:-}" \
   && -n "${MORI_NEW_DEBS:-}" && -d "${MORI_NEW_DEBS:-}" ]]; then
  have_two_archives=true
fi
# The Settings gate reads a built component package, which a clone does not have and a release
# host does: build.sh puts it in out/debian. Finding it is the difference between the gate that
# proves the page reached a machine and the twelve that only prove the source still says so.
have_settings_deb=false
if [[ -n "$(ls -1v "$tree"/out/debian/cutefish-settings_*_amd64.deb 2>/dev/null | tail -1)" ]]; then
  have_settings_deb=true
fi
have_egress=false
if curl -fsS --max-time 20 -o /dev/null \
     "https://raw.githubusercontent.com/Morii-OS/mori-os/archive/debian/dists/trixie-nightly/InRelease" \
   > /dev/null 2>&1; then
  have_egress=true
fi

runnable() {
  case "$1" in
    clone) return 0 ;;
    debs) $have_debs ;;
    built) $have_settings_deb ;;
    network) $have_egress ;;
    signing-host) $have_gnupg_home ;;
    container) $have_two_archives ;;
    job) return 1 ;;
    *) return 1 ;;
  esac
}

reason() {
  case "$1" in
    debs) say "        needs the built packages: bash debian/build.sh mori-update mori-archive-keyring" ;;
    built) say "        needs out/debian/cutefish-settings_*_amd64.deb: bash debian/build.sh settings, or the packages artifact of a build run" ;;
    network) say "        could not reach the published archive over HTTPS from here" ;;
    signing-host) say "        needs GNUPGHOME holding the archive secret key, and the recorded revocation certificate" ;;
    container) say "        needs MORI_OLD_DEBS and MORI_NEW_DEBS beside a Debian 13 runner (RUNNER or docker)" ;;
    # It names the scratch script rather than the signed tree on purpose: the install job has
    # not needed the signing key since the two were split apart, which is the only reason the
    # job ever ran on an ordinary push.
    job) say "        proven by the install job in .github/workflows/build.yml, which indexes this run's packages with debian/ci/scratch-repository.sh and installs them into debian:trixie" ;;
  esac
}

passed_gates=0
failed_gates=0
skipped=()
failures=()
log_dir="$(mktemp -d "${TMPDIR:-/tmp}/mori-gates.XXXXXX")"
# A CI run that ends in a failure deletes its own evidence, which is how a gate that died
# for a reason nobody can read ends up being "fixed" by changing the gate. Where the caller
# names a directory, the per-gate logs are kept there whatever the outcome.
keep_logs="${MORI_GATE_LOG_DIR:-}"

say "== Mori OS release gates (${mode} mode) =="

# Which key the archive gates sign their fixtures with, stated before any of them runs. The
# published archive key is the one every installed system pins, and a clone does not have
# it; when the fingerprint below is not the published one, the signature gates are proving
# verification behaviour and nothing about the published trust root.
sign_home="${MORI_LAB_KEYRING:-${GNUPGHOME:-/root/.mori-keys/gnupg}}"
if [[ -d "$sign_home/private-keys-v1.d" ]]; then
  sign_fpr="$(gpg --homedir "$sign_home" --batch --list-secret-keys --with-colons 2>/dev/null \
    | awk -F: '$1=="fpr"' | head -1 | cut -d: -f10)"
  recorded="$(sed -n 's/^ *primary \{1,\}\([0-9A-F]\{40\}\).*/\1/p' "$tree/docs/APT-KEY-CUSTODY.md" 2>/dev/null | head -1)"
  say "signing key available: ${sign_fpr:-unreadable} in $sign_home"
  if [[ -n $recorded && $sign_fpr == "$recorded" ]]; then
    say "  that is the published archive key recorded in docs/APT-KEY-CUSTODY.md."
  else
    say "  that is NOT the published archive key (${recorded:-unreadable}), so updater, publish"
    say "  and publish-archive run against a fixture signed by a throwaway key. They prove that"
    say "  a good signature is accepted and a bad one refused; they do not prove that Mori's"
    say "  published key is the one clients trust. key-custody is the gate that binds that, and"
    say "  it is a signing-host gate."
  fi
fi
say ""

for row in "${gates[@]}"; do
  IFS='|' read -r id where what cmd <<<"$row"
  script="$tree/$cmd"
  if [[ ! -f "$script" ]]; then
    # A gate that is gone is not a gate that passed. This is the failure mode a
    # checklist has: the file moved, the loop skipped it, the run stayed green.
    say "FAIL  $id"
    say "        $cmd does not exist, and it cannot be reported as skipped"
    failed_gates=$((failed_gates + 1))
    failures+=("$id: the gate script is missing")
    continue
  fi
  if ! runnable "$where"; then
    if [[ "$mode" == release && "$where" != job ]]; then
      say "FAIL  $id"
      say "        a release may not be published on gates that were not run"
      reason "$where"
      failed_gates=$((failed_gates + 1))
      failures+=("$id: not run ($where)")
    else
      say "--    $id  ($where)"
      say "        $what"
      reason "$where"
      skipped+=("$id|$where")
    fi
    continue
  fi

  say "run   $id  ($where)"
  say "        $what"

  # The three gates that publish a fixture suite sign it with the key in MORI_LAB_KEYRING, so
  # the keyring their fixture system is told to trust has to be the package built from that
  # same key. Where a host holds the published archive key the two are one file and nothing
  # is overridden; where CI generated a throwaway pair, the fixture is named for those three
  # gates only, inside their own subshell, so live-archive and iso-archive keep reading the
  # keyring the tree actually ships.
  gate_env=()
  case "$id" in
    updater|publish|publish-archive)
      if [[ -n "${MORI_FIXTURE_KEYRING_DEB:-}" ]]; then
        gate_env+=("MORI_KEYRING_DEB=$MORI_FIXTURE_KEYRING_DEB")
        say "        keyring under test: $(basename "$MORI_FIXTURE_KEYRING_DEB") (fixture, not the shipped package)"
      fi
      ;;
  esac

  # Every other gate finds its own input in the tree; migration-test.sh needs to be *told*, because
  # the archive a machine is already on is not something this checkout can invent. Passing the two
  # directories the operator named is the difference between a migration gate that ran and one that
  # printed a usage line and exited 1 while the summary still counted fourteen gates as run here.
  gate_args=()
  if [[ "$id" == migration ]]; then
    mwork="${MIG_WORK:-$log_dir/migration-work}"
    mkdir -p "$mwork"
    gate_args=("$MORI_OLD_DEBS" "$MORI_NEW_DEBS" "$mwork")
    gate_env+=("MIG_WORK=$mwork" "MIG_RESET=${MIG_RESET:-1}")
  fi

  status=0
  if [[ "$cmd" == *.py ]]; then
    (cd "$tree" && env ${gate_env[@]+"${gate_env[@]}"} python3 "$cmd" ${gate_args[@]+"${gate_args[@]}"}) > "$log_dir/$id.log" 2>&1 || status=$?
  else
    (cd "$tree" && env ${gate_env[@]+"${gate_env[@]}"} bash "$cmd" ${gate_args[@]+"${gate_args[@]}"}) > "$log_dir/$id.log" 2>&1 || status=$?
  fi
  if (( status == 0 )); then
    say "        ok  $(tail -n 3 "$log_dir/$id.log" | grep -Eo '[0-9]+ passed, [0-9]+ failed' | tail -1 || printf 'exit 0')"
    passed_gates=$((passed_gates + 1))
  else
    say "        FAILED (exit $status) - the last lines:"
    tail -n 40 "$log_dir/$id.log" | sed 's/^/          /'
    # A gate that dies without printing a FAIL line is the one failure mode this file exists
    # to prevent, so say so rather than let 40 lines of ok stand in for an explanation.
    if ! grep -q ' failed$' "$log_dir/$id.log"; then
      say "        no summary line: the suite stopped before it finished counting, so this is"
      say "        an abort inside $cmd, not a check that returned false. Read the whole log."
    fi
    say "        full output: $log_dir/$id.log"
    failed_gates=$((failed_gates + 1))
    failures+=("$id: $cmd exited $status")
  fi
done

# The logs outlive the run when somewhere to put them was named, pass or fail: a green gate
# whose numbers nobody kept is a claim, and a red gate whose log was deleted is a rumour.
if [[ -n "$keep_logs" ]]; then
  mkdir -p "$keep_logs"
  cp -f "$log_dir"/*.log "$keep_logs/" 2>/dev/null || true
  say "gate logs kept in: $keep_logs"
fi

total=$((passed_gates + failed_gates + ${#skipped[@]}))
say ""
say "----------------------------------------"
say "gates: $passed_gates passed, $failed_gates failed, ${#skipped[@]} not run, of $total"
for skip in ${skipped[@]+"${skipped[@]}"}; do
  IFS='|' read -r id where <<<"$skip"
  say "  not run  $id ($where)"
done
if (( ${#failures[@]} > 0 )); then
  for failure in "${failures[@]}"; do
    say "  failed   $failure"
  done
fi
# A `job` gate is not a gate this host left unrun: the install check runs inside the packaging
# pipeline, on the artifacts of that same run, and `runnable job` returns false on every host
# including this one. Counting it here meant the paragraph below printed on every single release -
# "refused", on a release that had run everything it can run - which is how a warning stops being
# read. A real gap is already counted as a failure above, so this refusal now fires only when a
# gate that *could* have run here did not, and it exits 1 so the verdict and the exit code cannot
# disagree about whether a release may go out.
refusable=()
for skip in ${skipped[@]+"${skipped[@]}"}; do
  [[ "${skip##*|}" == job ]] || refusable+=("$skip")
done
if [[ "$mode" == release && ${#refusable[@]} -gt 0 ]]; then
  say ""
  say "--release refused: ${#refusable[@]} gate(s) that could have run here did not:"
  for skip in "${refusable[@]}"; do say "  ${skip%%|*}"; done
  say "A release published without the key custody check or the migration test is a release whose"
  say "trust chain and upgrade path nobody looked at. Run this on the signing host."
  exit 1
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## Mori release gates ($mode mode)"
    echo
    echo "| gate | result | proves |"
    echo "| --- | --- | --- |"
    for row in "${gates[@]}"; do
      IFS='|' read -r id where what cmd <<<"$row"
      result="--"
      [[ -f "$log_dir/$id.log" ]] && result="ok"
      for failure in ${failures[@]+"${failures[@]}"}; do
        [[ "$failure" == "$id:"* ]] && result="**failed**"
      done
      echo "| \`$id\` | $result | $what |"
    done
    echo
    echo "$passed_gates passed, $failed_gates failed, ${#skipped[@]} not run."
  } >> "$GITHUB_STEP_SUMMARY"
fi

if (( failed_gates > 0 )); then
  rm -rf "$log_dir"
  exit 1
fi
say "log directory kept for reading: $log_dir"
