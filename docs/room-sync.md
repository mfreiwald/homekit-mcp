# Room and zone sync from Home Assistant

`scripts/manage_homekit_rooms.py` makes Apple Home follow Home Assistant: area → room,
floor → zone, entity → the room of its area. It uses the MCP server on this Mac and a JSON export
from HA, so it needs neither `hass-cli` nor a token.

## Export format

```json
{
  "areas": [{"name": "Studio", "floor": "North Wing"}, {"name": "Shaft", "floor": null}],
  "entities": [{"entity_id": "light.studio", "name": "Ceiling", "area": "Studio"}]
}
```

`area` is the entity's own area, else its device's. `name` is the friendly name. Export all
entities, including those without an area: an entity_id that is missing here is reported as stale.

## Workflow

```bash
python3 scripts/manage_homekit_rooms.py plan --ha artifacts/ha-export.json   # changes nothing
python3 scripts/manage_homekit_rooms.py apply --plan artifacts/homekit-plan-….json
python3 scripts/manage_homekit_rooms.py verify --plan artifacts/homekit-plan-….json
```

`apply` runs exactly the operations in the file: add rooms, add zones, put rooms into zones, move
accessories. It first checks that HomeKit still matches the plan, then writes a snapshot, and stops
at the first error. Running the same plan again resumes it. Everything is addressed by UUID.

To go back, `restore --snapshot FILE` writes a plan for `apply`. Rooms and zones created since then
stay, because nothing is ever deleted. `rename-plan --names FILE` plans accessory renames from
`{"light.studio": "New name"}`. Names are compared by what the Home app shows (`visible_name`).

## What is only reported

- accessories that are native, a bridge itself, have no serial number, have an entity_id HA does not
  know, or whose entity has no area
- rooms and zones that HA does not have
- rooms that already belong to another zone
- names that differ from HA (compared after HA's own clean-up for HomeKit)

Plans, snapshots and exports contain household data. Keep them in `artifacts/` (gitignored).
