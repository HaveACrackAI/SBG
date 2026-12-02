# AI capability actions: focused design proposal

29 October 2026 | Branch document for review | Proposed interfaces, not implemented

## Purpose and boundary

Update, 31 October 2026: the separate [AI Collaboration workspace](AI_COLLABORATION.md)
now provides the supported shared plan-layout stage and callable Ruby actions.
Use its operating guide for actual entries. The broader capability catalogue,
whole-project status checker and durable job-status interfaces below remain proposals.

Make the correct SBG workflow easier for a connected AI to discover and execute.
Retain the current design freedom, native assembly tools, project choices and
library. Avoid another generator, a provider-specific AI application or a blanket
permission gate. This document is the first deliverable; it does not expose new
server tools, add UI controls, change the guide or authorise changes to the model.

The owner separately authorised the narrow Trace fittings level-resolution fix on
this branch. The label-refresh visibility code fix is not part of that scope.

## Confirmed observations and their limits

| Observation | Established evidence | What remains unverified |
| --- | --- | --- |
| Internal builders can omit dependent work | SlabTool.start calls build and then lower_brick_finish for a positive rebate drop; build alone omits that integration. | Exact calls used by the other AI and a complete independent repro of its slab result. |
| Different gable operations are easy to confuse | Add Insert Gable uses InsertGablePicker -> insert_gable_update -> replace_with_update. The other AI reported using projecting_gable_update, a different perimeter operation. | Cause of the reported underside/cladding defect through the normal Insert Gable path. |
| Roof coverage is a partial check | build_stable checks candidate roof-surface coverage, not every lining/cladding/junction. | A validated whole-roof assembly acceptance check. |
| Refresh can change visibility | OpeningPlanLabels.refresh synchronises labels and rewrites ground/first-floor label-tag visibility in every saved page and the current view. | A separately approved refresh code correction. |
| Fittings Trace visibility assumes particular IDs | TraceSetup.apply_trace_scene compares against ground-level/level-N; the inspected valid project uses ground-floor. | Native scene-switch/reopen verification of the branch fix. |
| Completeness is brief-dependent | Zones, fittings and ceilings can exist as saved SBG objects, but existence alone does not prove every intended room is complete. | A machine-readable agreed brief and reliable room-to-fitout/ceiling associations for each supported case. |

## 1. Discoverable, complete supported actions

Publish a small capability catalogue based on current working tool paths. Each
entry should state the design intent, accepted inputs/units, required selection,
level/dwelling context, actual callable entry point, validation, side effects,
result identity and read-back checks. Include unsupported cases explicitly.

Start with a few demonstrated pain points; do not promise a complete API merely
because every Ruby helper is callable. Suggested first actions:

- Create/edit a slab with its supported host and dependent brick-rebate updates.
- Add/edit an Insert Gable through the same geometry preparation and validation
  as the normal tool; keep full gable and projecting perimeter operations distinct.
- Inspect project/room completeness without changing the model or view.
- Refresh or update labels with explicit side-effect information and a separately
  defined visibility-preservation policy.

Implementation, if approved, should reuse the normal tool's operation rather
than duplicate its geometry maths. Shared validated data operations can serve
both the UI and an AI caller while the UI retains its picker/dialog interaction.
This may require a small extraction of a complete existing action; scope and
dependency checks are required before changing shared code.

For each action, require explicit scalar units and stable entity/context IDs;
validate stale or mismatched inputs before mutation. An action should return the
affected identity and verified state, not simply 'done'. Cancellation or failure
must leave accepted work intact. Do not add silent correction, component
substitution or defaults that change the agreed design.

## 2. Short worked examples

These are semantic examples to develop into tested recipes, not executable code
or new command names. Each recipe should show required inputs, action choice,
expected output and views/records to check.

| Request | Appropriate existing workflow | Required check |
| --- | --- | --- |
| Make this complete roof end a gable | Full gable/hip-eave edge action on the intended roof end. | Correct full end, cladding extent and eave/fascia junctions. |
| Add a gable feature within this roof plane | Add Insert Gable: measured endpoints on one plane, upslope, pitch and cladding setback, then the normal replacement action. | Roof surface and underside, cladding and any applicable front-eave porch-ceiling boundary. |
| Project a narrower front gable beyond the main boundary | Resolve the intended geometry and the appropriate supported action first; projecting_gable_update is not interchangeable with Add Insert Gable. | Consistent wall/perimeter/source-edge relationships, lining and regeneration. Separate test needed before declaring this a supported AI recipe. |
| Cover the alfresco with the main roof | Trace the agreed building/alfresco roof layout using the actual finished-face/eave conventions. | The main roof covers the intended area; no substitute boxed/parapet patio object added without a design request. |
| Create the selected waffle-pod slab and brick rebate | Complete slab action with host/default choices and its dependent brick-finish adjustment. | Slab footprint/top level, relevant rebate edges and supported brick drop; no assumption that rebate equals floor step-down. |

Do not invent a one-size-fits-all roof recipe, numeric construction detail or
worldwide planning rule. Use the current installed action contract and agreed
project information.

## 3. Read-only project status check

Proposed request: 'What is missing from this model against the agreed brief?'
It must inspect saved records and relevant visible geometry without invoking
builders, migrating records, refreshing labels, changing selection, creating
scenes, moving the camera, showing/hiding tags or saving the model. Existing
QA.audit stores a report and opens a dialog; it is not a read-only substitute.
ComponentSettings.read can migrate private settings; a status reader must not
invoke that migration as an incidental step.

Inputs: current model identity/revision, agreed scope/brief, intended rooms,
dwellings/levels and relevant completion stage. Read the project-selected level
and saved identities; do not infer level ownership from display names.

Return evidence-backed categories:

- **Present and checked:** identify the actual record/object and checks performed.
- **Missing:** an agreed requirement has no matching record/object after a
  supported search. A room name label alone is not a room zone.
- **Needs review:** ambiguous association, stale link, unresolved level or an
  object whose geometry does not establish the claimed result.
- **Not requested/not applicable:** avoid marking a concept incomplete for
  optional detail outside its agreed stage.
- **Not verifiable by this check:** name the limitation instead of guessing.

For each intended room, reconcile actual zone records, names/types, outline and
level/dwelling ownership. Check requested fittings and ceilings where their saved
metadata establishes the relationship. Missing semantic links must be reported
as unverified rather than inferred from a nearby bounding box. Account for open
plan spaces, voids, multiple dwellings and optional/unrequested items.

Report short findings with affected identities, evidence and suggested next
actions. Do not automatically create a missing zone/ceiling or repair a link.
Verify the checker itself is read-only with before/after comparisons of model
attributes, entities, tags, page visibility, selection, camera and modified state.

## 4. Make side effects explicit

Catalogue whether an action changes geometry, saved parameters, other assemblies,
labels, current visibility, saved scenes, selection, active tool/camera, private
settings or saved files. Opening a UI can also mutate state; do not classify it
as read-only solely because the user did not click Apply. Give the AI a narrower
action where available, and a clear reason when no safe supported action exists.

The installed guide already requires owner intent for label-visibility changes.
That instruction is not enforcement. A future refresh implementation change must
define its own scope, preserve accepted scene choices and be tested separately.

## 5. Trace fittings fix on this branch

Use the saved Trace level ID to resolve the current ComponentSettings storey
index and the existing ComponentBrowser fitout tag name. Remove the two
hard-coded ID-spelling conditions. Preserve tags, ownership and display names.
On unresolved/invalid records, retain fittings visibility and report the problem.
The later Trace component/representation visibility pass must also avoid treating
an unresolved index as ground floor. Opening-label and Presentation logic remain
outside the changed behaviour.

Ordering evidence: ComponentSettings.storey_index ranks saved levels by RL;
ComponentBrowser's legacy placement paths use array position. This branch uses
the existing visibility consumer's height ranking; it does not retag occupants,
reorder saved levels or redesign component placement. Existing components with
conflicting legacy tag/index metadata require separate inspection, not an
automatic migration. Basements and per-dwelling ordering need an explicit future
convention rather than renaming occupied levels.

## Wish list: visible calculation state for people and AI

Requested by the owner on 31 October 2026 after a roof build completed successfully
while its connection reply had already timed out. Give users a clear running,
completed or failed indication, and let a connected AI read that operation's
state/result separately from the original request. A response timeout must not
be reported as a confirmed calculation failure or trigger an automatic retry.

Show the actual stage where known, such as calculating the roof, generating
details or validating framing. Do not invent percentages or an estimated finish
time. Define how the indication remains available while SketchUp is occupied;
a status query queued on the same blocked UI thread is insufficient. Preserve
the final result long enough to reconnect and distinguish completion, failure
and an unknown/interrupted state. Any safe cancellation needs its own design.

This is a future improvement for review, not implemented by the roof fix.

## Acceptance before any capability implementation/release

Choose one complete action and a small approved test model. Compare the normal
UI path with the proposed callable path for fresh creation and existing edits.
Check cancellation, stale inputs, failure/rollback, defaults, ownership and saved/
reopened behaviour. Test the user's reported configuration and nearby accepted
behaviour. For the status check, prove no model/view/settings writes. No client
model diagnostic rebuilds. Update the guide, map and updater review with any
accepted implementation; required conversions must accompany a changed contract.

This document is a reviewable plan. None of the proposed capability commands,
status UI, show-all-levels toggle or new stable-ID migration is implemented here.
