# Verification — REA Windows installer

What was actually run, on what, and what came out. Evidence classes follow the
installer skill's definitions: **static** (parsing and code inspection),
**simulated** (fixtures/mocks), **native smoke** (the real OS executed it), and
**end-to-end** (the scenario ran through application readiness).

## Machine and inputs

| Item | Value |
| --- | --- |
| OS | Windows 10 Pro 25H2, build 26200.9974, x64 |
| CPU / RAM | Intel i7-1255U / 15.7 GB |
| PowerShell | 5.1.26100.9818 (the version the `.bat` entry uses) |
| Node.js used | 24.22.2 (`C:\deepseek-harness\runtime\node`) — a compatible system install |
| Other Node.js present | 26.3.0 at `F:\Program Files\nodejs` — **outside** `package.json#engines.node`, correctly not selected |
| npm | 11.19.1 |
| git | 2.56.0.windows.4 |
| Installer | `installer/REA-Setup.ps1` 1.0.0 |
| Source installed | `Back up Fork` = `https://github.com/AonzOG/rea` @ `main` = `93cc3d357a07773ab905bdf25145ce2abed04b04` |
| Verified upstream | `https://github.com/morluto/rea` @ `main` = `91a6856c0781b92a5d50f22d81e98b919cefe2d5` (fork differs in ~321 files, both report 7.0.0) |
| Date | 2026-12-02, Pacific/Fiji |

## Results

| # | Check | Method | Result | Class |
| --- | --- | --- | --- | --- |
| 1 | Both files parse | PowerShell parser on `REA-Setup.ps1` | 0 errors | static |
| 2 | Wizard builds all 8 pages | Off-screen render of every page to PNG (patched copy, shipped file untouched) | All 8 rendered: action+instances, source, folder, requirements, ports, review, progress, finished | native smoke |
| 3 | Requirements detection | Wizard page 3 on this machine | Node 24.22.2 supported / 26.3.0 marked unsupported; git 2.56.0; free space; engines "not detected (optional)"; native addon row | native smoke |
| 4 | Guard: system folder | `-Mode Install -RootDir C:\Windows\System32\rea` | Refused: "inside a Windows system folder" | native smoke |
| 5 | Guard: drive root | `-RootDir C:\` | Refused: "too close to a drive root" | native smoke |
| 6 | Guard: missing parent | `-RootDir C:\no-such-parent-xyz\rea` | Refused: parent does not exist | native smoke |
| 7 | Guard: non-HTTPS source | `-SourceUrl http://example.com/x.git` | Refused: "Only HTTPS source URLs are allowed" | native smoke |
| 8 | Guard: uninstall without manifest | `-Mode Uninstall` on a folder with one user file | Refused; the user file survived | native smoke |
| 9 | Guard: uninstall of `C:\Windows` | `-Mode Uninstall -RootDir C:\Windows` | Refused before any check of content | native smoke |
| 10 | Bad repository | `-SourceUrl .../definitely-not-a-repo-xyz` | Failed in 6 s with git's own message, after automatically retrying git's OpenSSL backend when Windows' TLS backend refused | native smoke |
| 11 | Clean install | `-Mode Install -RootDir C:\rea -SourceRef main` | Succeeded: revision `93cc3d3`, REA 7.0.0, 10 m 14 s total (clone 1 m 39 s, `npm ci` 5 m 32 s, build 2 m 0 s) | end-to-end |
| 12 | Provenance | `git rev-parse HEAD` in `C:\rea\app` vs remote `main` | Equal (`93cc3d3…`); recorded in `install-manifest.json` | end-to-end |
| 13 | Launcher | `cmd /c C:\rea\REA.cmd --version` | `7.0.0`, exit 0 | end-to-end |
| 14 | MCP over stdio | Installer's own handshake (`rea mcp`, one `initialize`) | Answered by `rea 7.0.0`, protocol `2025-06-18` | end-to-end |
| 15 | Configure Ports | `-Mode ConfigurePorts -Port 18765` on the installed copy | Manifest and `REA-MCP-HTTP.cmd` updated to `--port 18765`; URL `http://127.0.0.1:18765/mcp` | end-to-end |
| 16 | Listener actually binds | Spawned `rea mcp --http --port 18765`, polled TCP, `POST /mcp` initialize | Listening on 127.0.0.1:18765; HTTP 200, `text/event-stream`; `serverInfo {"name":"rea","version":"7.0.0"}`; no listener left afterwards | end-to-end |
| 17 | Repair | `-Mode Repair` on `C:\rea`, run three times | Succeeded: `npm ci` 3 m 48 s, native addon reused (already present), `build:cached` 11 s from the turbo cache, launchers and manifest rewritten, port 18765 preserved, `build.mode` and `repairedAt` recorded, exit 0 | end-to-end |
| 18 | Uninstall on a copy | Copied 1.6 GB installation, manifest repointed at the copy, one unmanaged file added, then `-Mode Uninstall` | Every owned path, launcher, the manifest and the installer folder were removed; the unmanaged file and its content survived; the folder stayed because of it; the Start Menu folder was removed; exit 0 | end-to-end |
| 19 | Windows native addon restore | `npm pack rea-agents@7.0.0`, copy `native/windows/build/*`, run the repository's verifier | Verifier accepts it: `{"ok":true,…, "packageVersion":"7.0.0"}`; `npm run build:cached` then succeeds | end-to-end |
| 20 | Build without the addon | Fresh checkout, `npm run build:cached` | Fails by design (`run-exclusive` needs the addon); installer falls back to `run-turbo.mjs run artifacts:skills` and records `turbo-artifacts` | native smoke |

## Defects this testing found (all fixed)

1. **Step logs were never written.** The generated `.cmd` files did not
   redirect their own output, so a failing step produced an empty log and the
   TLS-retry path could not detect the failure. Fixed by redirecting the whole
   command block into the step log.
2. **`Write-Manifest` rejected a parsed manifest.** It required a hashtable, so
   Repair, Update and Configure Ports failed on their first write. Fixed by
   accepting the parsed object as well.
3. **Native-addon unpacking used `set` + `%VAR%` in one cmd block.** cmd
   expands variables when it parses a block, so tar received empty paths and
   the restore silently reported "no addon in the archive". Fixed by inlining
   the quoted paths.
4. **Repair copied the installer onto itself** when it ran from the installed
   copy, aborting before the manifest was updated. Fixed by comparing source
   and destination first. Repair also left stale `build` provenance in the
   manifest; it now records the build mode, native-addon state and SHA-256.

One environmental finding: `Start-Process` blocks in this session's process
supervisor, so every child now starts through `System.Diagnostics.Process`
directly. That is also the more predictable choice for an installer.

## Not tested here

- **Clicking through the wizard by hand.** The pages were rendered and every
  engine action behind them was executed, but no human mouse run happened.
  Buttons share the same code paths that the CLI exercised.
- **Private-repository acquisition.** No credential was used or needed. The
  path relies on git's own credential helper; the wizard only reports git's
  error and offers *Check source* again.
- **Downloading the application-local Node.js runtime.** A compatible Node.js
  was present, so the option stayed disabled. The download code is
  HTTPS-only with a `SHASUMS256.txt` check, but it did not run natively here.
- **Change Source and Update against a moved revision.** Both are implemented;
  a failed stage cannot touch the live installation by construction, but a
  successful switch between two revisions was not run end to end in this pass.
- **Two installations coexisting.** Instance discovery, overlap rejection and
  per-instance manifests are implemented; only one copy was installed here.
- **Linux and macOS.** Out of scope for this installer; the repository's own
  `install.sh` covers those.

## Reproduce

```bat
powershell -NoProfile -ExecutionPolicy Bypass -File installer\REA-Setup.ps1 -Mode Detect
powershell -NoProfile -ExecutionPolicy Bypass -File installer\REA-Setup.ps1 -Mode Install -Silent -RootDir C:\rea -SourceRef main
powershell -NoProfile -ExecutionPolicy Bypass -File C:\rea\installer\REA-Setup.ps1 -Mode ConfigurePorts -Silent -RootDir C:\rea -Port 18765
```
