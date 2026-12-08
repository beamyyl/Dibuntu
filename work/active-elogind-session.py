#!/usr/bin/python3
"""Check a polkit subject against elogind's active local session."""
import pwd
import sys

import dbus

try:
    pid = int(sys.argv[1])
    uid = pwd.getpwnam(sys.argv[2]).pw_uid
    name = "org.freedesktop.login1"
    bus = dbus.SystemBus()
    manager = bus.get_object(name, "/org/freedesktop/login1")
    path = manager.GetSessionByPID(
        dbus.UInt32(pid), dbus_interface=name + ".Manager", timeout=1
    )
    session = bus.get_object(name, path)
    properties = session.GetAll(
        name + ".Session", dbus_interface="org.freedesktop.DBus.Properties", timeout=1
    )
    active_local = (properties["Active"] and not properties["Remote"]
                    and properties["Seat"][0] == "seat0" and properties["User"][0] == uid)
    if active_local:
        print("active-local")
except (dbus.DBusException, IndexError, KeyError, ValueError):
    pass
