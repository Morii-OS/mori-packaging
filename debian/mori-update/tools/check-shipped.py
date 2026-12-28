#!/usr/bin/env python3
"""Checks the two files mori-update ships, against mori-update itself.

`debian/rules` runs this before dh_install. Both files are read at run time by a
program on an installed system, where a mistake is an updater that will not start
and no way to see it before the image ships, so the check belongs to the build.

The program is asked what it knows rather than being told: Config.DEFAULTS is
imported from usr/sbin/mori-update, so a setting renamed in the program and not in
the config fails here instead of at the first "mori-update status" after install.
"""

import importlib.machinery
import importlib.util
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PROGRAM = os.path.join(ROOT, 'usr', 'sbin', 'mori-update')
CONFIG = os.path.join(ROOT, 'etc', 'mori-update', 'config.json')
SERVICE = os.path.join(ROOT, 'usr', 'lib', 'mori-update', 'mori-update-service')
ACTIVATION = os.path.join(ROOT, 'usr', 'share', 'dbus-1', 'system-services',
                          'org.mori.Services.service')
POLICY = os.path.join(ROOT, 'usr', 'share', 'polkit-1', 'actions',
                      'org.mori.services.softwareupdate.policy')
UNIT = os.path.join(ROOT, 'usr', 'lib', 'systemd', 'system',
                   'mori-update-dbus.service')
# dh_install reads debian/<package>.install, which for this source package is a
# sibling of debian/rules, not a file beside it. A list put in the wrong directory is
# silently ignored, and the package ships without the file the page needs.
INSTALL = os.path.join(ROOT, 'debian', 'mori-update.install')


def load_program():
    loader = importlib.machinery.SourceFileLoader('moriupdate', PROGRAM)
    spec = importlib.util.spec_from_loader('moriupdate', loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module



def check_service(errors):
    """The bus identity, compared across the files that have to agree with it."""
    if not os.path.exists(SERVICE):
        errors.append('there is no D-Bus service to check at %s' % SERVICE)
        return
    if not os.access(SERVICE, os.X_OK):
        errors.append('%s is not executable. dh_install copies the mode and '
                      'dh_fixperms never adds a bit that was lost' % SERVICE)
    text = open(SERVICE, encoding='utf-8').read()

    def constant(name):
        found = re.search(r'^%s = ["\']([^"\']+)' % name, text, re.M)
        return found.group(1) if found else ''

    bus = constant('BUS_NAME')
    path = constant('OBJECT_PATH')
    interface = constant('INTERFACE')
    actions = re.findall(r"org\.mori\.services\.softwareupdate\.[a-z]+", text)
    if not bus or not path or not interface:
        errors.append('%s does not name BUS_NAME, OBJECT_PATH and INTERFACE' % SERVICE)

    # The activation file is what dbus-daemon reads before the program runs, so a
    # name that disagrees with the program is a service that never starts.
    activation = read(ACTIVATION)
    if not re.search(r'^Name=%s$' % re.escape(bus), activation, re.M):
        errors.append('%s does not activate the bus name %s the service requests'
                      % (ACTIVATION, bus or '?'))
    exec_path = os.path.relpath(SERVICE, ROOT)
    if 'Exec=/%s' % exec_path not in activation:
        errors.append('%s runs /%s rather than the service file this package installs'
                      % (ACTIVATION, exec_path))
    if 'mori-update-dbus.service' not in activation:
        errors.append('%s does not name the systemd unit, so an installed system starts '
                      'the program the slow way' % ACTIVATION)

    unit = read(UNIT)
    # Measured on a booted system: the unit existed in the tree, debhelper never
    # installed it, and the bus answer to Mori Settings was "Unit not found". A file
    # the package does not ship cannot activate anything, so shipping is checked.
    if os.path.relpath(UNIT, ROOT) not in read(INSTALL):
        errors.append('%s is not listed in %s, so the package ships without the unit '
                      'the bus name activates' % (UNIT, INSTALL))
    if 'BusName=%s' % bus not in unit:
        errors.append('%s does not declare BusName=%s, so systemd would not know when '
                      'the service is up' % (UNIT, bus or '?'))
    if 'ExecStart=/%s' % exec_path not in unit:
        errors.append('%s starts something other than /%s' % (UNIT, exec_path))

    policy = read(POLICY)
    for action in sorted(set(actions)):
        if 'id="%s"' % action not in policy:
            errors.append('the service asks polkit for %s, which %s does not define'
                          % (action, POLICY))

    install = read(INSTALL)
    busconf = os.path.relpath(os.path.join(ROOT, 'etc', 'dbus-1', 'system.d',
                                           '%s.conf' % bus), ROOT)
    for shipped in (exec_path, os.path.relpath(ACTIVATION, ROOT),
                    os.path.relpath(POLICY, ROOT), busconf):
        if shipped not in install:
            errors.append('mori-update.install does not list %s, so a file this package '
                          'needs at run time is not in the package' % shipped)


def read(path):
    try:
        return open(path, encoding='utf-8').read()
    except OSError:
        return ''


def main():
    errors = []
    if not os.access(PROGRAM, os.X_OK):
        errors.append('%s is not executable. dh_install copies the mode and '
                      'dh_fixperms never adds a bit that was lost' % PROGRAM)
    module = load_program()
    try:
        with open(CONFIG) as handle:
            loaded = json.load(handle)
    except ValueError as error:
        errors.append('%s is not valid JSON: %s' % (CONFIG, error))
    else:
        if not isinstance(loaded, dict):
            errors.append('%s does not hold a JSON object' % CONFIG)
        else:
            unknown = sorted(set(loaded) - set(module.Config.DEFAULTS))
            if unknown:
                errors.append('%s names settings mori-update does not know: %s'
                              % (CONFIG, ', '.join(unknown)))
            # "AMD64 only" is a product decision, not a tuning knob, and the suite
            # has to be the one debian/publish.sh writes indexes for. A shipped
            # config that quietly disagreed with the program would decide them
            # differently on a real system, where the config wins.
            for key in ('architecture', 'suite', 'component'):
                if key in loaded and loaded[key] != module.Config.DEFAULTS[key]:
                    errors.append('%s says %s=%r while mori-update defaults to %r'
                                  % (CONFIG, key, loaded[key],
                                     module.Config.DEFAULTS[key]))
    check_service(errors)
    for error in errors:
        print('check-shipped: %s' % error, file=sys.stderr)
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
