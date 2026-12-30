#!/usr/bin/env python3
"""One scenario of the Mori Settings contract, exercised over a real bus.

Called by debian/ci/test-mori-update-dbus.sh inside dbus-run-session, with the
service already reachable through the environment the script exported. It is a
client and nothing else: it reads properties, calls methods, waits for the state
the updater reports, and says what it saw. The assertions are the ones that matter
for the page rather than a count of lines, because a page cannot tell the
difference between an absent property and an empty one, and both are bugs.
"""

import json
import os
import re
import subprocess
import sys
import time

from dasbus.connection import SessionMessageBus, SystemMessageBus
from dasbus.error import DBusError

BUS_NAME = 'org.mori.Services'
OBJECT_PATH = '/org/mori/Services/SoftwareUpdate'
INTERFACE = 'org.mori.Services.SoftwareUpdate'
NOT_AUTHORIZED = 'org.mori.Services.Error.NotAuthorized'

SCRATCH = os.environ['MORI_DBUS_SCRATCH']

passed = 0
failed = 0


def ok(what):
    global passed
    passed += 1
    print('  ok    %s' % what)


def bad(what):
    global failed
    failed += 1
    print('  FAIL  %s' % what)


def check(condition, what):
    ok(what) if condition else bad(what)


def says(pattern, text):
    return bool(re.search(pattern, text or ''))


def wait_for(proxy, attribute, predicate, limit=25.0):
    """Poll a property until it answers, because the service works in a thread."""
    deadline = time.time() + limit
    value = None
    while time.time() < deadline:
        value = getattr(proxy, attribute)
        if predicate(value):
            return True, value
        time.sleep(0.1)
    return False, value


def calls_file():
    path = os.path.join(SCRATCH, 'calls')
    if not os.path.exists(path):
        return ''
    with open(path, encoding='utf-8') as handle:
        return handle.read()


def status_path():
    with open(os.path.join(SCRATCH, 'etc/mori-update/config.json'), encoding='utf-8') as handle:
        return json.load(handle)['status_file']


def write_status(payload):
    path = status_path()
    with open(path, 'w', encoding='utf-8') as handle:
        json.dump(payload, handle, indent=1, sort_keys=True)


def history_lines():
    with open(os.path.join(SCRATCH, 'var/lib/mori-update/history.jsonl'), encoding='utf-8') as handle:
        return [line for line in handle.read().splitlines() if line.strip()]


def fixture(name):
    with open(os.path.join(SCRATCH, 'fixture', name), encoding='utf-8') as handle:
        return json.load(handle)


def main():
    scenario = sys.argv[1]
    # The same bus the service publishes itself on, so a test that ran on the session
    # bus would not be testing the interface Mori Settings is allowed to reach.
    bus = SessionMessageBus() if os.environ.get('MORI_DBUS_SESSION') else SystemMessageBus()
    if not bus.check_connection():
        bad('there is no bus to connect to')
        return 1
    proxy = bus.get_proxy(BUS_NAME, OBJECT_PATH, INTERFACE)
    properties = bus.get_proxy(BUS_NAME, OBJECT_PATH, 'org.freedesktop.DBus.Properties')

    # --- present on the bus ------------------------------------------------
    check(owned(bus), '%s is owned, by activation or by the unit' % BUS_NAME)
    introspect = bus.get_proxy(BUS_NAME, OBJECT_PATH, 'org.freedesktop.DBus.Introspectable')
    xml = introspect.Introspect()
    check('name="%s"' % INTERFACE in xml, 'the object advertises %s' % INTERFACE)
    for member in ('State', 'Pending', 'Phase', 'Progress', 'CanCancel', 'Error', 'LastCheck',
                   'Archive', 'Suite', 'Architecture', 'Fingerprint', 'Signer', 'KeyExpires',
                   'Bytes', 'Product', 'Version', 'UpdaterVersion', 'IndexSha256',
                   'RestartNeeded', 'Automatic', 'History', 'Recovery',
                   'Release', 'PendingDetails', 'SecurityCount', 'Behind', 'Broken',
                   'BrokenUnknown', 'Channel', 'Notes'):
        # Attribute order is the bus's business, not ours: GDBus writes type before
        # name and dasbus writes it the other way round.
        check(re.search(r'<property[^>]*\bname="%s"' % member, xml) is not None,
              'the interface publishes %s' % member)
    for member in ('Refresh', 'Check', 'Update', 'Cancel', 'Restart', 'SetAutomatic'):
        check(re.search(r'<method[^>]*\bname="%s"' % member, xml) is not None,
              'the interface offers %s()' % member)

    if scenario == 'root':
        read_only(proxy, properties)
        drives_updater(proxy)
        authorise(proxy)
        blocked_by_the_updater(proxy)
    elif scenario == 'unprivileged':
        refuses(proxy)
    elif scenario == 'polkit-deny':
        refused_by_polkit(proxy)
    elif scenario == 'polkit-grant':
        granted_by_polkit(proxy)
    elif scenario == 'polkit-challenge':
        challenged_by_polkit(proxy)
    elif scenario == 'polkit-broken':
        broken_authority(proxy)
    else:
        bad('unknown scenario %s' % scenario)

    print('\nmori-update D-Bus (%s): %d passed, %d failed' % (scenario, passed, failed))
    return 1 if failed else 0


def owned(bus):
    try:
        dbus = bus.get_proxy('org.freedesktop.DBus', '/org/freedesktop/DBus')
        return BUS_NAME in dbus.ListNames()
    except Exception:                                          # noqa: BLE001
        return False


def read_only(proxy, properties):
    base = fixture('status.json')
    check(proxy.State == 'available', 'the state is what the status file said')
    check([row[0] for row in proxy.Pending] == [row['package'] for row in base['pending']],
          'the pending set names the packages the signed index offered')
    check(all(row[1] and row[2] for row in proxy.Pending),
          'each row carries the installed version and the version offered')
    check([int(row[3]) for row in proxy.Pending] == [row['size'] for row in base['pending']],
          'each row carries the download size')
    # The page has to name the release, not only count packages, and say which rows are
    # security fixes. Both come off the bus rather than out of the application.
    release = dict(proxy.Release)
    check(release.get('version') == '1.2.0', 'the signed index names the available release')
    check(release.get('name') == 'Mori OS 1.2.0 Validation', 'and gives it a human name')
    check(release.get('notes', '').startswith(
        'https://github.com/Morii-OS/mori-os/releases/tag/'),
          'the release notes link is Mori\'s own release page')
    check(release.get('channel') == 'nightly', 'the channel the page describes is the index\'s')
    details = [row for row in proxy.PendingDetails]
    check([row[0] for row in details] == [row['package'] for row in base['pending']],
          'the detailed rows are the same packages in the same order')
    check([row[3] for row in details] == [row['summary'] for row in base['pending']],
          'each row carries its one-line description')
    check([bool(row[4]) for row in details] == [row['security'] for row in base['pending']],
          'each row says whether Mori flagged it as a security fix')
    check([row[5] for row in details] == [row['security_note'] for row in base['pending']],
          'a security row carries the reason, and a plain row carries nothing')
    check(int(proxy.SecurityCount) == base['security'],
          'the security count the page shows is the updater\'s')
    check([row[0] for row in proxy.Behind] == [row['package'] for row in base['behind']],
          'packages installed ahead of the archive are listed rather than hidden')
    check(proxy.Broken == [], 'a consistent package database reports nothing broken')
    check(proxy.BrokenUnknown == '', 'and says no reason, because there was none')
    check(int(proxy.Bytes) == base['bytes'], 'the total is the sum of the pending sizes')
    check(proxy.Archive == base['archive'] and proxy.Suite == base['suite']
          and proxy.Architecture == base['architecture'],
          'the page can say which archive and suite the update comes from')
    # The channel the machine is on, and the channel the index called itself, are two
    # different answers and the page has to be able to show both: they disagree the moment
    # someone points a machine at another channel's suite.
    check(proxy.Channel == 'nightly', 'the page is told which channel this machine follows')
    check(dict(proxy.Release).get('channel') == 'nightly',
          'and which channel the offered release says it is')
    check(proxy.Fingerprint == base['fingerprint'] and proxy.Signer == base['signer'],
          'the key fingerprint and the signing key id come from the verified check')
    check(proxy.KeyExpires == base['key_expires'] and proxy.IndexSha256 == base['index_sha256'],
          'the key expiry and the index hash are reported as recorded')
    check(proxy.LastCheck == base['time'], 'the time of the check that produced this is shown')
    check(proxy.Product == 'Mori OS 1.0.1 (trixie)' and proxy.Version == '1.0.1',
          'the product version comes from os-release rather than from a constant')
    check(proxy.UpdaterVersion == '3', 'the updater version comes from the package database')
    check(proxy.Automatic is True, 'the daily timer is reported as enabled')
    check(len(proxy.History) == 1 and proxy.History[0][0] == '20261228T020000',
          'the history shows the records the updater wrote, newest first')
    check('package(s)' in proxy.History[0][3], 'a history row says what it changed')
    check(proxy.RestartNeeded is False, 'an apply from this boot does not ask for a reboot')
    check(says('fallback', proxy.Recovery), 'the recovery text is the updater\'s own boot report')
    check(proxy.Progress == -1 and proxy.CanCancel is False,
          'nothing is running, so no progress is claimed and there is nothing to cancel')

    # A page that only reads once goes stale; refresh has to pick up a new check.
    changed = dict(base, status='up-to-date', pending=[], bytes=0)
    write_status(changed)
    proxy.Refresh()
    deadline = time.time() + 10
    while time.time() < deadline and proxy.State != 'up-to-date':
        proxy.Refresh()
        time.sleep(0.2)
    check(proxy.State == 'up-to-date', 'refresh picks up a status file the timer rewrote')
    check(proxy.Pending == [], 'a system with nothing pending shows an empty list')

    # And a status file that reports a refusal is not shown as "up to date". It is also not an
    # error: nothing failed, the updater declined and said why, and the reason has to arrive as
    # something a page can put under a button rather than as a fault to diagnose.
    write_status(dict(base, status='blocked', notes=['the archive is not signed by the key']))
    proxy.Refresh()
    time.sleep(0.4)
    proxy.Refresh()
    check(proxy.State == 'blocked', 'a blocked check is refused rather than shown as up to date')
    check(any(says('not signed', note) for note in proxy.Notes),
          'the updater\'s own reason reaches the page as a note')
    check(proxy.Error == '', 'a refusal is not reported as a failure of the check')

    # The 1.1 updater writes a status file with none of these keys, and the 1.2 service
    # has to read it without inventing anything: an installed system gets its updates
    # from the archive before it ever gets a new updater, so this order is normal.
    legacy = {key: value for key, value in base.items()
              if key not in ('release', 'security', 'behind', 'broken', 'broken_unknown')}
    legacy['pending'] = [{'package': row['package'], 'from': row['from'],
                          'to': row['to'], 'size': row['size']}
                         for row in base['pending']]
    write_status(legacy)
    proxy.Refresh()
    time.sleep(0.4)
    proxy.Refresh()
    check(dict(proxy.Release) == {}, 'an index that named no release shows no release')
    check(int(proxy.SecurityCount) == 0 and proxy.Behind == [],
          'and no security count or behind set is claimed for it')
    check(all(not row[3] and not row[4] and not row[5] for row in proxy.PendingDetails),
          'the detail rows are present but empty rather than wrong')
    check([row[0] for row in proxy.PendingDetails] == [row[0] for row in proxy.Pending],
          'and they still name the same packages as the original Pending property')

    # A database that is not consistent is shown as it is, including the case where the
    # updater could not ask at all - "nothing broken" and "unknown" are different answers.
    write_status(dict(base, broken=['mori-desktop'], broken_unknown=''))
    proxy.Refresh()
    time.sleep(0.4)
    proxy.Refresh()
    check(list(proxy.Broken) == ['mori-desktop'],
          'a half-configured package reaches the page as the name dpkg gave')
    write_status(dict(base, broken=[], broken_unknown='dpkg-query could not read /var/lib/dpkg'))
    proxy.Refresh()
    time.sleep(0.4)
    proxy.Refresh()
    check(proxy.Broken == [] and says('could not read', proxy.BrokenUnknown),
          'an unreadable database is reported as unknown, not as clean')
    write_status(base)
    proxy.Refresh()
    time.sleep(0.4)

    # A record applied in an earlier boot is the only thing that can honestly say
    # "restart to finish", because this layout has no other way back.
    path = os.path.join(SCRATCH, 'var/lib/mori-update/history.jsonl')
    with open(path, encoding='utf-8') as handle:
        first = handle.read().splitlines()[0]
    foreign = json.loads(first)
    foreign['id'] = '20261228T030000'
    foreign['boot_id'] = '00000000-0000-0000-0000-000000000000'
    with open(path, 'a', encoding='utf-8') as handle:
        handle.write(json.dumps(foreign, sort_keys=True) + '\n')
    proxy.Refresh()
    got, state = wait_for(proxy, 'RestartNeeded', lambda value: value is True)
    check(got, 'an update applied in an earlier boot is reported as needing a restart')
    check(proxy.State == 'restart',
          'the state the page draws is "restart", not "up to date"')
    with open(path, 'w', encoding='utf-8') as handle:
        handle.write(first + '\n')
    write_status(base)
    proxy.Refresh()
    time.sleep(0.4)


def drives_updater(proxy):
    """The operations are the updater's commands, and the page sees them happen."""
    proxy.Check()
    got, state = wait_for(proxy, 'State', lambda value: value == 'available')
    check(got, 'a check runs the updater and comes back to the state the new file says')
    got, count = wait_for(proxy, 'Pending', lambda value: len(value) == 3)
    check(count if got else len(proxy.Pending), 'the check\'s answer replaces the old pending set')
    with open(os.path.join(SCRATCH, 'calls'), encoding='utf-8') as handle:
        check('check --json' in handle.read(), 'the service ran mori-update check, not its own copy')

    proxy.Update()
    got, phase = wait_for(proxy, 'Phase', lambda value: value == 'installing')
    check(got, 'the install reports the phase the updater\'s own output named')
    got, state = wait_for(proxy, 'State', lambda value: value == 'up-to-date')
    check(got, 'a completed install leaves the page up to date')
    check(proxy.CanCancel is False, 'a finished install has nothing to cancel')
    check(len(history_lines()) == 2, 'the install was recorded in the updater\'s history')
    with open(os.path.join(SCRATCH, 'calls'), encoding='utf-8') as handle:
        check('apply --yes' in handle.read(), 'the service ran mori-update apply --yes')
    check(os.path.exists(os.path.join(SCRATCH, 'var/lib/mori-update/applied')),
          'the updater ran the install rather than the service only reporting one')

    proxy.Restart()
    check('reboot' in calls_file(), 'restart asks systemd to reboot, which is all this layout offers')
    proxy.SetAutomatic(False)
    check(proxy.Automatic is False, 'turning the daily check off is visible to the page')
    proxy.SetAutomatic(True)
    check(proxy.Automatic is True, 'and turning it back on is too')


def authorise(proxy):
    """Cancel is offered while a download runs and refused once installation starts."""
    before = len(history_lines())
    # The previous run left the system up to date; the cancel tests need a pending
    # set to work on, so put the file back the way a fresh check would leave it.
    write_status(fixture('status.json'))
    proxy.Refresh()
    slow = os.path.join(SCRATCH, 'fixture', 'slow')
    with open(slow, 'w', encoding='utf-8') as handle:
        handle.write('slow')
    proxy.Update()
    got, cancelable = wait_for(proxy, 'CanCancel', lambda value: value is True)
    check(cancelable if got else proxy.CanCancel, 'a running download can be cancelled')
    proxy.Cancel()
    got, _state = wait_for(proxy, 'State', lambda value: value == 'error')
    check(got, 'cancelling ends the run and says so rather than pretending success')
    check(os.path.exists(os.path.join(SCRATCH, 'download-stopped')),
          'the updater process was stopped while it was still downloading')
    os.remove(slow)
    check(len(history_lines()) == before,
          'a cancelled run wrote no history record, because it changed nothing')

    # The same call once dpkg is running must not be allowed.
    marker = os.path.join(SCRATCH, 'fixture', 'slowinstall')
    write_status(fixture('status.json'))
    with open(marker, 'w', encoding='utf-8') as handle:
        handle.write('slowinstall')
    proxy.Update()
    got, _phase = wait_for(proxy, 'Phase', lambda value: value == 'installing')
    check(got, 'the install phase reaches the page from the updater\'s output')
    error = None
    try:
        proxy.Cancel()
        bad('cancelling an installation was accepted')
    except DBusError as raised:
        error = raised
        check(NOT_AUTHORIZED in getattr(error, 'dbus_name', ''),
              'cancelling an installation is refused as a D-Bus error, not as a crash')
        check(says('dpkg', str(error)),
              'the refusal says why: dpkg would be left for a person to finish')
    os.remove(marker)
    wait_for(proxy, 'State', lambda value: value in ('up-to-date', 'error'), limit=40)


def blocked_by_the_updater(proxy):
    """The updater refused, so the service says refused - not broken, not up to date.

    Exit status 2 is mori-update's own contract for "I stopped and here is the reason": no room
    on the disk, an index naming a channel this machine does not follow. A page that showed that
    as an error sends a person to look for a fault that does not exist, and a page that showed it
    as up to date hides an update that will not happen.
    """
    before = len(history_lines())
    write_status(dict(fixture('status.json'), status='available'))
    # An install earlier in this scenario left the marker; this is about whether *this* run
    # put anything on the system, so start from a state where nothing has.
    applied = os.path.join(SCRATCH, 'var/lib/mori-update/applied')
    if os.path.exists(applied):
        os.remove(applied)
    marker = os.path.join(SCRATCH, 'fixture', 'block-apply')
    with open(marker, 'w', encoding='utf-8') as handle:
        handle.write('block-apply')
    try:
        proxy.Update()
    except DBusError as error:
        bad('a refused install came back as a D-Bus error: %s' % error)
        return
    got, state = wait_for(proxy, 'State', lambda value: value in ('blocked', 'error'), limit=40)
    check(got and state == 'blocked',
          'a refusal by the updater is shown as blocked, not as an error (saw %s)' % state)
    check(any(says('free space', note) for note in proxy.Notes),
          'the updater\'s reason for refusing reaches the page as a note')
    check(proxy.Error == '', 'a refusal leaves no error to diagnose')
    check(not os.path.exists(applied), 'the refused install installed nothing')
    check(len(history_lines()) == before,
          'a run that installed nothing wrote no history record')
    os.remove(marker)
    write_status(fixture('status.json'))
    proxy.Refresh()
    got, state = wait_for(proxy, 'State', lambda value: value == 'available', limit=20)
    check(got, 'the refusal is gone once the archive answers again, rather than sticking')
    check(proxy.State == 'available' and proxy.Error == '',
          'a normal check leaves nothing refused and nothing wrong')


def refuses(proxy):
    """No polkit on this bus, and the caller is not root: nothing is permitted."""
    for name in ('Update', 'Restart'):
        try:
            getattr(proxy, name)()
            bad('%s() was accepted from an unprivileged caller' % name)
        except DBusError as error:
            text = getattr(error, 'dbus_name', '') + ' ' + str(error)
            check(NOT_AUTHORIZED in text, '%s() reports %s' % (name, NOT_AUTHORIZED))
            check(says('polkit|root', text), '%s() explains who is missing' % name)
    check(not os.path.exists(os.path.join(SCRATCH, 'var/lib/mori-update/applied')),
          'the refused install installed nothing')
    check('reboot' not in calls_file(), 'the refused restart did not reboot the machine')
    try:
        proxy.SetAutomatic(False)
        bad('SetAutomatic() was accepted from an unprivileged caller')
    except DBusError as error:
        check(NOT_AUTHORIZED in getattr(error, 'dbus_name', ''),
              'SetAutomatic() reports %s' % NOT_AUTHORIZED)
    check(proxy.Automatic is True, 'and the timer is still enabled, as it was')
    proxy.Check()
    got, state = wait_for(proxy, 'State', lambda value: value in ('available', 'up-to-date', 'error'))
    check(got, 'checking the archive is still allowed, because it changes nothing')


def refused_by_polkit(proxy):
    """polkit is on the bus and says no. Its answer is obeyed even for root."""
    for name in ('Update', 'Restart'):
        try:
            getattr(proxy, name)()
            bad('%s() went ahead while polkit was refusing' % name)
        except DBusError as error:
            check(NOT_AUTHORIZED in getattr(error, 'dbus_name', ''),
                  '%s() refused by polkit reports %s' % (name, NOT_AUTHORIZED))
    check(os.path.exists(os.path.join(SCRATCH, 'polkit-asked')),
          'the service asked the authority rather than assuming its own rights')
    check(not os.path.exists(os.path.join(SCRATCH, 'var/lib/mori-update/applied')),
          'a refused install installed nothing even as root')


def asked():
    """What the authority was actually asked, line per question."""
    path = os.path.join(SCRATCH, 'polkit-asked')
    if not os.path.exists(path):
        return ''
    with open(path, encoding='utf-8') as handle:
        return handle.read()


def granted_by_polkit(proxy):
    """polkit says yes for a caller that is not root, and the work is done."""
    proxy.Update()
    got, state = wait_for(proxy, 'State', lambda value: value == 'up-to-date', limit=40)
    check(got, 'a caller polkit trusts can install the pending set')
    check(os.path.exists(os.path.join(SCRATCH, 'var/lib/mori-update/applied')),
          'the install ran through the updater rather than being reported only')

    # The sentence behind those two lines: was the question a well-formed
    # CheckAuthorization, and was it about the person who asked? Mori 1.3 called it with
    # three arguments to a five-argument method, so dasbus raised before the message left,
    # and the desktop reported an absent polkit to a user on a machine that had one.
    lines = [line for line in asked().splitlines() if line.strip()]
    check(bool(lines), 'the service put a question to the authority')
    check(all('cancel=-' not in line and 'pid=-' not in line for line in lines),
          'each question carried a unix-process subject with a pid in it')
    check(all('details=0' in line and "cancel=''" in line for line in lines),
          'and the details and cancellation arguments the signature asks for')
    check(all('flags=1' in line for line in lines),
          'the question allowed an authentication agent to be used')
    check(any('org.mori.services.softwareupdate.install' in line for line in lines),
          'the action asked about is the one the install policy names')
    # The subject is the caller's process. Asking about the service's own pid would make
    # every check answer "root", which is the failure this whole path exists to avoid.
    pids = {line.split('pid=')[1].split()[0] for line in lines if 'pid=' in line}
    check(pids == {str(os.getpid())},
          'the subject was the calling process, not the service\'s own')


def challenged_by_polkit(proxy):
    """The authority wants a password nobody was asked for. That is not a refusal.

    It is the answer an installed Mori desktop gives when mori-core's agent is not
    registered for the session, and the person has to be able to tell it apart from a
    policy that says no - one is fixed by authenticating, the other is not fixed.
    """
    for name in ('Update', 'Restart'):
        try:
            getattr(proxy, name)()
            bad('%s() went ahead while authentication was outstanding' % name)
        except DBusError as error:
            text = str(error)
            check(NOT_AUTHORIZED in getattr(error, 'dbus_name', ''),
                  '%s() without an answer reports %s' % (name, NOT_AUTHORIZED))
            check(says('password', text), '%s() says a password is what is missing' % name)
            check(not says('no polkit authority', text),
                  '%s() does not blame an authority that was there' % name)
    check(not os.path.exists(os.path.join(SCRATCH, 'var/lib/mori-update/applied')),
          'an unauthenticated install installed nothing')
    check(not says('reboot', calls_file()), 'and an unauthenticated restart did not reboot')


def broken_authority(proxy):
    """The authority is there and said something else than yes or no.

    Mori 1.3 reported any failure as an absent polkit and then fell back to the service's
    own uid, which is root, which let an ordinary user through in exactly the case where the
    check could not be completed. A broken answer is its own answer now, and it is not a yes.
    """
    for name in ('Update', 'Restart'):
        try:
            getattr(proxy, name)()
            bad('%s() was allowed on a failed authorisation' % name)
        except DBusError as error:
            text = str(error)
            check(NOT_AUTHORIZED in getattr(error, 'dbus_name', ''),
                  '%s() on a failed check reports %s' % (name, NOT_AUTHORIZED))
            check(says('failed to answer', text), '%s() says the check failed' % name)
            check(not says('no polkit authority', text),
                  '%s() does not invent an absent authority' % name)
    check(not os.path.exists(os.path.join(SCRATCH, 'var/lib/mori-update/applied')),
          'a failed authorisation installed nothing')
    check(not says('reboot', calls_file()), 'and nothing was rebooted')


if __name__ == '__main__':
    sys.exit(main())
