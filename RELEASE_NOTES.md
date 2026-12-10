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
