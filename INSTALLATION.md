# Installing SBG

This guide targets Windows with SketchUp 2026 for Desktop, the host used for the
recorded development checks. Other host versions and macOS are unverified.

## Extension

1. Save your work. Download the installer bundle from the SBG release page.
2. Extract the bundle to a normal local folder. Keep the licence and notices.
3. Open SketchUp for Desktop and choose **Extensions > Extension Manager**.
4. Choose **Install Extension** and select the supplied `.rbz` file. Do not
   select GitHub's source-code ZIP.
5. Approve the installation only if you trust this publisher. Restart SketchUp.
6. Find **Extensions > Solid Building Group Build**, the existing in-app name.
   Confirm the extension's version matches the downloaded release.

Installation reference: [SketchUp's manual extension installation guide](https://help.sketchup.com/en/extension-warehouse/installing-trial-extension).

If the extension is unsigned, SketchUp's loading policy can require you to
approve it. Prefer approving the particular trusted extension rather than
lowering the loading policy globally. See [SketchUp's loading-policy guide](https://help.sketchup.com/en/extensions-loading-policy).

## Libraries and Python

The bundle includes the Australian starter data/assets and the US starter library
in the extension. It does not contain the developer's personal database or company
defaults. Install Python 3.12 or newer if it is not already present, using the
[official Python downloads](https://www.python.org/downloads/windows/).

Close SketchUp. Open PowerShell in the extracted download folder and run:

```powershell
py -3 setup_library.py --destination "$env:LOCALAPPDATA\SBG\Library" --configure-user
```

You may choose another local destination instead. Choose a **new folder**, outside
Dropbox; the setup refuses to overwrite any existing library. It verifies the
starter asset checksums, creates a fresh editable catalogue, and configures this
library and Python for your Windows user. It does not copy company details or a
personal database. Sign out of Windows and sign back in to apply the environment
settings before opening SketchUp. Keep the extracted starter files for recovery.

If you already use SBG, follow [Updating](UPDATING.md) rather than replacing your
library with these initial starters.

The existing library editor and drawing readers call an external Python
interpreter. The main adapter supports `SBG_PYTHON_EXE`; the PDF/OCR helpers have
additional discovery requirements. Simply installing Python or putting Poppler
on PATH has not been shown to configure every feature.

The library setup uses Python's standard library and was tested with Python 3.12.
PDF readers and OCR additionally
use Pillow, OpenCV, NumPy, pdfplumber, pypdf, pypdfium2, RapidOCR and a PDF renderer.
Their complete clean-machine installation/discovery is not verified by this
release. They are optional advanced workflows, not installed by the library setup.
Do not assume installing Python alone enables PDF/OCR import.

## First project

Use a new test model first. Open SBG's Project Setup, choose your units and
dwelling/floor settings, and add your own company information and logo through
the supported controls. Follow [Quick start](QUICK_START.md).

## Troubleshooting

- **No menu:** restart SketchUp, check the extension is enabled, then check its
  loading-policy status. Record the actual startup error if one appears.
- **Release verification error:** keep the model unchanged and reinstall the
  complete downloaded package. Do not mix Ruby files from different versions.
- **Library or reader runtime missing:** check the documented Python and library
  setup. Do not delete your personal library to resolve a runtime error.
- **Geometry action fails:** retain the error, note the tool and selected edge,
  and report it using [Support](SUPPORT.md). A rejected operation is not proof
  that the existing visible frame has been regenerated.

Do not send private customer models, drawings, addresses, company settings or
personal library databases to a public issue.
