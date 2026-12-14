#!/usr/bin/env python3
"""Throwaway Secret Service + Notifications stand-in for helper tests.

Owns org.freedesktop.secrets and org.freedesktop.Notifications on the
session bus named by DBUS_SESSION_BUS_ADDRESS (a private dbus-daemon).
Items are seeded from a JSON file: {"items": [{"label": ..., "attrs":
{...}, "secret": "..."}]}. Notify summaries are appended to a log file.
Usage: secret_service.py <seed.json> <notify.log>
"""
import json
import os
import sys
import time

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
BUS = dbus.SessionBus()

SEED = {}
SEED_PATH = sys.argv[1] if len(sys.argv) > 1 else ""
NOTIFY_LOG = sys.argv[2] if len(sys.argv) > 2 else ""
if SEED_PATH and os.path.exists(SEED_PATH):
    with open(SEED_PATH) as f:
        SEED = json.load(f)

ITEMS = {}  # path -> {"label": str, "attrs": {str: str}, "secret": bytes}
_next_item = [0]
_next_session = [0]
_next_notify = [0]


def now():
    return dbus.UInt64(int(time.time()))


def register_item(label, attrs, secret):
    _next_item[0] += 1
    path = "/org/freedesktop/secrets/collection/login/%d" % _next_item[0]
    ITEMS[path] = {
        "label": label,
        "attrs": {str(k): str(v) for k, v in attrs.items()},
        "secret": secret if isinstance(secret, bytes) else str(secret).encode(),
        "created": now(),
        "modified": now(),
        "path": path,
    }
    return ITEMS[path]


for entry in SEED.get("items", []):
    register_item(entry.get("label", ""), entry.get("attrs", {}), entry.get("secret", ""))


def matches(item, attrs):
    return all(item["attrs"].get(str(k)) == str(v) for k, v in attrs.items())


def search(attrs):
    return [dbus.ObjectPath(it["path"]) for it in ITEMS.values() if matches(it, attrs)]


def props_of(item):
    # dbus-python marshals plain typed values into variants per the declared
    # signature (there is no Variant class in this build).
    return {
        "org.freedesktop.Secret.Item.Label": dbus.String(item["label"]),
        "org.freedesktop.Secret.Item.Attributes": dbus.Dictionary(
            {k: dbus.String(v) for k, v in item["attrs"].items()}, signature="sv"
        ),
        "org.freedesktop.Secret.Item.Created": dbus.UInt64(item["created"]),
        "org.freedesktop.Secret.Item.Modified": dbus.UInt64(item["modified"]),
    }


class Collection(dbus.service.Object):
    @dbus.service.method("org.freedesktop.Secret.Collection", in_signature="a{sv}vo", out_signature="oo")
    def CreateItem(self, properties, secret, transaction):
        attrs = {}
        label = ""
        for key, val in properties.items():
            if str(key).endswith("Attributes"):
                attrs = {str(k): str(v) for k, v in val.items()}
            elif str(key).endswith("Label"):
                label = str(val)
        secret_bytes = b""
        try:
            secret_bytes = bytes(secret[1])
        except Exception:
            secret_bytes = b""
        item = register_item(label, attrs, secret_bytes)
        return (dbus.ObjectPath(item["path"]), dbus.ObjectPath("/"))

    # go-keyring (gh) searches the collection with plain string attributes.
    @dbus.service.method("org.freedesktop.Secret.Collection", in_signature="a{ss}", out_signature="aoao")
    def SearchItems(self, attributes):
        return (dbus.Array(search(attributes), signature="o"), dbus.Array([], signature="o"))

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="ss", out_signature="v")
    def Get(self, interface, name):
        vals = self.get_all(interface)
        if str(name) in vals:
            return vals[str(name)]
        raise dbus.exceptions.DBusException("org.freedesktop.DBus.Error.InvalidArgs", "no such property")

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        return self.get_all(interface)

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="ssv")
    def Set(self, interface, name, value):
        raise dbus.exceptions.DBusException("org.freedesktop.DBus.Error.PropertyReadOnly", "read-only")

    def get_all(self, interface):
        items = dbus.Array([dbus.ObjectPath(i["path"]) for i in ITEMS.values()], signature="o")
        out = {
            "Label": dbus.String("Login"),
            "Items": items,
            "Created": now(),
            "Modified": now(),
        }
        return dbus.Dictionary(out, signature="sv")


class Item(dbus.service.Object):
    def __init__(self, bus, path, record):
        super().__init__(bus, path)
        self.rec = record

    @dbus.service.method("org.freedesktop.Secret.Item", in_signature="o", out_signature="oay")
    def GetSecret(self, session):
        return (dbus.ObjectPath(session), dbus.Array(self.rec["secret"], signature="y"))

    @dbus.service.method("org.freedesktop.Secret.Item", in_signature="oay")
    def SetSecret(self, session, secret):
        self.rec["secret"] = bytes(secret)
        self.rec["modified"] = now()

    @dbus.service.method("org.freedesktop.Secret.Item")
    def Delete(self):
        ITEMS.pop(self.rec["path"], None)

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="ss", out_signature="v")
    def Get(self, interface, name):
        vals = self.get_all(interface)
        if str(name) in vals:
            return vals[str(name)]
        raise dbus.exceptions.DBusException("org.freedesktop.DBus.Error.InvalidArgs", "no such property")

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        return self.get_all(interface)

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="ssv")
    def Set(self, interface, name, value):
        raise dbus.exceptions.DBusException("org.freedesktop.DBus.Error.PropertyReadOnly", "read-only")

    def get_all(self, interface):
        p = props_of(self.rec)
        out = {}
        for k, v in p.items():
            out[k.rsplit(".", 1)[-1]] = v
        return dbus.Dictionary(out, signature="sv")


class Service(dbus.service.Object):
    def __init__(self, bus):
        super().__init__(bus, "/org/freedesktop/secrets")
        self.collection = Collection(bus, "/org/freedesktop/secrets/collection/login")

    @dbus.service.method("org.freedesktop.Secret.Service", in_signature="sv", out_signature="ov")
    def OpenSession(self, algorithm, key):
        if str(algorithm) != "plain":
            raise dbus.exceptions.DBusException(
                "org.freedesktop.DBus.Error.NotSupported", "only plain sessions"
            )
        _next_session[0] += 1
        session = dbus.ObjectPath("/org/freedesktop/secrets/session/s%d" % _next_session[0])
        return (session, dbus.String(""))

    @dbus.service.method("org.freedesktop.Secret.Service", in_signature="o")
    def CloseSession(self, session):
        pass

    @dbus.service.method("org.freedesktop.Secret.Service", in_signature="a{sv}", out_signature="aoao")
    def SearchItems(self, attributes):
        return (dbus.Array(search(attributes), signature="o"), dbus.Array([], signature="o"))

    # libsecret calls GetSecrets(items, session); values are
    # (session, parameters, secret, content-type) tuples.
    @dbus.service.method("org.freedesktop.Secret.Service", in_signature="aoo", out_signature="a{o(oayays)}")
    def GetSecrets(self, items, session):
        out = {}
        for path in items:
            rec = ITEMS.get(str(path))
            if rec is not None:
                out[dbus.ObjectPath(path)] = dbus.Struct(
                    (
                        dbus.ObjectPath(session),
                        dbus.Array([], signature="y"),
                        dbus.Array(rec["secret"], signature="y"),
                        "text/plain",
                    )
                )
        return dbus.Dictionary(out, signature="o(oayays)")

    @dbus.service.method("org.freedesktop.Secret.Service", in_signature="ao", out_signature="aoo")
    def Unlock(self, objects):
        return (dbus.Array(objects, signature="o"), dbus.ObjectPath("/"))

    @dbus.service.method("org.freedesktop.Secret.Service", in_signature="ao", out_signature="aoo")
    def Lock(self, objects):
        return (dbus.Array([], signature="o"), dbus.ObjectPath("/"))

    @dbus.service.method("org.freedesktop.Secret.Service", in_signature="s", out_signature="o")
    def ReadAlias(self, alias):
        return dbus.ObjectPath("/org/freedesktop/secrets/collection/login")

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="ss", out_signature="v")
    def Get(self, interface, name):
        vals = self.get_all(interface)
        if str(name) in vals:
            return vals[str(name)]
        raise dbus.exceptions.DBusException("org.freedesktop.DBus.Error.InvalidArgs", "no such property")

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        return self.get_all(interface)

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="ssv")
    def Set(self, interface, name, value):
        raise dbus.exceptions.DBusException("org.freedesktop.DBus.Error.PropertyReadOnly", "read-only")

    def get_all(self, interface):
        colls = dbus.Array([dbus.ObjectPath("/org/freedesktop/secrets/collection/login")], signature="o")
        out = {"Collections": colls}
        return dbus.Dictionary(out, signature="sv")


class Notifications(dbus.service.Object):
    def __init__(self, bus):
        super().__init__(bus, "/org/freedesktop/Notifications")

    @dbus.service.method("org.freedesktop.Notifications", in_signature="susssasa{sv}i", out_signature="u")
    def Notify(self, app_name, replaces_id, app_icon, summary, body, actions, hints, expire_timeout):
        _next_notify[0] += 1
        if NOTIFY_LOG:
            with open(NOTIFY_LOG, "a") as f:
                f.write("%s\t%s\n" % (summary, body))
        return dbus.UInt32(_next_notify[0])

    @dbus.service.method("org.freedesktop.Notifications", in_signature="u")
    def CloseNotification(self, nid):
        pass

    @dbus.service.method("org.freedesktop.Notifications", out_signature="as")
    def GetCapabilities(self):
        return dbus.Array(["actions", "body"], signature="s")

    @dbus.service.method("org.freedesktop.Notifications", out_signature="ssss")
    def GetServerInformation(self):
        return ("standin", "standin", "1", "1.0")

    @dbus.service.signal("org.freedesktop.Notifications", signature="us")
    def NotificationClosed(self, nid, reason):
        pass

    @dbus.service.signal("org.freedesktop.Notifications", signature="us")
    def ActionInvoked(self, nid, action):
        pass


svc_name = dbus.service.BusName("org.freedesktop.secrets", BUS)
service = Service(BUS)
items = {}
collection = service.collection
# go-keyring reaches the default collection through its alias path.
alias_collection = Collection(BUS, "/org/freedesktop/secrets/aliases/default")
for rec in list(ITEMS.values()):
    Item(BUS, rec["path"], rec)
notif_name = dbus.service.BusName("org.freedesktop.Notifications", BUS)
notifications = Notifications(BUS)

print("READY", flush=True)
if len(sys.argv) > 3:
    with open(sys.argv[3], "w") as f:
        f.write("READY\n")
GLib.MainLoop().run()
