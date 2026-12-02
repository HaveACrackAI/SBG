# Section execution and editable layers

Read the applicable section when entering/resuming that work or when its instructions change. This supplements the main guide; it does not remove its per-instruction read or any approval, preservation or verification requirement. Reuse unchanged operating knowledge instead of rediscovering it through broad searches.

### Current decisions and efficient execution inside each section

Keep the existing stage order, approvals and checks. Optimise execution within
it, not by removing checks or treating normal client revisions as errors.
Read the complete guide as required; then use the software/action map to find
the relevant supported entry point. Avoid repeated whole-source dumps, broad
filesystem searches and guessing method names. Fetch bounded source ranges and
complete relevant tool instructions; a truncated result is not a complete read.

Use `AIWorkflowController.working_context(model)` for the compact current view.
Record each settled choice with `record_decision(decision:, reason:, topic:,
status:)`: use a stable topic including dwelling and floor where appropriate,
and status `accepted`, `deferred` or `rejected`. A later correction of the same
topic replaces its current value, retaining the history. Reconcile legacy prose
against the latest explicit client decisions and actual model once; do not
silently infer current facts from an older brief or overwrite stage evidence.
After reconciling older prose into current topics against actual approvals/model state, call `confirm_current_brief(evidence:)` once. It acknowledges the reviewed history without deleting it; later unkeyed notes trigger a new review. A deferred/rejected topic is not permission to perform that work later.

Before a section, use `plan_execution(objective:, actions:, missing:)` to record
the intended result, short supported action sequence and genuinely unanswered
client decisions. The plan grants no permissions and does not close a stage.
Inspect the model and supplied references before asking questions. Reuse settled
answers, group related missing choices, and proceed through authorised actions.
Record actual action outcomes with `record_execution_result(action:, status:, evidence:)`; built work remains in `working_context.remaining_actions` until checked or saved. Updating questions for the same objective retains checked results. These records do not themselves save the model or prove geometry. A new decision is required only when it materially changes design, scope or a
required approval. Keep this planning internal and explain only useful outcomes.

Measure actual elapsed work with `record_execution_time(phase:, seconds:)` where
available: retrieval, modelling, verification, client_wait and design_revision.
Do not invent durations or attribute unobserved host thinking time. Compare time
to a verified client-accepted result, preserving normal revision work separately.

Progress must distinguish planned, attempted, built, checked and saved. A promise,
an aborted operation, a saved note or a tool success alone is not completed work.
Report unfinished work explicitly. Do not announce a ready-to-inspect result
until the relevant visible change exists and its scope has been checked.

Before constructing stairs, compare the actual corresponding upper/lower frame
and finished wall faces, floor levels, opening, stair envelope, landings and rail
choices together. Do not cut another opening to compensate for unexplained wall
offsets. After a wall or assembly changes, identify and recheck its dependent
slab/cassette edges and bearings, connected walls, openings, zones, fixtures,
joinery and access. A prior coverage/fit check is stale for the affected area;
unaffected work and approvals remain preserved. Stop claiming roof readiness
while those dependencies or guards remain unresolved.

### Find requested items throughout the workflow

Resource discovery applies in every section, not just to balustrades. Check the
installed supported actions and project/personal libraries first. If the desired
item is absent, research a suitable external source (for example 3D Warehouse
for model components, manufacturer resources or another appropriate library).
Extension Warehouse supplies extensions; do not confuse it with model assets.
Use [project_library.rb](project_library.rb) and [component_browser.rb](component_browser.rb) for the existing supported library/import procedure, preserving provenance,
licence, scale, orientation, materials, ownership and editability where supported.
Client authorisation to source an item is not permission to install arbitrary
extensions, execute downloaded scripts or substitute an unapproved design.
Ask only for a real product/design/cost choice or an unsupported operation.
Do not say an item is impossible merely because a preset is absent. The installed
aluminium and glass deck/balcony balustrade tools are reusable native options.

Library layers must be checked through product selection, units, thickness,
position, inclusion, saved specification and generated geometry. Distinguish a
drawn layer from an intentional recorded-only specification. Do not claim a
recorded layer was built. For brick-to-block replacement, inspect the existing
wall finish/cavity/frame path before proposing a separate retaining-wall tool;
keep the specified frame datum and accepted neighbouring work. Insulation within
a frame occupies that space rather than automatically increasing wall depth.

### Editable layer geometry

Use the complete editors and saved assembly actions, not patched faces. See
[wall_assembly.rb](wall_assembly.rb), [wall_added_layers.rb](wall_added_layers.rb),
[floor_library.rb](floor_library.rb) and [roof_added_layers.rb](roof_added_layers.rb).
Library product thickness reaches wall layers through both material dropdowns
and the library chooser; explicit unsized/texture-only products retain the entered
size. Masonry leaf sizes are editable; preset leaf count/order remain protected.
For an existing framed wall that must stay put while replacing brick with block,
choose the frame anchor (`anchor: 'frame'` in the WallLibrary payload); the
existing outside-face anchor remains the default. Recheck attached openings and
adjacent assemblies after any thickness change.

New additional layers default to Draw, with a required material and positive size. Each layer has an explicit drawn/recorded choice. Existing recorded
layers stay recorded. Give drawn layers a product, positive thickness and an
actual supported position; do not call an empty or rejected layer built. Outer
and inner wall additions can sit beyond the existing finish/lining. In-frame
layers occupy clear space without intersecting framing; frame-adjacent additions
must fit the available gap rather than overlap the existing lining or finish.
Floor/slab additions preserve outlines and stair voids: above/below the existing
assembly, or downwards below sheeting/topping within available clear spaces.
These do not automatically redesign supporting structure or move level datums.

Roof additions follow the actual covering planes. Above-framing, within-framing
and below-raked-frame positions use clear spaces; below-raked-frame does not mean
a new flat ceiling beneath a truss. Envelope-only roofs have no framing cavity to
infer. Mixed-pitch layer junctions require an explicit detail and are rejected
rather than filled with invented geometry. Roof blanket nominal product thickness
and installed compressed modelling depth are different values; inspect both.
Other explicitly recorded-only roof slots remain specifications, not a claim that
the corresponding geometry was generated. Verify weathering, clearances, exposed
ends and adjoining finishes after layer changes before accepting the result.


## Ordered physical build-up trial

Use the construction editor's explicit Ordered physical build-up mode for inserting sheets between existing assembly layers. Preserve the selected structural/reference datum. An included physical layer reserves thickness even with Draw off; specification-only notes do not. Do not silently convert legacy recorded notes. Review material, thickness and position before explicitly marking a note physical. Preserve core order; use Before/Between placement and Earlier/Later for added layers. In-frame insulation occupies its host space rather than increasing the serial envelope.

The saved optional `layer_stack` version is 1. Each added row in that recipe requires an explicit `physical` boolean. Preserve its stable ID, order and datum through library apply, defaults and presets. Unknown versions or incomplete orders require review, not guessed conversion. Existing recipes without this field keep legacy behaviour. Selecting the existing sarking material slot alone is specification-only; use Add layer for physical sarking.

Ordered compound inserted-gable junctions are not supported in this trial. Do not change an accepted roof form or invent a model-only workaround to bypass that refusal. Use the supported native editor/replacement path, not direct raw compound-builder experiments in client models. Do not downgrade and rebuild a physical recipe with an older software version; retain the pre-trial recovery model.
