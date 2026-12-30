#!/usr/bin/env python3
"""A stand-in for polkit's authority, so the service's authorisation path is tested.

An installed Mori system has real polkit, and no CI job or chroot does. The thing worth
proving is not polkit's arithmetic but that mori-update-service asks the authority on the
bus and obeys its answer, so this answers the same method with the same signature and takes
its verdict from the environment the test sets.

  MORI_POLKIT_FAKE=grant     every action is authorized
  MORI_POLKIT_FAKE=deny      no action is authorized, and no password would change that
  MORI_POLKIT_FAKE=challenge no action is authorized until somebody authenticates
  MORI_POLKIT_FAKE=broken    the authority raises, which is not the same as refusing

The signature is copied from polkit's own published interface and not from what the service
happens to send. That distinction is the reason this file exists: Mori 1.3 sent three
arguments to a method that takes five, and CI was green because the fake declared the same
three, so the bug an installed system reported as "no polkit authority on this bus" was
invisible to the suite that was supposed to catch it. A call in the old shape lands here,
does not match, and the test fails - which is the outcome that should have happened then.

It records each question in $MORI_DBUS_SCRATCH/polkit-asked, which is how the test tells
"the service refused" apart from "the service never asked anybody".
"""

import os
import sys

from dasbus.connection import SystemMessageBus
from dasbus.error import ErrorMapper, ErrorRule
from dasbus.loop import EventLoop
from dasbus.server.interface import dbus_interface
from dasbus.typing import Bool, Dict, Str, Tuple, UInt32, Variant

SERVICE = 'org.freedesktop.PolicyKit1'
PATH = '/org/freedesktop/PolicyKit1/Authority'
INTERFACE = 'org.freedesktop.PolicyKit1.Authority'


class Failed(Exception):
    """org.freedesktop.PolicyKit1.Error.Failed, which polkit answers with freely."""

    DBUS_ERROR = 'org.freedesktop.PolicyKit1.Error.Failed'


def plain(value):
    """A value out of the subject's a{sv}.

    dasbus hands dictionary values over as Variants rather than unpacking them, because the
    whole point of an a{sv} is that each entry has its own type - which is also why the
    service has to put a uint32 and a uint64 in there in the first place.
    """
    return value.unpack() if hasattr(value, 'unpack') else value


@dbus_interface(INTERFACE)
class Authority(object):
    """polkit's Authority, as far as an authorisation check goes.

    The types are polkit's: the subject is a kind and a dictionary of Variants, because
    polkit insists the pid is a uint32 and the start time a uint64 and says so when it is
    not; the details, the flags and the cancellation id are separate arguments.
    """

    def __init__(self, mode, scratch):
        super().__init__()
        self.mode = mode
        self.scratch = scratch

    def CheckAuthorization(self, subject: Tuple[Str, Dict[Str, Variant]],
                           action_id: Str, details: Dict[Str, Str],
                           flags: UInt32, cancellation_id: Str
                           ) -> Tuple[Bool, Bool, Dict[Str, Str]]:
        kind, keys = subject
        # The whole question, not just the action: the arity of this call is what Mori 1.3
        # got wrong, and a record of it is how a test notices the fifth argument went missing.
        with open(os.path.join(self.scratch, 'polkit-asked'), 'a', encoding='utf-8') as handle:
            handle.write('%s %s pid=%s flags=%s details=%s cancel=%s\n'
                         % (action_id, kind, plain(keys.get('pid', '-')), flags,
                            len(details), repr(cancellation_id)))

        if kind != 'unix-process':
            raise Failed('Unsupported subject %s' % kind)
        # polkit resolves the uid itself from the pid, and refuses a subject whose start time
        # does not match the process it finds. Mori 1.3 handed it microseconds and was told
        # the process had been replaced, so this says the same sentence.
        if 'pid' not in keys:
            raise Failed("Didn't find value for key `pid' of type u")
        if 'start-time' not in keys:
            raise Failed("Didn't find value for key `start-time' of type t")
        pid = int(plain(keys['pid']))
        start = int(plain(keys['start-time']))
        if not self._alive(pid, start):
            raise Failed('process with PID %s has been replaced' % pid)

        if self.mode == 'broken':
            raise Failed('the authority cannot answer')
        if self.mode == 'grant':
            return (True, False, {})
        if self.mode == 'challenge':
            return (False, True, {})
        return (False, False, {})

    @staticmethod
    def _alive(pid, start):
        """Whether pid is the process that started at `start`, in clock ticks."""
        try:
            with open('/proc/%d/stat' % pid, encoding='ascii', errors='replace') as handle:
                return int(handle.read().rsplit(') ', 1)[1].split()[19]) == start
        except (OSError, ValueError, IndexError):
            return False


def main():
    scratch = os.environ['MORI_DBUS_SCRATCH']
    mode = os.environ.get('MORI_POLKIT_FAKE', 'deny')
    mapper = ErrorMapper()
    mapper.add_rule(ErrorRule(Failed, Failed.DBUS_ERROR))
    bus = SystemMessageBus(error_mapper=mapper)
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
