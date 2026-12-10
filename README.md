# ITToolBox

**Language:** English · [Español (España)](README.es.md)

Toolbox for **Windows** system administrators in **a single PowerShell file** (`ITToolBox.ps1`), with no installation and no dependencies. It manages the software of one or many PCs, keeps it in sync from a shared catalog and can be used from the console, from a **built-in web UI** or in **natural language** with a local AI. The program runs in **English** by default, with **Spanish (Spain)** selectable in Settings.

**Current version:** 4.40.1 · [Full documentation](docs/Documentation.md) ([ES](docs/Documentacion.md)) · [Changelog](CHANGELOG.md)

## Features

- **Software:** install, uninstall and update apps (winget, MS Store, `.exe`/`.msi`/`.msix` installers and remote scripts), by selection, category or pack; chained prerequisites; SHA-256 verification of installers.
- **Catalog:** apps (with a description of what each one does), categories (also empty) and packs stored inside the script itself; winget search, silent install templates.
- **Administration:** auditable history, inventory report (CSV/HTML), scheduled tasks (as user or SYSTEM; update all, sync, inventory, Wake on LAN) and remote deployment over WinRM; apps from the latest GitHub release.
- **Remote Box:** a PC is either *Orchestrator* or *Agent*. The *agent* is prepared to receive orders (WinRM + scoped firewall + hidden task that answers discovery); the *orchestrator* discovers the PCs, installs apps / packs / scripts, sends and gets files, browses and edits their folders (remote explorer), checks installed apps, keeps credentials per PC (DPAPI) or uses a user / password typed on the spot, controls power (Wake on LAN, shut down, restart, schedule, cancel), adds them to Wake on LAN with the detected MAC and **updates ITToolBox on the agents** (clean copy verified with SHA-256, backup and rollback). Menu `[R]`, web page *Remote Box*, `-EnableAgent` for mass deployment.
- **Self-update:** Settings > *Update ITToolBox* downloads the latest published version, verifies its SHA-256 and replaces the script keeping your catalog and settings (backup included).
- **Sync:** shared `AppsDB.json` catalog (URL, Nextcloud, Google Drive, OneDrive, Dropbox, GitHub, folder or own HTTP server) with a preview before applying.
- **Export / import:** apps, packs, scripts, Wake on LAN, Remote Box PCs and **app settings** (web UI, AI providers, NetAgent, sync, HTTP server).
- **Tools:** PowerShell script library, Wake on LAN with network scan, **NetAgent** (network tools with or without AI: ping, discovery, nmap, Wi-Fi, DNS...; presets and editable custom actions).
- **AI Mode:** drive the application by talking (Ollama, LM Studio or any OpenAI-compatible server, local or on the LAN). It only runs registered actions, with confirmation by risk.
- **Web UI** (`-UI`): the whole program in the browser, with native dialogs, **progress bars**, **parallel tasks**, themes and settings, English / Español (España). Nothing to install (.NET HttpListener).
- **Security:** remote code is reviewed and approved, certificates pinned by SHA-256, API keys and credentials encrypted with DPAPI, the web UI listens on localhost only with an access key.

## Requirements

- Windows 10 / 11
- Windows PowerShell 5.1 or PowerShell 7+
- Run as **Administrator**
- winget (if missing, the script tries to install it)
- Optional: Ollama / LM Studio for AI Mode and the NetAgent chat

> **Microsoft Defender** may flag the script as a false positive (e.g. `VirTool:PowerShell/Revwinrez.A`, `Trojan:Win32/Powbr.A!MTB`, because of WinRM and SYSTEM tasks). Add an exclusion for its folder; on agents it is created automatically since 4.32.1. See *Troubleshooting* in the documentation.

## Quick start

```powershell
# PowerShell as Administrator, in a writable folder
Set-ExecutionPolicy Bypass -Scope Process
.\ITToolBox.ps1            # start screen: UI Mode / Verbose Mode / AI Mode / Agent Mode
.\ITToolBox.ps1 -UI        # opens the web UI directly
```

Web UI options: `-Port <n>`, `-Lan` (reachable from the local network), `-NoBrowser`. Self-test: `.\ITToolBox.ps1 -UISelfTest`. Language: `[S]` > `[1]` (console) or Settings (web); the program is English and Spanish is downloaded on demand as a language pack.

> The script **rewrites itself** to store apps, packs, scripts and settings: keep it in a writable folder and do not move the `# <<NAME_START>>` / `# <<NAME_END>>` markers. The published version is **clean of data**: sync or import your catalog to start.

## Repository layout

| File | Content |
|---|---|
| `ITToolBox.ps1` | The whole program (one file, pure ASCII) |
| `modules/ITToolBox.NetAgent.ps1` (+ `.sha256`) | NetAgent module, downloaded on demand (SHA-256 checked) from the latest published version tag, or the version chosen in NetAgent; copy it to a `modules` folder next to the script for offline use |
| `ITToolBox.ps1.sha256` | Checksum of the script, used by *Update ITToolBox* |
| `i18n/es-ES.json` | Spanish (Spain) language pack (console and web texts, plus the `vocab` of Spanish words the program understands when typing), downloaded when Spanish is chosen (SHA-256 checked) from the tag of the running version; copy it to an `i18n` folder next to the script for offline use |
| `i18n/es-ES.netagent.json` | Spanish texts of the NetAgent module: only downloaded when the program is in Spanish and NetAgent is used (same checks); otherwise NetAgent is in English |
| `docs/Documentation.md` / `docs/Documentacion.md` | Brochure, features, technical specification, user manual and troubleshooting (English / Spanish) |
| `CHANGELOG.md` | Detailed version history |

## Development

- **`ITToolBox.ps1`** is the distributed artifact (a single self-rewriting file).
- **`src/`** is the same source split by module (`00-header.ps1`, `01-module-1-...`, ...), for review and diffs.
  - After changing `ITToolBox.ps1`: `./tools/split.ps1` regenerates `src/`.
  - After changing `src/`: `./tools/build.ps1` regenerates `ITToolBox.ps1` (checks that it parses); `./tools/build.ps1 -Check` verifies they match byte for byte.
  - **`modules/netagent/`** is the NetAgent source: `./tools/build.ps1` builds `modules/ITToolBox.NetAgent.ps1` and writes its SHA-256 into `src/` (`$script:NA_ModuleSha256`). Each version is published with a `v<version>` tag, which is where the script downloads the module from.
- **`tests/`**: `tests/Invoke-Checks.ps1` (fast checks without Pester, also on Linux pwsh) and Pester 5 tests (`Invoke-Pester ./tests`): parsing, pure ASCII, clean delivery, consistent versions, `src/` = script, data / JSON / sync round trips, progress helpers, AI self-test and, on Windows, winget (with `ITB_CATALOG_CHECK=1` every catalog ID is verified).
- **Tests run locally** before every version (`tests/Invoke-Checks.ps1`, Pester). The GitHub Actions workflow (`windows-latest`, PowerShell 7 and 5.1) is disabled; it can be run by hand.
- **`catalog/ITToolBox_SysAdmin_Apps.json`**: sample catalog for system and network administrators (importable / syncable).
- **Documentation:** English is the default; every change is documented in both `docs/Documentation.md` and `docs/Documentacion.md` (and both READMEs).
