# REA — Windows installer

A wizard that installs REA (`rea-agents`) on Windows from a selected source
repository: it downloads that source, installs the locked dependencies, builds
the runtime, proves the MCP server starts, and writes launchers.

```
installer/
|-- REA-Setup.cmd        double-click entry point
|-- REA-Setup.ps1        wizard and engine (PowerShell 5.1, WinForms)
`-- README-Installer.md  this file
```

Both files must stay in the same folder; `REA-Setup.cmd` checks for the script
before it starts and names the missing path if it is not there.

## Requirements

| Component | Requirement | How it is satisfied |
| --- | --- | --- |
| Windows | 10 or 11, x64 | — |
| Git | any recent version | Reused. Needed to download the selected source. |
| Node.js | `^22.23.4 \|\| ^24.22.1 \|\| >=26.12.1` (the range in `package.json#engines.node`) | Reused when a compatible install is found. Otherwise an application-local runtime can be downloaded after you tick the option. |
| Disk | about 5 GB | Source, locked dependencies, build output and a local npm cache. |
| Rights | none | Per-user install; no administrator prompt. |

Node.js is **not** installed system-wide, upgraded, or added to `PATH`. That
follows this repository's rule that installers must not install or upgrade
unrelated software. The optional local runtime is opt-in, lives inside the
install folder, is fetched over HTTPS from `nodejs.org` and is checked against
the publisher's own `SHASUMS256.txt`.

This machine's `node` is not always the right one: a v26.3.0 install is outside
the engine range while a v24.22.2 install beside it is fine. The installer
lists every Node.js it finds, marks which are supported, and uses a supported
one.

## Run it

Double-click `REA-Setup.cmd`, or:

```bat
powershell -NoProfile -ExecutionPolicy Bypass -File installer\REA-Setup.ps1
```

The wizard walks through:

1. **Action** — install, repair, update, change source or uninstall; installed
   copies on this account are listed with their path, source and revision.
2. **Source repository** — *Back up Fork* (`AonzOG/rea`, selected first),
   *Original* (`morluto/rea`), or an additional repository you paste in, with
   a branch/tag field and **Check source**.
3. **Installation folder** — defaults to `C:\rea`, with **Browse**.
4. **Requirements and optional components** — what was detected, plus the
   opt-in local Node.js runtime, skipping Frida, and the optional Windows
   native addon.
5. **Ports / network** — the one listener REA can open (`rea mcp --http`).
6. **Review** — the exact plan, before anything is written.
7. **Working** — live log with a **Copy log** button.
8. **Finished** — what was verified, with **Open REA**, **Open folder** and
   **Open log**.

## What gets installed

```
C:\rea\
|-- app\                    source checkout at the recorded revision
|-- runtime\node\           optional application-local Node.js
|-- cache\npm\              npm cache used by install/repair
|-- cache\downloads\        Node.js archive and checksum list, if downloaded
|-- logs\                   one log per installer action
|-- installer\              this installer, kept for Repair and Uninstall
|-- install-manifest.json   ownership record (identity, source, revision,
|                           runtime, listener, owned paths, user data)
|-- REA.cmd                 command line, PATH scoped to the process
|-- REA-MCP.cmd             stdio MCP server (what agent clients launch)
|-- REA-MCP-HTTP.cmd        streamable HTTP MCP server at /mcp
|-- Repair REA.cmd
|-- Uninstall REA.cmd
`-- README-Installed.txt
```

A Start Menu folder (`REA`) is created for the current user.

Launchers resolve `%~dp0`, set `PATH` only for their own process, and print an
actionable message with a `pause` if `app\scripts\rea.mjs` is missing instead
of closing silently.

## Source selection, provenance and private access

Every install records the repository URL, the requested ref, and the resolved
commit (`git rev-parse HEAD`) in the manifest; the wizard shows the revision it
will install on **Check source**. Nothing is installed from npm or from an
upstream package in place of the repository you chose: the code that runs is
the code in `app\`, built here.

The fork and the upstream are genuinely different (`7.0.0` in both, ~321 files
different), so the choice changes what you get.

Private repositories use whatever git already uses on the account — Git
Credential Manager, a credential helper, or SSH. The installer never asks for a
token, never stores one, and refuses a URL that already contains credentials
(`https://user:token@host/...`) rather than logging it. If access fails, the
error is git's own, shown in the log and in the failure panel.

`git` is invoked with `-c safe.directory=<install root>` so a source checkout
on a drive that does not record ownership (FAT/exFAT, some network shares)
works without changing your global git configuration. If Windows cannot produce
TLS credentials through `schannel`, the same command is retried once with git's
OpenSSL backend, which still verifies certificates against git's own CA bundle.

## The Windows native addon (why a source build is special here)

`native/windows/build/` is git-ignored, and `CONTRIBUTING.md` states that a
source checkout does not contain `manifest.json` or `rea-windows-x64.node`.
Only the Linux + MinGW-w64 lane builds them, and that lane does not run on
Windows. This has two consequences the installer handles:

1. `npm run build:cached` wraps the build in `run-exclusive`, which needs the
   native addon, so it **fails on a plain Windows source checkout** even though
   the TypeScript build itself is fine.
2. Without the addon, REA's Windows-native controls are unavailable.

So the installer offers — selected by default — **Restore the Windows native
addon from the matching published `rea-agents` package**. It runs
`npm pack rea-agents@<the checkout's own version>`, copies only
`native/windows/build/{manifest.json,rea-windows-x64.node}`, and then runs the
**repository's own** `scripts/verify-windows-native-artifact.mjs`. If that
verifier refuses the artifact, the copy is deleted and the build continues
without it. No application source is taken from the published package.

When the addon is not restored (option off, version not published, or the
verifier refuses), the installer falls back to `scripts/check-dependency-install.mjs`
followed by `scripts/run-turbo.mjs run artifacts:skills` — the same build
pipeline without the native-dependent lock — and records
`"build": { "mode": "turbo-artifacts", "nativeControls": "unavailable" }` in
the manifest so the state is visible later.

Both paths were exercised on this machine; see [VERIFICATION.md](VERIFICATION.md).

## Ports / network

REA is a stdio MCP server by default — no listener. It can also serve MCP over
streamable HTTP:

```
rea mcp --http [--host 127.0.0.1] [--port N]     endpoint: /mcp
```

| | |
| --- | --- |
| Service | REA MCP server, streamable HTTP, TCP |
| Bind | `127.0.0.1` (loopback). A non-loopback bind additionally requires `--allowed-hosts` and is not offered here |
| Default | port `0` — Windows assigns a free port at launch and REA prints the URL |
| Saved choice | written to `install-manifest.json` and applied by `REA-MCP-HTTP.cmd` through `--port` |

The wizard offers **Use default** (automatic), **Auto-select** (probes for a
free port starting at 18765), manual entry validated against 1–65535, and
**Recheck**. Availability is probed by binding the port on `127.0.0.1`; a probe
is not a reservation, so if the port is taken when the server starts, REA's own
bind error is shown and you can change the port and retry. Nothing stops or
reconfigures another program.

## Lifecycle

| Action | What it does |
| --- | --- |
| **Install** | Acquisition → `npm ci` → restore and verify the Windows native addon → `npm run build:cached` (or the turbo `artifacts:skills` pipeline when the addon is unavailable) → version check → MCP handshake → manifest, launchers, shortcut. |
| **Repair** | Keeps the identity, source, revision and listener; revalidates the runtime, reacquires the source only if `app\package.json` is missing, reinstalls locked dependencies, rebuilds, regenerates launchers, re-verifies. |
| **Update** | `git fetch` on the recorded ref, checkout the new revision, `npm ci` + rebuild, verify; on failure the previous revision is restored and rebuilt. |
| **Change source** | Stages the new repository in `staging\`, builds and verifies it there, then swaps it in and keeps the previous checkout under `staging\previous-*` for rollback. The live installation is untouched until the staged build passes. |
| **Uninstall** | Requires the manifest to identify the folder as an REA installation and to record exactly this root. Removes only the recorded owned paths, the Start Menu folder and (only if you ask) the per-user data. Anything you put in the folder yourself is kept, and the folder is then left in place. |

## What is *not* yours to lose

- The installer never runs `rea setup`. That command edits your agent
  configuration files, so it stays a separate step you review yourself:
  `REA.cmd setup`.
- Analysis engines (Hopper, Ghidra, IDA, Kuna) are bring-your-own. The
  requirements page only reports what it can see.
- Per-user REA data (`%USERPROFILE%\.config\rea`, `%USERPROFILE%\.rea`) is
  outside the install folder, shared by every copy on the account, and kept by
  Uninstall unless you tick removal.
- Agent registrations written by `rea setup` belong to those agents, not to
  this installer. `rea uninstall` manages them; this wizard does not.

## Security notes

- HTTPS only for sources and downloads; an `http://` source URL is refused.
- The Node.js archive is checked against `SHASUMS256.txt` from the same
  publisher path before it is extracted.
- No secrets are collected, stored, logged or passed on a command line. The
  log records paths, versions, revisions and exit codes.
- No permanent `PATH`, registry or system changes. Launchers set `PATH` for
  their own process only.
- Deletion is gated: manifest identity, recorded root, owned-path and
  inside-root checks, plus explicit refusals for drive roots, Windows folders,
  Program Files, ProgramData and personal folder roots.

## Automation

The same engine runs headless, which is how it was tested:

```bat
powershell -NoProfile -ExecutionPolicy Bypass -File installer\REA-Setup.ps1 ^
  -Mode Install -Silent -RootDir "D:\tools\REA" -SourceRef main
```

`-Mode` also accepts `Repair`, `Update`, `ChangeSource`, `Uninstall` and
`Detect`. `-SourceId fork|original|custom`, `-SourceUrl`, `-Port`,
`-ConsentNodeDownload`, `-OmitOptional`, `-BuildWindowsNative`,
`-RemoveUserData` and `-NoShortcut` map to the wizard controls. Exit codes:
`0` success, `1` failure, `2` uninstall finished with items it could not remove.

## Verified

See [VERIFICATION.md](VERIFICATION.md) for the test log: what was run, on which
machine, with which result, and what remains untested.
