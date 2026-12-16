#!/usr/bin/env python3
"""Plan and apply Apple Home rooms and zones from Home Assistant areas and floors.

    plan --ha FILE         compare HomeKit with an HA export, write a plan (changes nothing)
    apply --plan FILE      snapshot, then run exactly the operations of a reviewed plan
    verify --plan FILE     check HomeKit against a plan
    snapshot               save the current rooms, zones and accessories
    restore --snapshot F   write a plan that returns to a snapshot; run it with `apply`
    rename-plan --names F  write a plan that only renames accessories ({"entity_id or UUID": "name"})

HA export: {"areas": [{"name", "floor"}], "entities": [{"entity_id", "name", "area"}]}
Only `apply` writes to HomeKit. Nothing is ever deleted.
"""

import argparse
import json
import re
import sys
import unicodedata
from datetime import datetime
from pathlib import Path

import homekitctl

ENTITY_ID = re.compile(r"[a-z0-9_]+\.[a-z0-9_]+")
BRIDGE_SERIAL = "homekit.bridge"

# Same rules as cleanup_name_for_homekit in Home Assistant (components/homekit/util.py).
_HA_TRANSLATIONS = {
    **{ord(char): "-" for char in "!$%()*+/:;<=>?@[\\]^`{|}~\x7f"},
    **{ord(char): " " for char in '\0\n\r"_'},
}


class SyncError(Exception):
    pass


class Client:
    def __init__(self, server: str, home: str = ""):
        self.server = server
        self.home = home

    def call(self, tool: str, **arguments):
        if self.home and tool != "list_homes":
            arguments["home"] = self.home
        try:
            payload = homekitctl.call_tool(self.server, tool, arguments)
        except (SystemExit, OSError) as exc:
            raise SyncError(f"{tool}: {exc}") from exc
        result = payload.get("result") or {}
        if payload.get("error") or result.get("isError"):
            text = "; ".join(item.get("text", "") for item in result.get("content", []))
            raise SyncError(f"{tool}: {text or payload.get('error')}")
        content = result["structuredContent"]
        return content.get("items", content)


# --- names -----------------------------------------------------------------


def nfc(name: str) -> str:
    return unicodedata.normalize("NFC", name)


def fold(name: str) -> str:
    return nfc(name).casefold()


def homekit_name(name: str) -> str:
    """The name Home Assistant's bridge publishes for an entity called `name`."""
    return name.translate(_HA_TRANSLATIONS).lstrip("-_ ")[:64].rstrip("-_ ")


def by_name(items: list, kind: str) -> dict:
    index = {}
    for item in items:
        if fold(item["name"]) in index:
            raise SyncError(f"Two {kind}s are called '{item['name']}'; resolve that first.")
        index[fold(item["name"])] = item
    return index


# --- state -----------------------------------------------------------------


def read_state(client) -> dict:
    homes = client.call("list_homes")
    if len(homes) != 1:
        raise SyncError(f"Expected exactly one home, found {len(homes)}.")
    return {
        "home": {"name": homes[0]["name"], "uuid": homes[0]["uuid"]},
        "rooms": [
            {"uuid": room["uuid"], "name": room["name"], "default_room": room["default_room"]}
            for room in client.call("list_rooms")
        ],
        "zones": [
            {"uuid": zone["uuid"], "name": zone["name"], "rooms": zone["rooms"]}
            for zone in client.call("list_zones")
        ],
        "accessories": [
            {
                "uuid": item["uuid"],
                "name": item["name"],
                "visible_name": item["visible_name"],
                "serial": item["serial_number"],
                "room": item["room"],
                "room_uuid": item["room_uuid"],
            }
            for item in client.call("list_accessories")
        ],
    }


def zones_of(state: dict, room_uuid: str) -> list:
    return [zone["name"] for zone in state["zones"] if any(r["uuid"] == room_uuid for r in zone["rooms"])]


# --- planning --------------------------------------------------------------


def new_plan(kind: str, state: dict) -> dict:
    return {
        "kind": kind,
        "home": state["home"],
        "ops": [],
        "zone_conflicts": [],
        "name_diffs": [],
        "untouched": [],
        "extra_rooms": [],
        "extra_zones": [],
        "missing": [],
    }


def move_op(accessory: dict, room_name: str, room_uuid) -> dict:
    return {
        "op": "move",
        "uuid": accessory["uuid"],
        "name": accessory["name"],
        "serial": accessory["serial"],
        "from": accessory["room"],
        "from_uuid": accessory["room_uuid"],
        "to": room_name,
        "to_uuid": room_uuid,
    }


def untouched_reason(serial: str, entities: dict) -> str:
    if serial == BRIDGE_SERIAL:
        return "bridge"
    if serial in entities:
        return "" if entities[serial]["area"] else "no_area"
    if not serial:
        return "no_serial"
    return "stale_entity" if ENTITY_ID.fullmatch(serial) else "native"


def build_plan(state: dict, ha: dict) -> dict:
    plan = new_plan("sync", state)
    areas = by_name(ha["areas"], "HA area")
    entities = {entity["entity_id"]: entity for entity in ha["entities"]}
    for entity in ha["entities"]:
        if entity["area"] and fold(entity["area"]) not in areas:
            raise SyncError(f"{entity['entity_id']} is in area '{entity['area']}', which the export does not list.")

    rooms = by_name(state["rooms"], "room")
    zones = by_name(state["zones"], "zone")
    floors = list(dict.fromkeys(area["floor"] for area in ha["areas"] if area["floor"]))

    def diff(kind, item, wanted):
        if nfc(shown(item)) != nfc(wanted):
            plan["name_diffs"].append({"kind": kind, "uuid": item["uuid"], "homekit": shown(item), "ha": wanted})

    for area in ha["areas"]:
        room = rooms.get(fold(area["name"]))
        if room and room["default_room"]:
            raise SyncError(f"HA area '{area['name']}' has the name of the HomeKit default room.")
        if room:
            diff("room", room, area["name"])
        else:
            plan["ops"].append({"op": "add_room", "name": area["name"]})

    for floor in floors:
        zone = zones.get(fold(floor))
        if zone:
            diff("zone", zone, floor)
        else:
            plan["ops"].append({"op": "add_zone", "name": floor})

    for area in ha["areas"]:
        if not area["floor"]:
            continue
        room, zone = rooms.get(fold(area["name"])), zones.get(fold(area["floor"]))
        current = zones_of(state, room["uuid"]) if room else []
        others = [name for name in current if fold(name) != fold(area["floor"])]
        if others:
            plan["zone_conflicts"].append({"room": area["name"], "wanted": area["floor"], "current": others})
        elif not current:
            plan["ops"].append({
                "op": "add_room_to_zone",
                "room": area["name"],
                "room_uuid": room and room["uuid"],
                "zone": area["floor"],
                "zone_uuid": zone and zone["uuid"],
                "zones_before": [],
            })

    for accessory in state["accessories"]:
        reason = untouched_reason(accessory["serial"], entities)
        if accessory["serial"] in entities:
            diff("accessory", accessory, homekit_name(entities[accessory["serial"]]["name"]))
        if reason:
            plan["untouched"].append({**accessory, "reason": reason})
            continue
        target = entities[accessory["serial"]]["area"]
        if fold(accessory["room"]) != fold(target):
            room = rooms.get(fold(target))
            plan["ops"].append(move_op(accessory, target, room and room["uuid"]))

    plan["extra_rooms"] = [r["name"] for r in state["rooms"] if not r["default_room"] and fold(r["name"]) not in areas]
    plan["extra_zones"] = [z["name"] for z in state["zones"] if fold(z["name"]) not in {fold(f) for f in floors}]
    return plan


def shown(item: dict) -> str:
    """The name the Home app shows. HomeKit can keep another one for the accessory itself."""
    return item.get("visible_name", item["name"])


def rename_op(kind: str, item: dict, new_name: str) -> dict:
    return {"op": f"rename_{kind}", "uuid": item["uuid"], "from": shown(item), "to": new_name}


def build_restore_plan(state: dict, snapshot: dict) -> dict:
    """Return to `snapshot`, matching on UUIDs. Rooms and zones created since then stay and are reported."""
    plan = new_plan("restore", state)
    if state["home"]["uuid"] != snapshot["home"]["uuid"]:
        raise SyncError("The snapshot belongs to another home.")
    current = {kind: {item["uuid"]: item for item in state[kind]} for kind in ("rooms", "zones", "accessories")}
    saved = {kind: {item["uuid"]: item for item in snapshot[kind]} for kind in current}

    for kind, label in (("rooms", "room"), ("zones", "zone"), ("accessories", "accessory")):
        for uuid, item in saved[kind].items():
            if uuid not in current[kind]:
                plan["missing"].append(f"{label} '{item['name']}' [{uuid}]")
            elif not item.get("default_room"):
                now = current[kind][uuid]
                # snapshots from before visible_name only know the accessory name
                name = shown if "visible_name" in item else lambda entry: entry["name"]
                if name(now) != name(item):
                    plan["ops"].append(rename_op(label, now, name(item)))

    for uuid, zone in current["zones"].items():
        members = {room["uuid"]: room["name"] for room in zone["rooms"]}
        wanted = {room["uuid"]: room["name"] for room in saved["zones"].get(uuid, {"rooms": []})["rooms"]}
        base = {"zone": zone["name"], "zone_uuid": uuid}
        for room_uuid in wanted.keys() - members.keys() & current["rooms"].keys():
            plan["ops"].append({
                "op": "add_room_to_zone", "room": wanted[room_uuid], "room_uuid": room_uuid, **base,
                "zones_before": zones_of(state, room_uuid),
            })
        # Rooms created after the snapshot keep their zone; they did not exist to be restored.
        for room_uuid in (members.keys() - wanted.keys()) & saved["rooms"].keys():
            plan["ops"].append({
                "op": "remove_room_from_zone", "room": members[room_uuid], "room_uuid": room_uuid, **base,
            })

    for uuid, item in saved["accessories"].items():
        now = current["accessories"].get(uuid)
        if now and now["room_uuid"] != item["room_uuid"] and item["room_uuid"] in current["rooms"]:
            plan["ops"].append(move_op(now, item["room"], item["room_uuid"]))

    plan["extra_rooms"] = [r["name"] for uuid, r in current["rooms"].items() if uuid not in saved["rooms"]]
    plan["extra_zones"] = [z["name"] for uuid, z in current["zones"].items() if uuid not in saved["zones"]]
    return plan


def build_rename_plan(state: dict, names: dict) -> dict:
    plan = new_plan("rename", state)
    for key, new_name in names.items():
        matches = [a for a in state["accessories"] if key in (a["serial"], a["uuid"])]
        if len(matches) != 1:
            raise SyncError(f"'{key}' matches {len(matches)} accessories; expected exactly one.")
        if {matches[0]["name"], shown(matches[0])} != {new_name}:
            plan["ops"].append(rename_op("accessory", matches[0], new_name))
    return plan


# --- applying --------------------------------------------------------------


def lookup(state: dict, kind: str, uuid, name: str) -> str:
    """UUID from the plan, or of the item created under `name` since the plan was made."""
    if uuid:
        return uuid if any(item["uuid"] == uuid for item in state[kind]) else ""
    item = by_name(state[kind], kind[:-1]).get(fold(name))
    return item["uuid"] if item else ""


def is_done(state: dict, op: dict) -> bool:
    kind = op["op"]
    if kind in ("add_room", "add_zone"):
        return bool(lookup(state, kind[4:] + "s", None, op["name"]))
    if kind in ("add_room_to_zone", "remove_room_from_zone"):
        room = lookup(state, "rooms", op["room_uuid"], op["room"])
        zone_uuid = lookup(state, "zones", op["zone_uuid"], op["zone"])
        members = [r["uuid"] for z in state["zones"] if z["uuid"] == zone_uuid for r in z["rooms"]]
        return (room in members) == (kind == "add_room_to_zone")
    if kind == "move":
        target = lookup(state, "rooms", op["to_uuid"], op["to"])
        return any(a["uuid"] == op["uuid"] and a["room_uuid"] == target for a in state["accessories"])
    items = state[{"rename_room": "rooms", "rename_zone": "zones", "rename_accessory": "accessories"}[kind]]
    return any(item["uuid"] == op["uuid"] and {item["name"], shown(item)} == {op["to"]} for item in items)


def stale_reason(state: dict, op: dict, plan: dict) -> str:
    """Why `op` no longer fits the current state, or an empty string."""
    if is_done(state, op):
        return ""
    kind = op["op"]
    if kind == "move":
        item = next((a for a in state["accessories"] if a["uuid"] == op["uuid"]), None)
        if not item:
            return "accessory is gone"
        if item["serial"] != op["serial"]:
            return f"serial number is now '{item['serial']}'"
        if item["room_uuid"] != op["from_uuid"]:
            return f"accessory is now in '{item['room']}'"
        if op["to_uuid"] and not lookup(state, "rooms", op["to_uuid"], op["to"]):
            return "target room is gone"
    elif kind in ("add_room_to_zone", "remove_room_from_zone"):
        for items, uuid in (("rooms", op["room_uuid"]), ("zones", op["zone_uuid"])):
            if uuid and not lookup(state, items, uuid, ""):
                return f"{items[:-1]} is gone"
        if kind == "add_room_to_zone":
            room = lookup(state, "rooms", op["room_uuid"], op["room"])
            planned = [o["zone"] for o in plan["ops"] if o["op"] == kind and o["room"] == op["room"]]
            allowed = {fold(name) for name in op["zones_before"] + planned}
            others = [name for name in zones_of(state, room) if fold(name) not in allowed]
            if others:
                return f"room is now in zone '{others[0]}'"
    elif kind.startswith("rename_"):
        items = state[{"room": "rooms", "zone": "zones", "accessory": "accessories"}[kind[7:]]]
        item = next((i for i in items if i["uuid"] == op["uuid"]), None)
        if not item or shown(item) != op["from"]:
            return f"name is now '{shown(item)}'" if item else "item is gone"
    return ""


def describe(op: dict) -> str:
    kind = op["op"]
    if kind in ("add_room", "add_zone"):
        return f"{kind} '{op['name']}'"
    if kind == "add_room_to_zone":
        return f"zone '{op['zone']}' += room '{op['room']}'"
    if kind == "remove_room_from_zone":
        return f"zone '{op['zone']}' -= room '{op['room']}'"
    if kind == "move":
        return f"move {op['serial'] or op['uuid']} ('{op['name']}'): {op['from']} -> {op['to']}"
    return f"{kind} [{op['uuid']}]: '{op['from']}' -> '{op['to']}'"


def write_json(directory: Path, kind: str, data: dict) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"homekit-{kind}-{datetime.now():%Y%m%d-%H%M%S-%f}.json"
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return path


def run_op(client, state: dict, op: dict) -> None:
    kind = op["op"]
    if kind in ("add_room", "add_zone"):
        client.call(kind, name=op["name"])
    elif kind in ("add_room_to_zone", "remove_room_from_zone"):
        client.call(
            kind,
            room=lookup(state, "rooms", op["room_uuid"], op["room"]),
            zone=lookup(state, "zones", op["zone_uuid"], op["zone"]),
        )
    elif kind == "move":
        client.call(
            "set_accessory_room", accessory=op["uuid"], room=lookup(state, "rooms", op["to_uuid"], op["to"])
        )
    else:
        client.call(kind, **{kind[7:]: op["uuid"]}, new_name=op["to"])


def apply_plan(client, plan: dict, output_dir: Path) -> None:
    state = read_state(client)
    if state["home"]["uuid"] != plan["home"]["uuid"]:
        raise SyncError("The plan belongs to another home.")
    stale = [f"{describe(op)}: {reason}" for op in plan["ops"] if (reason := stale_reason(state, op, plan))]
    if stale:
        raise SyncError("The plan is out of date, nothing was written:\n  " + "\n  ".join(stale))

    print(f"Snapshot before writing: {write_json(output_dir, 'snapshot', state)}")
    total = len(plan["ops"])
    created = False
    for number, op in enumerate(plan["ops"], 1):
        creates = op["op"] in ("add_room", "add_zone")
        if created and not creates:
            state = read_state(client)  # UUIDs of the rooms and zones just created
            created = False
        try:
            run_op(client, state, op)
        except SyncError as exc:
            raise SyncError(f"Stopped at {number}/{total}, {number - 1} done. {describe(op)}\n  {exc}") from exc
        created = created or creates
        print(f"[{number}/{total}] {describe(op)}")


def verify(state: dict, plan: dict) -> list:
    return [describe(op) for op in plan["ops"] if not is_done(state, op)]


# --- command line ----------------------------------------------------------


def print_plan(plan: dict) -> None:
    def section(title, lines):
        if lines:
            print(f"\n{title} ({len(lines)})")
            for line in lines:
                print(f"  {line}")

    for kind in dict.fromkeys(op["op"] for op in plan["ops"]):
        section(kind, [describe(op) for op in plan["ops"] if op["op"] == kind])
    section("Report only: room already in another zone",
            [f"{c['room']}: wanted {c['wanted']}, is in {', '.join(c['current'])}" for c in plan["zone_conflicts"]])
    section("Report only: names differ",
            [f"{d['kind']} '{d['homekit']}' (HA: '{d['ha']}') [{d['uuid']}]" for d in plan["name_diffs"]])
    for reason in dict.fromkeys(item["reason"] for item in plan["untouched"]):
        section(f"Not touched: {reason}",
                [f"{item['name']} | {item['serial'] or '-'} | {item['room']}"
                 for item in plan["untouched"] if item["reason"] == reason])
    section("Not touched: room unknown to the source", plan["extra_rooms"])
    section("Not touched: zone unknown to the source", plan["extra_zones"])
    section("Gone, cannot be restored", plan["missing"])
    print(f"\n{len(plan['ops'])} operations planned.")


def load(path: str) -> dict:
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SyncError(f"Cannot read {path}: {exc}") from exc


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--server", default=homekitctl.DEFAULT_SERVER)
    parser.add_argument("--output-dir", type=Path, default=Path(__file__).resolve().parents[1] / "artifacts")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("plan").add_argument("--ha", required=True)
    commands.add_parser("apply").add_argument("--plan", required=True)
    commands.add_parser("verify").add_argument("--plan", required=True)
    commands.add_parser("snapshot")
    commands.add_parser("restore").add_argument("--snapshot", required=True)
    commands.add_parser("rename-plan").add_argument("--names", required=True)
    return parser.parse_args()


def run(args: argparse.Namespace) -> int:
    client = Client(args.server)
    if args.command == "apply":
        plan = load(args.plan)
        apply_plan(client, plan, args.output_dir)
        open_ops = verify(read_state(client), plan)
        print("Verified: HomeKit matches the plan." if not open_ops else "NOT in HomeKit:\n  " + "\n  ".join(open_ops))
        return 1 if open_ops else 0

    state = read_state(client)
    if args.command == "verify":
        open_ops = verify(state, load(args.plan))
        print("\n".join(open_ops) or "HomeKit matches the plan.")
        return 1 if open_ops else 0
    if args.command == "snapshot":
        print(write_json(args.output_dir, "snapshot", state))
        return 0

    if args.command == "plan":
        plan = build_plan(state, load(args.ha))
    elif args.command == "restore":
        plan = build_restore_plan(state, load(args.snapshot))
    else:
        plan = build_rename_plan(state, load(args.names))
    print_plan(plan)
    print(f"Plan written, nothing changed: {write_json(args.output_dir, 'plan', plan)}")
    return 0


def main() -> int:
    try:
        return run(parse_args())
    except SyncError as exc:
        print(exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
