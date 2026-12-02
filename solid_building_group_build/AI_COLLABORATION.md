# AI Collaboration

Use this shared plan workspace to agree room layouts and flow before the AI
continues into normal SBG construction. Collaboration contains flat plan shapes,
labels and native door plan previews; roofs, elevations and building rendering
belong to the normal workflow. It opens explicitly; starting the server or ordinary manual work
does not create a collaboration scene.

The design guide's [protected-scene rules](AI_DESIGN_GUIDE.md) apply here.
AI Collaboration is the only scene available for free concept editing.
Navigate Presentation and Trace through the supported workflow while preserving
their saved settings. Standard scene generation requires the client's request.

Choose **Extensions > SBG SketchUp > Start AI Collaboration**, then select the
project dwelling and floor. All concept dwellings on that floor share the same
canvas; the selected dwelling owns new items. The same scene is reused. Presentation and Trace
pages remain available and retain their own cameras and construction content.

Right-click **Add collaboration item** and enter its label, dimensions and type:
Room, Area, Circulation, Alfresco, Patio, Balcony, Porch, External area, Window,
Note or Other. Use Circulation for halls, hallways, corridors and passage zones;
they display yellow while rooms and other internal zones remain light blue.
Collaboration labels use a compact six-point size to reduce overlaps; this does
not change labels or annotations in Trace, Presentation or generated drawings.
Outdoor zones visibly include **/ External** and do not contribute to the internal
building outline. Classification is saved independently of the label.
Use **Add SBG hinged door / cavity
slider** for independent native SBG door previews with handing and editable
dimensions. These do not cut or attach to the constructed building.

Drag inside an item to move it with its label. Double-click a zone to edit its
name, dimensions or type. Right-click **Rename zone** is also available while
reshaping. Use Pencil for corner and edge handles; the orange centre handle
moves the whole shape within that editor. Drag a corner to
reshape it; drag an edge to move both endpoints square to that edge. Double-click
an edge to insert another point, and Delete removes a hovered point. Enter saves;
Esc discards the draft. Right-click **Edit item details** changes
the name or overall dimensions. Double-click an SBG door for its door editor.
Items belonging to another visible dwelling retain that ownership when edited.
Esc cancels the drag or exits the tool. Native SketchUp Move also carries the
whole room and label together. Reopen Start AI Collaboration to change the
dwelling/floor or reactivate the editing tool.

There is no separate editable building perimeter. The exterior is derived from
the internal room and circulation shapes. `internal_outline(model)` reads that
union without creating model geometry. It excludes outdoor areas, notes and
door/window markers. Gaps and separate islands remain explicit; the tool does
not invent wall thickness or bridge missing areas. Retired perimeter records
from the earlier trial are retained hidden for rollback.

These coloured shapes are concept records, not walls, final room zones or
structural assemblies. Review entry, circulation, storage, wall alignment,
door access, stairs and outdoor connections with the client. Keep AI concept
options in this workspace rather than extra ad hoc scenes or disconnected
drawings. Accepted construction is not rebuilt merely because a concept moves.

Once the client and AI agree the room layout and flow, record that decision and
read back the latest shapes, door choices and dimensions. Then continue with the
normal SBG tools in the matching Trace dwelling/floor. Building construction,
roofs and final scenes belong to that normal workflow. There is no automatic
conversion of every sketch into construction or replacement of accepted work.

## Connected assistant actions

Use actual saved project IDs. Opening the workspace is a view/model action;
it does not connect an AI provider or detect an AI session automatically.

```ruby
sbg = SolidBuildingGroupBuild
model = Sketchup.active_model
sbg::AICollaboration.open(model, level_id: saved_level_id, unit_id: saved_unit_id)
sbg::AICollaboration.put_room(model, name: 'Living',
  outline_mm: [[0, 0], [4000, 0], [4000, 5000], [0, 5000]])
```

Nonrectangular outlines are supported. Read the current world coordinates after
client edits: native Move changes the group transform, so the stored original
outline alone is not the final position.

```ruby
model = Sketchup.active_model
api = SolidBuildingGroupBuild::AICollaboration
rows = api.rooms(model)
rows.map(&:last).to_json
group, spec = rows.first
# An authorised revision keeps the existing room identity:
api.put_room(model, name: spec['name'],
  outline_mm: revised_outline_mm, existing: group)
```

`put_item` accepts the same arguments as `put_room`. Generic Door/Window shapes
are only markers. For the actual native SBG door preview, use:

```ruby
api.put_door(model, name: 'D1', family: 'internal_hinged', width_mm: 900,
  height_mm: 2100, x_mm: 4000, y_mm: 2000, angle_degrees: 90,
  swing_position: 'inside_left')
api.put_door(model, name: 'CS1', family: 'cavity', width_mm: 900,
  x_mm: 6000, y_mm: 2000)
```

Door edits use `put_door(... existing: group)` and retain the current Move/Rotate
transform. Never reshape a native door mesh through room boundary handles.
These flat previews reuse the SBG leaf footprint and swing geometry without a host wall. A cavity preview
does not verify a physical pocket or framing connection; check those when building.
Default read-back is limited to the selected collaboration dwelling/floor;
`rooms(model, all: true)` inspects all concept contexts. Once the client accepts
the layout, use its current outlines in the existing SBG workflow on the matching
Trace dwelling/floor. Verify final usable room zones and wall/door/stair
relationships. A concept shape and area label do not establish design compliance.

## Saving and compatibility

The dedicated **Collaboration** tag folder groups the workspace's intent tags.
Its independent groups and private records keep editing separate from constructed
assemblies; a tag folder alone does not enforce that separation.

An optional **Add whole-house example to empty layout** action creates an authored
two-bedroom illustration with entry, yellow circulation hall, storage, wet
rooms, open living/kitchen/dining, alfresco and five native door previews. It is
an editable demonstration, not the client's accepted design or a site-fit claim.

Concepts and labels are normal saved SketchUp groups with a separate kind and
hidden-by-default concept tags. The scene saves which context is displayed.
Existing projects need no conversion. Older SBG releases retain the groups as
SketchUp geometry but cannot edit them through this tool. Existing room-zone
and assembly schemas are unchanged.
