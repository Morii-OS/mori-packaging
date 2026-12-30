#!/usr/bin/env bash
# Proves that the Settings package a Mori system installs is the one that asks Mori's own
# updater - read off the built .deb, not off a source tree.
#
# This gate exists because of a sentence in the Mori 1.1 release notes: "No shipped Settings
# binary in this image names org.mori.Services; the ones present still talk to PackageKit."
# The page had been written, reviewed and tested, and none of that reached a machine, because
# everything checked the source while the thing people run is the package. A release whose
# archive holds a Settings build from before the merge is exactly that, and it looks green from
# inside a repository.
#
# From the mori-packaging root:
#
#   debian/ci/settings-update-page-check.sh                      # find the built package
#   debian/ci/settings-update-page-check.sh path/to/cutefish-settings_1.2.0_amd64.deb
#
# It reports the package version it read, so a pass names which build it passed on.
set -Eeuo pipefail

tree="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mori-settings-page.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

passed=0
failed=0
say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }

# Which package to read. A named argument wins; otherwise the build output, then the packaging
# directory, newest first, because a release host has just built one.
debs=("$@")
if (( ${#debs[@]} == 0 )); then
  while IFS= read -r line; do debs+=("$line"); done < <(
    ls -1v "$tree"/out/debian/cutefish-settings_*_amd64.deb \
           "$tree"/out/debian/cutefish-settings_*_all.deb \
           "$tree"/debian/cutefish-settings_*_amd64.deb 2>/dev/null | tac)
fi
if (( ${#debs[@]} == 0 )); then
  bad "no built cutefish-settings package under $tree/out/debian - bash debian/build.sh settings"
  say "$passed passed, $failed failed"
  exit 1
fi

deb="${debs[0]}"
say "package under test: $deb"
if [[ -n "${debs[1]:-}" ]]; then
  say "  (${#debs[@]} candidates, reading the newest)"
fi

version="$(dpkg-deb -f "$deb" Version 2>/dev/null)" || version=""
if [[ -z "$version" ]]; then
  bad "$deb is not a readable Debian package"
  say "$passed passed, $failed failed"
  exit 1
fi
ok "Version: $version"

if [[ "$(dpkg-deb -f "$deb" Package)" != cutefish-settings ]]; then
  bad "the package read is $(dpkg-deb -f "$deb" Package), not cutefish-settings"
else
  ok "Package: cutefish-settings"
fi

root="$scratch/root"
mkdir -p "$root"
dpkg-deb -x "$deb" "$root" || { bad "could not unpack $deb"; say "$passed passed, $failed failed"; exit 1; }

# The page is compiled into the application: the Software Update page is C++ under
# src/pages/softwareupdate, and its widget names and D-Bus strings land in the binary's read-only
# data. An extracted tree with no such binary is a packaging miss, not a test failure to work around.
bin="$root/usr/bin/cutefish-settings"
if [[ -f "$bin" ]]; then
  ok "the package ships usr/bin/cutefish-settings ($(wc -c < "$bin") bytes)"
else
  bad "no usr/bin/cutefish-settings in the package; nothing here can talk to the updater"
  say "$passed passed, $failed failed"
  exit 1
fi

# What the page has to name to be the Mori page rather than the PackageKit one. These are the
# strings SoftwareUpdate::connectTo() and the page's own object names put in the binary, so a
# build from before the merge - or one that dropped the page again - fails here.
say "-- the updater it asks, and the state it reads from it"
for needle in \
    org.mori.Services \
    /org/mori/Services/SoftwareUpdate \
    org.mori.Services.SoftwareUpdate \
    PendingDetails SecurityCount Behind Broken RestartNeeded IndexSha256 \
    Channel Notes
do
  if grep -aqF -- "$needle" "$bin"; then ok "names $needle"; else bad "does not name $needle"; fi
done

say "-- the sections the page lays out"
for needle in \
    softwareupdate:release:available softwareupdate:release:name softwareupdate:release:notes \
    softwareupdate:release:detail softwareupdate:release:intro softwareupdate:release:features \
    softwareupdate:release:improvements softwareupdate:release:fixes \
    softwareupdate:release:security softwareupdate:release:silent softwareupdate:release:size \
    softwareupdate:archive:key softwareupdate:archive:updater softwareupdate:autoSwitch \
    softwareupdate:broken softwareupdate:recovery:text softwareupdate:history softwareupdate:list \
    softwareupdate:blocked softwareupdate:blocked:reasons
do
  if grep -aqF -- "$needle" "$bin"; then ok "names $needle"; else bad "does not name $needle"; fi
done

# The 1.1 defect, stated as an assertion rather than remembered: that build's binary named
# "softwareupdate" for its sidebar entry and nothing for the updater.
if grep -aqF "softwareupdate:release:available" "$bin" && ! grep -aqF "org.mori.Services" "$bin"; then
  bad "the page is present but the updater is not: a Settings build with the section names and no D-Bus name is a mixed tree"
else
  ok "page and updater name are both present, or neither is"
fi

say "$passed passed, $failed failed"
(( failed == 0 ))
