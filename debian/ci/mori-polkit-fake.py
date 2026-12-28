#!/usr/bin/env python3
"""A stand-in for polkit's authority, so the service's authorisation path is tested.

An installed Mori system has real polkit, and no CI job or chroot does. The thing
worth proving is not polkit's arithmetic but that mori-update-service asks the
authority on the bus and obeys its answer, so this answers the same method with the
same signature and takes its verdict from a file the test writes.

  MORI_POLKIT_FAKE=grant   every action is authorized
  MORI_POLKIT_FAKE=deny    no action is authorized

It records each question in $MORI_DBUS_SCRATCH/polkit-asked, which is how the test
tells "the service refused" apart from "the service never asked anybody".
"""

import os
import sys

from dasbus.connection import SystemMessageBus
from dasbus.loop import EventLoop
from dasbus.server.interface import dbus_interface
from dasbus.typing import Bool, Dict, Str, Tuple, UInt32, Variant

SERVICE = 'org.freedesktop.PolicyKit1'
PATH = '/org/freedesktop/PolicyKit1/Authority'
INTERFACE = 'org.freedesktop.PolicyKit1.Authority'


@dbus_interface(INTERFACE)
class Authority(object):
    def __init__(self, mode, scratch):
        super().__init__()
        self.mode = mode
        self.scratch = scratch

    def CheckAuthorization(self, subject: Tuple[Str, Dict[Str, Variant]],
                           action: Tuple[Str, Dict[Str, Str]],
                           flags: UInt32) -> Tuple[Bool, Bool, Dict[Str, Str]]:
        with open(os.path.join(self.scratch, 'polkit-asked'), 'a', encoding='utf-8') as handle:
            handle.write('%s %s\n' % (action[0], subject[0]))
        allowed = self.mode == 'grant'
        return (allowed, False, {})


def main():
    scratch = os.environ['MORI_DBUS_SCRATCH']
    mode = os.environ.get('MORI_POLKIT_FAKE', 'deny')
    bus = SystemMessageBus()
    bus.publish_object(PATH, Authority(mode, scratch))
    if hasattr(bus, 'request_name'):
        if not bus.request_name(SERVICE):
            print('the fake authority could not own %s' % SERVICE, file=sys.stderr)
            return 1
    else:
        try:
            bus.register_service(SERVICE)
        except Exception:                                      # noqa: BLE001
            print('the fake authority could not own %s' % SERVICE, file=sys.stderr)
            return 1
    EventLoop().run()
    return 0


if __name__ == '__main__':
    sys.exit(main())
