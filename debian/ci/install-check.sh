#!/usr/bin/env bash
# The container half of the install job in .github/workflows/build.yml. It runs
# as root inside debian:trixie with a repository mounted read-only at /repo and this
# repository at /packaging; SIGNED is how apt is told to trust it and SUITE the suite
# inside it.
#
# On an ordinary run that tree is the scratch one debian/ci/scratch-repository.sh indexed
# from the packages the same run built, because the job no longer waits for the signed
# repository - see the comment on the install job for why waiting for it meant never running.
# Whether /repo carries an InRelease is read from the tree rather than passed in, so the same
# script is right on both a nightly scratch index and a signing host's published one.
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

# A desktop that offers to remember a password has to have somewhere to put it.
#
# Mori 1.3 shipped no Secret Service provider at all. Nothing owned org.freedesktop.secrets and
# no activation file could start one, so a Wi-Fi key or a git credential that an application had
# just been told to save was written to a name with nobody behind it and was gone at the next
# connect - and the shell could not tell an empty keyring apart from no keyring, so it never said
# so either. The display manager's PAM stack had already been written to unlock the login
# collection with the password the user just typed, but as "-auth optional pam_gnome_keyring.so":
# the leading dash means "stay quiet when the module is not installed", which is why a fresh
# 1.3 install never once asked for a keyring password. There was no keyring to ask about.
#
# The fix is two Depends lines. A Depends is exactly the kind of line a rename or a tidy-up loses
# with nothing failing - the image still boots - so it is checked here, on the system the archive
# actually built, rather than in a review comment.
echo "==> the credential store"
for project in mori-desktop cutefish-framework; do
  if ! sed -n "/^Package: $project\$/,/^\$/p" "$index" | grep -q '^Depends: '; then
    echo "$project is not in the index this archive publishes, so nothing pulls a keyring in." >&2
    exit 1
  fi
  depends="$(sed -n "/^Package: $project\$/,/^\$/p" "$index" | sed -n 's/^Depends: //p')"
  for name in gnome-keyring libpam-gnome-keyring; do
    if ! grep -q "\b$name\b" <<<"$depends"; then
      echo "$project no longer depends on $name: $depends" >&2
      exit 1
    fi
  done
  echo "  ok  $project depends on the provider and the PAM module"
done

# Not the dependency alone: the files the dependency is supposed to put on disk. A package
# pulled in but configured by a half-installed hook is the same desktop with a greener log.
for file in /usr/share/dbus-1/services/org.freedesktop.secrets.service \
            /usr/bin/gnome-keyring-daemon; do
  if [[ ! -s $file ]]; then
    echo "$file is not on the installed system, so nothing answers org.freedesktop.secrets." >&2
    exit 1
  fi
done
echo "  ok  a Secret Service provider is installed and activatable"

# The stack names the module, so the module has to be there. This is the line whose absence 1.3
# hid behind a leading dash.
pam_named=false
for stack in /etc/pam.d/cutefish-dm /etc/pam.d/cutefish-dm-greeter; do
  [[ -f $stack ]] || continue
  if grep -q 'pam_gnome_keyring\.so' "$stack"; then
    pam_named=true
    if [[ ! -f /lib/security/pam_gnome_keyring.so && ! -f /usr/lib/x86_64-linux-gnu/security/pam_gnome_keyring.so ]]; then
      echo "$stack asks PAM to unlock a keyring that this system does not have; the leading dash" \
           "in that file makes the whole line do nothing, which is the 1.3 defect." >&2
      exit 1
    fi
  fi
done
if [[ $pam_named != true ]]; then
  echo "Neither PAM stack unlocks the login keyring; a saved credential now needs a second" \
       "password the user never chose." >&2
  exit 1
fi
echo "  ok  login unlocks the keyring with the password the user already typed"

# The other half of the same chain: a bus to ask the keyring over.
#
# Through 1.4.0 the login was never given XDG_RUNTIME_DIR or DBUS_SESSION_BUS_ADDRESS. The
# shell did not notice - it talks sd-bus, which falls back to /run/user/<uid> on its own - so
# the desktop came up looking whole. Everything else is written against libdbus or GDBus and
# has no such fallback: Chromium, Firefox, GNOME and KDE applications, and any program using
# libsecret. With no bus address in its environment they reach nothing, and the password they
# were just asked to remember is kept nowhere and asked for again next time. That is the
# report the display manager is fixed for in 1.4.1, and the socket the address names belongs
# to dbus-user-session, so this checks the package that opens the session still depends on
# the package that owns the socket, and that the units making it are on disk.
echo "==> the session bus"
depends="$(sed -n '/^Package: cutefish-dm$/,/^$/p' "$index" | sed -n 's/^Depends: //p')"
if ! grep -q '\bdbus-user-session\b' <<<"$depends"; then
    echo "cutefish-dm no longer depends on dbus-user-session, so the bus the login is given" \
         "the address of is nobody's to provide: $depends" >&2
    exit 1
fi
echo "  ok  the display manager depends on the session bus"

for unit in /usr/lib/systemd/user/dbus.socket /usr/lib/systemd/user/dbus.service; do
    if [[ ! -s $unit ]]; then
        echo "$unit is not on the installed system, so /run/user/<uid>/bus is never made and" \
             "the address every application is handed names nothing." >&2
        exit 1
    fi
done
if [[ ! -s /usr/share/dbus-1/session.conf ]]; then
    echo "No session bus configuration: a bus started with nothing to say is a bus no name" \
         "can be looked up on, and org.freedesktop.secrets is one of those names." >&2
    exit 1
fi
echo "  ok  the socket and the units that make it are installed"
