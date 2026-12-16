"""Run with: python3 -m unittest discover -s scripts/tests"""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import manage_homekit_rooms as sync


class FakeHome:
    """In-memory stand-in for the MCP server, same tool names and result shapes."""

    def __init__(self):
        self.rooms = {"r-default": "Default", "r-studio": "Studio", "r-lab": "Labor"}
        self.zones = {"z-north": ("Nordflügel", ["r-studio"])}
        self.accessories = {
            "a-1": ("Lampe", "light.studio", "r-default"),
            "a-2": ("Markise", "cover.lab", "r-lab"),
            "a-3": ("Fremdgerät", "SN-123", "r-default"),
            "a-4": ("Bridge", "homekit.bridge", "r-default"),
            "a-5": ("Weg", "light.gone", "r-default"),
            "a-6": ("Skript", "script.hello", "r-default"),
        }
        self.shown = {}  # visible name, where it differs from the accessory name
        self.writes = []
        self.fail_on = None

    def call(self, tool, **args):
        if tool == "list_homes":
            return [{"name": "Testhaus", "uuid": "h-1"}]
        if tool == "list_rooms":
            return [{"uuid": u, "name": n, "default_room": u == "r-default"} for u, n in self.rooms.items()]
        if tool == "list_zones":
            return [
                {"uuid": u, "name": n, "rooms": [{"uuid": r, "name": self.rooms[r]} for r in members]}
                for u, (n, members) in self.zones.items()
            ]
        if tool == "list_accessories":
            return [
                {"uuid": u, "name": n, "serial_number": s, "room_uuid": r, "room": self.rooms[r],
                 "visible_name": self.shown.get(u, n)}
                for u, (n, s, r) in self.accessories.items()
            ]
        if tool == self.fail_on:
            raise sync.SyncError("boom")
        self.writes.append((tool, args))
        if tool == "add_room":
            self.rooms[f"r-new-{args['name']}"] = args["name"]
        elif tool == "add_zone":
            self.zones[f"z-new-{args['name']}"] = (args["name"], [])
        elif tool == "add_room_to_zone":
            self.zones[args["zone"]][1].append(args["room"])
        elif tool == "remove_room_from_zone":
            self.zones[args["zone"]][1].remove(args["room"])
        elif tool == "set_accessory_room":
            name, serial, _ = self.accessories[args["accessory"]]
            self.accessories[args["accessory"]] = (name, serial, args["room"])
        elif tool == "rename_accessory":
            _, serial, room = self.accessories[args["accessory"]]
            self.accessories[args["accessory"]] = (args["new_name"], serial, room)
            self.shown.pop(args["accessory"], None)
        elif tool == "rename_room":
            self.rooms[args["room"]] = args["new_name"]
        elif tool == "rename_zone":
            self.zones[args["zone"]] = (args["new_name"], self.zones[args["zone"]][1])
        else:
            raise AssertionError(f"unexpected tool {tool}")
        return {"changed": True}


HA = {
    "areas": [
        {"name": "Studio", "floor": "Nordflügel"},
        {"name": "Labor", "floor": "Nordflügel"},
        {"name": "Atelier", "floor": "Südflügel"},
        {"name": "Schacht", "floor": None},
    ],
    "entities": [
        {"entity_id": "light.studio", "name": "Lampe", "area": "Studio"},
        {"entity_id": "cover.lab", "name": "Markise (groß)", "area": "Atelier"},
        {"entity_id": "script.hello", "name": "Skript", "area": None},
    ],
}


def ops(plan, kind):
    return [op for op in plan["ops"] if op["op"] == kind]


class PlanTests(unittest.TestCase):
    def setUp(self):
        self.home = FakeHome()

    def plan(self, ha=HA):
        return sync.build_plan(sync.read_state(self.home), ha)

    def test_missing_rooms_and_zones_are_planned(self):
        plan = self.plan()
        self.assertEqual([op["name"] for op in ops(plan, "add_room")], ["Atelier", "Schacht"])
        self.assertEqual([op["name"] for op in ops(plan, "add_zone")], ["Südflügel"])

    def test_floor_becomes_zone_and_area_without_floor_gets_none(self):
        pairs = [(op["room"], op["zone"]) for op in ops(self.plan(), "add_room_to_zone")]
        self.assertEqual(pairs, [("Labor", "Nordflügel"), ("Atelier", "Südflügel")])

    def test_only_accessories_with_a_current_entity_id_and_area_move(self):
        moves = {op["uuid"]: (op["from"], op["to"]) for op in ops(self.plan(), "move")}
        self.assertEqual(moves, {"a-1": ("Default", "Studio"), "a-2": ("Labor", "Atelier")})

    def test_untouched_accessories_are_reported_with_reason(self):
        reasons = {item["uuid"]: item["reason"] for item in self.plan()["untouched"]}
        self.assertEqual(
            reasons, {"a-3": "native", "a-4": "bridge", "a-5": "stale_entity", "a-6": "no_area"}
        )

    def test_operations_are_ordered_rooms_zones_memberships_moves(self):
        kinds = [op["op"] for op in self.plan()["ops"]]
        order = ["add_room", "add_zone", "add_room_to_zone", "move"]
        self.assertEqual(kinds, sorted(kinds, key=order.index))

    def test_room_already_in_another_zone_is_reported_not_changed(self):
        self.home.zones["z-own"] = ("Eigene", ["r-lab"])
        plan = self.plan()
        self.assertNotIn("Labor", [op["room"] for op in ops(plan, "add_room_to_zone")])
        self.assertEqual(
            plan["zone_conflicts"], [{"room": "Labor", "wanted": "Nordflügel", "current": ["Eigene"]}]
        )

    def test_rooms_and_zones_unknown_to_ha_are_reported(self):
        self.home.rooms["r-old"] = "Altraum"
        self.home.zones["z-old"] = ("Altzone", [])
        plan = self.plan()
        self.assertEqual((plan["extra_rooms"], plan["extra_zones"]), (["Altraum"], ["Altzone"]))

    def test_room_differing_only_in_case_is_reused_and_reported(self):
        self.home.rooms["r-lab"] = "labor"
        plan = self.plan()
        self.assertNotIn("Labor", [op["name"] for op in ops(plan, "add_room")])
        self.assertIn({"kind": "room", "uuid": "r-lab", "homekit": "labor", "ha": "Labor"}, plan["name_diffs"])

    def test_decomposed_umlauts_count_as_the_same_name(self):
        self.home.zones["z-north"] = ("Nordflügel", ["r-studio"])
        self.assertEqual([op["name"] for op in ops(self.plan(), "add_zone")], ["Südflügel"])

    def test_duplicate_room_names_abort_the_plan(self):
        self.home.rooms["r-twin"] = "STUDIO"
        with self.assertRaises(sync.SyncError):
            self.plan()

    def test_entity_in_an_unknown_area_aborts_the_plan(self):
        broken = {"areas": [], "entities": [{"entity_id": "light.studio", "name": "L", "area": "Studio"}]}
        with self.assertRaises(sync.SyncError):
            self.plan(broken)

    def test_names_are_compared_the_way_ha_publishes_them(self):
        self.home.accessories["a-2"] = ("Markise -groß", "cover.lab", "r-lab")
        self.assertEqual([d for d in self.plan()["name_diffs"] if d["kind"] == "accessory"], [])


class HomeKitNameTests(unittest.TestCase):
    def test_special_characters_are_replaced_and_ends_stripped(self):
        self.assertEqual(sync.homekit_name("Licht_(Süd/West)!"), "Licht -Süd-West")

    def test_name_is_cut_to_64_characters(self):
        self.assertEqual(len(sync.homekit_name("x" * 80)), 64)


class ApplyTests(unittest.TestCase):
    def setUp(self):
        self.home = FakeHome()
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.out = Path(self.dir.name)

    def plan(self):
        return sync.build_plan(sync.read_state(self.home), HA)

    def test_apply_reaches_the_plan_and_addresses_by_uuid(self):
        plan = self.plan()
        sync.apply_plan(self.home, plan, self.out)
        self.assertEqual(self.home.accessories["a-2"][2], "r-new-Atelier")
        self.assertEqual(self.home.zones["z-new-Südflügel"][1], ["r-new-Atelier"])
        self.assertEqual(sync.verify(sync.read_state(self.home), plan), [])
        moves = [args for tool, args in self.home.writes if tool == "set_accessory_room"]
        self.assertEqual({m["accessory"] for m in moves}, {"a-1", "a-2"})

    def test_second_plan_after_apply_is_empty(self):
        sync.apply_plan(self.home, self.plan(), self.out)
        self.assertEqual(self.plan()["ops"], [])

    def test_snapshot_is_written_before_the_first_write(self):
        self.home.fail_on = "add_room"
        with self.assertRaises(sync.SyncError):
            sync.apply_plan(self.home, self.plan(), self.out)
        snapshot = json.loads(next(self.out.glob("homekit-snapshot-*.json")).read_text(encoding="utf-8"))
        self.assertEqual(len(snapshot["accessories"]), 6)
        self.assertEqual(self.home.writes, [])

    def test_first_error_stops_the_run(self):
        self.home.fail_on = "add_zone"
        with self.assertRaises(sync.SyncError):
            sync.apply_plan(self.home, self.plan(), self.out)
        self.assertEqual({tool for tool, _ in self.home.writes}, {"add_room"})

    def test_plan_is_refused_when_an_accessory_moved_since(self):
        plan = self.plan()
        self.home.accessories["a-1"] = ("Lampe", "light.studio", "r-lab")
        with self.assertRaises(sync.SyncError):
            sync.apply_plan(self.home, plan, self.out)
        self.assertEqual(self.home.writes, [])

    def test_plan_is_refused_when_a_room_joined_another_zone_since(self):
        plan = self.plan()
        self.home.zones["z-own"] = ("Eigene", ["r-lab"])
        with self.assertRaises(sync.SyncError):
            sync.apply_plan(self.home, plan, self.out)
        self.assertEqual(self.home.writes, [])

    def test_partly_applied_plan_can_be_resumed(self):
        plan = self.plan()
        self.home.fail_on = "set_accessory_room"
        with self.assertRaises(sync.SyncError):
            sync.apply_plan(self.home, plan, self.out)
        self.home.fail_on = None
        sync.apply_plan(self.home, plan, self.out)
        self.assertEqual(sync.verify(sync.read_state(self.home), plan), [])

    def test_verify_reports_what_is_missing(self):
        self.assertEqual(len(sync.verify(sync.read_state(self.home), self.plan())), len(self.plan()["ops"]))


class RestoreTests(unittest.TestCase):
    def test_restore_plan_puts_rooms_zones_and_names_back_by_uuid(self):
        home = FakeHome()
        before = sync.read_state(home)
        with tempfile.TemporaryDirectory() as out:
            sync.apply_plan(home, sync.build_plan(before, HA), Path(out))
            home.call("rename_accessory", accessory="a-1", new_name="Anders")
            home.call("rename_room", room="r-lab", new_name="Anderes Labor")
            plan = sync.build_restore_plan(sync.read_state(home), before)
            sync.apply_plan(home, plan, Path(out))
        after = sync.read_state(home)
        self.assertEqual(after["accessories"], before["accessories"])
        self.assertEqual(after["zones"][0], before["zones"][0])
        self.assertEqual(home.rooms["r-lab"], "Labor")
        self.assertEqual(plan["extra_rooms"], ["Atelier", "Schacht"])


class RenamePlanTests(unittest.TestCase):
    def test_rename_plan_addresses_by_serial_and_skips_matching_names(self):
        home = FakeHome()
        plan = sync.build_rename_plan(
            sync.read_state(home), {"light.studio": "Deckenlampe", "cover.lab": "Markise"}
        )
        self.assertEqual([(op["uuid"], op["from"], op["to"]) for op in plan["ops"]], [("a-1", "Lampe", "Deckenlampe")])

    def test_accessory_whose_visible_name_lags_behind_is_renamed(self):
        home = FakeHome()
        home.shown["a-1"] = "Altes Licht"
        plan = sync.build_rename_plan(sync.read_state(home), {"light.studio": "Lampe"})
        self.assertEqual([(op["from"], op["to"]) for op in plan["ops"]], [("Altes Licht", "Lampe")])
        self.assertTrue(sync.verify(sync.read_state(home), plan))
        with tempfile.TemporaryDirectory() as tmp:
            sync.apply_plan(home, plan, Path(tmp))
        self.assertEqual(sync.verify(sync.read_state(home), plan), [])

    def test_restore_uses_visible_names_and_accepts_older_snapshots(self):
        home = FakeHome()
        home.shown["a-2"] = "Schatten"
        new = sync.read_state(home)
        old = json.loads(json.dumps(new))
        for item in old["accessories"]:
            del item["visible_name"]
        self.assertEqual(sync.build_restore_plan(new, new)["ops"], [])
        self.assertEqual(sync.build_restore_plan(new, old)["ops"], [])
        home.call("rename_accessory", accessory="a-2", new_name="Neu")
        now = sync.read_state(home)
        self.assertEqual([op["to"] for op in sync.build_restore_plan(now, new)["ops"]], ["Schatten"])
        self.assertEqual([op["to"] for op in sync.build_restore_plan(now, old)["ops"]], ["Markise"])

    def test_unknown_serial_is_refused(self):
        with self.assertRaises(sync.SyncError):
            sync.build_rename_plan(sync.read_state(FakeHome()), {"light.nope": "X"})


if __name__ == "__main__":
    unittest.main()
