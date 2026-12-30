#!/usr/bin/env bash
# Upgrades a Mori system to a newer Mori on the SAME package names.
#
# This is the counterpart of upgrade-check.sh, and it exists because that script answers a
# question 1.4 never asks. upgrade-check.sh takes two archives built from the same sources, one
# under each name, and asks whether a system installed as cutefish-* reaches mori-* - the rename.
# 1.4 renames nothing: the name set published for 1.3 and the name set built for 1.4 are the same
# 34 names, so there is no pre-rename archive to pair against the post-rename one and rename
# parity has no input. The question a rename-free release does raise is narrower, and the install
# job cannot see it either, because that job starts from a clean Debian:
#
#   a machine already running the previous release has to come up on this one - the release
#   identity moved, the transitional stand-ins the rename left behind still standing in and still
#   owning nothing, the /usr/lib/os-release divert still held by one owner, the updater and the
#   keyring still there, and nothing left half-configured.
#
# Those are exactly what a same-name in-place upgrade breaks: Provides, Breaks and Replaces
# written against a version rather than a name, a divert that changed hands, a stand-in rebuilt as
# a real package, a payload that moved between two names that both read as "ii" in dpkg -l.
#
# Runs as root inside a Debian 13 with two read-only archives mounted at the paths
# upgrade-check.sh already uses:
#
#   /repo-old   the archive the system is already on
#   /repo-new   the archive it is being upgraded to
#
# Environment:
#   SUITE                  suite inside both archives         (default trixie-nightly)
#   SIGNED                 how apt is told to trust them      (default trusted=yes)
#   OLD_REPO NEW_REPO      where the two archives are mounted (defaults as above)
#   MORI_UPGRADE_SEED      the package names to start from    (required)
#   MORI_EXPECT_VERSION_ID what /usr/lib/os-release must report afterwards (required)
#
# The seed is named rather than derived on purpose. A full desktop measures 1.9 GB unpacked,
# which is more than a throwaway guest is worth, and a check that installed everything would say
# nothing about which property it proved. So the seed is chosen for what a same-name upgrade can
# break: the packages owning the release identity and the divert, the stand-ins left behind by the
# rename, the content packages this release changed, the updater, the keyring, and at least one
# compiled application, so the transaction moves a binary payload and not only metadata.
set -Eeuo pipefail

old=${OLD_REPO:-/repo-old}
new=${NEW_REPO:-/repo-new}
signed=${SIGNED:-trusted=yes}
suite=${SUITE:-trixie-nightly}
seed=${MORI_UPGRADE_SEED:?MORI_UPGRADE_SEED is not set - name the packages this upgrade is tested on}
expect=${MORI_EXPECT_VERSION_ID:?MORI_EXPECT_VERSION_ID is not set - name the version the upgraded system must report}
pairs="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/rename-pairs.txt"
[[ -s $pairs ]] || { echo "no rename-pairs.txt beside this script" >&2; exit 1; }

# One line each, because both go into the eval strings below: a newline there ends the command
# rather than extending the list.
if [[ $seed == *$'\n'* || $expect == *$'\n'* ]]; then
  echo "MORI_UPGRADE_SEED and MORI_EXPECT_VERSION_ID must each be one line" >&2
  exit 2
fi

fail=0
ok_count=0
# Checked by release-gates.sh, which reports a gate's own counts rather than "exit 0", so an
# upgrade that passed eleven of sixteen assertions could not be shown as a green gate.
check() { if ! eval "$2"; then echo "FAIL $1" >&2; fail=$((fail + 1)); else ok_count=$((ok_count + 1)); echo "ok   $1"; fi; }

# dpkg-query format strings go through eval here. An unquoted ${Package} inside a check line is
# read as a shell variable by the eval rather than by dpkg, so the formats live in functions,
# where the single quotes survive to dpkg and the assertion stays readable.
versions() { dpkg-query -W -f '${Package} ${Version}\n' "$@" 2>/dev/null; }
version_of() { dpkg-query -W -f '${Version}' "$1" 2>/dev/null; }
status_of() { dpkg-query -W -f '${Status}' "$1" 2>/dev/null; }
section_of() { dpkg-query -W -f '${Section}' "$1" 2>/dev/null; }

installed() { [[ $(status_of "$1") == "install ok installed" ]]; }

# payload_of <package>: how many real files that name owns outside its documentation directory.
# Same meaning as in upgrade-check.sh: a stand-in that owns nothing and a package that owns the
# desktop both read as "ii", so the file list is the only answer, and a guest without /dev/fd
# makes it silently zero rather than wrong - which is why step 1 refuses to continue on zero.
payload_of() {
  local n=0 f
  while IFS= read -r f; do
    if [[ -f $f && $f != /usr/share/doc/* ]]; then n=$((n + 1)); fi
  done < <(dpkg -L "$1" 2>/dev/null)
  printf '%s' "$n"
}

echo "== step 0: a source list this run owns, and a guest a real system resembles =="
# A rerun inherits whatever the last one mounted, so the list is written from scratch. Debian's
# own source is left in place: the pockets it names are the ones a running Mori machine has too.
rm -f /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources
echo "deb [$signed] file:$old $suite main" > /etc/apt/sources.list.d/mori-old.list
apt-get update -qq
# Mori's Qt stack depends on a libavcodec61 newer than the one in Debian's release pocket; it
# reaches trixie through -updates and security. A guest without those pockets fails the baseline
# install for a reason that has nothing to do with the upgrade, so the check says so and refuses
# rather than reporting a migration nobody ran. Read into a variable rather than piped into
# grep -q: under pipefail a grep that stops at its first match kills the writer, and a true answer
# would come back as a failed pipeline.
need=7:7.1.6
have=$(apt-cache policy libavcodec61 2>/dev/null | awk '/Candidate:/{ print $2 }')
if [[ -z ${have:-} || ${have} == "(none)" ]] || ! dpkg --compare-versions "$have" ge "$need"; then
  echo "this guest offers libavcodec61 ${have:-nothing}, and Mori's Qt packages need $need." >&2
  echo "That version arrives through Debian's -updates or security pocket, which every installed" >&2
  echo "Mori machine has. Enable them and rerun; refusing to report an upgrade nobody performed." >&2
  exit 2
fi
echo "     libavcodec61 $have - the guest has the pockets an installed system has"

echo "== step 1: install the seed at the previous release =="
# Downloads are dropped as soon as they are unpacked: a tmpfs guest has room for the installed
# system or for the packages, not both.
apt-get install -y -qq -o APT::Keep-Downloaded-Packages=false $seed > /tmp/seed.log 2>&1 \
  || { echo "the starting install failed" >&2; tail -n 25 /tmp/seed.log >&2; exit 1; }
versions $seed | sort > /tmp/versions-before.txt
before_names=$(dpkg-query -W -f '${Package}\n' 'mori-*' 'cutefish-*' 2>/dev/null | wc -l || true)
version_before=$(sed -n 's/^VERSION_ID=//p' /usr/lib/os-release | tr -d '"')
divert_before=$(dpkg-divert --list /usr/lib/os-release | tr -d ' \n')
payload_before=$(payload_of mori-icon-theme)
echo "before: $before_names Mori names, VERSION_ID=$version_before, divert=$divert_before"
echo "before: mori-icon-theme owns $payload_before files, $(wc -l < /tmp/versions-before.txt) of $(wc -w <<<"$seed") seeded names installed"
(( payload_before > 0 )) || { echo "step 1 installed an icon theme that owns no files" >&2; exit 1; }
[[ $version_before != "$expect" ]] \
  || { echo "the old archive already reports $expect, so there is no upgrade to measure" >&2; exit 1; }

echo "== step 2: dist-upgrade against the new archive, the old one left in the index =="
# Both archives stay enabled deliberately. A published suite keeps its history rather than
# replacing packages in place, so an upgrade that only resolves once the previous version has
# vanished from the index is one the real archive would never perform.
echo "deb [$signed] file:$new $suite main" > /etc/apt/sources.list.d/mori-new.list
apt-get update -qq
apt-get dist-upgrade -y -o APT::Keep-Downloaded-Packages=false > /tmp/upgrade.log 2>&1 \
  || { echo "the dist-upgrade failed" >&2; tail -n 40 /tmp/upgrade.log >&2; exit 1; }
apt-get clean
echo "upgrade: $(grep -c '^Preparing to unpack' /tmp/upgrade.log || true) packages unpacked, $(grep -c '^Setting up' /tmp/upgrade.log || true) configured"

echo "== step 3: assert the system came out whole =="
check "nothing is left half-configured" 'test -z "$(dpkg --audit 2>&1)"'
check "apt is satisfied"                'apt-get check'
check "the version landed in /usr/lib/os-release" \
      'test "$(sed -n "s/^VERSION_ID=//p" /usr/lib/os-release | tr -d "\"")" = "$expect"'
check "PRETTY_NAME reads as the new release" \
      'grep -q "^PRETTY_NAME=\"Mori OS $expect" /usr/lib/os-release'
check "the system still identifies as Mori" 'test "$(sed -n "s/^ID=//p" /usr/lib/os-release)" = mori'

# The release package has to move, because it is the one owning the version string and the divert.
# And the transaction has to have moved something, or the check proved only that apt was invoked.
# Which seeded names did not move is printed rather than asserted: holding a version across a
# release is a legitimate outcome for a package nothing changed.
check "the release identity moved" \
      'installed mori-release && [[ "$(version_of mori-release)" != *"$version_before"* ]]'
check "at least one seeded package changed version" \
      '! cmp -s /tmp/versions-before.txt <(versions '"$seed"' | sort)'
not_moved=$(comm -12 <(sort /tmp/versions-before.txt) <(versions $seed | sort) | awk '{print $1}' | tr '\n' ' ' || true)
echo "     unchanged across the upgrade: ${not_moved:-none}"

# The rename left stand-ins behind. A same-name release must not disturb that: the old names stay
# installed, stay in oldlibs, still own nothing, still name the Mori package that does, and are
# still removable. Only the pairs this system actually carries are asserted, so the check says
# something about the installed machine instead of failing over a seed that left a package out.
while read -r oldpkg newpkg; do
  [[ -z "$oldpkg" || "$oldpkg" == \#* ]] && continue
  installed "$oldpkg" || continue
  check "$oldpkg still stands in for $newpkg, owning nothing" \
        '[[ $(section_of '"$oldpkg"') == oldlibs ]] \
         && [[ $(payload_of '"$oldpkg"') -eq 0 ]] \
         && [[ $(payload_of '"$newpkg"') -gt 0 ]] \
         && [[ "$(version_of '"$oldpkg"')" == "$(version_of '"$newpkg"')" ]] \
         && [[ "$(dpkg-query -W -f "\${Depends}" '"$oldpkg"')" == *'"$newpkg"'* ]]'
done < "$pairs"

check "mori-icon-theme still owns its payload" '(( $(payload_of mori-icon-theme) >= payload_before ))'
check "the os-release divert survived with one owner" \
      '[[ $(dpkg-divert --list /usr/lib/os-release) == *"by mori-release"* ]]'
check "no divert is recorded against the renamed-away name" \
      '[[ $(dpkg-divert --list /usr/lib/os-release) != *"by cutefish-release"* ]]'
check "the updater binary is on the upgraded system" \
      'test -x /usr/bin/mori-update || test -x /usr/sbin/mori-update'
# The keyring owns the source entry, so the two are asserted together - and only where this system
# carries the keyring, since an image without it has nothing that could have survived.
if installed mori-archive-keyring; then
  check "the archive keyring and the source entry it owns survived" \
        'test -s /usr/share/keyrings/mori-os-archive-keyring.gpg && test -s /etc/apt/sources.list.d/mori-os.sources'
fi
if installed mori-wallpapers; then
  check "the wallpapers this release ships are on disk" \
        'test -n "$(ls /usr/share/backgrounds/cutefishos 2>/dev/null)"'
fi

echo
echo "== the seeded packages afterwards =="
versions $seed
echo "== the Mori names on the upgraded system =="
dpkg -l | awk '$1 ~ /^ii/ && ($2 ~ /^cutefish/ || $2 ~ /^mori/) { print $1, $2, $3 }' | sort

if (( fail )); then
  echo "== same-name upgrade check FAILED =="
  echo "$ok_count passed, $fail failed"
  exit 1
fi
echo "== same-name upgrade check passed: $version_before -> $expect on the same package names =="
echo "$ok_count passed, 0 failed"
