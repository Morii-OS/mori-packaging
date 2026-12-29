#!/usr/bin/env bash
# The container half of the install job in .github/workflows/build.yml. It runs
# as root inside debian:trixie with the built repository mounted read-only at
# /repo and this repository at /packaging; SIGNED is how apt is told to trust it
# and SUITE the suite inside it.
#
# Installing everything the index offers is the point of this job: a package
# whose dependency Mori does not build fails here rather than on a developer's
# machine. That includes cutefish-desktop, which it did not use to. The
# metapackage hard-depends on a Plymouth theme and Mori had none, so the job
# skipped it and the desktop was never proven installable. mori-plymouth-theme
# closed that gap; if this job starts failing on the metapackage again, the
# answer is a package Mori does not build, not another line of grep.
set -Eeuo pipefail

echo "deb [$SIGNED] file:/repo $SUITE main" > /etc/apt/sources.list.d/mori.list
apt-get update

arch="$(dpkg --print-architecture)"
index="/repo/dists/$SUITE/main/binary-$arch/Packages"
if [[ ! -s "$index" ]]; then
  echo "No package index at $index." >&2
  exit 1
fi
packages="$(sed -n "s/^Package: //p" "$index" | sort -u | tr "\\n" " ")"
echo "Installing: $packages"
apt-get install -y $packages
dpkg -l | grep -E 'cutefish|mori' || true
# The metapackage is only really installed if apt is left with nothing broken
# behind it, which is the state that killed run 51797410437. dpkg --audit exits
# non-zero when it finds something, so its status cannot be the branch here.
if ! broken="$(dpkg --audit 2>&1)"; then
  echo "dpkg --audit failed:" >&2
  printf '%s\n' "$broken" >&2
  exit 1
fi
if [[ -n "$broken" ]]; then
  echo "dpkg --audit reports broken packages:" >&2
  printf '%s\n' "$broken" >&2
  exit 1
fi
apt-get check

# Installing everything the index offers only proves the packages fit together. What
# this section proves is the thing the ISO depends on: that a machine which installed
# this archive is left holding a key, an updater, and a timer - and that the updater
# reports the truth about what it can see, rather than a reassuring "up to date".
echo "==> the updatable system"
for name in mori-archive-keyring mori-update; do
  if ! grep -q "^Package: $name$" "$index"; then
    echo "$name is not offered by the archive, so an installed system cannot update it." >&2
    exit 1
  fi
  installed="$(dpkg-query -W -f='${Package} ${Status} ${Version}\n' "$name" 2>/dev/null || true)"
  if ! grep -q ' install ok installed ' <<<"$installed"; then
    echo "$name did not install." >&2
    exit 1
  fi
  echo "  ok  $name installed: $(dpkg-query -W -f='${Version}' "$name")"
done

# The key an installed system trusts, from the package rather than from this script,
# and the files naming it. mori-update refuses a keyring whose fingerprint differs from
# these, so one line each is part of the contract, not a detail.
if [[ ! -s /usr/share/keyrings/mori-os-archive-keyring.gpg ]]; then
  echo "mori-archive-keyring installed no keyring at /usr/share/keyrings/mori-os-archive-keyring.gpg." >&2
  exit 1
fi
for name in fingerprint keyid subkey-fingerprint subkey-id created expires; do
  file="/usr/share/mori/archive/$name"
  if [[ ! -s $file ]]; then
    echo "$file is missing or empty." >&2
    exit 1
  fi
  lines="$(wc -l < "$file")"
  if [[ "$lines" != 1 ]]; then
    echo "$file holds $lines lines; mori-update reads the first and there should be exactly one." >&2
    exit 1
  fi
done
echo "  ok  the keyring and the six files naming the key are in place"

# debhelper enables the timer at install. In a container systemd is not running, so
# what is checked is the symlink that says it will be started when it is.
if [[ ! -f /lib/systemd/system/mori-update.timer || ! -f /lib/systemd/system/mori-update.service ]]; then
  echo "mori-update installed no systemd units." >&2
  exit 1
fi
if [[ ! -L /etc/systemd/system/timers.target.wants/mori-update.timer ]]; then
  echo "mori-update.timer was not enabled by its postinst: $(ls -l /etc/systemd/system/*.target.wants/ 2>/dev/null || echo 'no wants directories')" >&2
  exit 1
fi
echo "  ok  the daily timer is installed and enabled"

# The updater runs, and says what it sees.
#
# "There is no archive here" is the answer this check wants from a system that has no
# configured Mori source, and an updater that said "up to date" to a machine it had never
# checked would be the defect. But a container that has installed this archive is not such a
# machine: mori-archive-keyring ships /etc/apt/sources.list.d/mori-os.sources itself, so that
# the URI an installed system updates from moves with a package update rather than with an
# image rebuild (see debian/publish-archive.sh). The earlier version of this check assumed the
# only source present was the one-line file:/repo entry it wrote itself, and that the updater -
# which reads deb822 - would therefore find nothing. It was wrong in a way that matters: the
# file the assumption needed absent is a file the release ships.
#
# So the shipped source is moved aside for this one command and put back afterwards. The system
# is left with the same files it had before, and the answer measured is the updater's, not the
# gate's guess about it.
source_file=/etc/apt/sources.list.d/mori-os.sources
moved_aside=false
if [[ -f $source_file ]]; then
  mv "$source_file" "$source_file.install-check-held"
  moved_aside=true
fi
status_out="$(mori-update status 2>&1)" && status_rc=0 || status_rc=$?
if [[ $moved_aside == true ]]; then
  mv "$source_file.install-check-held" "$source_file"
fi
if [[ $status_rc -ne 2 ]] || ! grep -q 'no-archive' <<<"$status_out"; then
  echo "mori-update status with no Mori deb822 source anywhere exited $status_rc:" >&2
  printf '%s\n' "$status_out" >&2
  exit 1
fi
echo "  ok  with no configured archive the updater says no-archive rather than up-to-date"

# What the same command says with the keyring's own source in place is recorded rather than
# asserted: it depends on what the published archive holds at the minute the job runs, and the
# job's business is the archive being prepared here, not the one already serving other systems.
# It is printed because a release that changed what an installed system sees should say so.
shipped_out="$(mori-update status 2>&1)" && shipped_rc=0 || shipped_rc=$?
echo "  --  the updater against the archive the installed keyring names (exit $shipped_rc):"
printf '%s\n' "$shipped_out" | sed -n '1,6p' | sed 's/^/      /'

# Now the deb822 source, authenticated by the keyring the package installed - the state
# an installed Mori system is meant to be in. Whether the updater accepts the archive is
# then decided by the archive's own signature, which is what this job is for.
cat > /etc/apt/sources.list.d/mori-os.sources <<EOF
Types: deb
URIs: file:/repo
Suites: $SUITE
Components: main
Architectures: $arch
Signed-By: /usr/share/keyrings/mori-os-archive-keyring.gpg
EOF
verify_out="$(mori-update verify 2>&1)" && verify_rc=0 || verify_rc=$?
if [[ -f "/repo/dists/$SUITE/InRelease" ]]; then
  if [[ $verify_rc -ne 0 ]]; then
    echo "mori-update verify refused a signed archive (exit $verify_rc):" >&2
    printf '%s\n' "$verify_out" >&2
    exit 1
  fi
  echo "  ok  the installed updater authenticates this archive with the installed keyring"
  printf '%s\n' "$verify_out" | sed -n '1,14p'
else
  if [[ $verify_rc -eq 0 ]]; then
    echo "mori-update verify accepted an archive that was never signed." >&2
    exit 1
  fi
  echo "  ok  the installed updater refuses the unsigned archive:"
  printf '%s\n' "$verify_out" | sed -n '1,6p'
fi
