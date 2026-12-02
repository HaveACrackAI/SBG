# Deck and balcony balustrades

Choose **SBG Components → Balustrades → Aluminium pickets / Glass panels**.
Select the owning deck/floor, or its Trace floor and dwelling, before starting.
Set dimensions, then choose the aluminium finish in the existing Colours library.
Select an open connected edge chain first, or click the required deck-edge points
at the finished surface and press Enter. Repeat the first point to close a whole
perimeter; leave doorway/access openings out of the selected run. Escape cancels.
This creates level-deck balustrades. Use the stair workflow for sloping stair rails.
Glass panels are framed by aluminium posts and top/bottom rails in this version.

Use Pencil on the assembly to edit its dimensions/style or choose another library
colour. Existing page visibility and floor/dwelling ownership are preserved.
Move/rotate the assembly normally; remove non-unit scaling or tilt before editing
its dimensions. Saved paths use millimetres and rebuild from the current transform.
Post, rail, infill and finish choices are model design inputs. The geometry does
not certify glass selection, structural loads, attachment, deck adequacy or local
compliance; those remain project-specific confirmation, not automatic approvals.

## Connected-server workflow

Inspect the owning floor, finished surface, intended guarded edges and chosen
finish before building. Do not add rails across an access opening or guard every
edge without reviewing the layout. Read the complete current implementation.
`BalustradeRun.build(model, spec, points, existing=nil, operation:true)` is the
complete assembly action. `spec` includes `style` (`Aluminium pickets` or `Glass
panels`), `level_id`, actual `unit_id` where applicable and `colour_id` from
`LibraryAdapter.texture_materials('Colours')`. An optional `host_floor_pid` must
identify the actual deck/slab and match its ownership. Reuse approved dimensions;
`DEFAULTS` supplies editable design starting values, not universal minimums.

Supply a list of world `[x,y,z]` millimetre points at the deck finished surface.
The action validates inputs, builds closed member solids and shared corner posts,
saves `balustrade_spec_json`, stamps ownership and applies the existing component
display rule. For an existing run, read its saved spec and world-transform its
saved points before passing it as `existing`; do not regenerate the deck or
substitute a stair rail. Verify the actual rail/infill result, deck-edge fit,
openings, selected material and saved views before accepting it.

No previous Cordeaux custom balustrade is auto-converted. New assemblies use
`kind: balustrade_run`, schema 1, and the supported Pencil editor/updater route.
