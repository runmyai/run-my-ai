#!/usr/bin/env python3
"""Throwaway Secret Service + Notifications stand-in for helper tests.

Owns org.freedesktop.secrets and org.freedesktop.Notifications on the
session bus named by DBUS_SESSION_BUS_ADDRESS (a private dbus-daemon).
Plain sessions only (the broker terminates DH clients itself). Items are
seeded from a JSON file: {"items": [{"label": ..., "attrs": {...},
"secret": "..."}]}. Notify summaries are appended to a log file.
Usage: secret_service.py <seed.json> <notify.log> <ready-file>
"""
import json
import os
import sys
import time

from gi.repository import Gio, GLib

SEED_PATH = sys.argv[1] if len(sys.argv) > 1 else ""
NOTIFY_LOG = sys.argv[2] if len(sys.argv) > 2 else ""
READY_PATH = sys.argv[3] if len(sys.argv) > 3 else ""
SEED = {"items": []}
if SEED_PATH and os.path.exists(SEED_PATH):
    with open(SEED_PATH) as f:
        SEED = json.load(f)

ITEMS = {}  # path -> {"label", "attrs", "secret" (bytes), "created", "modified"}
_next = {"item": 0, "session": 0, "notify": 0}
COLL = "/org/freedesktop/secrets/collection/login"
ALIAS = "/org/freedesktop/secrets/aliases/default"
SVC_PATH = "/org/freedesktop/secrets"


def variant_of(v):
    return GLib.Variant.new_variant(v)


def paths_of(v):
    try:
        return [str(x) for x in v.get_objv()]
    except Exception:
        return [v.get_child_value(i).get_string() for i in range(v.n_children())]


def strval(v):
    """A GVariant already unwrapped to a string child, or None."""
    try:
        return v.get_string()
    except Exception:
        return None


def dict_strs(v):
    """a{ss} or a{sv} (string values) -> {str: str}."""
    out = {}
    n = v.n_children()
    for i in range(n):
        e = v.get_child_value(i)
        k = e.get_child_value(0).get_string()
        val = e.get_child_value(1)
        if val.get_type_string() == "v":
            val = val.get_variant()
        if val.get_type_string() == "s":
            out[k] = val.get_string()
    return out


def register_item(label, attrs, secret):
    _next["item"] += 1
    path = "%s/%d" % (COLL, _next["item"])
    ITEMS[path] = {
        "label": label,
        "attrs": {str(k): str(v) for k, v in attrs.items()},
        "secret": secret if isinstance(secret, bytes) else str(secret).encode(),
        "created": int(time.time()),
        "modified": int(time.time()),
        "path": path,
    }
    return ITEMS[path]


for entry in SEED.get("items", []):
    register_item(entry.get("label", ""), entry.get("attrs", {}), entry.get("secret", ""))


def search(attrs):
    # Empty attribute values are wildcards (how gnome-keyring matches).
    attrs = {k: v for k, v in attrs.items() if v != ""}
    return [p for p, it in ITEMS.items() if all(it["attrs"].get(k) == v for k, v in attrs.items())]


def err(invocation, name, msg):
    invocation.return_dbus_error(name, msg)


def on_service_method(conn, sender, path, iface, method, params, inv):
    if method == "OpenSession":
        alg = params.get_child_value(0).get_string()
        if alg != "plain":
            err(inv, "org.freedesktop.DBus.Error.NotSupported", "only plain sessions")
            return
        _next["session"] += 1
        session = "%s/session/s%d" % (SVC_PATH, _next["session"])
        conn.register_object(session, session_iface, on_session_method, None, None)
        inv.return_value(GLib.Variant("(vo)", (GLib.Variant("s", ""), session)))
    elif method == "CloseSession":
        inv.return_value(GLib.Variant("()", ()))
    elif method == "SearchItems":
        attrs = dict_strs(params.get_child_value(0))
        res = search(attrs)
        inv.return_value(GLib.Variant("(aoao)", (GLib.Variant("ao", res), GLib.Variant("ao", []))))
    elif method == "GetSecrets":
        # libsecret calls (ao items, o session); go-keyring (o session, ao items).
        a0, a1 = params.get_child_value(0), params.get_child_value(1)
        if a0.get_type_string() == "o":
            session, items = a0.get_string(), paths_of(a1)
        else:
            items, session = paths_of(a0), a1.get_string()
        out = {}
        for p in items:
            rec = ITEMS.get(p)
            if rec is not None:
                out[p] = (session, GLib.Variant("ay", b""), GLib.Variant("ay", rec["secret"]), "text/plain")
        inv.return_value(GLib.Variant("(a{o(oayays)})", (out,)))
    elif method == "Unlock":
        objects = paths_of(params.get_child_value(0))
        inv.return_value(GLib.Variant("(aoo)", (list(objects), "/")))
    elif method == "Lock":
        inv.return_value(GLib.Variant("(aoo)", ([], "/")))
    elif method == "ReadAlias":
        inv.return_value(GLib.Variant("(o)", (COLL,)))
    elif method == "SetAlias":
        inv.return_value(GLib.Variant("()", ()))
    else:
        err(inv, "org.freedesktop.DBus.Error.UnknownMethod", method)


def item_props(rec):
    return {
        "Label": GLib.Variant("s", rec["label"]),
        "Attributes": GLib.Variant("a{sv}", {k: GLib.Variant("s", v) for k, v in rec["attrs"].items()}),
        "Created": GLib.Variant("t", rec["created"]),
        "Modified": GLib.Variant("t", rec["modified"]),
    }


def on_item_method(conn, sender, path, iface, method, params, inv):
    rec = ITEMS.get(path)
    if rec is None:
        err(inv, "org.freedesktop.DBus.Error.UnknownObject", path)
        return
    if method == "GetSecret":
        session = params.get_child_value(0).get_string()
        inv.return_value(GLib.Variant("((oayays))", ((session, GLib.Variant("ay", b""), GLib.Variant("ay", rec["secret"]), "text/plain"),)))
    elif method == "SetSecret":
        struct = params.get_child_value(0)
        val = struct.get_child_value(2)
        rec["secret"] = val.get_data_as_bytes().get_data()
        rec["modified"] = int(time.time())
        inv.return_value(GLib.Variant("()", ()))
    elif method == "Delete":
        ITEMS.pop(path, None)
        inv.return_value(GLib.Variant("()", ()))
    else:
        err(inv, "org.freedesktop.DBus.Error.UnknownMethod", method)


def on_collection_method(conn, sender, path, iface, method, params, inv):
    if method == "SearchItems":
        # go-keyring: a{ss}; tolerate a{sv} too.
        arg = params.get_child_value(0)
        if arg.get_type_string() == "a{ss}":
            attrs = {}
            for i in range(arg.n_children()):
                e = arg.get_child_value(i)
                attrs[e.get_child_value(0).get_string()] = e.get_child_value(1).get_string()
        else:
            attrs = dict_strs(arg)
        inv.return_value(GLib.Variant("(ao)", (GLib.Variant("ao", search(attrs)),)))
    elif method == "CreateItem":
        props = params.get_child_value(0)
        label = ""
        attrs = {}
        for i in range(props.n_children()):
            e = props.get_child_value(i)
            k = e.get_child_value(0).get_string()
            v = e.get_child_value(1)
            if v.get_type_string() == "v":
                v = v.get_variant()
            if k == "org.freedesktop.Secret.Item.Label":
                label = v.get_string()
            elif k == "org.freedesktop.Secret.Item.Attributes":
                attrs = dict_strs(v)
        secret_v = params.get_child_value(1)
        # (o session, ay parameters, ay secret, s content-type); plain: field2 is the secret.
        secret = secret_v.get_child_value(2).get_data_as_bytes().get_data()
        rec = register_item(label, attrs, secret)
        register_item_object(rec)
        inv.return_value(GLib.Variant("(oo)", (rec["path"], "/")))
    else:
        err(inv, "org.freedesktop.DBus.Error.UnknownMethod", method)


def props_handler(get_all):
    def handler(conn, sender, path, iface, method, params, inv):
        if method == "Get":
            _iface = params.get_child_value(0).get_string()
            name = params.get_child_value(1).get_string()
            vals = get_all(path)
            if name in vals:
                inv.return_value(GLib.Variant("(v)", (variant_of(vals[name]),)))
            else:
                err(inv, "org.freedesktop.DBus.Error.InvalidArgs", "no such property")
        elif method == "GetAll":
            inv.return_value(GLib.Variant("(a{sv})", ({k: variant_of(v) for k, v in get_all(path).items()},)))
        elif method == "Set":
            err(inv, "org.freedesktop.DBus.Error.PropertyReadOnly", "read-only")
        else:
            err(inv, "org.freedesktop.DBus.Error.UnknownMethod", method)

    return handler


def service_props(path):
    return {"Collections": GLib.Variant("ao", [COLL])}


def collection_props(path):
    return {
        "Label": GLib.Variant("s", "Login"),
        "Items": GLib.Variant("ao", list(ITEMS.keys())),
        "Created": GLib.Variant("t", int(time.time())),
        "Modified": GLib.Variant("t", int(time.time())),
    }


def on_notify_method(conn, sender, path, iface, method, params, inv):
    if method == "Notify":
        _next["notify"] += 1
        summary = params.get_child_value(3).get_string()
        body = params.get_child_value(4).get_string()
        if NOTIFY_LOG:
            with open(NOTIFY_LOG, "a") as f:
                f.write("%s\t%s\n" % (summary, body))
        inv.return_value(GLib.Variant("(u)", (_next["notify"],)))
    elif method == "CloseNotification":
        inv.return_value(GLib.Variant("()", ()))
    elif method == "GetCapabilities":
        inv.return_value(GLib.Variant("(as)", (["actions", "body"],)))
    elif method == "GetServerInformation":
        inv.return_value(GLib.Variant("(ssss)", ("standin", "standin", "1", "1.0")))
    else:
        err(inv, "org.freedesktop.DBus.Error.UnknownMethod", method)


XML = """
<node>
  <interface name="org.freedesktop.Secret.Service">
    <method name="OpenSession"><arg name="algorithm" type="s" direction="in"/><arg name="input" type="v" direction="in"/><arg name="output" type="v" direction="out"/><arg name="result" type="o" direction="out"/></method>
    <method name="CloseSession"><arg name="session" type="o" direction="in"/></method>
    <method name="SearchItems"><arg name="attributes" type="a{ss}" direction="in"/><arg name="unlocked" type="ao" direction="out"/><arg name="locked" type="ao" direction="out"/></method>
    <method name="GetSecrets"><arg name="items" type="ao" direction="in"/><arg name="session" type="o" direction="in"/><arg name="secrets" type="a{o(oayays)}" direction="out"/></method>
    <method name="Unlock"><arg name="objects" type="ao" direction="in"/><arg name="unlocked" type="ao" direction="out"/><arg name="prompt" type="o" direction="out"/></method>
    <method name="Lock"><arg name="objects" type="ao" direction="in"/><arg name="locked" type="ao" direction="out"/><arg name="prompt" type="o" direction="out"/></method>
    <method name="ReadAlias"><arg name="alias" type="s" direction="in"/><arg name="collection" type="o" direction="out"/></method>
    <method name="SetAlias"><arg name="alias" type="s" direction="in"/><arg name="collection" type="o" direction="in"/></method>
    <property name="Collections" type="ao" access="read"/>
  </interface>
  <interface name="org.freedesktop.Secret.Collection">
    <method name="SearchItems"><arg name="attributes" type="a{ss}" direction="in"/><arg name="unlocked" type="ao" direction="out"/></method>
    <method name="CreateItem"><arg name="properties" type="a{sv}" direction="in"/><arg name="secret" type="(oayays)" direction="in"/><arg name="replace" type="b" direction="in"/><arg name="item" type="o" direction="out"/><arg name="prompt" type="o" direction="out"/></method>
    <property name="Label" type="s" access="read"/>
    <property name="Items" type="ao" access="read"/>
    <property name="Created" type="t" access="read"/>
    <property name="Modified" type="t" access="read"/>
  </interface>
  <interface name="org.freedesktop.Secret.Item">
    <method name="GetSecret"><arg name="session" type="o" direction="in"/><arg name="secret" type="(oayays)" direction="out"/></method>
    <method name="SetSecret"><arg name="session" type="o" direction="in"/><arg name="value" type="ay" direction="in"/></method>
    <method name="Delete"/>
    <property name="Label" type="s" access="read"/>
    <property name="Attributes" type="a{sv}" access="read"/>
    <property name="Created" type="t" access="read"/>
    <property name="Modified" type="t" access="read"/>
  </interface>
  <interface name="org.freedesktop.Notifications">
    <method name="Notify"><arg name="app_name" type="s" direction="in"/><arg name="replaces_id" type="u" direction="in"/><arg name="app_icon" type="s" direction="in"/><arg name="summary" type="s" direction="in"/><arg name="body" type="s" direction="in"/><arg name="actions" type="as" direction="in"/><arg name="hints" type="a{sv}" direction="in"/><arg name="expire_timeout" type="i" direction="in"/><arg name="id" type="u" direction="out"/></method>
    <method name="CloseNotification"><arg name="id" type="u" direction="in"/></method>
    <method name="GetCapabilities"><arg name="capabilities" type="as" direction="out"/></method>
    <method name="GetServerInformation"><arg name="name" type="s" direction="out"/><arg name="vendor" type="s" direction="out"/><arg name="version" type="s" direction="out"/><arg name="spec_version" type="s" direction="out"/></method>
    <signal name="NotificationClosed"><arg name="id" type="u"/><arg name="reason" type="u"/></signal>
    <signal name="ActionInvoked"><arg name="id" type="u"/><arg name="action_key" type="s"/></signal>
  </interface>
  <interface name="org.freedesktop.Secret.Session">
    <method name="Close"/>
  </interface>
</node>
"""

node = Gio.DBusNodeInfo.new_for_xml(XML.replace("COLLECTION_SEARCH_SIG", "a{sv}"))
node_alias = Gio.DBusNodeInfo.new_for_xml(XML.replace("COLLECTION_SEARCH_SIG", "a{ss}"))
ifaces = {i.name: i for i in node.interfaces}
ifaces_alias = {i.name: i for i in node_alias.interfaces}
addr = os.environ["DBUS_SESSION_BUS_ADDRESS"]
conn = Gio.DBusConnection.new_for_address_sync(
    addr,
    Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
    None,
    None,
)
flags = Gio.BusNameOwnerFlags.NONE
Gio.bus_own_name_on_connection(conn, "org.freedesktop.secrets", flags, None, None)
Gio.bus_own_name_on_connection(conn, "org.freedesktop.Notifications", flags, None, None)


def _get_property(conn_, sender, path, iface, prop):
    if path in ITEMS:
        vals = item_props(ITEMS[path])
    elif path == SVC_PATH:
        vals = service_props(path)
    else:
        vals = collection_props(path)
    return vals.get(prop)


def _reg(path, iface_name, handler):
    info = ifaces[iface_name]
    conn.register_object(path, info, handler, _get_property, None)


def register_item_object(rec):
    _reg(rec["path"], "org.freedesktop.Secret.Item", on_item_method)


session_iface = ifaces["org.freedesktop.Secret.Session"]


def on_session_method(conn_, sender, path, iface, method, params, inv):
    inv.return_value(GLib.Variant("()", ()))


# Object registrations: one handler dispatches by interface name.
def dispatch(conn_, sender, path, iface, method, params, inv):
    if iface == "org.freedesktop.DBus.Properties":
        if path in ITEMS:
            return props_handler(lambda p: item_props(ITEMS[p]))(conn_, sender, path, iface, method, params, inv)
        if path == SVC_PATH:
            return props_handler(lambda p: service_props(p))(conn_, sender, path, iface, method, params, inv)
        return props_handler(lambda p: collection_props(p))(conn_, sender, path, iface, method, params, inv)
    if iface == "org.freedesktop.Secret.Item":
        return on_item_method(conn_, sender, path, iface, method, params, inv)
    if iface == "org.freedesktop.Secret.Collection":
        return on_collection_method(conn_, sender, path, iface, method, params, inv)
    if iface == "org.freedesktop.Notifications":
        return on_notify_method(conn_, sender, path, iface, method, params, inv)
    return on_service_method(conn_, sender, path, iface, method, params, inv)


for pth in (SVC_PATH, COLL, "/org/freedesktop/Notifications"):
    for info in node.interfaces:
        conn.register_object(pth, info, dispatch, _get_property, None)
for info in node_alias.interfaces:
    conn.register_object(ALIAS, info, dispatch, _get_property, None)
for rec in list(ITEMS.values()):
    register_item_object(rec)

if READY_PATH:
    with open(READY_PATH, "w") as f:
        f.write("READY\n")
print("READY", flush=True)
GLib.MainLoop().run()
