# Peel

Look inside an archive on macOS without extracting it. Browse the folders, press Space to preview a file, and drag out only what you need.

Opens ZIP, RAR, 7z, TAR (gz, bz2, xz), ISO, CAB, CPIO, LHA, XAR and JAR, including split archives (`.part1.rar`, `.r00`, `.001`).

In Finder, select an archive and press Space to see what's in it without opening Peel. If nothing shows, turn Peel on in System Settings > General > Login Items & Extensions > Quick Look.

## Build

Needs Xcode's command line tools, macOS 14 or later, and Apple silicon. There are no other dependencies: archives are read by the libarchive that ships with macOS.

```bash
./build.sh install   # build, copy to /Applications and turn on the Finder extension
./build.sh           # build only
build/Peel.app/Contents/MacOS/Peel --selftest   # RAR checks need the `rar` tool installed
```

## Limits

- Passwords work for ZIP only. libarchive can't decrypt RAR or 7z.
- TAR.GZ and solid RAR/7z archives have no way to jump to one file, so everything before it is decompressed (but not written to disk).
- Archives are read-only: Peel can't create or change them.
- Files opened from an archive are read-only temporary copies, deleted when Peel quits.
- Quick Look in Finder is for looking only: open the archive in Peel to preview or drag out files. It shows just the selected part of a split archive.
