# Harness Link modules: the catalog

Optional packs a paired computer installs with the `module` tool of Claude (e.g. a renderer). Each module is one card,
`<id>.json`, in this folder. The server reads the cards here, then those of the workspace (`<workspace>/link-modules/`):
a workspace card with the same id replaces the one shipped here. Any file of this folder that is not `<id>.json`
(this README) is ignored.

## A card

```json
{
  "id": "demo",
  "name": "Demo",
  "version": "1.0",
  "description": "What it adds to the computer",
  "size_mb": 12,
  "platforms": ["darwin/arm64"],
  "files": [
    {"name": "demo-1.0.tar.gz", "size": 12345678, "sha256": "<64 hex digits>",
     "url": "https://github.com/<owner>/<repo>/releases/download/demo-1.0/demo-1.0.tar.gz"}
  ],
  "steps": [
    {"op": "unpack", "file": "demo-1.0.tar.gz", "to": "."},
    {"op": "chmod", "path": "bin/demo", "mode": "755"},
    {"op": "symlink", "target": "bin/demo", "link": "~/harness-demo"}
  ],
  "verify": ["bin/demo", "--version"],
  "commands": {"demo": "bin/demo"},
  "caps": ["demo.run"],
  "skills": []
}
```

## Fields

| Field | Meaning |
|---|---|
| `id` | the card's file name without `.json`: `a-z`, `0-9`, `-`, `_`, at most 64 characters |
| `name`, `description`, `size_mb` | what the person sees (menu bar, `module list`); `size_mb` is said before an install |
| `version` | letters, digits, `.`, `_`, `+`, `-`; the files are kept per version, and an install keeps the previous version if it fails |
| `platforms` | list of `<os>/<arch>` the module is made for (`darwin/arm64`; os `darwin`, `linux`, `windows`, arch `amd64`, `arm64`, at most 8); another computer is refused with `unsupported`. Empty: no check |
| `files` | every file the steps use: a bare `name` (no `/`, not starting with `.`), its exact `size` in bytes (2 GiB at most) and `sha256` (64 hex digits), and optionally an https `url` |
| `steps` | the install, from a closed set (below), run in order inside the module's folder |
| `verify` | a command that must exit 0 after the steps |
| `commands` | `{name: relative path}` of programs the module brings, shown to Claude with the module's folder |
| `caps` | what the module adds (at most 16 names of `a-z`, `0-9`, `.`, `_`, `-`), reported by the device in its hello |
| `skills` | optional, at most 8 names of workspace skills that use the module: shown to Claude as a suggestion, never a rule |

**Files.** With a `url` the server downloads the file on the first install (size and SHA-256 checked, written
atomically, at most 2 GiB) and keeps it in `<state>/devices/modules/<id>/<version>/<name>`; the Mac then downloads it
from the server with its device token (only a device the owner accepted), and checks size and SHA-256 again. Without a
`url` the file must already be in that cache (`maxxing devices modules add`, below).

**Steps.** Nothing else exists; the device never runs anything a card does not name, and every path stays inside the
module's folder.

| `op` | Fields | Does |
|---|---|---|
| `unpack` | `file`, `to` | unpacks a `.tar` / `.tar.gz` file of the card into `to` (a relative folder, `.` for the module's folder); absolute names, `..`, links leaving the folder and device files are refused |
| `chmod` | `path`, `mode` | sets the mode (`"755"`); write permission for group and others is never kept |
| `symlink` | `target`, `link` | `link` points to `target` (a path of the module); `link` is inside the folder, or exactly `~/harness-<name>` in the home folder, nowhere else |
| `write_file` | `path`, `content` | writes a small text file |

**Verify.** `verify[0]` is a file of the module written `./name` or `dir/name` (never absolute, never a bare name
looked up in the PATH, never a file a `write_file` step writes), run without a shell and stopped after 2 minutes. A
failure removes the version folder and records nothing.

## Add a module

**On one server only** (a module of your own, no change to Harness Maxxing): write the card, then

```bash
maxxing devices modules add demo.json demo-1.0.tar.gz   # the card + the files it lists
maxxing devices modules list                            # every module and where its files are
```

The card goes to `<workspace>/link-modules/` (same id as a shipped card: yours wins) and the files to the server's
cache, checked against the card. A file the card gives a `url` for may be left out. The module then shows in the
**Modules** menu of the Mac app and in Claude's `module` tool. Only a device you accepted can download its files.

**To the catalog** (for everyone, a pull request):

1. Upload the files as release assets of a public repository (a tag per version) and note each asset's size and
   `sha256sum`.
2. Add `link/modules/<id>.json` with those `url`, `size` and `sha256`, `"platforms": ["darwin/arm64"]` (the Mac app
   is Apple Silicon only for now), the steps, `verify`, `caps` and, if a skill of the workspace uses it, `skills`.
3. Check the card: `python3 -c "import json,sys; from maxxing.devices import modules as m; m.validate(json.load(open(sys.argv[1])))" link/modules/<id>.json`
   from `server/` (`uv run`), and add or adjust a test in `server/tests/test_device_modules.py`.
4. Install it from a Mac, remove it, and install it again: a hash that does not match or a `verify` that fails shows
   in `harness-link module list` and the Harness Link log.

## Example: Montage

`montage.json.example` and `montage/` describe a real module, not yet in the catalog: HyperFrames rendering and
Whisper transcription on a Mac. `montage/build-archive.sh` builds its archive and its card on an Apple Silicon Mac
(see the script's header); the `.example` suffix keeps the server from loading the card until it has a real
`sha256`, `size` and `url`.
