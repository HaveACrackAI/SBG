# SBG 2.6.46 - AI assistant choice and wall splitting

Project Setup now offers Auto, Codex, Claude, Gemini and Custom AI assistants,
with saved selection and a Save & Test CLI check. Windows executable and command
wrappers are supported. AI review can use the existing drawing-packet cache
when no output folder is configured. Existing packet and geometry validation,
source checks and explicit candidate Apply remain in place.

Codex detection and Save & Test were verified in the installed SketchUp extension.
Claude/Gemini transport and validation were checked with synthetic responses;
authenticated reviews with those services remain unverified. Install and sign
in to the chosen CLI separately. Custom adapters must accept prompts on stdin
and return the requested JSON on stdout. Running a review sends selected packet
data and drawing images to the chosen service. Save & Test only checks the CLI.

This update also includes the previously accepted internal/external Split Wall
tool and finite/manual roof-abutment preparation corrections since 2.6.42.
Opening hosts and offsets are preserved when splitting supported walls. The
accepted dual-roof framing comparison was regenerated for the roof corrections
and matched the baseline. Existing timber construction and validations remain.

Australian/US base libraries, personal-library preservation, setup, MIT code
licence and supplier notices are unchanged. No personal database, company
defaults, logo, client model or private repository history is included.

Verified host: SketchUp 2026 on Windows. Other host releases, macOS and complete
fresh-machine PDF/OCR dependency discovery remain unverified. Review assemblies
for the project before construction; these checks are not structural certification.

---

# SBG 2.6.42 - roof editing and framing update

This update includes the accepted manual takeover/resume control in the existing
AI Workflow Controller, and connected-wall roof corrections approved since the
initial public release. Manual takeover preserves the saved workflow stage;
resume restores the existing AI stage checks.

Roof improvements cover partial wall abutments stopping at the finished wall
end, zero-eave and high-side preparation, square wall/exposed corner edits,
and bounded missing upper framing courses. Existing full timber sizes,
clearances, finite connections and surface/coverage validation remain enforced.

Focused checks exercised fresh roof creation, normal wall/exposed edits,
framing generation, repeated member geometry, and assembly-SKP disk reload and
regeneration in SketchUp 2026 on Windows. The owner tested and accepted the
installed update. These checks do not certify every roof shape or structural
capacity. Review generated assemblies for the project before construction.

The Australian and US base libraries, installation process, MIT code licence,
supplier notices and demonstration video are unchanged. Personal company
settings, logos, project models and private Git history are excluded.

Install the new RBZ through Extension Manager as described in INSTALLATION.md.
PDF/OCR dependency setup, other host versions and macOS remain unverified.

---

# SBG 2.6.37 - initial public release

This release publishes the approved SBG 2.6.37 software with its source,
Australian and US starters, and installation documentation. The extension's
roof and construction baseline is retained. This version also escapes model
metadata safely in window/arrangement/elevation dialogs, removes a publisher-only
project-folder restriction, and defaults drawing saves to the user's model folder.
The bundle adds starter setup, licence and guides alongside the installer.

This baseline includes the accepted complete layered roof construction,
Full Gable and Insert Gable work, roof abutments and terminal connections,
copied-roof batten isolation, removed legacy clipping assembly fallback,
restored Colorbond/gutters, and the approved eave and exposed-end controls.

Recorded focused native tests cover shortening and extending eaves, returning
to original gutters, wall/exposed-end transitions, finite stock connections,
sheet coverage and clearance, and preserved unrelated model geometry/settings.
These checks are not a certification of all possible roof shapes or structural
capacity. Balcony-return crossings remain explicitly rejected where unsupported.

The Australian base catalogue contains 1,055 editable starter records. A fresh
catalogue is created from that published metadata; no developer personal database,
company settings, logo or client model is copied. US starter data is included
with the extension. Library supplier notices remain distinct from the MIT code
licence. The download includes checksums for the bundle and library assets.

Host compatibility exercised during development is Windows with SketchUp 2026.
The standalone library setup uses the standard library and was tested with Python 3.12. Full
clean-machine PDF/OCR dependency discovery, other desktop versions and macOS
remain unverified. No automatic updater is included. Read the installation and
update guides before using the release on an important project.
