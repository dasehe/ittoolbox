# ITToolBox v4.40.1 - Product documentation and user manual

**Language:** English · [Español (España)](Documentacion.md)

> Documented version: **4.40.1** (script `ITToolBox.ps1` on GitHub `dasehe/ittoolbox`). This document is updated with every new version.

---

## 1. Brochure

**ITToolBox** is a toolbox for **Windows** system administrators in **a single `.ps1` file**, with no installation and no dependencies of its own. It manages the software of one or many PCs, keeps it in sync from a shared catalog and can be driven **in natural language** by a local AI (no data sent to the cloud).

**Why ITToolBox**
- **One self-contained file:** apps, packs, scripts and Wake on LAN devices live inside the script itself; copying it copies the whole configuration.
- **Unattended installs:** winget, MS Store, .exe / .msi / .msix installers and remote scripts, with chained prerequisites.
- **Shared catalog:** a published `AppsDB.json` (URL, Nextcloud, Google Drive, OneDrive, Dropbox, GitHub, local folder or own HTTP server) keeps every PC the same, with a preview before applying.
- **Fleet administration (since 4.15.0):** auditable history of every install, inventory report, scheduled tasks and remote deployment over WinRM; Remote Box orchestrator / agent (since 4.16.0).
- **You always know what it is doing (since 4.14.13):** progress bar or busy indicator with elapsed time at startup, installs, updates, winget queries, downloads, network scans and AI replies, in the console and the web UI.
- **Every app says what it does (since 4.14.12):** one-line description in the console, the web UI and AI Mode.
- **Built-in web UI (since 4.14.0):** `.\ITToolBox.ps1 -UI` opens a modern, responsive, configurable interface (light / dark theme, accent colour, density, English / Spanish) with **the whole program**. It is inside the script and needs nothing installed (.NET HttpListener). It builds itself from the program state: new apps, packs, scripts, AI actions and classic menus appear without touching the UI.
- **No Python (since 4.14.0):** the local HTTP server is native (PowerShell + HttpListener), so it works on freshly installed PCs.
- **Local AI:** drive the whole application by talking (Ollama, LM Studio or any OpenAI-compatible server, on the PC or on the LAN). The AI can only run registered actions, never free commands. Typo tolerant: if a name is not in the catalog it proposes the closest matches and a Winget / MS Store search.
- **NetAgent:** network tools with or without AI (ping, discovery, nmap, Wi-Fi, DNS, traceroute...).
- **Secure by design:** all remote code is shown and approved, certificates pinned by SHA-256, API keys encrypted with DPAPI, the script is never rewritten if it does not parse.
- **Bilingual:** English (the program's only built-in language) and Spanish (Spain) as a **language pack downloaded from Git when you choose it**; other languages by AI translation.

**For whom:** system administrators, IT support teams, labs and anyone who prepares or maintains many Windows PCs.

---

## 2. Requirements

| Requirement | Detail |
|---|---|
| Operating system | Windows 10 / 11 (Windows only since 4.14.3) |
| Interpreter | Windows PowerShell **5.1** or PowerShell **7+** |
| Permissions | **Administrator** (`#Requires -RunAsAdministrator`) |
| Package manager | winget (if missing, the script tries to install it) |
| Network | Internet for winget, downloads and the remote catalog; TLS 1.2 automatic |
| Browser (optional) | Any modern one (Edge, Chrome, Firefox) for the web UI; Edge ships with Windows 10/11 |
| Python | **Not needed** (native HTTP server since 4.14.0) |
| AI (optional) | Ollama (11434) or LM Studio (1234) or another OpenAI v1 compatible server; suggested model: `gemma4:e2b-it-qat` |
| NetAgent (optional) | Ollama server for the chat; **nmap**, **tshark**, **iperf3** installable with winget |
| Auxiliary data | `%LOCALAPPDATA%\ITToolBox\` |

The script is pure ASCII.

> **Microsoft Defender** may flag the script as a false positive (e.g. `VirTool:PowerShell/Revwinrez.A`, `Trojan:Win32/Powbr.A!MTB`, because of WinRM and SYSTEM tasks). See *Troubleshooting*.

---

## 3. Full feature list

### 3.1 Applications (menu [1] Install, [2] Uninstall, [3] Update, [4] Catalog)
- **Install** (`[1]`): multiple selection with check boxes, whole category, whole pack, or from a script / URL.
- **Uninstall** (`[2]`): selection or pack, confirmed by typing YES. Download apps are uninstalled by finding their uninstaller in the registry.
- **Update all** (`[3]`): `winget upgrade` (retry, second pass **without Administrator**, force pending ones, force one app by ID).
- **Install types:** `Winget`, `MSStore`, `Download` (.exe / .msi / .msix / .appx, detected by extension), `Script` (remote .ps1, always HTTPS) and **`GitHub`** (4.15.0): `owner/repo` or `owner/repo|pattern` (`*` `?`); at install time the **latest published release** is looked up in the GitHub API and the `.msi` / `.exe` is verified with the SHA-256 *digest* GitHub publishes. No pattern: the first x64 `.msi` (or `.exe`).
- **Silent parameter templates:** NSIS, Inno Setup, MSI/generic, InstallShield or custom. Exit codes 3010 and 1641 count as success.
- **Structured prerequisite** per app: winget package, another installer or a remote script.
- **Exact winget (4.14.14):** install, uninstall and prerequisites use `--exact` (never a "similar" package); MSStore apps are pinned to `--source msstore`.
- **SHA-256 integrity (4.14.14):** optional `Sha256` field on Download apps and Download prerequisites: the installer only runs if the hash matches; without a hash the computed one is shown. Paste the vendor's or compute it (`C` in the console, *Compute* button on the web).
- **Safe uninstall of Download apps (4.14.14):** optional `UninstallMatch` = MSI `{ProductCode}` (msiexec /x, exact) or the exact name in *Apps* (with `*` `?`). Without it, if several programs match the name you are asked which; the first one is never picked silently.
- **Per-app description (4.14.12):** one line (max. 300 characters) saying what the app does. In Verbose mode it is shown in grey after the name in every app list, in *View detail* and in *Edit* (`[7] Description`); it is asked (optional) when adding an app. Exported, imported and synced in the JSON (`Description` key); a catalog without descriptions never erases local ones.
- **Automatic description (4.15.0):** when adding a winget app (console, *Verify ID* on the web, AI `add_app`) the `winget show` description is proposed.
- **Catalog** (`[4]`): add apps from a winget search, by verified exact ID (`winget show`) or manually (installer / script URL); edit, delete, move between categories, view detail. Edits work on a copy: "Cancel" really discards.
- **Categories** (`[4]` > `C`): **create an empty one** (`[N]`; also on the web and with the AI action `add_category`), rename (propagates to apps and packs), delete (move or delete its apps). Empty ones are stored in Module 2b and leave it as soon as an app uses them.
- **Packs** (`[4]` > `L`): create, edit, rename, delete, add / remove apps; install and uninstall a whole pack.

### 3.1b Progress and status (4.14.13)
- **Startup in 6 visible steps** with a bar: settings and language, winget, database, startup sync, services and startup mode; ends with "Ready in Ns". The web UI start shows its own steps.
- **Install / uninstall** (menus, packs, web, AI): `[i/N] app` line, global bar and "Done: N app(s) in T". *Update all*, forced install, AI `upgrade_apps` and `check_installed` show progress.
- **Waits without percentage** (`[|] text  12s` indicator in the console): AI model reply (AI Mode and NetAgent, ESC cancels), `winget search / show / list` and reading pending updates (in a separate runspace; cancellable from the web), NetAgent external tools (nmap, ping, shell) and name resolution.
- **Ping sweeps** (NetAgent and Wake on LAN scan) with percentage; **downloads** (catalog sync, remote scripts) with connection / KB / %.
- **Web UI 1.6.2:** progress arrives structured (also from *worker* processes) and is drawn as one or more bars at the top of the task panel, never as console text. Silent tasks show a spinner notice after 1.2 s.
- Nothing is drawn when output is redirected (logs stay clean).

### 3.1c History, inventory, scheduled tasks and remote deployment (4.15.0)
- **History** (`[8]` > `H`, web Data & sync > *History*, AI `show_history`): every install, uninstall, update, forced install and remote action is written to `%LOCALAPPDATA%\ITToolBox\logs\history.jsonl` (date, user, PC, origin console/web/AI/task, action, app, result, exit code). Filter, export to CSV and clear (YES). Rotates at 5 MB.
- **Inventory** (`[8]` > `I`, web Install > *Inventory report* or Data & sync > *Inventory*, AI `inventory_report`): installed or not, installed version (`winget export --include-versions` or registry) and whether an update exists, for every catalog app. CSV + HTML report in `%LOCALAPPDATA%\ITToolBox\reports`.
- **Scheduled tasks** (`[9]` > `T`, web Services > *Scheduled tasks*, AI `schedule_task` / `list_scheduled_tasks` / `delete_scheduled_task`): *UpgradeAll* (winget upgrade --all), *Sync* (catalog from the default source, safe changes only, https), *Inventory* or *Wake* (Wake on LAN of saved PCs; only with the Orchestrator role, 4.32.0), daily or weekly at a time. Created in Task Scheduler (`\ITToolBox\`), they run the script hidden with `-RunTask`: as your user, elevated, with the session signed in (no password stored), or as **SYSTEM** without a session (4.29.0). Each run leaves a log (30 kept) and history entries.
- **Remote deployment over WinRM** (Install / Uninstall > `R`, web *On other PCs*, AI `deploy_apps` with *danger* risk): installs or uninstalls the chosen apps on other PCs in parallel. Checks WinRM first, accepts other credentials, finds winget on the target even when it is not in PATH, downloads and verifies SHA-256 on each PC and resolves GitHub apps locally. Result per PC and app, plus history entries. *Script* apps are not deployed remotely.

### 3.1d Remote Box: agent and orchestrator mode (4.16.0; renamed and extended in 4.18.0, menu `[R]`, Tools section)
Two roles inside the same script. Orders travel over **WinRM** (PowerShell remoting, 5985) with a Windows administrator account; ITToolBox adds PC preparation and discovery.
- **Agent** (*This PC: agent mode* > Prepare; web *Remote Box* > *Prepare this PC*; AI `agent_mode`; headless: `ITToolBox.ps1 -EnableAgent [-Group x] [-AllowFrom LocalSubnet|Any|IPs/CIDRs] [-Workgroup]` and `-DisableAgent [-DisableRemoting]`): enables WinRM, limits the WinRM and discovery (UDP 47820) firewall to the chosen scope (default **your subnet**), adds a Microsoft Defender exclusion for the agent folder (4.32.1), copies the script to `%ProgramData%\ITToolBox\Agent` and registers a **SYSTEM at startup** task (`\ITToolBox-Agent\ITToolBox Agent`) that runs `ITToolBox.ps1 -Agent`: a hidden process that **only answers discovery** (name, version, OS, IPs, WinRM state; it runs nothing). Options: *group* (the orchestrator must use the same one) and *workgroup* (sets `LocalAccountTokenFilterPolicy=1` to manage with a local admin). *Turn off* puts everything back (WinRM optional). Stop / start the agent without uninstalling (4.27.0).
- **Orchestrator** (`[R]` Remote Box; web *Remote Box*; AI `discover_pcs`): **Discover** sends a broadcast per local subnet (and to extra subnets / IPs you type, e.g. `10.0.5.0/24`, because broadcasts do not cross routers), lists the PCs running ITToolBox and stores them in `%LOCALAPPDATA%\ITToolBox\fleet\known.json`. With the ticked PCs: **Install / Uninstall apps**, **Update all** (`winget upgrade --all`), **Test connection**. PCs can also be added by hand.
- **Role (4.18.0):** a PC is **Orchestrator or Agent, never both**. Activating one blocks the other (menu, web, Agent startup mode, `-EnableAgent` and the AI refuse it with a message). Orchestrator = flag `%LOCALAPPDATA%\ITToolBox\fleet\role.json`; Agent = `agent.json` in ProgramData. Orchestrator functions require the role (`Assert-ItbOrchestrator`). AI: `orchestrator_mode` (on / off / status).
- **Remote install (4.18.0):** `[2]` Install on PCs combines **apps, packs and scripts** from the library (`Select-RemoteInstallItems`); on the web, *Install on PCs* dialog with filter and three sections. Packs expand to their apps (no duplicates). Scripts run on each PC with its own PowerShell and return exit code + last line (`Invoke-RemoteScripts`).
- **Power (4.18.0):** `[5]` Power / web (per-PC buttons and bulk bar) / AI `remote_power`: **Wake** (Wake on LAN with the saved MAC), **Shut down**, **Restart**, **Scheduled restart / shutdown** (`30s`, `30m`, `2h`, `1d` or `HH:mm`; max. 30 days) and **Cancel** the scheduled one; optional user message and `Force`. Uses `shutdown.exe` over WinRM (`Invoke-FleetPower`); history per PC.
- **Automatic Wake on LAN (4.18.0):** the agent includes `Mac` and `Bcast` of its main NIC in its reply; the orchestrator stores them. `[W]` / *Add to Wake on LAN* / AI `pcs_to_wol` (`Add-FleetPcToWol`) create the WoL device; a missing MAC is read over WinRM or, as a last resort, from the ARP cache (`Resolve-FleetMac`).
- **Shared list with Wake on LAN (4.22.0):** WoL devices and Remote Box PCs (with MAC) are one list; deleting in one deletes in the other (`Sync-FleetWol`).
- **Check installed apps (4.23.0):** `[I]` / web *Check apps* / AI `remote_inventory`: read-only comparison of the catalog with what is installed on the PCs (registry + winget, SYSTEM fallback), with version per PC, history and a CSV in `reports`.
- **PCs without agent (4.24.0):** PCs coming from Wake on LAN or added by hand without an agent are shown in **red** ("WoL only - no agent"). The web checks them in the background (`Test-FleetAgents`) and turns them green when the agent answers.
- **Check interval (4.25.0):** web *Check every* 5 / 10 / 20 s (default 10 s); console `[T]` (3-600 s); AI `remote_check_interval`. Stored in `fleet\settings.json`.
- **Send files (4.19.0):** `[F]` / web *Send files* / AI `send_files`: copies local files or folders to an absolute folder on the remote PCs over a WinRM session (`Send-FleetFiles`: creates the folder, overwrites, no size limit: 1 MB chunks, overall + per-file bar, ETA and cancel).
- **Remote browse and Get files (4.26.0):** **Browse remote...** opens a folder picker on the remote PC (refreshes every N s, can create a folder). **Get files** (web, console `[G]`, `Receive-FleetFiles`) copies files and whole folders from one or more PCs to a local folder (one subfolder per PC).
- **Remote explorer (4.20.0):** `[E]` / web *Remote files* / AI `remote_files`: browse drives and folders, create folders and files, edit text (max 5 MB), rename, delete (refuses roots and system folders), upload and download, all with the chosen account's permissions (`Invoke-FleetFs`). Changes are logged.
- **Local file picker (4.20.1):** on the web, *Send files*, *Upload* and *Download* have **Browse...** to pick paths on THIS PC (`Get-ItbLocalList`).
- **Credential manager (4.20.0):** `[C]` / web *Credentials* card / AI `list_credentials` (never returns passwords). Each credential = name, user, password protected with Windows **DPAPI** (only this user on this PC can use it), note and PC list (`*` = all). File `%LOCALAPPDATA%\ITToolBox\fleet\creds.json`.
- **Run with (4.20.0):** every remote action accepts `-Auth`: `current` (the script's own permissions; default), `ask` (user and password in the console), `auto` (the credential assigned to each PC; none = current) or the name of a saved credential. PCs are grouped by credential (`Split-FleetAuth`, `Invoke-FleetAuthSplit`). AI: `credential` parameter.
- **Manual credential (4.32.0):** *Run with* on the web offers *Manual: type user and password now* (user / password fields; sent as `manual:<b64>:<b64>` over the local API, `Resolve-FleetAuthFor`, never stored); console `[A]` or `[M]`; the remote explorer asks for it too.
- **Status and credential per PC (4.29.0):** PCs that do not answer are shown in red *Offline* (ping / 5985 / 445 / 135); each PC can have its default credential (`Cred` in `known.json`). Export / import includes the *Remote* section (PCs, logins without passwords, interval; `Merge-FleetImport`).
- **Update ITToolBox on the agents (4.32.0):** `[U]` / web *Update ITToolBox* (bulk bar; the card marks versions older than the orchestrator with an arrow) / AI `remote_update`. `Update-FleetAgents`: `Get-ItbCleanScriptText` builds a CLEAN copy of this script (APPSCONFIG, CATEGORIES, LISTS, SYNCCONFIG, SCRIPTS, WOL, AI and NETAGENT sections at their defaults: no catalog, scripts, keys or settings leave this PC), `New-ItbUpdatePackage` writes it to a temp file with SHA-256, it is sent over WinRM to `ProgramData\ITToolBox\Agent\update` and `$script:RemoteAgentUpdateSb` (on the agent) checks SHA-256 and syntax, saves `ITToolBox.ps1.bak`, the task definition (`rollback\task.xml`) and `agent.json`, stops the SYSTEM task and `-Agent` processes, swaps the file, starts the task and checks that it keeps running and that the new version logs its start in `agent.log`; on failure it restores everything and checks it works again. Same version = skipped; newer version on the agent = refused unless *Force*. Afterwards it confirms with the UDP beacon. Result per PC in the history.
- **Scheduled Wake on LAN task (4.32.0):** `Wake` type in *Scheduled tasks* (console, web, AI `schedule_task` with `computers`), only with the Orchestrator role. `Get-ItbWakeList` resolves MAC / broadcast when the task is created (`-WakeList "PC=MAC@bcast;..."`), so it also works as SYSTEM; no PCs = every known PC with a MAC.
- **Defender (4.32.1):** preparing the agent adds a Microsoft Defender exclusion for `%ProgramData%\ITToolBox\Agent` before copying the script (removed when agent mode is turned off). If the status says the agent script is missing, check *Windows Security > Protection history*.
- **WinRM help:** the client starts the WinRM service and, outside a domain, offers to add the targets to *TrustedHosts*; a failure explains the likely cause (access denied, name, firewall / agent off). Built-in guide: `[R]` > `[8]` and the *How it works* card on the web.
- **"Agent Mode" startup mode (4.17.0):** option `[4]` of the start screen (or *Settings > Startup mode*). Turns agent mode on directly and shows the status: `READY` = this PC can be discovered and controlled from the orchestrator. `[R]` refresh, `[O]` turn off, `[M]` main menu, `[Q]` quit (the agent keeps running).

### 3.2 Data and sync (menu [8])
- **Remote catalog sync** (`[1]`): downloads the JSON, optional SHA-256 check, preview (new / changed / same / local only) and: *Add new*, *Add + update*, *Pick one by one* or *Mirror* (makes the PC identical to the catalog; requires typing MIRROR).
- **Default source:** inside Sync, `[3]` changes it and `[4]` **resets** it: if this PC serves a catalog with the local HTTP server it uses `http://127.0.0.1:<port>/<catalog>.json`; otherwise the **built-in link** (Google Drive, `$BUILTIN_CATALOG_URL`).
- **Cloud links converted automatically:** Nextcloud / ownCloud, Google Drive, OneDrive personal and SharePoint, Dropbox and GitHub (`/blob/` -> raw). The file must be shared as **"Anyone with the link"**.
- **HTTPS certificates** (Sync > `[5]`): if the server presents a rejected certificate, the reason is shown and *that exact certificate* can be pinned by SHA-256 (per host:port).
- **Export / Import** (`[2]`) of **Apps, Packs, Scripts, Wake on LAN, Remote** and **App settings** (any combination), from a file or URL.
- **App settings (4.14.9):** web UI look and server, AI providers and settings, NetAgent (server, model, custom actions, presets), sync settings, HTTP server and empty categories. API keys are **not** exported unless you tick it (plain text, with a warning). On import you pick the groups, review (NetAgent commands are shown) and confirm with YES. Unticked by default so a published AppsDB.json carries no personal settings; with everything ticked the file is `ITToolBox_Backup_<date>.json`.
- **Startup sync** (`[3]`): sections (Apps, Scripts, WoL), one shared source or one per section, **Ask** or **Auto** mode (safe changes only), automatic local server, folder to share.
- **Catalog safety:** size limit (5 MB), max apps / packs / scripts, validation of each entry, sanitised text. An empty catalog can never empty your database.
- **Reset database** (`[R]`) with confirmation.
- **FACTORY RESET** (`[X]`, also AI `factory_reset`): erases apps, packs, scripts, Wake on LAN, certificates, recent sources, history and sync settings, AI providers / keys / settings, NetAgent state and HTTP server settings. Requires typing `RESET`.
- **Import a `winget export -o file.json`** from another PC (4.15.0): its packages go to the catalog (*Imported (winget export)* category) and to a pack ready to reinstall.
- Old export formats are accepted (`AppManagerDB`, `AppsConfig` only, a `List`, a plain app list).

### 3.3 PowerShell scripts (menu [5])
- Stores scripts **inside the file** (base64) or as an **HTTPS link**.
- Add from a `.ps1` file, by pasting code (end with `:END`) or from a URL; view, edit, delete, export / import JSON.
- `[6]` runs a script **without saving it** (URL, file or pasted).
- Engine per script: **Any / PowerShell 5.1 / PowerShell 7+**. They run in an elevated **child process**; `exit` does not close ITToolBox and arguments never go through `Invoke-Expression`. Output is shown and the result is the real one.
- **All new or changed code is shown and requires YES** (with SHA-256) before it is saved or run.

### 3.4 Wake on LAN (menu [6])
- Devices (Name / MAC / optional broadcast / UDP port / IP) and device **packs**.
- **Live screen:** every 5 s it checks who is online (ping or `Get-NetNeighbor`), with IP and name.
- **Network scan** (`[S]`): pings the local networks (up to /24), reads neighbours, resolves names and lets you save devices. `[G]` manages devices and packs.
- Magic packet on **every active network**, twice; `[M]` for a manual MAC. Import / export JSON.

### 3.5 NetAgent (menu [7])
Natural-language network agent on a local or LAN Ollama, **and a network tool usable without AI**. `[1]` quick actions and presets (no AI), `[2]` agent with AI, `[3]` offline self-test, `[4]` advanced options.
- **On-demand module (4.34.0):** the NetAgent code is `modules/ITToolBox.NetAgent.ps1`, not part of `ITToolBox.ps1`. The first time NetAgent is opened (console, web, AI) it is taken from a `modules` folder next to the script, from the cache (`<data folder>\modules\ITToolBox.NetAgent-<version>.ps1`) or downloaded from `https://raw.githubusercontent.com/dasehe/ittoolbox/v<version>/modules/ITToolBox.NetAgent.ps1`, and loaded only if its SHA-256 matches the one built into the script (`$script:NA_ModuleSha256`). The web page shows *Loading the NetAgent module...* and the download in the task panel, then opens as before. Settings, custom actions and presets are still stored in the script (NETAGENT block).
- **Module version (4.35.0):** by default the **latest published** module is used (the version tags are read from GitHub when NetAgent is opened; if the newest tag has no module, the previous one is used). Console `[7]` > `[5]` and web NetAgent > *Module version* show the last 3 tags (latest published, this ITToolBox, loaded) to fix one, or *Always the latest published*. The choice is the NetAgent setting `ModuleVersion`. Versions known to this ITToolBox are checked against their built-in SHA-256 (`$script:NA_ModuleHashes`); newer ones against the `.sha256` file published in the same tag. A module with another API is not loaded.
- **Language (4.36.0):** the module is written in English, like the rest of ITToolBox; with the program in Spanish its texts (actions, parameters, built-in presets, panels, messages, help) come from the es-ES.netagent language pack (4.37.2, downloaded only if the program is in Spanish and NetAgent is used; on error English is kept and the reason shown), and anything not translated is shown in English. Modules 4.35.0 and older (only if chosen on purpose) are still in Spanish. Slash commands work in English (`/help`, `/actions`, `/file`...) and in Spanish (`/ayuda`, `/acciones`, `/archivo`...).
- **Without AI (4.30.0):** `Invoke-NetAgent -NoAI` / `[1]`; inside the AI chat, `/rapido`. Numbered list of actions by group (Local network, Wi-Fi, Discovery, Diagnostics, DNS, Connections & security, Files, Other); parameters are asked one by one with their default (`!` cancels) and `[!]` actions are confirmed according to their risk. **Presets** = action + values: 6 built in (My Wi-Fi, Internet?, public IPs, live hosts, ping 8.8.8.8, resolve google.com) and your own (`P<n>` runs, `E` changes values on the fly, `D<n>` deletes yours). Stored in `NA_State.Presets` and exported with the settings (NetAgent group). Web: NetAgent page with the action list, presets and a form (`netagent.plan` / `netagent.run` / `netagent.preset`; preview and confirmation before risky actions).
- **Advanced options (4.31.0):** console `[7]` > `[4]` (or `[A]` in the quick menu) and web NetAgent > *Advanced options*: **create, edit, duplicate and delete actions** (title, description, risk, powershell / cmd interpreter, command with `{name}` placeholders that become parameters, timeout and parameters `name | type | required/optional | description`). Built-in command actions can be fully edited (a modified copy with the same name; *Restore original* removes it); native-code ones are duplicated to change title, description, risk or parameters; deleting a built-in can be undone (*Bring back deleted built-ins*). Everything is saved in the app and travels with settings export / import (NetAgent group: `Custom`, `Deleted`, `Presets`). Actions are shown with a **readable title**, by group, sorted and searchable. An action without a description is described by what it runs, and the AI (`netagent_list` / `netagent_run`, and the NetAgent chat) works out whether it is what the user needs.
- **NetAgent web page (4.31.0):** at the top the **Start NetAgent** button, *Advanced options*, self-test and the provider / model; below, actions and presets.
- **AI Mode with access to everything (4.30.0):** actions `netagent_list` and `netagent_run` (any NetAgent action or preset, `key=value` parameters, same safeguards) and `call_function` (any function defined in the script, always approved with YES; found with `find_in_script`).
- **Actions (~37):** ping_sweep, ping_host, discover_network, scan_network_detailed, port_scan, test_port, arp_table, public_ip, local_networks, wifi_info, wifi_profiles, list_interfaces, adapters_status, adapter_traffic, ipconfig_all, routing_table, gateway_check, dns_servers, dns_lookup, dns_lookup_server, reverse_dns, traceroute, path_mtu, http_check, internet_check, listening_ports, active_connections, firewall_status, smb_shares, wake_on_lan, flush_dns, check_tools, and files: list_files, read_file, search_files.
- **Wi-Fi panel (4.28.0):** `wifi_info` (`wifi` shortcut without AI): connected AP (SSID, BSSID, vendor, band / channel / MHz, Wi-Fi generation, signal bar + dBm, rx/tx rate, security level), every BSSID of the same SSID marking yours, and the other networks.
- PowerShell / cmd actions; custom ones accept `shell`: `powershell` or `cmd`. Wi-Fi with `netsh wlan`.
- **Reference files:** `/archivo <path>`, `/archivos`, `/usar <n|todos>`, `/quitar` (txt, csv, tsv, xlsx, docx, json, log). `lookup_connected_ap` matches the Wi-Fi scan with your list by MAC / BSSID.
- **AP consoles:** `/api 1` = **Cisco Meraki Dashboard**. Planned: UniFi, Aruba, Omada, Ruckus, Catalyst/WLC 9800, Mist, FortiGate, Zyxel Nebula, ExtremeCloud IQ.
- **Small models (4.14.8):** if the model writes the action instead of calling it, NetAgent really runs it (taking IP / range, port or domain from the request) or asks it to call it properly; only actions related to the request are sent (max. 12 + meta).
- **Learning:** if it does not know how to do something, it researches the web or lets you teach it the command. `/salir` kills every child process.
- Risk per action: `safe` or `confirm`. Missing tools (nmap, tshark, iperf3) with winget (free software only).

### 3.6 AI Mode (menu [A])
- Menu: `[1]` chat, `[2]` providers and models, `[3]` install / configure Ollama or LM Studio (winget), `[4]` start Ollama in the background, `[5]` self-test without a model.
- **Providers:** Ollama (`/api/*`) and OpenAI v1 compatibles (LM Studio, llama.cpp, vLLM, LocalAI, OpenAI...), local or on the network.
- **~80 actions** grouped in: core, catalog, install, packs, data, services, scripts, wol, ai, settings, help (`help_topic`, `explain_error_code`) and navigation.
- **Typo-tolerant names:** with no match the AI says it **was not found**, offers the **closest matches** and, as another option, **searching** Winget / Store. It does not search or install until the user chooses.
- **Descriptions (4.14.12):** `list_apps` shows each app's description and its search also looks in it; `app_info`, `add_app` / `edit_app` show it and accept `description`.
- **Security model:** registered actions only; risk `safe` (runs), `confirm` (plan + y/N) and `danger` (type YES). Names are resolved by **code**; the AI never invents IDs. API keys encrypted with DPAPI.
- **Chat commands:** `/ayuda`, `/nuevo`, `/estado`, `/modelo`, `/proveedor`, `/herramientas`, `/idioma`, `/log`, `/salir`.

### 3.7 Background services (menu [9])
`[1]` HTTP server, `[T]` scheduled tasks, `[K]` KILL the HTTP server and orphan processes.
- **Native HTTP server** (PowerShell + HttpListener, `ittoolbox-httpd.ps1` in the data folder; **no Python**) as a **hidden, persistent** process: state in a file, re-adopted on restart, "keep running on exit", automatic start, **KILL** for orphans. Listens on localhost only unless LAN access is enabled (firewall rule `ITToolBox HTTP server (TCP <port>)`, Domain and Private profiles, removed when stopped).
- From the server: import a served file, set it as the **default source**, run a served `.ps1`, open the folder in Explorer, publish.
- **Closing the window (4.27.0):** closing the console with X stops background processes (HTTP server unless "keep on exit", Ollama started by ITToolBox, web workers).

### 3.8 Settings (menu [S])
`[1]` Language: **English (default)**, **Spanish (Spain, es-ES; the pack is downloaded)**, another language translated by the AI, export / import `<data>/i18n/<language>.json`. `[2]` Startup mode: Ask / **UI Mode** / **Verbose Mode** / **AI Mode** / **Agent Mode**. Each option lives in one place only: startup sync and certificates in Data & sync, HTTP server start in Services, AI providers in AI Mode.

### 3.9 Web UI (menu [W], `-UI`)
- **Start:** `.\ITToolBox.ps1 -UI` (options `-Port N`, `-Lan`, `-NoBrowser`); also main menu `[W]`, start screen (`[1]` UI Mode) or Settings > Startup mode = UI. The default browser opens (as the desktop user, not elevated). In the console: `[O]` reopens the browser, `[Q]` stops the UI and returns to the classic menu.
- **Side menu** (same order as the console): *General:* Home | AI Mode. *Software:* Install | Uninstall | Updates | Catalog. *Tools:* Scripts | Wake on LAN | NetAgent | Remote Box. *System:* Data & sync | Services | Settings. Each classic menu belongs to one page and opens with the **classic menu** button in the top bar. The **Actions** page is hidden (Ctrl+K, or Settings > Behaviour > "Show the Actions page").
- **Selection bars (4.31.2):** the actions for the selected items (Install, Uninstall, On other PCs, Add to pack, Clear, etc.) appear ONCE, at the top under the header (sticky while scrolling), the same on every page.
- **Everything is UI (1.4.0):** classic-code questions are shown as **dialogs** built from the screen (title, text, `[x]` items as toggles, `[K]` options as buttons or list, numbered lists, YES as *Confirm / Cancel*, Y/N as *Yes / No* and a text field when a value is asked). Console output stays under *Details*.
- **AI providers and models (1.5.0):** native manager from AI Mode, Settings and NetAgent; the **model is picked from the list the server returns**.
- **Parallel tasks (1.6.0):** long tasks run in their **own hidden PowerShell process** (*worker*), so several can run at once. Only tasks touching the same resource wait; on a clash: *View the task / Stop it and continue / Close*. The script is written by one process at a time (mutex) and the main process reloads data changed by a worker.
- **Self-generated:** the page is built from `/api/state`. **Actions** creates a form for every action of the AI registry from its schema, with plan preview and risk confirmation.
- **Tasks:** long work runs as a task with a terminal panel. Every classic question (`Read-Host`) appears with suggested buttons. Tasks can be minimised, maximised and **cancelled** (cancel ends any task in seconds, even while it waits for an answer).
- **Configurable:** theme (system / light / dark), 7 accent colours, density, text size, collapsed sidebar, start page, confirm before installing, close finished tasks, WoL refresh, terminal (history, time, size), **interface language** (Automatic = follows the program language, English by default; English; Español (España)) and program language, port / LAN / open browser. Command palette with `Ctrl+K`.
- **LAN over HTTPS (1.7.0):** with `-Lan` plain HTTP stays on `127.0.0.1`; the network is served over **HTTPS** on the next free port with a self-signed certificate (`LocalMachine\My`, *ITToolBox Web UI*) bound with `netsh http sslcert` while the UI runs. The console shows its SHA-256. `Secure` cookie. If binding fails it falls back to HTTP with a warning.
- **Hide the PowerShell window:** removed in 4.33.0 (it did not work reliably; the P/Invoke window code and the page heartbeat were removed too).
- **Self-test:** `.\ITToolBox.ps1 -UISelfTest`.

---

## 4. Technical specifications

### 4.1 Architecture
A single monolithic script organised in modules (also split in `src/` in the repository):

| Module | Content |
|---|---|
| 1 | Initial configuration, global variables, version |
| 2 | App database (`AppsConfig`) |
| 2b | Empty categories (`CategoriesConfig`) |
| 3 | Packs (`PredefinedLists`) |
| 4 / 4b / 4c / 4d | Sync settings, script library, Wake on LAN, AI settings |
| 5 / 6 | Visual engine (incl. progress: `Show-Progress`, `Show-BusyTick`, `Invoke-Busy`, `Invoke-AppBatch`) and generic selection engine (`Invoke-SelectionMenu`) |
| 7 | Data persistence (safe self-rewrite) |
| 8 | Utilities: winget, downloads, certificates, dialogs, JSON, cloud links |
| 9 / 9b / 10 / 11 / 12 | Install / uninstall (incl. GitHub), history, inventory, scheduled tasks, Remote Box and remote deployment, app CRUD, categories, packs |
| 13 / 14 | JSON backup and remote catalog sync |
| 14b / 14c / 14d | Script library, Wake on LAN, NetAgent |
| 14e | AI assistant (sections AI-1 to AI-9) |
| 15 / 14f | Menu wiring; services (native HTTP server `HTTPD_Code`), data & sync, menus |
| **15b** | **Web UI:** HttpListener in its own runspace + queue to the main thread, which runs the same engine functions; `UI-Op` operation table; output capture and `Read-Host` / `Clear-Host` / `Out-Host` / `Write-Progress` bridge; embedded HTML/CSS/JS page (`$script:UI_Html`, pure ASCII) |
| 16 | Startup |

### 4.2 Self-persistence
The script **rewrites itself** between `# <<NAME_START>>` / `# <<NAME_END>>` markers: `APPSCONFIG`, `CATEGORIES`, `LISTS`, `SYNCCONFIG`, `SCRIPTS`, `WOL`, `AI`, `NETAGENT`. **Do not move or delete the markers.**
Guarantees (`Update-ScriptSection`): markers only at line start; the new script goes through the parser and **nothing is written if it has errors**; atomic write in UTF-8 with BOM; keeps CRLF/LF; single-quoted literals.
Each app is stored as `@{Name=...; ID=...; Type=...; Category=...; Params=...; Prereq=@{...}; Description=...}`.

### 4.3 Web UI: internal API
- `GET /?t=<key>` -> HttpOnly SameSite=Strict `itb<port>` cookie and redirect to `/`. Without cookie: 401.
- `GET /api/state` (JSON snapshot published by the main thread after every change), `GET /api/ping` (busy, task, sequence), `GET /api/job?id=&from=` (incremental log, pending question, result).
- `POST /api/run {op, args}`: quick operation (direct reply) or task (returns its id). `POST /api/job/answer {id, pid, value}` and `/api/job/cancel {id}`. POSTs require the `X-ITB: 1` header and Origin equal to Host.
- Settings: `<data>/services/webui.json` (port, LAN, open browser) and `webui-prefs.json` (UI preferences).

### 4.4 JSON catalog format
```json
{ "Format": "ITToolBoxDB", "SchemaVersion": 1, "ExportVersion": "4.14.12",
  "ExportDate": "...", "AppsConfig": [ <app> ], "Lists": [ <pack> ],
  "Scripts": [ <script> ], "WolDevices": [ ... ], "WolPacks": [ ... ],
  "Settings": { "WebUI", "AI", "NetAgent", "Sync", "HttpServer", "Categories" } }
```
- `<app>` = `{ Name, ID, Type (Winget|MSStore|Download|Script|GitHub), Category, Params, Prereq:{Type,ID,Params[,Sha256]}, Description, Sha256, UninstallMatch }` (new fields optional)
- `<pack>` = `{ Name, Apps:[<app>] }`
- `<script>` = `{ Name, Category, Engine (Any|5.1|7), Source (Embedded|Url), Url, Params, Description, Code }`
- Apps are compared by ID (case-insensitive), packs and scripts by name.

### 4.5 Limits and defaults
Catalog max. 5 MB, 2000 apps, 200 packs, 500 scripts; single script max. 262144 characters; app description max. 300 characters; Wake on LAN max. 1000 devices and 200 packs; download timeout 20 s; WoL UDP port 9; HTTP server port 8080; web UI port 8765 (tries the next ones if busy); AI: max. 8 steps per request and 6 history turns; NetAgent warns from 1024 hosts; Remote Box discovery UDP 47820.

### 4.6 Security
- Remote code (scripts, Script apps, catalog scripts): preview + YES, once per URL and session.
- `[SCRIPT]`, `[DL]`, `[HTTP]` warnings next to risky entries; strong warning for plain-HTTP sources.
- Certificates pinned by fingerprint, never "ignore errors".
- API keys and Remote Box credentials encrypted with DPAPI (only your Windows user). The Meraki key only in memory.
- AI: no free execution, confirmation by risk level, names resolved by code.
- Local audit history (`history.jsonl`) of every software action, including remote ones and scheduled tasks.
- Remote deployment: WinRM with your account's Kerberos, a saved credential or one typed on the spot (never stored); YES / *danger* confirmation.
- Agent updates: clean copy (no user data), SHA-256 + syntax check on the target, backup and automatic rollback.
- Web UI: 127.0.0.1 only by default; on the LAN, HTTPS with its own certificate; random one-time key in the link -> HttpOnly SameSite=Strict cookie; POST with a custom header and Origin check; Host check (DNS rebinding); strict Content-Security-Policy, no external resources; texts always escaped.

---

## 5. User manual

### 5.1 First start
0. Versions are delivered **clean** (no apps, packs, scripts, WoL, certificates or providers; only the default catalog link): sync from the default source or import your JSON. To return to that state: `[8]` > `X`.
1. Save `ITToolBox.ps1` in a writable folder (it rewrites itself).
2. Open **PowerShell as Administrator** and run `.\ITToolBox.ps1` (if needed, `Set-ExecutionPolicy Bypass -Scope Process`).
3. Start screen: `[1]` **UI Mode** (web UI, ENTER), `[2]` **Verbose Mode** (console menus), `[3]` **AI Mode**, `[4]` **Agent Mode**. To skip it: `[S]` > `[2]`.
4. The program starts in **English**. For Spanish (Spain): `[S]` > `[1]` > `[2]`, or on the web Settings > *Program language* / *Interface language*; the first time, the Spanish pack is downloaded from the Git tag of this version (a few seconds, task panel on the web) and used offline afterwards.
5. If winget is missing, the script tries to install it.

### 5.2 Main menu
Same order and names as the web side bar:

| Group | Options |
|---|---|
| SOFTWARE | `[1]` Install apps · `[2]` Uninstall · `[3]` Update (winget upgrade) · `[4]` Catalog (apps, categories, packs) |
| TOOLS | `[5]` PowerShell scripts · `[6]` Wake on LAN · `[7]` NetAgent · `[R]` Remote Box |
| SYSTEM | `[8]` Data & sync · `[9]` Background services · `[S]` Settings |
| INTERFACES | `[A]` AI Mode · `[W]` Web UI |
| | `[Q]` Quit |

Conventions: in lists, **number** = tick / untick, **T** = all, action letter = run on the ticked items, **V** = back.

### 5.3 Common tasks
**Install several apps:** `[1]` > Catalog > tick with numbers > `I`.
**Install a pack:** `[1]` > Pack > choose > `I`.
**Add a winget app:** `[4]` > `[2]` > type the name > choose > category > parameters / prerequisite / description (optional). For an exact ID type `M`.
**Create a category:** `[4]` > `C` > `N` > name (web: Catalog > Categories > New category).
**Add your own installer:** `[4]` > `[3]` > direct URL (.exe / .msi) > category > parameters > description.
**Verify your own installer:** `[4]` > edit > `[8]` SHA-256 (paste the vendor's or `C` to compute it); `[9]` uninstall match.
**View history / make an inventory:** `[8]` > `H` / `I`.
**Update everything every night:** `[9]` > `T` > `N` > *UpgradeAll* > daily > time.
**Update ITToolBox on the agents:** `[R]` > `[U]` > PCs > YES (web: tick the PCs > *Update ITToolBox*).
**Wake PCs every morning:** with the Orchestrator role, `[9]` > `T` > `N` > *Wake* > PCs > daily > time.
**Install on other PCs:** `[1]` > tick apps > `R` > computers (`PC01, PC02` or `@C:\list.txt`) > YES.
**Add a GitHub app:** `[4]` > `[3]` > `[3]` GitHub release > `owner/repo|*x64.msi`.
**Update all:** `[3]`; `R` retries, `U` without Administrator, `A` forces pending, `F` forces one by ID.
**Sync with the shared catalog:** `[8]` > `[1]` > `1` > review the preview > `A`, `U`, `P` or `M` > confirm.
**Export / import:** `[8]` > `[2]`.
**Wake PCs:** `[6]` > tick > `W`. `S` discovers devices, `G` manages.
**Run a script:** `[5]` > `[1]` (library) or `[6]` (URL, file or pasted); review the code and type YES.

### 5.4 Using the AI
1. `[A]` > `[2]` configure a provider and a model. If you have none, `[3]` offers to install Ollama and download the model.
2. `[1]` and write in natural language: *"install 7-Zip and VLC"*, *"which apps are in NETWORK TOOLS"*, *"what is Sysmon for"*, *"wake the file server"*, *"update everything"*.
3. Depending on the risk, the AI shows the plan and asks **y/N** (`confirm`) or to type **YES** (`danger`).
4. If you mistype a name, the AI proposes the closest apps and the option to search winget / Store.
5. Commands: `/ayuda`, `/nuevo`, `/modelo`, `/proveedor`, `/idioma`, `/estado`, `/salir`.

### 5.5 Using the web UI
1. PowerShell as Administrator > `.\ITToolBox.ps1 -UI`, or main menu `[W]`.
2. The browser opens with a link that carries an access key (do not share it). If it does not open, copy the link shown in the console.
3. Navigate with the side bar (or `Ctrl+K`). In Install / Uninstall tick apps with a click and use the selection action bar (at the top, under the header; the same on every page). The terminal button in the top bar opens the matching classic menu.
4. Tasks show their status in a compact panel. If the program asks something, a dialog with buttons appears; *Cancel task* ends it and *Details* shows the console output.
5. Settings > Appearance / Behaviour / Terminal to customise it, and the interface language (English / Español (España)).
6. To quit: "Stop the web UI" (Services or Settings) or `[Q]` in the console.
7. From another LAN PC: `-Lan` (or Settings > Web UI server) and use the "LAN" link shown in the console.

### 5.6 Using NetAgent
0. **Without AI:** `[7]` > `[1]` (or the NetAgent web page): pick an action or a preset (`P1`...), answer the parameters and done; it offers to save the values as a preset.
1. `[7]` > `[2]` (needs a reachable Ollama). If its URL does not answer it uses the **active AI Mode provider** and its model; otherwise it asks for the URL (`q` quits).
2. Ask in natural language: *"which devices are on my network"*, *"scan the ports of 192.168.1.10"*, *"which AP am I connected to"*.
3. To match your inventory: `/archivo <path>`. For managed consoles: `/api` and `/api 1` (Meraki, `/meraki` for the key).
4. `/ayuda` lists the commands and `/salir` closes everything.

### 5.7 HTTP server and startup sync
- **Server:** `[9]` > `[1]` > folder and port > `1`. *Automatic start* or *Keep running on exit* if needed; `K` kills orphan processes.
- **Startup sync:** `[8]` > `[3]`: enable it, pick sections and source, and *Ask* (recommended) or *Auto* mode.

### 5.8 Troubleshooting
| Symptom | Likely cause / fix |
|---|---|
| "Winget not detected" | Install *App Installer* from Microsoft Store or let the script try |
| "The script ... requires elevation" | Open PowerShell as Administrator |
| Spanish does not appear / stays in English | No access to GitHub (or a proxy blocks raw.githubusercontent.com) or the check failed: the program says so and keeps English. Copy `i18n/es-ES.json` of the same version into an `i18n` folder next to `ITToolBox.ps1`, or retry with `[S]` > `[1]` > `[2]`. A file that is not the one of this version is rejected (SHA-256) |
| NetAgent does not open: *NetAgent module not available* | Pick another version (`[5]` / *Choose version*). No access to GitHub (or a proxy blocks raw.githubusercontent.com / api.github.com): copy `modules/ITToolBox.NetAgent.ps1` of the same version into a `modules` folder next to `ITToolBox.ps1`. *Integrity check failed*: the file is not the one of this version; download it again from the `v<version>` tag |
| Defender blocks ITToolBox (e.g. `VirTool:PowerShell/Revwinrez.A`, `Trojan:Win32/Powbr.A!MTB` "This script contains malicious content") | False positive caused by WinRM / SYSTEM tasks: add an exclusion for the script folder (on agents `%ProgramData%\ITToolBox\Agent`, automatic since 4.32.1), restore the file from Protection history and, optionally, submit it to Microsoft as a false positive (WDSI) |
| An app fails with a code other than 0 | `0x8A15002B` / `0x8A150061` = already installed; use `F` to force |
| `Script path unavailable` | Run the file from disk in a writable folder (not through a pipe / stdin) |
| Sync says it is not JSON | The link is not downloadable: share the file as "Anyone with the link" |
| "SHA-256 DOES NOT MATCH" when installing | The vendor published another version at the same URL or the file was altered: verify the new hash and update it |
| Uninstalling a Download app asks between several programs | Fill *Uninstall match* with the exact name or the MSI `{ProductCode}` |
| Remote Box: Discover finds nothing | On each PC: `[R]` > `[7]` > Prepare (agent mode). They must be on your LAN or in the subnets you type; the agent scope (default its subnet) must include your IP; if you used a *group*, type the same one. If the agent status says the script is missing, Defender may have quarantined it |
| Remote deployment: "Access denied" | Wrong user / password or not an admin there: use another credential (`DOMAIN\user` or `PC\admin`, saved or *Manual*). Outside a domain, prepare the agent with the *workgroup* option |
| Remote deployment: "WinRM not reachable" | Enable PowerShell remoting on the target (`Enable-PSRemoting -Force` or GPO), WinRM firewall (5985) and name resolution; in a workgroup add the target to `TrustedHosts` |
| Remote deployment: "winget not found on this PC" | Install App Installer on the target (or use Download / GitHub apps) |
| Agent update fails | The error shows the task result and the last `agent.log` lines; the previous version is restored automatically |
| Scheduled task does not run | As a user it only runs with your session signed in (or create it as SYSTEM); check `[9]` > `T` > `L` (log) and that the script is still at the same path |
| GitHub app: "no file matches" | Adjust the pattern (`|*x64.msi`); the error lists the files of the latest release |
| LAN: the browser warns about the certificate | It is self-signed: compare the SHA-256 with the one shown in the console and accept |
| HTTPS certificate rejected | Check the fingerprint and pin that certificate only if you recognise it (`[8]` > `[1]` > `[5]`) |
| The HTTP server does not start | Port busy (use another or `K` to kill leftovers) or the folder does not exist |
| The web UI does not open the browser | Copy the link from the console (with `?t=`) |
| The web UI says "Session expired" / 401 | The UI restarted (new key): open the current link from the console |
| A web UI task does not finish | Press Cancel: it aborts the task even while it asks or retries |
| WoL does not wake a PC | Enable WoL in BIOS / NIC, send from the same LAN or set the broadcast; wait 30-60 s |
| NetAgent / AI does not answer | Check Ollama / LM Studio (11434 / 1234) and the model; `Esc` cancels |
| AI keys "lost" after copying the config to another PC or user | They are DPAPI-encrypted per user; enter them again |

---

## 6. Version history (summary)

| Version | Main changes |
|---|---|
| **4.40.1** | Web fix (intentional "busy" rejections no longer log errors) and test batteries (API and menus). |
| **4.40.0** | Update channels: published versions (with a GitHub Release) or development (newer tag without Release, with a beta warning). |
| **4.39.1** | Web task log line "Starting a separate process" translated; NetAgent module menu flags an unpublished local version. |
| **4.39.0** | The source is English only: the Spanish input words (yes/no, intent routing, section names, NetAgent commands) live in the `vocab` of the language packs; NetAgent slash commands are English. |
| **4.38.1** | The web TrustedHosts question also appears when the WinRM service was stopped (it is started first). |
| **4.38.0** | **Update ITToolBox** (console `[S]` > `[3]`, web Settings): downloads the latest tag's `ITToolBox.ps1`, checks `ITToolBox.ps1.sha256`, copies all data sections of the current script into it, keeps a backup in `<data folder>\backups` and swaps the file; restart to use it. Orchestrator: update the agents from Remote Box afterwards; Agent PCs are refused. |
| **4.37.3** | Web Remote files: outside a domain the page asks to add the PC to TrustedHosts (the question used to be asked on the server console and the connection failed). |
| **4.37.2** | NetAgent texts become their own pack (`i18n/es-ES.netagent.json`), downloaded only with the program in Spanish and NetAgent in use; on any error NetAgent stays in English and says why. |
| **4.37.1** | Going back to English removes the output proxies (none run in English). |
| **4.37.0** | **Language packs:** the program is English only (no translation tables or code in English mode; ~310 KB less). Choosing Spanish downloads `i18n/es-ES.json` from the version's Git tag, checks its SHA-256 (pinned in the script) and applies it; cached in `<data folder>\packs`; a folder `i18n` next to the script is used first. The web UI downloads it as a task and loads the dictionary from `/api/i18n`. |
| **4.36.0** | NetAgent module in English as source language (actions, parameters, presets, panels, messages, help, AI prompts), Spanish via the es-ES dictionary; the web NetAgent page translates descriptions and built-in presets; older Spanish modules shown in English too. |
| **4.35.0** | NetAgent module version: latest published by default (falls back to the previous tag), console `[7]` > `[5]` / web *Module version* to pick one of the last 3 tags; built-in or published SHA-256, API check. |
| **4.34.1** | Web NetAgent page no longer stays on "Loading the NetAgent module..." (the download runs in a separate process; the server now uses the verified local copy) and stops with Retry after a failure. Scheduled tasks created while running as SYSTEM now run as SYSTEM. |
| **4.34.0** | NetAgent becomes an on-demand module (`modules/ITToolBox.NetAgent.ps1`): downloaded from the version's GitHub tag the first time it is used, SHA-256 checked, loaded into ITToolBox; settings stay in the script. |
| **4.33.2** | Agent update without the smoke test on the target (it helped trigger the Defender false positive `Trojan:Win32/Powbr.A!MTB`); SHA-256, syntax check, backup and rollback unchanged. |
| **4.33.1** | English by default with Spanish (Spain) option made explicit in the language menus; documentation in English (default) and Spanish (Spain). |
| **4.33.0** | "Hide the PowerShell window" removed (with its P/Invoke code and heartbeat). Web state refresh ~2x faster with large catalogs. |
| **4.32.1** | Agent mode: Defender exclusion for the agent folder before copying the script (removed when agent mode is turned off); status warns if the agent script is missing. |
| **4.32.0** | Remote Box: the orchestrator updates ITToolBox on the agents (clean copy, SHA-256, smoke test, backup and rollback; console `[U]`, web, AI `remote_update`, outdated marker). *Manual* credential in every remote action. Scheduled Wake on LAN task for the Orchestrator. |
| **4.31.2** | Web: selection action bars shown ONCE, at the top under the header (sticky), the same on every page. |
| **4.31.1** | Web Install / Uninstall: selection actions also at the top. |
| **4.31.0** | NetAgent: Start button and provider at the top, readable sorted searchable actions; advanced options to create / edit / duplicate / delete actions (exportable; usable by the AI). |
| **4.30.0** | NetAgent without AI: numbered quick actions with guided parameters and exportable presets; web page. AI Mode: `netagent_list` / `netagent_run` / `call_function`. |
| **4.29.0** | Remote Box: offline PCs in red, default credential per PC, Remote section in export / import. Scheduled tasks as SYSTEM. |
| **4.28.0** | NetAgent: clear Wi-Fi panel (`wifi_info`): connected AP, BSSIDs of the same SSID, other networks. |
| **4.27.0** | Closing the window stops background processes; agent stop / start without uninstalling. |
| **4.26.x** | Remote folder picker (Browse remote...) and *Get files* from remote PCs; Agent startup mode fix. |
| **4.25.0** | Configurable agent check interval (5 / 10 / 20 s, console 3-600 s). |
| **4.24.0** | Remote Box: PCs without agent in red with background check. |
| **4.23.x** | Remote Box: check installed catalog apps on remote PCs (CSV); winget via WindowsApps / SYSTEM. |
| **4.22.0** | Shared Wake on LAN <-> Remote Box list. |
| **4.21.x** | Transfers without size limit (1 MB chunks) with overall and per-file bars; web loading indicator. |
| **4.20.x** | Remote file explorer, credential manager (DPAPI) and *Run with* selector; local file picker. |
| 4.19.0 | **Send files** to remote PCs. |
| 4.18.0 | **Remote Box**: exclusive Orchestrator / Agent roles; remote install of apps, packs and scripts; power; automatic Wake on LAN. |
| 4.17.0 | **Agent Mode** startup mode. |
| 4.16.x | Remote PCs: **agent** and **orchestrator** mode, UDP 47820 discovery, WinRM help; web 1.8.x. |
| 4.15.x | **GitHub** type, automatic description, `winget export` import, **history**, **inventory**, **scheduled tasks**, **remote deployment over WinRM**; HTTPS on the LAN; `src/`, Pester and CI. |
| 4.14.14 | Exact winget, safe uninstall of Download apps (`UninstallMatch`), **SHA-256** verification. |
| 4.14.13 | **Progress and status** everywhere. |
| 4.14.12 | **Per-app description**. |
| 4.14.11 | Web 1.6.0: **parallel tasks** in separate processes. |
| 4.14.9 | **Export / import of app settings**. |
| 4.14.4 - 4.14.8 | Empty categories, start screen, AI providers manager, everything-is-UI dialogs, NetAgent with small models. |
| 4.14.3 | **Windows only** (Linux layer removed); console menu reorganised by area. |
| 4.14.0 - 4.14.2 | **Built-in web UI** (`-UI`), native HTTP server without Python, reliable task cancel. |
| 4.13.x | Linux support (removed in 4.14.3). |
| 4.11.x - 4.12.x | AI assistant, NetAgent, services, unified export / import, factory reset, cloud links. |
| 4.4.x - 4.10.0 | Remote catalog sync, script library, Wake on LAN, local HTTP server; renamed AppManager -> ITToolBox. |

> Full detail per version: `CHANGELOG` block in the script header and [CHANGELOG.md](../CHANGELOG.md).
