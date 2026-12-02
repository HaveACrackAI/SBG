# SBG

**Open-source residential design and building tools by Have a Crack AI.**

SBG is an independent extension for SketchUp for Desktop. It provides tools
for residential modelling, including project setup, walls and openings, floors,
roofs and framing, abutments, eaves, material libraries and presentation views.
The Australian and US starter libraries give you a starting point; add and
maintain your own materials, company information and logo.

## Download and install

[Download the latest SBG release](https://github.com/HaveACrackAI/SBG/releases/latest).
Choose the
SBG installer bundle, extract it, and install its `.rbz` file through SketchUp's
Extension Manager. GitHub's automatically generated source-code ZIP is for
developers; it is not the ready-to-install extension.

Read [Installation](INSTALLATION.md) before installing and
[Quick start](QUICK_START.md) before beginning your first project.

## Compatibility

- Desktop host tested during development: **SketchUp 2026 on Windows**.
- SketchUp for Web and iPad cannot load this desktop extension.
- Other desktop versions and macOS are not verified by this release.
- Library editing and drawing-reader tools use an external Python runtime.
  PDF rendering and OCR have additional dependencies. See installation details;
  downloading the extension does not install these runtimes automatically.

## Included and excluded

The release contains SBG's software and the identified Australian and US starter
library content. Your own projects, models, drawings, logo, company information
and personal library changes belong to you and are stored locally. No developer
company settings, personal library database or client house models belong in
the public download.

## Updates

Approved versions are published here as tagged releases, with matching source,
installer and release notes. Updates are installed manually; this release does
not promise automatic updates inside SketchUp. See [Updating](UPDATING.md).

## Help and videos

- [Quick start](QUICK_START.md)
- [Installation and troubleshooting](INSTALLATION.md)
- [Support and reporting a problem](SUPPORT.md)
- [Release notes](RELEASE_NOTES.md)

[Watch the SBG demonstration on YouTube](https://www.youtube.com/watch?v=8HVHkOlM5dA).

## Build from source

Developers can build the extension from this snapshot with Python:

```powershell
py -3 tools/build_release.py --output SBG.rbz
```

The command creates a new package and refuses to overwrite an existing file.
The starter-library assets are supplied in the release bundle; they are not
in GitHub's automatic source archive.

## Source and licence

SBG-authored code is released under the [MIT licence](LICENSE).
Library supplier images, product information and other third-party material
retain their respective ownership and notices; they are not relicensed as
SBG-authored code. See [Third-party notices](THIRD_PARTY_NOTICES.md).

SBG is a modelling tool, not structural engineering or regulatory certification.
Check generated assemblies, connections and project requirements before relying
on them for construction or procurement.

SketchUp is a trademark of Trimble Inc. SBG and Have a Crack AI are independent
and are not affiliated with or endorsed by SketchUp or Trimble.
