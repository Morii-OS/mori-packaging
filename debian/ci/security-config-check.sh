#!/usr/bin/env bash
# The security configuration of what Mori ships, read out of the files themselves.
#
#   debian/ci/security-config-check.sh
#
# Every other suite in this directory asks what the updater *does*. This one asks who
# is allowed to make it do it, and on what terms, because those answers live in four
# configuration files that nothing else reads:
#
#   usr/share/polkit-1/actions/*.policy   who may ask the service to write to the system
#   etc/dbus-1/system.d/*.conf            who may own the bus name and send to it
#   debian/mori-update.{service,timer}    what runs unattended, and sandboxed how
#   etc/mori-update/config.json           which archive, suite and architecture it trusts
#
# A mistake in any of them is invisible on a development machine. An action left at
# allow_active=yes means any process in the open session can trigger it; a wildcard
# <allow own=> means a user process can answer Mori Settings with invented versions; a
# dropped ProtectSystem= means the unattended check can write anywhere. None of those
# fail a build, and all of them are the class of defect Gate E was opened for - the
# installer service that erased a disk for whoever was logged in.
#
# The rules are therefore stated as assertions, and the reason each one is here is
# written beside it. Where a permission is deliberately loose, the assertion says so and
# pins the loose end: cancel needs no password, so nothing that runs apt or systemctl
# may be granted the same way.
#
# What is real: the files read are the ones the package installs, and when a built
# .deb is present its packaged modes, owners and file list are read from the archive
# rather than from the copy in the tree, because a dh_install rule can change both.
#
# What is not tested here: whether polkit and the bus behave as configured on a running
# system. That is debian/ci/test-mori-update-dbus.sh, which starts a real bus and refuses
# a caller that is not entitled.
set -Eeuo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tree="$(cd "$here/../.." && pwd)"
updater_dir="$tree/debian/mori-update"
policy_dir="$updater_dir/usr/share/polkit-1/actions"
bus_dir="$updater_dir/etc/dbus-1/system.d"

update_deb="${MORI_UPDATE_DEB:-$(ls -1v "$tree"/debian/mori-update_*_all.deb 2>/dev/null | tail -1)}"

passed=0
failed=0
say() { printf '%s\n' "$*"; }
ok() { passed=$((passed + 1)); say "  ok    $*"; }
bad() { failed=$((failed + 1)); say "  FAIL  $*"; }
note() { say "        $*"; }

# grep -q exits at the first match and closes the pipe on its writer, which under
# pipefail turns a successful search into a failed command. Content first, match second.
# Called with one argument the content arrives on stdin, which is how the herestring
# calls below read a variable.
has() {
  if (( $# > 1 )); then
    grep -Eq -- "$1" <<<"$2"
  else
    grep -Eq -- "$1"
  fi
}
reads() { grep -Eiq -- "$1" "$2"; }

say "== the updater ships the files this gate reads =="
for required in "$policy_dir/org.mori.services.softwareupdate.policy" \
                "$bus_dir/org.mori.Services.conf" \
                "$tree/debian/mori-update/debian/mori-update.service" \
                "$tree/debian/mori-update/debian/mori-update.timer" \
                "$updater_dir/etc/mori-update/config.json" \
                "$updater_dir/usr/lib/systemd/system/mori-update-dbus.service" \
                "$updater_dir/usr/sbin/mori-update" \
                "$updater_dir/usr/lib/mori-update/mori-update-service"; do
  if [[ -s "$required" ]]; then
    ok "$(realpath -m --relative-to="$tree" "$required") is present"
  else
    bad "$(realpath -m --relative-to="$tree" "$required") is missing or empty"
  fi
done

# ---------------------------------------------------------------- polkit
say
say "== polkit: who may make the updater write to the system =="

# A program that can change the system. An action annotated with one of these must never
# be granted to whatever process holds the session, because "the screen is unlocked" is
# not consent to install packages - it is the state a stolen laptop is in.
WRITE_PROGRAMS='/usr/sbin/mori-update|/usr/bin/apt|/usr/bin/dpkg|/usr/bin/systemctl|/usr/bin/apt-get'

actions="$(python3 - "$policy_dir" <<'PY'
import glob, os, sys, xml.etree.ElementTree as ET

out, bad_xml = [], []
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.policy"))):
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as exc:
        print("UNPARSEABLE %s: %s" % (path, exc))
        continue
    for action in root.findall("action"):
        defaults = action.find("defaults")
        fields = {} if defaults is None else {c.tag: (c.text or "").strip() for c in defaults}
        execpath = ""
        for ann in action.findall("annotate"):
            if ann.get("key") == "org.freedesktop.policykit.exec.path":
                execpath = (ann.text or "").strip()
        out.append("|".join([os.path.basename(path), action.get("id") or "?",
                             fields.get("allow_any", "-"), fields.get("allow_inactive", "-"),
                             fields.get("allow_active", "-"), execpath]))
print("\n".join(out))
PY
)"

if has '^UNPARSEABLE' "$actions"; then
  bad "every polkit action file parses"
  sed -n 's/^UNPARSEABLE /      /p' <<<"$actions" >&2
else
  ok "every polkit action file parses"
fi

rows="$(grep -v '^UNPARSEABLE' <<<"$actions" | sed '/^$/d' || true)"
count="$(wc -l <<<"$rows" | tr -d ' ')"
if [[ "$count" -gt 0 ]]; then
  ok "$count polkit actions read"
else
  bad "no polkit actions found in $policy_dir"
fi

# allow_any=yes means any caller at all, including a remote or inactive session, gets the
# action without a password. Nothing in a desktop product earns that. Field 3 is
# allow_any; the values are compared, not grepped, because a pattern like "yes" as a
# substring also matches the word inside a description.
unknown="$(awk -F'|' '$3 !~ /^(auth_admin|auth_admin_keep|auth_self|auth_self_keep|yes|no|im_admin)$/ { print "      " $2 " allow_any=" $3 }' <<<"$rows")"
if [[ -n "$unknown" ]]; then
  bad "every allow_any value is one polkit understands"
  printf '%s\n' "$unknown" >&2
else
  ok "every allow_any value is one polkit understands"
fi

any_yes="$(awk -F'|' '$3 == "yes" { print "      " $2 " allow_any=yes" }' <<<"$rows")"
if [[ -n "$any_yes" ]]; then
  bad "no action allows without an administrator for any caller"
  printf '%s\n' "$any_yes" >&2
else
  ok "no action allows without an administrator for any caller"
fi

# The rule that matters: an action wired to a program that writes to the system must ask
# for an administrator. This is Gate E's S-1 shape - a privileged helper whose
# allow_active was "yes" so any process in the session could call it.
offenders="$(awk -F'|' -v re="$WRITE_PROGRAMS" \
  '$6 ~ re && $5 !~ /^auth_admin/ { print "      " $2 " allow_active=" $5 " exec=" $6 }' <<<"$rows")"
if [[ -n "$offenders" ]]; then
  bad "no write-capable action is granted to the active session alone"
  printf '%s\n' "$offenders" >&2
else
  ok "no write-capable action is granted to the active session alone"
fi

# What is loose, on purpose, is listed so it stays a decision rather than an oversight.
# Cancelling a transaction installs nothing: it stops apt, and the updater is built to
# recover from an interrupted run. Every other action asks.
loose="$(awk -F'|' '$5 == "yes" && $6 == "" { print $2 }' <<<"$rows" | sort | tr '\n' ' ')"
if [[ "$loose" == "org.mori.services.softwareupdate.cancel " ]]; then
  ok "the only password-free action is cancel, and it runs no program"
else
  bad "expected exactly one password-free action (cancel, no exec.path); found: ${loose:-none}"
fi

# An action with no <defaults> is a policy nobody checked; auth_admin reads as a typo for
# auth_admin_keep and both are easy to lose in a rename.
missing="$(awk -F'|' '$3 == "-" || $4 == "-" || $5 == "-" { print "      " $2 }' <<<"$rows")"
if [[ -n "$missing" ]]; then
  bad "every action states allow_any, allow_inactive and allow_active"
  printf '%s\n' "$missing" >&2
else
  ok "every action states allow_any, allow_inactive and allow_active"
fi

# The service consults polkit by these exact ids; an action renamed here would make the
# service refuse a caller who is entitled, or - worse - ask about an id nothing defines.
granted="$(grep -oE 'org\.mori\.services\.softwareupdate\.[a-z]+' "$updater_dir/usr/lib/mori-update/mori-update-service" | sort -u || true)"
declared="$(awk -F'|' '{ print $2 }' <<<"$rows" | sort -u)"
undeclared="$(comm -23 <(printf '%s\n' "$granted") <(printf '%s\n' "$declared") | sed '/^$/d' || true)"
if [[ -n "$undeclared" ]]; then
  bad "every action the service asks about is declared in the policy"
  sed 's/^/      /' <<<"$undeclared" >&2
else
  ok "every action the service asks about is declared in the policy"
fi

# ---------------------------------------------------------------- D-Bus
say
say "== D-Bus: who may own the name and who may talk to it =="

bus="$(cat "$bus_dir/org.mori.Services.conf")"

# A user process that could own org.mori.Services would answer Mori Settings with versions
# it made up, and the page is the thing a person trusts before they install anything. The
# file is parsed rather than grepped so that an allow-own inside the root policy block
# cannot be confused with one in the default context.
own="$(python3 - "$bus_dir/org.mori.Services.conf" <<'PY'
import sys, xml.etree.ElementTree as ET
try:
    root = ET.parse(sys.argv[1]).getroot()
except ET.ParseError as exc:
    print("UNPARSEABLE|%s" % exc)
    raise SystemExit(0)
for policy in root.findall("policy"):
    who = " ".join("%s=%s" % (k, v) for k, v in sorted(policy.attrib.items())) or "policy"
    for child in policy:
        if child.tag in ("allow", "deny") and child.get("own"):
            print("%s|%s|%s" % (who, child.tag, child.get("own")))
PY
)"
if has '^UNPARSEABLE' "$own"; then
  bad "the bus policy parses as XML"
else
  ok "the bus policy parses as XML"
fi
grants="$(grep '|allow|org\.mori\.Services$' <<<"$own" | sed 's/^/      /' || true)"
if [[ "$grants" == "      user=root|allow|org.mori.Services" && "$(grep -c '|allow|org\.mori\.Services$' <<<"$own")" == "1" ]]; then
  ok "only root may own org.mori.Services"
else
  bad "only root may own org.mori.Services"
  [[ -n "$grants" ]] && printf '%s\n' "$grants" >&2
fi

if has '<deny[[:space:]]+own="org\.mori\.Services"' <<<"$bus"; then
  ok "the default context is explicitly denied ownership"
else
  bad "the default context is explicitly denied ownership: without the deny, the absence of an allow is a default, not a rule"
fi

# Wildcards on a system bus are how a service ends up reachable by everything: a
# send_interface="*" or a busname wildcard lets any client address any method, including
# ones added later without anyone revisiting this file.
if has 'send_destination="\*"' <<<"$bus" || has 'send_interface="org\.freedesktop\.DBus\.[Aa]ll"' <<<"$bus" || has 'own="org\.mori\.\*"' <<<"$bus"; then
  bad "no wildcard grants on the bus"
else
  ok "no wildcard grants on the bus"
fi

# Send is open to any user, deliberately: the read-only properties are the state of the
# machine a person is using. The write methods are gated by polkit inside the service.
# So the interface that carries the write methods must be reachable, and the service must
# be the one checking. Pin both halves.
if has 'send_interface="org\.mori\.Services\.SoftwareUpdate"' <<<"$bus"; then
  ok "any user may reach org.mori.Services.SoftwareUpdate, which the service gates per call"
else
  bad "any user may reach org.mori.Services.SoftwareUpdate: without it the Settings page cannot read anything"
fi
if reads 'polkit' "$updater_dir/usr/lib/mori-update/mori-update-service" \
   && reads 'org\.mori\.services\.softwareupdate\.' "$updater_dir/usr/lib/mori-update/mori-update-service"; then
  ok "the service consults polkit itself rather than trusting the bus policy"
else
  bad "the service consults polkit itself rather than trusting the bus policy"
fi

# ---------------------------------------------------------------- systemd
say
say "== systemd: what runs unattended, and how far it is fenced in =="

check_unit="$(cat "$tree/debian/mori-update/debian/mori-update.service")"
dbus_unit="$(cat "$updater_dir/usr/lib/systemd/system/mori-update-dbus.service")"
timer_unit="$(cat "$tree/debian/mori-update/debian/mori-update.timer")"

# The unattended check runs as root with no human in the loop. Anything in its ExecStart
# that installs a package is an unrequested change to the system on a product whose only
# recovery path is the previous kernel in the GRUB menu.
if has 'ExecStart=.*/usr/sbin/mori-update ([a-z]+)' <<<"$check_unit"; then
  verb="$(sed -n 's|.*ExecStart=/usr/sbin/mori-update \([a-z]*\).*|\1|p' <<<"$check_unit")"
  if [[ "$verb" == @(run|check|status) ]]; then
    ok "the unattended service only reads: ExecStart=mori-update $verb"
  else
    bad "the unattended service must not change the system: ExecStart=mori-update $verb"
  fi
else
  bad "the unattended service names mori-update in ExecStart"
fi

# A oneshot that can write to / cannot be trusted to nothing. ProtectSystem=full (or
# strict) makes the package and configuration directories read-only for the check, so a
# compromised index cannot make the timer install anything even in principle.
for key in ProtectSystem PrivateTmp NoNewPrivileges UMask; do
  if has "^$key=" <<<"$check_unit"; then
    ok "the unattended check sets $key ($(sed -n "s/^$key=//p" <<<"$check_unit" | head -1))"
  else
    bad "the unattended check sets $key: a root process reached by the network without it"
  fi
done
if ! has 'ProtectSystem=(full|strict)' <<<"$check_unit"; then
  bad "the unattended check makes the system directories read-only, not just the tmp"
else
  ok "the unattended check makes the system directories read-only"
fi

# The D-Bus service does write to the system by design, so the assertions on it are about
# who it is, not what it is fenced from: root-owned unit, absolute path, bus-activated and
# not permanently enabled.
if has 'ExecStart=/usr/lib/mori-update/mori-update-service' <<<"$dbus_unit" \
   && ! has 'ExecStart=[^/]' <<<"$dbus_unit"; then
  ok "the bus service starts an absolute path inside /usr/lib"
else
  bad "the bus service starts an absolute path inside /usr/lib: a relative ExecStart is resolved by the unit's working directory"
fi
if has 'BusName=org\.mori\.Services' <<<"$dbus_unit" && has 'own="org\.mori\.Services"' <<<"$bus"; then
  ok "the unit's BusName is the name the bus policy lets root own"
else
  bad "the unit's BusName matches the bus policy"
fi
if has 'PrivateTmp=yes' <<<"$dbus_unit"; then
  ok "the bus service gets a private /tmp"
else
  bad "the bus service gets a private /tmp: it runs apt, whose temp files a user could otherwise pre-seed"
fi
if has 'UMask=0(00[0-7]|027|077)' <<<"$dbus_unit"; then
  ok "the bus service sets a UMask ($(sed -n 's/^UMask=//p' <<<"$dbus_unit"))"
else
  bad "the bus service sets a UMask that does not make files world-writable"
fi
if has '^\[Install\]' <<<"$dbus_unit"; then
  bad "the bus service is not enabled at install: a root process kept running on machines that never open the page is a standing attack surface"
else
  ok "the bus service is bus-activated and not enabled at install"
fi

# The timer is what runs without anybody there, so it may not be pointed at anything that
# installs. Unit= must name the read-only check, and it must not be an apt or a reboot.
unit_target="$(sed -n 's/^Unit=//p' <<<"$timer_unit" | head -1)"
if [[ "$unit_target" == "mori-update.service" ]]; then
  ok "the timer starts only the read-only check ($unit_target)"
else
  bad "the timer starts only the read-only check, found Unit=${unit_target:-unset}"
fi
if has 'Persistent=true' <<<"$timer_unit" && has 'RandomizedDelaySec=' <<<"$timer_unit"; then
  ok "the timer catches up after downtime and spreads its requests"
else
  bad "the timer catches up after downtime and spreads its requests"
fi

# ---------------------------------------------------------------- config
say
say "== the archive this updater trusts =="

config="$(cat "$updater_dir/etc/mori-update/config.json")"
if ! python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$updater_dir/etc/mori-update/config.json"; then
  bad "etc/mori-update/config.json parses"
else
  ok "etc/mori-update/config.json parses"
fi

read -r c_suite c_arch c_comp <<<"$(python3 - "$updater_dir/etc/mori-update/config.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
print(cfg.get("suite", "-"), cfg.get("architecture", "-"), cfg.get("component", "-"))
PY
)"
want_arch="amd64"
# Which archive an installed machine follows is written down twice on that machine, and both
# halves have to answer the same question: /etc/mori-update/config.json, which the updater
# reads, and the Suites: field of the apt source mori-archive-keyring installs, which apt
# reads. mori-update's sources_from() looks for an apt source naming exactly its own suite and
# refuses to update when it finds none, so a machine whose two answers differ is a machine
# that cannot be updated at all. That pairing is the one checked here, because both files are
# installed on the same system and one of them is what the trust anchor points at.
#
# What is deliberately not required is that the updater's suite equal the suite
# debian/release-info happens to be staged for. That file describes the release a publish
# writes into an index - 1.4.1 names trixie-stable - while the shipped suite says what a
# machine should follow by default, and someone already on nightly has to leave nightly by an
# act rather than by an update landing on their disk. The two differing is the design of
# channels, not a hole in the configuration; what must not differ is the updater and the apt
# source standing on the same machine.
keyring_sources="$tree/debian/mori-archive-keyring/etc/apt/sources.list.d/mori-os.sources"
k_suite="$(awk '/^Suites:/{print $2}' "$keyring_sources" 2>/dev/null | head -1)"
published_suites=" trixie-stable trixie-prerelease trixie-nightly "
if [[ -z "$k_suite" ]]; then
  bad "the shipped apt source names the suite a fresh install follows"
elif [[ "$c_suite" == "$k_suite" ]]; then
  ok "the updater and the shipped apt source name the same suite ($c_suite)"
else
  bad "the updater and the shipped apt source name different suites: config.json says $c_suite," \
      "mori-os.sources says $k_suite. The updater finds no source for its own suite and refuses to update"
fi
if [[ "$published_suites" == *" $c_suite "* ]]; then
  ok "the suite a fresh install follows ($c_suite) is one Mori publishes"
else
  bad "the suite a fresh install follows is one Mori publishes, found '${c_suite:-none}'"
fi

# The pair a publish stamps into the signed index, checked the way mori-update reads it: the
# updater compares the channel in the index with the suite its own apt source names and stops
# when the two disagree, so a release staged as one channel for another suite's index is an
# archive every machine on that suite declines to install from.
want_suite="$(sed -n 's/^suite:[[:space:]]*//p' "$tree/debian/release-info" 2>/dev/null | head -1)"
want_channel="$(sed -n 's/^channel:[[:space:]]*//p' "$tree/debian/release-info" 2>/dev/null | head -1)"
case "$want_suite" in
  trixie-stable) expected_channel=stable ;;
  trixie-prerelease) expected_channel=prerelease ;;
  trixie-nightly) expected_channel=nightly ;;
  *) expected_channel= ;;
esac
if [[ -z "$want_suite" ]]; then
  bad "debian/release-info names the suite its release publishes into"
elif [[ -z "$expected_channel" ]]; then
  bad "debian/release-info stages a release for suite $want_suite, which Mori does not publish"
elif [[ -n "$want_channel" && "$want_channel" != "$expected_channel" ]]; then
  bad "debian/release-info stages channel $want_channel for suite $want_suite, which is the $expected_channel channel"
else
  ok "the staged release names channel ${want_channel:-$expected_channel} for suite $want_suite"
fi
if [[ "$c_arch" == "$want_arch" ]]; then
  ok "the updater is configured for $want_arch only"
else
  bad "the updater is configured for $want_arch only, found '${c_arch:-none}'. Mori ships AMD64 and nothing else"
fi
if [[ "$c_comp" == "main" ]]; then
  ok "the updater reads component main only"
else
  bad "the updater reads component main only, found '${c_comp:-none}'"
fi

# A credential in a world-readable configuration file on every installed machine is the
# mistake the rename-parity and secret scans already refuse elsewhere; the archive is
# anonymous by design, so anything that looks like authorisation here is wrong.
if has 'BEGIN [A-Z]+ PRIVATE KEY|BEGIN [A-Z]+ PUBLIC KEY|[Aa]ccess[Kk]ey|[Tt]oken|[Pp]assword|[Ss]ecret' "$config"; then
  bad "the updater configuration holds no credential"
else
  ok "the updater configuration holds no credential"
fi

# The default must be that nothing installs without a person asking. config.json is the
# shipped answer, and "automatic": true would make the daily timer an unattended upgrade.
if has '"automatic"[[:space:]]*:[[:space:]]*true' "$config"; then
  bad "the shipped configuration does not install anything unattended"
else
  ok "the shipped configuration does not install anything unattended"
fi

# No way to turn verification off. The updater has a verify command and refuses unsigned
# indexes; a configuration key that disabled either would be an insecure fallback, which
# is the thing Phase 2 says must not exist.
for forbidden in allow_unsigned unsigned_insecure skip_verify insecure_no_verify allow_http; do
  if has "\"$forbidden\"" "$config"; then
    bad "no configuration key disables verification ($forbidden)"
  fi
done
ok "no configuration key can turn signature verification off"

# ---------------------------------------------------------------- the built package
say
say "== what the built .deb actually contains =="

if [[ -z "$update_deb" || ! -f "$update_deb" ]]; then
  say "  --  no built .deb found; run: bash debian/build.sh mori-update"
  say "      The mode and ownership checks below are skipped, and they are the reason"
  say "      debian/ci/release-gates.sh refuses a release run without the artifacts."
else
  say "  read from $(basename "$update_deb")"
  tar_listing="$(dpkg-deb --fsys-tarfile "$update_deb" | tar -tv 2>/dev/null || true)"

  # setuid and setgid binaries in a desktop image are a standing local root, and Mori
  # needs none: the privileged work goes through a root service gated by polkit. The mode
  # is read by position - index 4 is the owner's execute bit and index 7 the group's - so
  # an "s" appearing in a filename cannot be mistaken for a permission.
  suid="$(awk '$1 ~ /^[-dl]/ && (substr($1,4,1) ~ /[sS]/ || substr($1,7,1) ~ /[sS]/) { print "      " $1 " " $NF }' <<<"$tar_listing")"
  if [[ -n "$suid" ]]; then
    bad "no setuid or setgid file in the package"
    printf '%s\n' "$suid" >&2
  else
    ok "no setuid or setgid file in the package"
  fi

  # A world-writable file owned by root is a path to code execution as root, because
  # whoever edits it is editing what a root service runs. A directory with the sticky bit
  # (drwxrwxrwt, what /tmp looks like) is the one writable-by-all mode that is correct, and
  # this package ships no such path.
  world="$(awk '$1 ~ /^[-d]/ && substr($1,10,1) == "w" { print "      " $1 " " $NF }' <<<"$tar_listing")"
  if [[ -n "$world" ]]; then
    bad "no world-writable file or directory in the package"
    printf '%s\n' "$world" >&2
  else
    ok "no world-writable file or directory in the package"
  fi

  # tar -tv lists "mode owner/group size date time path": read the mode and the owner
  # out of the archive listing rather than the tree, since a rules file can change either.
  # `|| true` because a path that is not in the package is an answer, not an error: this
  # script runs under set -e and pipefail, and a grep that finds nothing would otherwise
  # end the run at the line below the last one printed.
  entry_of() { grep -F " $1" <<<"$tar_listing" | head -1 || true; }
  mode_of() { awk '{ print $1 }' <<<"$(entry_of "$1")"; }
  owner_of() { awk '{ print $2 }' <<<"$(entry_of "$1")"; }

  # entry_any <path...>: the first of several candidate paths that the package does carry,
  # printed as "<path>\t<listing line>", or nothing at all. debhelper installs
  # a systemd unit under /usr/lib/systemd/system on a merged-usr host and under
  # /lib/systemd/system on an older one, so which path is right depends on the machine that
  # ran the build. Asking for one of them by name would mean the check quietly stopped
  # existing the moment Mori was built somewhere else.
  entry_any() {
    local path line
    for path in "$@"; do
      if [[ -z "$path" ]]; then
        continue
      fi
      line="$(entry_of "$path")"
      if [[ -n "$line" ]]; then
        printf '%s\t%s\n' "$path" "$line"
        return 0
      fi
    done
    return 0
  }
  group_writable() {
    # The type letter and the owner triad are not what is being asked about: a regular
    # file -rw-r--r-- is writable by its owner and that is correct. Group and other bits
    # start at index 4. A symlink's own mode is always 777 and means nothing.
    [[ "${1:0:1}" != l ]] && [[ "${1:4}" == *w* ]]
  }

  # The privileged entry points must be root-owned and not writable by a group, or the
  # polkit gate above protects a file a user can rewrite. These two are not optional: a
  # package that stopped carrying them would leave the updater running from nowhere, and
  # the only thing a reader would see is a green gate.
  for path in ./usr/sbin/mori-update ./usr/lib/mori-update/mori-update-service; do
    if [[ -z "$(entry_of "$path")" ]]; then
      bad "$path is in the package"
      continue
    fi
    mode="$(mode_of "$path")"
    if [[ "$(owner_of "$path")" == "root/root" ]] && ! group_writable "$mode"; then
      ok "$path is root-owned and not writable past the owner ($mode)"
    else
      bad "$path must be root-owned and not writable past the owner: $(owner_of "$path") $mode"
    fi
  done

  # The bus and polkit configuration has to be readable by the daemons that parse it and
  # writable by nobody but root, or a user can widen their own permissions. The two systemd
  # units are named by both install locations a Debian build can produce, and a unit found
  # in neither is a failure rather than a skip.
  for spec in "org.mori.Services.conf|./etc/dbus-1/system.d/org.mori.Services.conf" \
              "org.mori.services.softwareupdate.policy|./usr/share/polkit-1/actions/org.mori.services.softwareupdate.policy" \
              "mori-update-dbus.service|./usr/lib/systemd/system/mori-update-dbus.service|./lib/systemd/system/mori-update-dbus.service" \
              "mori-update.service|./usr/lib/systemd/system/mori-update.service|./lib/systemd/system/mori-update.service"; do
    label="${spec%%|*}"
    candidates="${spec#*|}"
    IFS='|' read -r -a paths <<<"$candidates"
    found="$(entry_any "${paths[@]}")"
    if [[ -z "$found" ]]; then
      bad "$label is in the package"
      note "looked for it at: ${candidates//|/   and }"
      continue
    fi
    path="${found%%$'\t'*}"
    line="${found#*$'\t'}"
    mode="$(awk '{ print $1 }' <<<"$line")"
    owner="$(awk '{ print $2 }' <<<"$line")"
    if [[ "$owner" == "root/root" ]] && ! group_writable "$mode"; then
      ok "$label is root-owned and not group- or world-writable ($mode, $path)"
    else
      bad "$label must be root-owned and not writable past the owner: $owner $mode ($path)"
    fi
  done

  # A shipped configuration file a user can edit is a privilege boundary that does not
  # hold, whatever the policy above says about who may call what.
  writable="$(while read -r line; do
                mode="$(awk '{ print $1 }' <<<"$line")"
                path="$(awk '{ print $NF }' <<<"$line")"
                case "$path" in ./etc/*|./usr/share/polkit-1/*|./usr/lib/mori-update/*|./usr/sbin/*|./lib/systemd/*|./usr/lib/systemd/*)
                  [[ "${mode:0:1}" != l ]] && { [[ "${mode:4}" == *w* || "$(awk '{print $2}' <<<"$line")" != "root/root" ]]; } && printf '      %s %s\n' "$mode" "$path" ;;
                esac
              done <<<"$tar_listing"; true)"
  if [[ -n "$writable" ]]; then
    bad "no privileged configuration file in the package is group- or world-writable"
    printf '%s\n' "$writable" >&2
  else
    ok "no privileged configuration file in the package is group- or world-writable"
  fi

  # The archive line the package installs must be HTTPS and signed-by. A deb http:// URL,
  # or a signed-by-free entry on a modern apt, is exactly the insecure fallback Phase 2
  # prohibits, and this file is copied onto every machine by the image build.
  sources="$(dpkg-deb --fsys-tarfile "$update_deb" | tar -xO --wildcards './etc/apt/sources.list.d/*.sources' 2>/dev/null || true)"
  if [[ -n "$sources" ]]; then
    if has 'URIs: http://[^l]' <<<"$sources"; then
      bad "the shipped archive entry is not plain HTTP"
    else
      ok "the shipped archive entry is HTTPS"
    fi
    if has 'Signed-By:' <<<"$sources"; then
      ok "the shipped archive entry names the keyring it trusts"
    else
      bad "the shipped archive entry names a keyring: without Signed-By apt treats the archive as trusted by the web of trust, which is not a Mori key Mori can rotate"
    fi
  else
    say "  --  the updater package carries no apt source; mori-archive-keyring or the image does. Checked by test-iso-archive.sh."
  fi
fi

# ---------------------------------------------------------------- summary
say
say "----------------------------------------"
say "security configuration: $passed passed, $failed failed"
if (( failed > 0 )); then
  say "refusing: a permission Mori did not choose is a permission Mori does not control"
  exit 1
fi
