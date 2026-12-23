# Peel

Look inside ZIP, RAR and 7z archives on a Mac without extracting them. Click a file to see it, then drag it out or extract just that one.

<img src="docs/preview.png" width="600" alt="Peel listing the files in a RAR archive, with a photo from it previewed beside the list">

[Download for macOS 14 or later](https://apps.aryamanchandra.com/peel), for Apple silicon and Intel.

## What it does

- **Opens most formats:** ZIP, RAR, 7z, TAR (gz, bz2, xz), ISO, CAB, CPIO, LHA, XAR and JAR, plus single GZ, BZ2 and XZ files.
- **Works in Finder.** Select an archive and press Space to see what's in it, without opening Peel.
- **Shows a file when you click it,** beside the list. Press Space for a bigger look. Arrow keys move to the next one.
- **Takes out only what you need.** Drag files to Finder, copy them with ⌘C, or click Extract. They go next to the archive unless you pick another folder. With nothing selected, Extract takes everything.
- **Finds split archives.** Open any part (`.part1.rar`, `.r00`, `.001`) and it reads the whole set.
- **Opens archives inside archives** in their own window.

Open Peel once to turn this on in Finder. If Space still shows a plain icon, switch Peel on in System Settings > General > Login Items & Extensions > Quick Look.

<img src="docs/finder.png" width="600" alt="Finder's Quick Look listing the files in a ZIP archive">

## What it's careful about

- Files can't be extracted outside the folder you chose, whatever paths the archive contains.
- Nothing is overwritten. A second `photo.jpg` becomes `photo 2.jpg`.
- Files from a downloaded archive stay marked as downloaded, so macOS still checks them.
- It checks RAR 5 files for damage and encryption itself, because the macOS library returns bad data without an error.
- It has no network access of its own, and your archives are never changed.

## Limits

- Passwords work for ZIP only, not RAR or 7z.
- It can't create or change archives.
- TAR.GZ and solid RAR or 7z archives can only be read from the start, so files near the end take longer to open.
- Damage inside a TAR.GZ can go unnoticed, as it does with macOS's own `tar`. `gunzip -t` checks for it.
- Files you open are read-only temporary copies, deleted when you quit.
- Quick Look in Finder lists what's inside. To preview or take out files, open the archive in Peel.

## Build

Needs Xcode's command line tools. There are no dependencies: archives are read by the libarchive that comes with macOS.

```bash
./build.sh install   # build, copy to /Applications and turn on Quick Look in Finder
./build.sh           # build only
build/Peel.app/Contents/MacOS/Peel --selftest   # RAR checks need the `rar` tool
```

| Where | What |
| --- | --- |
| `Archive.swift` | Reading and extracting |
| `Browser.swift` | The file list, extracting, dragging and Quick Look |
| `PreviewPane.swift` | The preview beside the list |
| `Welcome.swift` | The window with nothing open, and dropping archives |
| `QuickLook/` | The Finder extension |
| `SelfTest.swift` | Tests, on real and hostile archives |

`./release.sh` makes the installer. `./release.sh --notarize` makes the one to share, using the developer account you're signed in to in Xcode.

## Licence

[MIT](LICENSE)
