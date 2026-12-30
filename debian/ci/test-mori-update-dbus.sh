#!/usr/bin/env bash
# Proves the D-Bus service Mori Settings talks to.
#
#   debian/ci/test-mori-update-dbus.sh
#
# The page has to show what the updater knows and be able to ask it to work, so the
# questions this suite asks are the page's: is org.mori.Services there, does it
# publish the state the status file records, do check/update/cancel/restart run the
# updater's own commands, and does a caller who is not entitled get refused?
#
# Every scenario starts a private bus of type system - the bus an installed system
# uses, and the only kind that lets a caller of another uid connect at all - then runs
# the real service on it and a client that speaks only the published interface. Nothing
# is mocked on the client side: the fake updater, the fake systemctl and the fake polkit
# authority are separate programs reached over the bus and through argv, as the real
# ones are.
#
# It needs python3 with dasbus and GI, and dbus-daemon. An installed Mori system has
# all three, because mori-update depends on the first two; a build container may not.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
service="$tree/debian/mori-update/usr/lib/mori-update/mori-update-service"
client="$here/mori-update-dbus-client.py"
authority="$here/mori-polkit-fake.py"

passed=0
failed=0
say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }

python=""
for candidate in ${MORI_DBUS_PYTHON:-} python3 python3.13 python3.12 python3.11 python3.10; do
  [[ -n $candidate ]] || continue
  if "$candidate" -c 'import dasbus, gi' >/dev/null 2>&1; then
    python="$candidate"
    break
  fi
done
if [[ -z $python ]]; then
  say "mori-update D-Bus: SKIPPED, not tested."
  say "  no interpreter here can import dasbus and gi (apt-get install python3-dasbus python3-gi)."
  say "  The service ships in mori-update, which depends on both, so an installed system has them;"
  say "  this suite is what proves that before it ships."
  exit 2
fi
if ! command -v dbus-daemon >/dev/null || ! command -v setpriv >/dev/null; then
  say "mori-update D-Bus: SKIPPED, not tested. dbus-daemon and setpriv are needed to run"
  say "  a private system bus and to run a caller that is not root."
  exit 2
fi
[[ -x $service ]] || { echo "no service to start: $service" >&2; exit 1; }
[[ -r $client && -r $authority ]] || { echo "missing client or fake authority" >&2; exit 1; }

# The fake declares polkit's published interface rather than the one the service happens to
# send. That is the whole reason the polkit scenarios can fail: Mori 1.3 shipped a fake that
# matched the caller, so CI agreed with itself while every installed system was refused. The
# five arguments are checked here by name so the fake cannot quietly shrink again.
if ! python3 - "$authority" <<'PYCHK'
import sys

text = open(sys.argv[1], encoding='utf-8').read()
if 'def CheckAuthorization' not in text:
    sys.exit('the fake authority publishes no CheckAuthorization')
head = text.split('def CheckAuthorization', 1)[1].split('->', 1)[0]
for name, hint in (('subject', 'Tuple[Str, Dict[Str, Variant]]'),
                   ('action_id', 'action_id: Str'),
                   ('details', 'Dict[Str, Str]'),
                   ('flags', 'UInt32'),
                   ('cancellation_id', 'Str')):
    if hint not in head:
        sys.exit('the fake authority is missing polkit\'s %s argument' % name)
PYCHK
then
  say "mori-update D-Bus: SKIPPED, not tested. The fake authority no longer publishes"
  say "  polkit's published signature, so the scenarios below cannot tell a wrong call from"
  say "  a refused one."
  exit 2
fi

base_dir="${MORI_DBUS_BASE:-/tmp}"
boot_id="$(cat /proc/sys/kernel/random/boot_id)"
archive=https://raw.githubusercontent.com/Morii-OS/mori-os/archive/debian

# --- one scratch system ----------------------------------------------------
make_scratch() {
  local scratch=$1
  mkdir -p "$scratch"/bin "$scratch"/etc/mori-update "$scratch"/fixture \
           "$scratch"/var/lib/mori-update "$scratch"/tmp
  chmod 777 "$scratch/tmp" "$scratch"

  cat > "$scratch/etc/os-release" <<'EOF'
NAME="Mori OS"
VERSION="1.0.1 (trixie)"
VERSION_ID="1.0.1"
PRETTY_NAME="Mori OS 1.0.1 (trixie)"
VERSION_CODENAME=trixie
ID=mori
EOF
  cat > "$scratch/etc/mori-update/config.json" <<EOF
{
 "status_file": "$scratch/var/lib/mori-update/status.json",
 "history": "$scratch/var/lib/mori-update/history.jsonl"
}
EOF

  # The two shapes a check produces: three packages offered, then nothing pending.
  python3 - "$scratch" "$archive" "$boot_id" <<'EOF'
import json, os, sys
scratch, archive, boot = sys.argv[1], sys.argv[2], sys.argv[3]
base = {
    'time': '2026-12-28T02:00:00+00:00',
    'status': 'available',
    'suite': 'trixie-nightly',
    # Written by the updater since 1.4; present here so the service is tested against a
    # file that carries it as well as against the older ones below, which do not.
    'channel': 'nightly',
    'architecture': 'amd64',
    'keyring': '/usr/share/keyrings/mori-os-archive-keyring.gpg',
    'keyring_present': True,
    'fingerprint': '7B5704606FCE451848A2787197CAE3EB68F8D844',
    'key_expires': '2027-12-27T12:00:00Z',
    'sources': ['<deb %s trixie-nightly main>' % archive],
    'pending': [{'package': 'mori-desktop', 'from': '1.0.0', 'to': '1.0.1', 'size': 1048576,
                 'summary': 'Mori desktop metapackage', 'security': False,
                 'security_note': ''},
                {'package': 'mori-update', 'from': '1', 'to': '2', 'size': 19180,
                 'summary': 'Mori signed-archive updater', 'security': True,
                 'security_note': 'CVE-2026-0002 updater integrity'},
                {'package': 'mori-qt-plugins', 'from': '1.0.0', 'to': '1.0.1', 'size': 524288,
                 'summary': 'Qt platform plugins for Mori', 'security': False,
                 'security_note': ''}],
    'bytes': 1048576 + 19180 + 524288,
    'release': {'version': '1.2.0', 'name': 'Mori OS 1.2.0 Validation',
                'channel': 'nightly', 'suite': 'trixie-nightly',
                'origin': 'Mori OS', 'index_date': 'Mon, 28 Dec 2026 12:34:42 +0000',
                'notes': 'https://github.com/Morii-OS/mori-os/releases/tag/morios-1.2.0'},
    'security': 1,
    'behind': [{'package': 'cutefish-settings', 'installed': '9+local',
                'archive': '1.0~git20261226.e67e0f0-1'}],
    'broken': [],
    'broken_unknown': '',
    'notes': [],
    'signer': '4C3F3EC1E23C384F',
    'archive': archive,
    'index_sha256': 'b6d33d58417a10dd5fd0d7e55bcd0ed924c2dc236406cb8b866fe490f887ffc7',
}
fixture = os.path.join(scratch, 'fixture')
pending = base['pending'][:2]
two = dict(base, pending=pending, bytes=sum(p['size'] for p in pending))
for name, payload in (('status.json', two),
                      ('status-check.json', base),
                      ('status-after.json', dict(base, status='up-to-date', pending=[], bytes=0))):
    with open(os.path.join(fixture, name), 'w') as handle:
        json.dump(payload, handle, indent=1, sort_keys=True)
        handle.write('\n')
with open(os.path.join(scratch, 'var/lib/mori-update/status.json'), 'w') as handle:
    json.dump(two, handle, indent=1, sort_keys=True)
    handle.write('\n')
record = {'id': '20261228T020000', 'action': 'apply', 'started': '2026-12-28T02:00:00+00:00',
          'finished': '2026-12-28T02:01:00+00:00', 'status': 'ok', 'exit': 0,
          'archive': archive, 'suite': 'trixie-nightly', 'architecture': 'amd64',
          'key_id': '4C3F3EC1E23C384F',
          'key_fingerprint': '7B5704606FCE451848A2787197CAE3EB68F8D844',
          'index_sha256': two['index_sha256'],
          'packages': [{'package': 'mori-update', 'from': '1', 'to': '2', 'sha256': 'b49b'}],
          'bytes': 19180, 'removals': [], 'kernel_running': '6.12.122+deb13-amd64',
          'boot_id': boot, 'full': False, 'notes': []}
with open(os.path.join(scratch, 'var/lib/mori-update/history.jsonl'), 'w') as handle:
    handle.write(json.dumps(record, sort_keys=True) + '\n')
with open(os.path.join(fixture, 'record.json'), 'w') as handle:
    handle.write(json.dumps(record, sort_keys=True) + '\n')
EOF
  echo enabled > "$scratch/fixture/timer-state"

  # A private bus of type system. The session bus refuses a caller of another uid -
  # that is what makes it a session bus - so a test that wants to ask "may this
  # unprivileged process install packages?" has to use the bus an installed Mori
  # system actually uses, which is also the one the service publishes itself on.
  cat > "$scratch/bus.conf" <<BUSCONF
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>system</type>
  <listen>unix:path=$scratch/bus.sock</listen>
  <pidfile>$scratch/bus.pid</pidfile>
  <policy context="default">
    <allow user="*"/>
    <allow own="*"/>
    <allow send_destination="*"/>
    <allow eavesdrop="true"/>
  </policy>
</busconfig>
BUSCONF

  cat > "$scratch/bin/mori-update" <<EOF
#!/bin/sh
# A stand-in for the updater with the same commands, output and files. The engine is
# exercised by test-mori-update.sh; what is proved here is that the service asks for
# these commands and reports what they said.
STATE="$scratch/var/lib/mori-update"
STATUS="\$STATE/status.json"
FIX="$scratch/fixture"
CALLS="$scratch/calls"
trap 'touch "$scratch/download-stopped"; exit 143' TERM INT
cmd=""
for arg in "\$@"; do
  case "\$arg" in check|apply|boot|status|run) cmd="\$arg";; esac
done
case "\$cmd" in
  check)
    echo "check --json" >> "\$CALLS"
    cp "\$FIX/status-check.json" "\$STATUS"
    cat "\$FIX/status-check.json"
    exit 0 ;;
  apply)
    echo "apply --yes" >> "\$CALLS"
    if [ -e "\$FIX/block-apply" ]; then
      # The updater refusing on its own contract: exit 2, one sentence saying why, and no
      # write of any kind. What the service does with that is what is being proved.
      echo "mori-update: there is not enough free space for this update (the 1.0 GiB download plus the 1.0 GiB copy kept for rollback, on the filesystem holding $scratch/var/cache/apt/archives: needs 1.1 GiB free, 40.0 MiB is free). Nothing was downloaded or installed." >&2
      exit 2
    fi
    echo "Downloading 3 package(s) from $archive"
    while [ -e "\$FIX/slow" ]; do sleep 0.1; done
    echo "Installing 3 package(s)"
    while [ -e "\$FIX/slowinstall" ]; do sleep 0.1; done
    echo install >> "\$CALLS"
    touch "\$STATE/applied"
    sed 's/"boot_id": "[^"]*"/"boot_id": "$boot_id"/' "\$FIX/record.json" | \\
      sed 's/20261228T020000/20261228T030000/' >> "\$STATE/history.jsonl"
    cp "\$FIX/status-after.json" "\$STATUS"
    echo "Installed. History record 20261228T030000."
    exit 0 ;;
  boot)
    echo "running kernel   6.12.122+deb13-amd64"
    echo "GRUB config      /boot/grub/grub.cfg"
    echo "  entry           Mori OS, with Linux 6.12.122+deb13-amd64"
    echo "  entry           Mori OS, with Linux 6.12.121+deb13-amd64"
    echo "fallback         yes, 6.12.121+deb13-amd64, 6.12.122+deb13-amd64"
    exit 0 ;;
esac
echo "mori-update: unsupported arguments: \$*" >&2
exit 2
EOF

  cat > "$scratch/bin/systemctl" <<EOF
#!/bin/sh
# Enough systemctl to answer the three questions the service asks.
CALLS="$scratch/calls"
echo "systemctl \$*" >> "\$CALLS"
case "\$1" in
  is-enabled) state=\$(cat "$scratch/fixture/timer-state"); echo "\$state"; [ "\$state" = enabled ] ;;
  enable)  echo enabled  > "$scratch/fixture/timer-state"; exit 0 ;;
  disable) echo disabled > "$scratch/fixture/timer-state"; exit 0 ;;
  reboot)  echo reboot >> "\$CALLS"; exit 0 ;;
esac
exit 0
EOF

  cat > "$scratch/bin/dpkg-query" <<'EOF'
#!/bin/sh
# dpkg-query -W -f '${Version}' mori-update
printf '3\n'
EOF
  chmod +x "$scratch"/bin/*
}

# --- scenarios -------------------------------------------------------------
# The service, and the bus it lives on, are started by a generated script rather than
# by a quoted argument: the three programs have to share one session bus, and nested
# quoting is how a test ends up asserting something other than what it looks like.
write_runner() {
  local scratch=$1 polkit=$2 caller=$3 name=$4
  cat > "$scratch/run.sh" <<RUNNER
#!/usr/bin/env bash
set -Eeuo pipefail
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=$scratch/bus.sock

# The bus first, then the authority, then the service: the service takes the bus
# name at once and would otherwise fail to connect.
dbus-daemon --config-file=$scratch/bus.conf --fork
for _ in \$(seq 60); do
  [[ -S $scratch/bus.sock ]] && break
  sleep 0.1
done
[[ -S $scratch/bus.sock ]] || { echo "private system bus did not start" >&2; exit 1; }
chmod 777 $scratch/bus.sock

if [[ "$polkit" != none ]]; then
  MORI_POLKIT_FAKE=$polkit $python $authority &
  sleep 0.7
fi
$python $service &
service_pid=\$!
for _ in \$(seq 60); do
  if $python -c '
import sys
from dasbus.connection import SystemMessageBus
try:
    names = SystemMessageBus().get_proxy("org.freedesktop.DBus", "/org/freedesktop/DBus").ListNames()
except Exception:
    sys.exit(1)
sys.exit(0 if "org.mori.Services" in names else 1)
'; then
    break
  fi
  sleep 0.25
done
rc=0
if [[ "$caller" == root ]]; then
  $python $client $name || rc=\$?
else
  # A caller who is not root, on the same bus, with the same files: the case the
  # authorisation rules exist for.
  setpriv --reuid=65534 --regid=65534 --clear-groups env HOME=$scratch/tmp \
    $python $scratch/client.py $name || rc=\$?
fi
kill \$service_pid 2>/dev/null || true
wait \$service_pid 2>/dev/null || true
[[ -s $scratch/bus.pid ]] && kill \$(cat $scratch/bus.pid) 2>/dev/null || true
exit \$rc
RUNNER
}

run_scenario() {
  local name=$1 polkit=${2:-none} caller=${3:-root}
  local scratch log rc
  scratch="$(mktemp -d "$base_dir/mori-dbus-$name.XXXXXX")"
  log="$scratch/client.log"
  make_scratch "$scratch"
  : > "$scratch/calls"

  export MORI_DBUS_SCRATCH="$scratch"
  export MORI_UPDATE_BIN="$scratch/bin/mori-update"
  export MORI_SYSTEMCTL="$scratch/bin/systemctl"
  export MORI_DPKG_QUERY="$scratch/bin/dpkg-query"
  export MORI_OS_RELEASE="$scratch/etc/os-release"
  export MORI_UPDATE_CONFIG="$scratch/etc/mori-update/config.json"
  export TMPDIR="$scratch/tmp"

  cp "$client" "$scratch/client.py"
  chmod 755 "$scratch"
  chmod 755 "$scratch/client.py" "$scratch/run.sh" 2>/dev/null || true
  write_runner "$scratch" "$polkit" "$caller" "$name"
  chmod 755 "$scratch" "$scratch/client.py"
  if bash "$scratch/run.sh" > "$log" 2>&1; then rc=0; else rc=$?; fi

  cat "$log"
  local counts line
  line="$(grep -E '^mori-update D-Bus' "$log" | tail -1 || true)"
  counts="$(printf '%s' "$line" | sed -n 's/.*: \([0-9]*\) passed, \([0-9]*\) failed.*/\1 \2/p')"
  if [[ -n $counts ]]; then
    passed=$((passed + ${counts% *}))
    failed=$((failed + ${counts#* }))
  else
    bad "scenario $name produced no summary (exit $rc)"
  fi
  if [[ $rc -eq 0 ]]; then
    ok "scenario $name exited clean"
  else
    bad "scenario $name exited $rc"
  fi
  rm -rf "$scratch"
}

say "-- root caller, no polkit on the bus --"
run_scenario root
say "-- unprivileged caller, no polkit on the bus --"
run_scenario unprivileged none nobody
say "-- root caller, polkit refuses --"
run_scenario polkit-deny deny root
say "-- unprivileged caller, polkit grants --"
run_scenario polkit-grant grant nobody
say "-- unprivileged caller, polkit wants a password nobody was asked for --"
run_scenario polkit-challenge challenge nobody
say "-- unprivileged caller, polkit is there and cannot answer --"
run_scenario polkit-broken broken nobody

say ""
say "mori-update D-Bus: $passed passed, $failed failed"
if (( failed )); then exit 1; fi
exit 0
