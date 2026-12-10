#Requires -RunAsAdministrator
<#
.SYNOPSIS
    ITToolBox v4.40.1
.DESCRIPTION
    Modular software management tool for Windows.
    Compatible with PowerShell 5.1 and PowerShell 7+.
    Web interface (v4.14.0): .\ITToolBox.ps1 -UI [-Port 8765] [-Lan] [-NoBrowser]
                Also main menu [W] or the start screen.
                Built in (HttpListener): nothing to install, opens in the default browser.
    The script self-modifies to persist apps, packs and sync settings between sessions.
    The file is pure ASCII on purpose: it parses identically on 5.1 and 7+ regardless
    of how an editor saves it (with or without BOM).

    FEATURES:
      - Install/Uninstall apps (multi-select, by category, by pack)
      - Bulk update via Winget
      - Full App CRUD (Add, Edit, Delete, Move between categories)
      - Progress and status everywhere (v4.14.13): startup steps, install / uninstall / update
        batches, winget queries, downloads, network scans, NetAgent tools and AI answers show a
        progress bar or a "[|] ... 12s" spinner (console) and a bar in the Web UI task panel
      - App descriptions (v4.14.12): one line per app saying what it does / what it is for,
        shown in the console lists and details, the Web UI and the AI assistant
      - Install methods: Winget, direct Download (.exe/.msi), remote Script (.ps1) or GitHub
        (latest release of owner/repo, verified with the published SHA-256 digest)
      - History of every install / uninstall / update, inventory report (CSV + HTML),
        scheduled tasks (Task Scheduler, -RunTask) and remote deployment over WinRM (v4.15.0)
      - Remote PCs (v4.16.0): AGENT mode prepares a PC to receive orders (WinRM + firewall + hidden
        startup task that answers discovery) and the ORCHESTRATOR finds the PCs running ITToolBox
        on the network and deploys to them (install / uninstall / update all)
      - Installer-type templates for one-shot silent-install parameters
        (NSIS / Inno Setup / MSI-Generic / InstallShield)
      - Structured prerequisites: a Winget package, another downloadable
        installer, or a remote script - checked/installed before the app itself
      - Robust Winget search parsing anchored to the table's header column
        positions, plus a manual-ID fallback verified via 'winget show'
      - Category management (Rename, Delete with app migration)
      - Pack management (Create, Edit, Export/Import - single or multiple at once)
      - JSON backup: export the FULL database (apps + packs) or apps only
      - NEW  Remote catalog sync (Catalog and data -> [S]): downloads a JSON catalog from a
             predefined URL or any other URL / file path, shows a preview of what is
             new / changed / local-only and lets you Add, Update, Mirror or pick items
      - Built-in Winget search
      - NEW  WEB INTERFACE (Module 15b): modern, responsive browser UI built into the script
             (dark / light theme, accent colours, density, English / Spanish). Every area of
             the program: install, updates, catalog, packs, scripts, Wake on LAN, data and
             sync, services, AI assistant, auto-generated forms for every AI action and the
             classic menus running inside the browser (all their questions are bridged).
      - NEW  Native HTTP file server (no Python): HttpListener in a hidden PowerShell process

    CATALOG JSON FORMAT (what "Export full database" writes and what Sync reads):
      { "Format":"ITToolBoxDB", "SchemaVersion":1, "ExportVersion":"4.5.0",
        "ExportDate":"...", "AppsConfig":[ <app>, ... ], "Lists":[ <pack>, ... ],
        "Scripts":[ <script>, ... ] }
      <app>  = { Name, ID, Type (Winget|MSStore|Download|Script|GitHub), Category, Params,
                 Prereq:{Type,ID,Params[,Sha256]}, Description, Sha256, UninstallMatch }
                 (Description max 300; Sha256 = 64 hex, Download only; UninstallMatch = exact
                  DisplayName with * ? or MSI {ProductCode}, Download only; all optional)
      <pack> = { Name, Apps:[ <app>, ... ] }
      <script> = { Name, Category, Engine (Any|5.1|7), Source (Embedded|Url), Url, Params,
                   Description, Code }
      Older exports (AppsConfig only, a single "List", or a bare array of apps)
      are accepted as well.

    CHANGELOG v4.40.1:
      FIX   Web UI: intentional "busy" rejections (a job is running) no longer show up as unhandled errors in the
            browser console.
      TEST  New API battery (tests/Invoke-WebApiTests.ps1: 134 checks over every web operation) and a check that
            walks every console menu (renders, rejects a wrong key, goes back).

    CHANGELOG v4.40.0:
      NEW   Update channels (like DLLM): "Published versions" (default; newest tag that has a GitHub Release) and
            "Development" (a newer tag without a Release). Tags that are not releases can be installed from the app,
            with the same checksum check, data kept and backup, and a clear warning that it is a development (beta)
            version. Web Settings > About has the channel selector; console [S] > [3] offers both. The matching
            NetAgent module and language packs are downloaded on demand from that tag, as for any version.
            A development build says so when it is the one you are running.

    CHANGELOG v4.39.1:
      FIX   Web task log: "Starting a separate process for this task..." (and its error) now follow the language.
      FIX   NetAgent module menu: says so when the loaded version is a local copy that is not published as a tag yet.

    CHANGELOG v4.39.0:
      CHG   The source is English only. The Spanish words the program used to understand while typing (yes / no / none,
            intent routing of the AI assistant, data-section names, NetAgent natural-language commands and slash command
            names, spreadsheet header words, prompt words read by the web page) moved out of the code into the "vocab"
            part of the language packs (es-ES.json, es-ES.netagent.json), which is only loaded when the program is in
            Spanish. Internal status codes and the cancel message are English too. What stays Spanish in the source is
            only the parsing of messages that Windows / winget / netsh print in the OS language, the names a user may
            type for a language and the legacy Spanish keys of old data files.
      CHG   A yes/no prompt ((y/N), [Y/n]) answered with the pack's word for yes ("si") now works in the console.
      FIX   NetAgent slash commands are English (/help, /actions, /files, /interface, /model...); Spanish names keep
            working in Spanish mode through the pack.

    CHANGELOG v4.38.1:
      FIX   The TrustedHosts question of the web page (4.37.3) did not appear when the WinRM service was
            stopped (the WSMan: drive does not exist then): the service is started first, as the console does.

    CHANGELOG v4.38.0:
      NEW   Update ITToolBox from its own Settings (console [S] > [3], web Settings > Update ITToolBox): checks the
            latest published version, downloads ITToolBox.ps1 from its tag, verifies it against the SHA-256
            published in the same tag (ITToolBox.ps1.sha256, written by tools/build.ps1), copies EVERY data section
            of the current script into it (catalog, categories, packs, scripts, Wake on LAN, sync, AI / NetAgent
            settings), keeps a backup (<data folder>\backups) and swaps the file. Restart to run the new version.
            On an Orchestrator it says to update the agent PCs from Remote Box afterwards; on an Agent PC it is
            refused (agents are updated from the Orchestrator).

    CHANGELOG v4.37.3:
      FIX   Web UI, remote PCs (Remote files and any quick action): outside a domain WinRM needs the PC in
            TrustedHosts, but the question was asked on the server console, where nobody could answer, so the
            connection failed with "add the target to TrustedHosts". Now any action on a PC that is not in
            TrustedHosts asks first: the page shows a dialog (quick actions) and, if you accept, adds the PC and
            repeats the request; tasks keep asking in their panel.

    CHANGELOG v4.37.2:
      CHG   NetAgent texts are their own language pack (i18n/es-ES.netagent.json, ~490 strings) instead of
            part of the main one. It is only downloaded when the program is NOT in English and NetAgent is
            used (same tag, SHA-256 pinned). If it cannot be downloaded or fails the check, NetAgent stays in
            English and the reason is shown.

    CHANGELOG v4.37.1:
      FIX   Going back to English after another language left the (pass-through) Write-Host / Read-Host
            proxies installed: they were not removed. English now runs with no proxies at all.

    CHANGELOG v4.37.0:
      NEW   Language packs. The program (console and web UI, and NetAgent) is English only: it carries no
            translation tables and, in English, no translation code runs (no output hooks). Choosing Spanish
            (menu [2] / web "Program language" / "Interface language") downloads the es-ES pack
            (i18n/es-ES.json) from the Git tag of this version, checks its SHA-256 and applies it at once;
            it is cached in %LOCALAPPDATA%\ITToolBox\packs and used offline afterwards. A folder "i18n" next
            to the script is used first. Anything not in the pack stays in English. The web UI downloads the
            pack as a task (the server never downloads itself) and loads its dictionary from /api/i18n.
      SEC   The pack must match the SHA-256 pinned in the script ($script:I18N_PackSha, written by
            tools/build.ps1 -which also validates the packs-); a failed check or download leaves English.
      CHG   The built-in es-ES and en-US dictionaries and the web "ES" dictionary are gone from the script
            (~310 KB less). The en-US table that mapped the Spanish texts of NetAgent modules v4.34.0-v4.35.0
            to English is gone too: those older modules (only if chosen on purpose) show in Spanish.
            Translations by the AI and import / export of translation files are unchanged.

    CHANGELOG v4.36.0:
      CHG   NetAgent module: English is now its source language, like the rest of ITToolBox. Action and
            parameter descriptions, built-in presets, panels, messages, help, self-test names and the AI
            prompts were Spanish-only and showed untranslated with the program in English. Spanish (Spain)
            comes from the built-in es-ES dictionary; anything not translated falls back to English.
      FIX   Web UI, NetAgent page: action and parameter descriptions and the built-in preset names are shown
            in the UI language (they were not translated).
      CHG   The en-US dictionary also maps the texts of the older (Spanish) modules v4.34.0-v4.35.0, so a
            fixed older module version shows in English too. NetAgent slash commands keep their Spanish
            names and English aliases (/help, /actions, /file...); the help lists the English ones.

    CHANGELOG v4.35.0:
      NEW   NetAgent module version: by default ITToolBox uses the LATEST published module (it asks GitHub for
            the version tags when NetAgent is opened; if that tag has no module it falls back to the previous
            one, then to the last used and to its own version). NetAgent menu [5] / web "Module version" list
            the last 3 tags (latest published, this ITToolBox, loaded) and fix one, or go back to "always the
            latest". The choice is a NetAgent setting (Config.ModuleVersion, exported with the app settings).
      SEC   Versions known to this ITToolBox must match their built-in SHA-256 (tools/build.ps1 writes the
            checksums of every version tag); newer ones must match modules/ITToolBox.NetAgent.ps1.sha256
            published in the same tag. A module with another API ($script:NA_ModuleApi) is not loaded.

    CHANGELOG v4.34.1:
      FIX   Web UI, NetAgent page: the module download runs as a task in a separate process, so the web
            server never saw it loaded and the page kept showing "Loading the NetAgent module...". The server
            now picks up the verified local copy (never downloads itself) and the page stops after a failed
            attempt with the reason and a Retry button.
      FIX   Scheduled tasks created while ITToolBox runs as SYSTEM (agent, remote session) failed: there is
            no interactive user, so they now run as SYSTEM.

    CHANGELOG v4.34.0:
      CHG   NetAgent is now an on-demand module: its code moved from ITToolBox.ps1 to
            modules/ITToolBox.NetAgent.ps1. The first time NetAgent is opened (console menu [7], web page,
            AI actions netagent_list / netagent_run, call_function on NA-*) ITToolBox loads it from the
            "modules" folder next to the script or from the local cache, or downloads it from the GitHub tag
            of its own version (v<version>). It is loaded ONLY if its SHA-256 matches the value built into
            ITToolBox.ps1; otherwise NetAgent does not open and the reason is shown. The web page shows
            "Loading the NetAgent module..." with the download in the task panel, then opens as before.
            NetAgent settings, custom actions and presets stay in ITToolBox.ps1 (same NETAGENT block).
            ITToolBox.ps1 is about 220 KB smaller. tools/build.ps1 also builds the module and its checksum.

    CHANGELOG v4.33.2:
      CHG   Agent update: the smoke test on the target (a hidden powershell -ExecutionPolicy Bypass run of the
            new copy before the swap) is removed. Microsoft Defender flagged the script (Trojan:Win32/Powbr.A!MTB,
            AMSI) and this block was one of the parts that tipped the verdict. SHA-256 + syntax check, .bak and
            the automatic rollback when the agent does not stay running are unchanged.

    CHANGELOG v4.33.1:
      CHG   Language labels: English is the default; Spanish is shown as "Spanish (Spain)" / "Espanol (Espana)"
            in the console language menu and the web language selectors. Documentation in English by default
            (README.md, docs/Documentation.md) with a Spanish (Spain) version (README.es.md, docs/Documentacion.md).

    CHANGELOG v4.33.0:
      DEL   Web UI: "Hide the PowerShell window" removed (it did not work reliably). Gone with it: the user32
            P/Invoke window code (Add-Type with DllImport, a common antivirus trigger), the page heartbeat
            Web Worker and the blob worker CSP exception.
      PERF  Web UI state refresh about 2x faster with large catalogs: category counts in one pass instead of
            one scan per category, risk tags without array growth / pipelines (same results).
      PERF  Scheduled Wake on LAN: the PC list is read once instead of once per PC.

    CHANGELOG v4.32.1:
      FIX   Agent mode on a PC where Microsoft Defender blocks the script: preparing the agent now adds a Defender
            exclusion for the agent folder BEFORE copying the script (step shown in the log; removed when agent
            mode is turned off), so the copy is not quarantined and the SYSTEM task can answer discovery.
            Agent status reports the Defender exclusion and, when the agent script is missing, says it may have been quarantined.

    CHANGELOG v4.32.0:
      NEW   Remote Box (orchestrator) can UPDATE ITToolBox on the agent PCs: it builds a clean copy of this
            script (no catalog, scripts, keys or settings), sends it over WinRM, verifies SHA-256 and syntax
            on the target, keeps a .bak, swaps the agent copy, restarts the SYSTEM task and rolls back
            if the agent does not come back. Console [U], web "Update ITToolBox", AI action remote_update,
            "outdated" marker next to each PC. Same version is skipped; a downgrade needs Force.
      NEW   Scheduled tasks: new "Wake" task (Wake on LAN of chosen / all known PCs, daily or weekly) available only
            while this PC is an Orchestrator (console, web and AI schedule_task). MACs are stored in the task.
      NEW   Manual credentials: every Remote Box action (web and console) can use a user / password typed
            on the spot ("Manual" in "Run with"), without saved credentials; used once, never stored.
      CHG   Agent update is safer: before touching the running agent the new copy is smoke-tested on the target
            (starts as an agent for 3 seconds in a scratch folder, must exit 0 and log its start line); the old task
            definition and agent.json are saved and restored on rollback; failures report the task result and the
            tail of agent.log; success needs the new version to log its start and stay Running.

    CHANGELOG v4.31.2:
      CHG   Web: selection action bars (Install / Uninstall, Updates, Catalog, Scripts, Wake on LAN,
            Remote Box) now appear ONCE, at the top under the page header (sticky), instead of at the
            bottom; same behavior in every menu. Replaces the duplicate of 4.31.1.
    CHANGELOG v4.31.1:
      NEW   Web Install / Uninstall: the selection actions (Install / Uninstall selected, On other PCs,
            Add to pack, Clear) also appear at the top, next to "from a script" and "Check installed".
    CHANGELOG v4.31.0:
      FIX   "Hide the PowerShell window" did nothing: the page heartbeat (Web Worker) used a relative
            URL that fails inside a blob worker, and ShowWindow was never verified. Now the window is
            found through the console window, its root owner (Windows Terminal / ConPTY) and the
            terminal host windows; the hide is verified (falls back to minimizing) and reports failure.
      NEW   NetAgent page: Start NetAgent button and provider/model on top; actions with readable titles,
            grouped, sorted and searchable (no command names).
      NEW   NetAgent advanced options (console [4] / web): create, edit, duplicate and delete actions
            (title, description, risk, shell, command with {placeholders}, parameters); built-in ones can
            be modified (restore original) or deleted (bring back). Saved in the app and exported /
            imported with the NetAgent settings. The AI lists and runs them: no description = inferred
            from what the action runs.
      FIX   Web: the NetAgent model "Save" button had been shadowed by the preset save handler.
    CHANGELOG v4.30.0:
      NEW   NetAgent WITHOUT AI: console menu [1] "Quick actions and presets" (also /rapido inside the
            AI chat): numbered actions by group (local network, Wi-Fi, discovery, diagnostics, DNS,
            connections, files), guided prompts with defaults, confirmation by risk, and presets
            (saved action + values: built-in ones plus your own, editable on the fly and exportable
            with the NetAgent settings). Web: NetAgent page with the action list, presets and a
            parameter form (plan + confirmation before risky actions).
      NEW   AI mode can run EVERYTHING: netagent_list / netagent_run (every NetAgent action and
            preset, same safeguards) and call_function (any function defined in the script, always
            shown for approval).
    CHANGELOG v4.29.0:
      NEW   Web UI: switch at the bottom of the left panel "Hide the PowerShell window" (Windows).
            The window stays hidden while the page is open; a heartbeat from the page (Web Worker)
            brings it back by itself when the page is closed or lost, showing the [O] open again /
            [Q] stop menu as before. It is also restored when the Web UI stops. Windows Terminal
            is handled (its window is the one hidden).
      NEW   Remote Box: PCs that answer nothing (ping, WinRM, file sharing) show a red "Offline"
            badge (web) / OFFLINE row (console), checked in the background; "WoL only" remains for
            PCs that are up but have no agent.
      NEW   Remote Box: default credential per PC (lock button in the web, [C] > [P] in the
            console). "Run with" defaults to it (else the credential assigned to the PC, else the
            current account); you can still pick another one each time.
      NEW   Export / Import: new section Remote Box (PCs, default logins, login definitions,
            check interval) with the rest or on its own (web, console, AI export_data). Passwords
            are never exported: imported logins wait for their password.
      NEW   Scheduled tasks can run as SYSTEM "even with nobody logged on" (console, web, AI
            run_as). The agent already starts with Windows and needs no session.
    CHANGELOG v4.28.0:
      NEW   NetAgent Wi-Fi panel (wifi_info): readable layout with the CONNECTED AP first (SSID,
            emitting MAC/BSSID, vendor, band/channel/MHz, Wi-Fi generation, signal bar + dBm,
            link speed rx/tx, security with a color-coded level), then every BSSID of the same
            SSID (>> marks yours, delta of signal vs your AP, hint when a stronger BSSID of the
            same band exists, co-channel warning) and the other visible networks. Type "wifi" in
            NetAgent for it without the LLM. Extra fields also reach the AI (generation,
            quality, security level, APs of the same SSID).
    CHANGELOG v4.27.0:
      FIX   Closing the console window with the X button left background processes running. A
            console-close handler now stops what ITToolBox started in the background: the HTTP
            file server (unless "Keep running on exit" is ON), Ollama if ITToolBox started it,
            and Web UI worker processes. A server orphaned by a window closed before this fix is
            stopped at the next start (it records its owner PID).
      NEW   Agent: the agent is the persistent service (startup task, SYSTEM) and survives closing
            the window by design. Agent menu (console [7] in Remote Box, and the start screen):
            [4]/[S] Stop the service now (stays installed), [5]/[T] Start it, and Uninstall (task,
            firewall rule, agent folder, optional WinRM). Web: Stop / Start service buttons.
    CHANGELOG v4.26.1:
      FIX   Start mode "Agent": [O] Turn agent mode off came back ON (the screen re-enabled the
            agent when it redrew) and never offered to turn WinRM off. Now it asks "Also turn
            WinRM off?", turns agent mode off and leaves the screen (main menu).
    CHANGELOG v4.26.0:
      NEW   Web: "Browse remote..." (remote folder picker) next to the destination of Send files:
            browse the folders of the remote PC (pick the PC when several), refreshed every N s
            (the Remote Box check speed), create a new remote folder from the picker and choose it.
      NEW   GET FILES (web button on the selected PCs, console [G]): copies remote files and whole
            folders from one or several PCs to a local folder (one sub folder per PC when
            several), with "Browse remote..." (tick files / folders) and "Browse..." for the local
            folder, overall + per-file progress, no size limit (Receive-FleetFiles, op fleet.get).
    CHANGELOG v4.25.0:
      NEW   Remote Box: speed of the background agent check selectable - web "Check every" 5 / 10 /
            20 s (default 10 s, was 60 s), console [T] (any 3-600 s), AI action
            remote_check_interval (any value from 3 to 600 s on request). Saved in
            fleet\settings.json; the console list re-checks when it redraws if the interval
            has passed.
    CHANGELOG v4.24.0:
      NEW   Remote Box marks in RED the PCs that have no agent ("WoL only - no agent"; also red in
            the console table): they came from Wake on LAN (or were added by hand) and only work
            for Wake on LAN. The web page checks in the background every 60 s (unicast probe,
            Test-FleetAgents / op fleet.agents) and turns the PC green with its agent version as
            soon as the agent answers; the console checks once when the menu opens.
    CHANGELOG v4.23.1:
      CHG   Remote app check: winget is now found even under WinRM (real winget.exe path in
            WindowsApps) and, if it still cannot run, it is executed once as SYSTEM through a
            temporary scheduled task whose export is read back and returned to the orchestrator.
            (A child powershell does not help: it inherits the same WinRM token.)
    CHANGELOG v4.23.0:
      NEW   Remote Box > CHECK INSTALLED APPS (console [I], web "Check apps", AI remote_inventory):
            read-only check of which catalog apps (all, or the ones you choose) are installed on
            the selected PCs (Uninstall registry + winget when available), with version per PC,
            a summary and a CSV in the reports folder. Works with every credential option.
    CHANGELOG v4.22.0:
      NEW   Wake on LAN devices and Remote Box PCs are ONE shared list (Sync-FleetWol): a device
            added, scanned, imported or edited in Wake on LAN appears in Remote Box, and a PC
            added or discovered in Remote Box (with its MAC) appears in Wake on LAN, wherever it
            was created. PCs without MAC stay only in Remote Box. Deleting an entry on one side
            deletes it on the other (also from WoL packs); fleet\wol-link.json remembers what was
            shared. Missing IP / MAC / broadcast are filled from the other side.
    CHANGELOG v4.21.2:
      NEW   Web UI: busy indicator (top bar + "Working..." notice with the current step) for slow
            calls; Remote Box shows "Loading Remote Box..." while it loads, and Discover, role
            change and the remote explorer (listing a folder) show what they are doing.
    CHANGELOG v4.21.1:
      FIX   Web UI stuck on "Loading..." in 4.21.0 (JavaScript syntax error in the explorer
            download handler). New check: node --check of the client JavaScript.
    CHANGELOG v4.21.0:
      CHG   File transfers (send / upload / download, console, web, AI) have NO size limit: the
            2 GB cap was ours, not a WinRM limit. Files go in 1 MB chunks over the WinRM session
            (works on 5.1, constant memory), folders are walked recursively, empty files kept.
      NEW   Transfers show an overall progress bar (file n/m, bytes, speed, ETA) and one bar for
            the current file, in the console and in the web task panel. Cancel works mid-file.
      CHG   Remote text editor limit 512 KB -> 5 MB (browser editor); folder listing 2000 -> 5000
            entries. Web download from the explorer is now a task with progress.
    CHANGELOG v4.20.1:
      NEW   Web UI: local file picker ("Browse...") for the paths of Send files, Upload and Download
            (browse this PC, tick files / folders, or choose the destination folder).
    CHANGELOG v4.20.0:
      NEW   REMOTE FILE EXPLORER (orchestrator -> agent PCs, WinRM): browse drives / folders, create
            folders and files, edit text files (max 512 KB), rename, delete (system folders refused),
            upload and download, with the permissions of the account chosen. Console [E], Web UI page
            "Remote files" (PC card button), AI remote_files.
      NEW   CREDENTIALS MANAGER (Remote Box): saved logins (DOMAIN\user + password protected with
            Windows DPAPI, fleet\creds.json) assigned to one, several or all PCs (also this one).
            Console [C], Web UI card, AI list_credentials (never passwords).
      NEW   "RUN WITH" on every remote action (install, scripts, power, send files, explorer): current
            account (this script's permissions, e.g. admin), another user (asked), saved: automatic per
            PC, or a saved credential. Actions are grouped per credential. AI: credential parameter.
    CHANGELOG v4.19.0:
      NEW   REMOTE BOX: SEND FILES. Copies files / folders from the orchestrator to a folder on the
            remote PCs over WinRM (Copy-Item -ToSession, creates the folder, overwrites, max 2 GB).
            Console [F], Web UI "Send files" (bulk bar), AI send_files; per-PC result in the history.
    CHANGELOG v4.18.0:
      CHG   REMOTE BOX: "Remote PCs" is now Remote Box (Tools). ROLE: a PC is either ORCHESTRATOR or
            AGENT, never both (fleet\role.json). Enabling one locks the other (menu, Web UI, start
            mode Agent, -EnableAgent and the AI refuse it); turn it off to switch. Orchestrator
            features need the Orchestrator role.
      NEW   REMOTE INSTALL: apps, PACKS and library SCRIPTS in one selection (console [2]; Web UI
            dialog with filter). Scripts run on each PC with its own PowerShell (5.1 or 7).
      NEW   POWER: Wake on LAN (saved PCs), shut down, restart, scheduled restart / shutdown
            (30s, 30m, 2h, 22:30) and cancel, with message / force (shutdown.exe over WinRM).
            Console [5], Web UI buttons per PC and bulk bar, AI remote_power.
      NEW   WAKE ON LAN: PCs are added automatically; the MAC and broadcast come from the agent beacon
            (agents v4.18+), else WinRM, else the ARP cache. Console [W], Web UI, AI pcs_to_wol.
      CHG   Web UI 1.10.0: Remote Box page redesigned (role cards, stats, PC cards with status / MAC /
            WoL, quick actions, bulk bar, collapsible guide). AI: orchestrator_mode, deploy_apps with
            packs and scripts.
    CHANGELOG v4.17.0:
      NEW   START MODE "Agent Mode": [4] on the start screen (and Settings > Start mode, also in the
            Web UI settings). It turns agent mode on directly (WinRM + scoped firewall + startup
            task, reusing the saved scope / group) and shows its status: READY = this PC can be found
            and controlled from the orchestrator. [R] refresh, [O] turn off, [M] main menu, [Q] quit
            (the agent keeps running in the background). Outside a domain it also allows remote local
            administrators (LocalAccountTokenFilterPolicy=1); turning agent mode off reverts it.
    CHANGELOG v4.16.1:
      CHG   Web UI 1.8.1: no repeated information. The sidebar shows program, version / OS, device
            name and PowerShell version; the top bar only shows the page name; pages no longer
            repeat their title (the Dashboard starts straight with its content).
    CHANGELOG v4.16.0:
      NEW   REMOTE PCs - AGENT MODE + ORCHESTRATOR (module 9c). Main menu [R], Web UI "Remote PCs",
            AI discover_pcs / agent_mode / deploy_apps.
            AGENT ("This PC: agent mode" > Prepare): enables WinRM, limits the WinRM and discovery
            firewall rules to the chosen scope (default: local subnet; Any; or IPs / CIDRs), copies
            the script to %ProgramData%\ITToolBox\Agent and registers a SYSTEM startup task
            (\ITToolBox-Agent\) that runs `ITToolBox.ps1 -Agent`: a hidden responder on UDP 47820
            that only answers discovery (name, version, OS, IPs, WinRM state). Optional group name
            and workgroup setting (LocalAccountTokenFilterPolicy). Turn off removes everything.
            Headless: -EnableAgent [-Group x] [-AllowFrom LocalSubnet|Any|IPs] [-Workgroup] and
            -DisableAgent [-DisableRemoting] (GPO / scripts / many PCs).
            ORCHESTRATOR: Discover broadcasts on every local subnet (+ extra CIDRs / IPs for other
            subnets), lists the PCs running ITToolBox and keeps them in fleet\known.json; pick PCs
            and Install / Uninstall apps, Update all apps (winget upgrade --all), Test connection.
            Install / Uninstall [R] and the Web UI "On other PCs" can pick from the discovered PCs.
      NEW   WinRM help: the client starts the WinRM service and, outside a domain, offers to add
            the targets to TrustedHosts; a failed connection explains the likely cause (access
            denied, name, firewall / agent off). Guide: Remote PCs > [8] and Web UI card.
      CHG   Web UI 1.8.0 (Remote PCs page); AI deploy_apps accepts verb UpdateAll.
    CHANGELOG v4.15.1:
      FIX   -UISelfTest on Windows PowerShell 5.1: the POST /api/run round trip timed out (the
            .NET Framework async request pattern does not complete while the test thread pumps
            the queue); the request is now sent synchronously from a helper runspace. The Web UI
            itself was not affected (browsers are not .NET clients).
      NEW   Repository: src/ (one file per module, rebuilt byte for byte by tools/build.ps1),
            Pester 5 tests (tests/) and GitHub Actions CI on windows-latest with PowerShell 7
            and 5.1: build check, Pester (incl. every winget ID of the sample catalog),
            tests/Invoke-Checks.ps1 and -UISelfTest on every push.
      CHG   Sample catalog (catalog/ITToolBox_SysAdmin_Apps.json, 128 apps): UltraVNC removed
            (not in the winget index; verified by CI).
    CHANGELOG v4.15.0:
      NEW   Install type "GitHub": ID = owner/repo or owner/repo|asset-pattern (* ?). The LATEST
            release is resolved at install time through the GitHub API and the matching .msi /
            .exe is verified with the SHA-256 digest GitHub publishes. Uninstall like Download
            (UninstallMatch). Console (add [3], edit type 5), Web UI, AI (type GitHub; github.com
            links are recognised).
      NEW   Descriptions from winget: adding a winget app (console search / exact ID, Web UI
            "Verify ID", AI add_app) proposes the package description of 'winget show'.
      NEW   Import a 'winget export -o file.json' of another PC (any import / sync source):
            its packages become catalog apps (category "Imported (winget export)") plus a pack.
      NEW   Module 9b. HISTORY: every install / uninstall / update / force-install / remote
            action is appended to %LOCALAPPDATA%\ITToolBox\logs\history.jsonl (date, user, PC,
            source, action, app, result, exit code); viewer with filter, CSV export and clear
            (Data and sync [H], Web UI Data > History, AI show_history).
      NEW   INVENTORY report: installed or not, installed version (winget export
            --include-versions / registry) and pending update of every catalog app; CSV + HTML in
            %LOCALAPPDATA%\ITToolBox\reports (Data and sync [I], Web UI Install > "Inventory
            report" / Data > Inventory, AI inventory_report).
      NEW   SCHEDULED TASKS: Task Scheduler jobs (\ITToolBox\) that run this script hidden with
            -RunTask UpgradeAll | Sync | Inventory, daily or weekly, as the current user, elevated,
            while logged on; transcript log per run (30 kept) and history entries (Services [T],
            Web UI Services card, AI schedule_task / list / delete).
      NEW   REMOTE DEPLOYMENT over WinRM: install or uninstall the selected apps on other PCs in
            parallel (Invoke-Command -AsJob), WinRM check first, optional other credentials,
            winget resolved from WindowsApps on the target, downloads verified with SHA-256 on
            each PC, GitHub assets resolved locally; result per PC and app + history (Install /
            Uninstall [R], Web UI "On other PCs", AI deploy_apps - danger).
      NEW   Web UI 1.7.0 LAN mode over HTTPS: plain HTTP stays on 127.0.0.1 only; the network is
            served on the next free port with a self-signed certificate (LocalMachine\My,
            "ITToolBox Web UI", host name + IPs, 2 years) bound with netsh http sslcert while the
            interface runs; the console shows its SHA-256; Secure cookie; falls back to HTTP with
            a warning if the binding fails.
      FIX   Web UI pages showed "UI 1.0.0" (stale constant); now the real Web UI version.
    CHANGELOG v4.14.14:
      FIX   winget install / uninstall / prerequisites now use --exact (an ID could match a
            different package by "closest match"); MSStore apps are pinned to --source msstore.
      FIX   Uninstall of Download apps no longer takes the FIRST registry entry whose name
            contains the app name. New optional field UninstallMatch: MSI {ProductCode}
            (msiexec /x, exact) or exact DisplayName (* ? allowed); without it, if several
            programs match the user picks one (console / Web UI dialog), never silently.
      NEW   SHA-256 integrity for Download installers (app field Sha256 and prerequisite
            Prereq.Sha256): the file only runs if its hash matches; without a hash the computed
            one is shown. Console: paste it or [C] download and compute (add / edit [8], [9]
            uninstall match); Web UI: fields + "Compute"; AI: add_app / edit_app sha256,
            uninstall_match, prereq_sha256. Synced and exported in the JSON; an older catalog
            without them never blanks the local values.
    CHANGELOG v4.14.13:
      NEW   PROGRESS AND STATUS for long work (Module 5: Show-Progress, Show-BusyTick, Invoke-Busy,
            Invoke-AppBatch, Format-Elapsed). Console: PowerShell progress bar plus a one-line
            "[|] label  12s" spinner for waits without a percentage (hidden when output is
            redirected); Web UI 1.6.2: the Write-Progress proxy now sends structured progress
            (log kind 'prog', also from worker processes) drawn as one or more bars at the top of
            the task panel (determinate % or indeterminate), never as console text.
      NEW   Startup: 6 visible steps with a bar (settings and language, winget, database, startup
            sync, services, start mode) and "Ready in Ns"; the fixed 1-second pause is gone; the
            language now loads first so every startup message is translated. Starting the web
            interface shows its own steps.
      NEW   Install / uninstall (console menus, packs, Web UI, AI): "[i/N] app" line, overall bar
            and "Finished: N app(s) in T". Update all / force-install / AI upgrade_apps and
            check_installed show progress; update all prints the elapsed time.
      NEW   Spinner with elapsed time while: the AI model answers (AI mode and NetAgent, "ESC
            cancels"), winget search / show / list / pending upgrades (run in a background
            runspace, cancellable from the Web UI), NetAgent external tools (nmap, ping, shell)
            and name resolution. Ping sweeps (NetAgent, Wake on LAN scan) show a percentage bar.
            Remote downloads (catalog sync, remote scripts) show connecting / KB / %.
    CHANGELOG v4.14.12:
      NEW   App DESCRIPTION field (what the app does / what it is for, one line, max 300 chars).
            Stored in the APPSCONFIG block, exported / imported / synced in the JSON (key
            "Description"; older files without it still load). Verbose mode: shown in dark grey
            after the name in every app list (install, uninstall, packs, edit...), in View app
            details and in Edit app ([7] Description); asked (optional) when an app is added.
            Web UI 1.6.1: description under the name in the install tiles and the catalog table,
            in the tooltip, in the app form (Description field) and included in the app search.
            AI mode: list_apps shows and searches the description, app_info and the add / edit
            summaries show it, add_app / edit_app accept "description"; new rule 15 tells the
            model to answer "what does X do / which app for Y" from the descriptions.
      CHG   Sync: a catalog without descriptions never blanks the local ones; a description
            change alone does not mark a pack as different.
    CHANGELOG v4.14.11:
      NEW   Web UI 1.6.0 - PARALLEL TASKS. Long tasks run in their own hidden PowerShell process (the
            same script started as a "worker", talking to the Web UI server over HTTP with a private
            token), so several can run at once: e.g. NetAgent scanning + updating apps + exporting.
            Only tasks that touch the same thing wait: software (install / uninstall / update /
            scripts), catalog, scripts, Wake on LAN, settings, HTTP server, NetAgent; classic menus
            and AI actions are exclusive. A clash shows the "task running" dialog (show / stop it
            and continue / close). Short tasks (save an app, verify an ID, check installed...) stay
            in the main process. While a task waits for an answer the server keeps serving.
      NEW   Script file written by ONE process at a time (named mutex + retry in
            Update-ScriptSection); after a worker changed data the main process reloads the data
            blocks before going on, so nothing is overwritten.
      NEW   Several task panels: one visible, the rest keep running; the top-bar task button shows how
            many there are and lists them; questions of background tasks queue as dialogs; a toast
            tells when a hidden task ends.
    CHANGELOG v4.14.10:
      FIX   Web UI: launching another action while a task runs (e.g. NetAgent minimized during a
            scan) no longer pops up / mixes with that task. A dialog says a task is running and
            offers: Show the task, Stop it and continue (cancels it, waits until it ends and then
            runs the new action) or Close. Nothing is sent to the running task.
    CHANGELOG v4.14.9:
      NEW   Export / import of the APP SETTINGS, new section "Config" next to Apps, Packs, Scripts
            and Wake on LAN (JSON object "Settings"; console Data and sync > Export / Import, Web UI
            Data and sync > Export / Import, AI actions export_data / import_data with "config"):
            Web UI look (theme, accent, density, text size, start page, terminal...) and server
            (port, LAN), AI providers (name, type, URL, model, active) and AI settings, NetAgent
            (server, model, custom actions), sync settings (default source, sync at startup,
            certificates), HTTP server (folder, port, LAN, auto-start) and empty categories.
            API keys: not exported by default (DPAPI); optional, in clear text, with a warning.
            Import: pick the groups (switches), review (custom NetAgent commands are shown) and
            confirm with YES; providers and categories are merged. Export of "Config" is off by
            default so a published AppsDB.json never carries personal settings; with every section
            the file is named ITToolBox_Backup_<date>.json.
    CHANGELOG v4.14.8:
      FIX   NetAgent with small models (e.g. gemma 2B): the model wrote "Ejecutando `discover_network`..."
            or a template "[Aqui se presentaria ...]" instead of calling the tool, so nothing ran.
            Now a tool written as text (name, JSON) is executed for real (required parameters taken
            from the request: IP / range, port, domain) or the model is asked again to call it; and
            only the actions related to the request are sent (max. 12 + meta), plus a clearer rule in
            the system prompt.
    CHANGELOG v4.14.7:
      NEW   Web UI 1.5.0: native "AI providers and models" manager (no classic menu): list,
            add / edit (presets Ollama local / LAN, LM Studio, OpenAI; type, URL, API key), the model
            is picked from the list the server returns (loaded automatically, connection status
            shown), activate, remove. Reachable from AI Mode, Settings and NetAgent.
      NEW   NetAgent page: "NetAgent model" card, choose the server (any configured provider) and
            the model from its list.
      CHG   Web AI chat: no classic setup screens; a missing / unreachable provider or model gives a
            clear message with a button to the providers manager.
    CHANGELOG v4.14.6:
      NEW   Web UI 1.4.0 - EVERYTHING UI: a question of the classic code (confirmations, menus,
            YES / Y-N, choices, sections to import, names...) is no longer shown as console text in
            the task panel but as a native dialog built from the screen the classic code drew:
            title, text, [x] items as switches, [K] options as buttons or a list, numbered lists,
            YES confirmations as Confirm / Cancel buttons, Y/N as Yes / No, text input when a value
            is asked. Tasks show a compact status view with the result; the console output is under
            "Details" (or Settings > Terminal > "Show the console output of tasks"). NetAgent and the
            AI console keep the terminal (they are chats). Verbose mode (console) is unchanged and
            AI mode confirms with Yes / No (Web UI) or s/N (console).
    CHANGELOG v4.14.5:
      FIX   AI mode with an OpenAI v1 provider (Ollama /v1, LM Studio...): the second request of a
            conversation failed with HTTP 400 "json: cannot unmarshal object into ... tool_calls.
            function.arguments of type string". Cause: every plain assistant answer of the history was
            sent with an empty, invalid tool call (@($null).Count = 1). Fixed; tool-call arguments are
            always a JSON string, and if a server still rejects the tool history the request is retried
            once with that history as plain text.
      FIX   NetAgent ignored the AI provider configured in AI mode and always tried
            http://localhost:11434. When its own Ollama URL does not answer it now uses the active AI
            provider (Ollama, or OpenAI v1 on an Ollama server) and its model before asking.
    CHANGELOG v4.14.4:
      NEW   Create a new, EMPTY category: Catalog > [C] Categories > [N], Web UI Catalog >
            Categories > "New category", AI action add_category. Empty categories are kept in the
            new data block Module 2b (CategoriesConfig, markers <<CATEGORIES_START/END>>) and
            leave it on their own as soon as an app uses them. Rename / delete work on them too.
      CHG   Start screen: only three choices, [1] UI Mode (web interface, default),
            [2] Verbose Mode (classic console menus), [3] AI Mode. Settings > Start mode uses the
            same names (Ask / UI Mode / Verbose Mode / AI Mode).
    CHANGELOG v4.14.3:
      CHG   WINDOWS ONLY. The Linux layer of v4.13.0 / v4.13.1 is removed: no bash launcher
            (polyglot header), no install type "Apt", no apt / dpkg / .deb, no Linux branches in
            install, updates, Wake on LAN, NetAgent, AI keys or the HTTP server. Back to
            '#Requires -RunAsAdministrator', %LOCALAPPDATA%\ITToolBox and DPAPI keys (same
            paths as before: existing data keeps working).
      CHG   Web UI 1.3.0: Linux-only parts removed ("other OS" filter, apt search, distro).
      CHG   Console main menu reorganised like the Web UI sidebar, no option listed twice:
            SOFTWARE [1] Install [2] Uninstall [3] Update [4] Catalog (apps, categories, packs) |
            TOOLS [5] Scripts (+ run without saving) [6] Wake on LAN [7] NetAgent |
            SYSTEM [8] Data and sync (new: remote sync, export / import, sync at startup, resets)
            [9] Services (HTTP server) [S] Settings (language, start mode) |
            INTERFACES [A] AI mode (+ start Ollama) [W] Web interface. Removed: Tools, Network
            tools and AI service menus (their options moved to the menus above).
    CHANGELOG v4.14.2:
      FIX   Web UI 1.2.0: cancelling a task no longer loops (e.g. NetAgent without Ollama). After
            Cancel only an answer that leaves the screen is given ('q', '/salir', 'V', ENTER = back);
            any other question, or the 4th one, aborts the task at once and frees the queue.
      CHG   Cancel button shows "Cancelling..."; 'q' / '/salir' answer chips in the task panel.
    CHANGELOG v4.14.1:
      CHG   Web UI sidebar reorganised. General: Dashboard, AI Mode (was "AI assistant").
            Software: Install, Uninstall (new page), Updates, Catalog. Tools: Scripts, Wake on
            LAN, NetAgent (new page). System: Data and sync, Services, Settings.
      CHG   "Classic console" is no longer a sidebar entry: every classic menu belongs to exactly
            one page and opens from the new "classic menu" button of the top bar (Catalog and
            Data and sync follow the open tab). No option is listed twice.
      CHG   "Actions" hidden from the sidebar (still in Ctrl+K); Settings > Behavior > "Show the
            Actions page (advanced)" brings it back.
      NEW   Uninstall page: own filters and selection, packs tab, "uninstall with a script";
            after "Check installed" it lists only installed apps. Install page: "install from a
            script"; the uninstall buttons moved to the Uninstall page.
      NEW   NetAgent page (open the agent in the task panel, offline self-test). Settings >
            Language: button for the classic language and translation menu.

    CHANGELOG v4.14.0:
      NEW   WEB INTERFACE (Module 15b). Start it with  .\ITToolBox.ps1 -UI  (-Port N, -Lan,
            -NoBrowser), from main menu [W], from the start screen ([5] / [6]) or by setting
            Settings > Start mode = Web UI. Nothing to install: System.Net.HttpListener (.NET)
            serves an embedded single-page app (HTML/CSS/JS, pure ASCII, works offline) that
            opens in the default browser. The script keeps working as before without -UI.
            Pages: Dashboard, Install (apps / packs / categories, installed check), Updates,
            Catalog (apps CRUD, winget search, categories, packs), Scripts, Wake on LAN
            (live status, scan, packs), Data and sync (sync, export / import, startup sync,
            certificates), Services, AI assistant (chat), Actions, Classic console, Settings.
            AUTO-GENERATED: the page is built from the live state; the Actions page builds a
            form for every action of the AI registry from its schema, and the Classic console
            lists the classic menus. New apps, actions or menus appear without UI changes.
            TASKS: long operations run on the main thread with their output captured live
            (Write-Host colours, winget, progress); every Read-Host of the classic code is
            bridged to the browser (Read-Host / Clear-Host / Out-Host / Write-Progress proxies,
            only while the Web UI runs), so every classic menu also works in the browser.
            SECURITY: 127.0.0.1 by default (-Lan = all interfaces + Windows firewall rule),
            one-time key in the first link -> HttpOnly SameSite=Strict cookie, X-ITB header and
            Origin check on POST, Host check, strict Content-Security-Policy. The existing
            confirmations (YES, script review, MIRROR) are kept.
            Configurable: theme, accent, density, text size, start page, confirmations, auto
            close of tasks, Wake on LAN refresh, terminal options, language, Web UI port / LAN.
            Self-test:  .\ITToolBox.ps1 -UISelfTest  (page, operations, task bridge, HTTP round
            trip, native file server).
      NEW   NATIVE HTTP FILE SERVER: python http.server replaced by a PowerShell HttpListener
            server (ittoolbox-httpd.ps1 in the data folder) in a hidden process. Same behaviour
            (state file, adoption, keep running on exit, auto-start, KILL, LAN), no Python, so it
            works on freshly installed machines. LAN mode adds a firewall rule (Windows).
      NEW   Start mode "UI" (open the web interface at start) next to Ask / AI / Classic.
      CHG   Wait-KeyPress and the live Wake on LAN screen do not wait for keys inside a Web UI
            task (the browser is the console there).
      FIX   Remote install scripts and library scripts: the child output is now shown and no
            longer mixed into the function result. Before, a failing script that printed text
            was reported as "Script executed" (Install-App) and its output was hidden.

    CHANGELOG v4.12.24:
      NEW   Catalog and data > [X] FACTORY RESET (also AI action factory_reset): clears apps,
            packs, scripts, Wake on LAN, trusted certificates, recent sources, sync history and
            startup sync, AI providers / keys / settings, NetAgent state and HTTP server settings,
            and restores the defaults. Default source = built-in shared link.
      CHG   Built-in / default catalog source is now the shared Google Drive link. Sync [4]
            uses this PC's HTTP server when it has a catalog, otherwise the built-in link.
      REL   Releases are delivered CLEAN (no apps, packs, scripts, WoL, pins or providers;
            only the default source link).

    CHANGELOG v4.12.23:
      CHG   Remote catalog sync [4] now resets the default source to THIS PC (the local HTTP
            server: http://127.0.0.1:<port>/<catalog>.json, using the served folder / port), not
            to the built-in remote URL.

    CHANGELOG v4.12.22:
      NEW   Catalog sources: Google Drive, OneDrive (personal and SharePoint / business),
            Dropbox and GitHub (blob) share links are converted to their direct download
            address automatically, like Nextcloud / ownCloud (the file must be shared as
            'Anyone with the link'). Fixes "The source did not return JSON" for those links.

    CHANGELOG v4.12.21:
      NEW   AI assistant, install / uninstall by name: when the typed name is not in the
            catalog (typo, missing or extra spaces) the AI now says it was NOT found, offers
            the closest catalog matches (bigram + edit-distance ranking, AI-SuggestApps) and,
            as another option, searching winget / Microsoft Store. Nothing is searched or
            installed until the user chooses. Ambiguous names also offer the winget option.

    CHANGELOG v4.12.20:
      DOC   Header, feature list and menu paths brought up to date with the current script.
            Summary of what v4.11.x -> v4.12.x added on top of v4.11.0 (NetAgent):
              - Module 14e AI assistant: natural-language control of ITToolBox (install /
                uninstall, packs, categories, import / export, sync, Wake on LAN, library
                scripts, updates) on a local or network LLM (Ollama, or OpenAI-compatible
                servers such as LM Studio). Risk levels safe / confirm / danger, app names
                resolved by code, API keys encrypted with DPAPI, offline self-test.
              - Module 14f: HTTP server as a hidden persistent background process, ONE
                Export / Import for Apps, Packs, Scripts and Wake on LAN, script sources
                (library / URL / file / paste), reorganised menus, language and start mode.
            Main menu now: [1] Install  [2] Uninstall  [3] Update (winget)  [4] Catalog and
            data  [5] Tools (Wake on LAN | NetAgent | PowerShell scripts)  [6] Background
            services  [7] Settings  [8] AI assistant.
      FIX   Texts that still pointed to the old menus (Management -> Packs / [J] -> Export)
            now say "Catalog and data" (English and Spanish).

    CHANGELOG v4.11.0:
      NEW   Module 14d NetAgent (ToolBox [3]): natural-language network agent on top of a local
            or LAN Ollama server. Updatable action list (ping sweep, public IPs, discovery, nmap
            scan, Wi-Fi AP info with BSSID/frequency, DNS, traceroute...), research-on-the-web or
            teach-it flow for unknown requests, model switching by just saying it, /salir kills
            every child process. Reference files (txt/csv/xlsx/docx/json) can be loaded with /archivo and cross-checked with the live Wi-Fi scan ("which AP of my list am I on"). Missing tools (nmap, tshark, iperf3...) are offered for install
            via winget, free/open-source only. State lives in the <<NETAGENT>> block.
            ToolBox [4] runs its offline self-test.

    CHANGELOG v4.10.0:
      - RENAMED: AppManager -> ITToolBox (titles, menus, messages, user-agent, temp files,
        export names ITToolBox_*.json). JSON Format is now "ITToolBoxDB"; imports and sync
        still accept the old "AppManagerDB" files. Settings/data blocks are unchanged.

    CHANGELOG v4.9.2:
      - Startup: if a sync source is THIS PC (loopback, own name/IP, extra names) and
        "Auto-start local server" is ON, the saved folder is served on the URL port before
        syncing. Remote sources just sync. No Python -> notice (configure in Settings).

    CHANGELOG v4.9.1:
      FIX   Settings -> Sync at startup: "Source mode" is now explicit (ONE shared file for all
            sections, or a different file per section) and the screen lists the real source each
            selected section will use and why (shared / own / default). Before, the sections
            always looked "shared" because the per-section sources were only an override.
      FIX   Startup sync with a source that does not answer (e.g. the Local HTTP server is
            off): no error dump any more, just one line ("local server (127.0.0.1:8080) is not
            running") per source, and AppManager carries on.

    CHANGELOG v4.9.0:
      NEW   Wake on LAN is now a LIVE screen: every 5 s (key [I]: 5 / 10 / 30 s / paused) it
            checks which devices are online or offline, with their IP and host name, so you
            know which ones to wake. [F] selects every offline device; single letters act at
            once. Online = answers ping, or its ARP entry is confirmed (devices that block
            ping); an IP used by another MAC counts as offline; unknown IP shows "?".
      NEW   Devices have an optional IP (add / edit / import / export). When a device has none,
            or it moved, the IP is learned from the ARP table by MAC and saved when you leave
            the screen. Imports copy the IP of NEW devices only (it never changes existing ones).
      NEW   [S] Scan the network: pings the local network(s) (at most a /24 each), reads the
            ARP table, resolves names and lets you save the devices found with an editable name.
            Saved devices that are found get their IP updated. Needs the devices to be ON.
      CHG   Falls back to the previous static menu when the console cannot be polled.

    CHANGELOG v4.8.0:
      NEW   Main menu [7] AppManager Settings -> Sync at startup. Switch it ON/OFF, choose the
            sections (Apps, Scripts, Wake on LAN), one shared source (the default catalog, any
            URL or file: a single JSON for everything) or a different source per section, and
            the mode: Ask (the usual preview + confirmation, only opened when something
            differs) or Auto (applies safe changes by itself; never removes anything, never
            applies installers / remote scripts / script code, and only over https, local files
            or localhost). [6] runs the startup sync on demand.
      CHG   Wake on LAN import: plan and apply moved to helper functions (same behavior).

    CHANGELOG v4.7.0:
      NEW   Local HTTP Sync [5] runs PowerShell (.ps1): a file served by the running server
            (downloaded through it), an https URL, a local file or a library script. The code
            is always previewed and needs YES, runs as Administrator in a child process and is
            not stored; [5] -> [5] copies a served .ps1 into the script library. .ps1 files in
            the served folder are listed with the JSON files.

    CHANGELOG v4.6.3:
      NEW   Local HTTP Sync also serves the PowerShell script library: files with a "Scripts"
            section are detected and listed, and [4] imports them from the running server
            (same preview, trust confirmation and merge modes as every other script import).

    CHANGELOG v4.6.2:
      NEW   ToolBox [2] Local HTTP Sync (moved from Remote sync [6]). The python http.server
            now keeps running in its own window while you use AppManager, until you stop it
            from the menu or close that window. From it: sync apps, set it as the default apps
            source (validated first) and import Wake on LAN data from the same folder. Files
            in the folder are classified as Apps and/or WoL.

    CHANGELOG v4.6.1:
      NEW   Sync -> [6] local HTTP server: the folder is chosen with a Windows dialog, every
            .json in it is validated as an AppManager catalog, and [2] sets the running server
            as the default source (the served catalog is validated first; the previous default
            is offered back when the server stops).
      NEW   Update everything [A]: pick pending upgrades and force-install them.

    CHANGELOG v4.6.0:
      NEW   Main menu [6] ToolBox -> Wake on LAN (Module 14c). One screen lists your saved devices
            and packs (device groups): tick ANY MIX of devices and packs and press [W]; every MAC
            is woken once. [M] wakes one or several MACs typed by hand (and can save a single
            one as a device).
      NEW   Devices (Name / MAC / optional broadcast / UDP port) and packs are stored INSIDE this
            file (Module 4c). Manage: add / edit / delete devices, packs (add / remove members,
            rename, wake, delete), import and export as JSON (file or URL, preview + merge modes).
            The JSON uses Format "ITToolBoxDB" with WolDevices / WolPacks sections.
      NEW   The magic packet goes out through EVERY active local network (subnet broadcast and
            255.255.255.255), twice; a device may pin its own directed broadcast address.

    CHANGELOG v4.5.1:
      NEW   Unattended .msi and .msix/.appx installers (type stays "Download"; the kind is
            detected from the URL extension). .msi runs through msiexec /i with /qn /norestart
            added automatically; .msi uninstall is silent too. Exit codes 3010/1641 = success.
      NEW   Update everything: --silent, retry [R], and a second pass WITHOUT Administrator
            rights [U] for user-scope packages (e.g. Ventoy) that winget cannot upgrade while
            elevated; [A] lists pending upgrades and force-installs the chosen ones, [F] one app by ID
            (fixes 'No applicable upgrade found').
      NEW   Remote sync [6]: local HTTP server with python http.server (installs Python via
            winget if missing; localhost by default) to test AppsDB.json sync. Folder is picked
            with a dialog, catalogs are validated, and the server can be set as the default source
            (previous default is offered back on stop).

    CHANGELOG v4.5.0:
      NEW   PowerShell script library (main menu [4], Module 14b): store scripts for Windows
            PowerShell 5.1 or PowerShell 7 INSIDE this file (Module 4b, base64) or as an https
            link. Add from a .ps1 file, typed/pasted code or a URL; view, edit, delete; run
            several at once with each script's engine or forcing 5.1 / 7 (PS 7 can be installed
            via Winget on demand). Scripts run in a child process, as Administrator.
      NEW   Import / export scripts as JSON (scripts file or a catalog with a "Scripts"
            section, local or remote, same certificate pinning). "Export full database" now
            includes the scripts. Every new or changed piece of code is shown to you and must
            be trusted (YES) before it is kept. Main menu: Management moved to [5].

    CHANGELOG v4.4.3:
      REMOVED  No more automatic copies: the "<script>.bak" file and the AppManager_Backups
               folder (safety snapshots) are gone, together with Sync -> "Restore from an
               automatic backup". Every change that overwrites data already asks for
               confirmation first (YES / MIRROR / DELETE). The script is still parse-checked
               and written atomically, so a failed save never leaves a half-written file.
               Use Management -> [J] -> Export if you want a copy of your database.
      CHANGE   Sync menu: "Trusted certificates" is now option [5].

    CHANGELOG v4.4.2:
      NEW   HTTPS certificate diagnosis: when a server's certificate is rejected the exact
            problem is shown (untrusted issuer / name mismatch / expired, subject, issuer,
            validity, SHA-256 fingerprint) and you may TRUST THAT EXACT CERTIFICATE
            (pinned by fingerprint, per host:port). It is never a blanket "ignore errors":
            if the server presents any other certificate it is rejected again.
            Pins are managed in Sync -> [6].
      NEW   Share pages with short/custom tokens (e.g. /s/AppDB): if the source returns an
            HTML page, AppManager retries once with the direct address (/download)
      FIX   The detailed (inner) error text is now shown for every download failure

    CHANGELOG v4.4.1:
      NEW   Nextcloud / ownCloud public share links are accepted as they are: a link such as
            https://host:port/s/<token> (the web PAGE of the share) is converted to the direct
            download https://host:port/s/<token>/download automatically
      NEW   Clearer errors: HTML instead of JSON (share-link hints) and untrusted HTTPS
            certificates (what it means and how to fix it)

    CHANGELOG v4.4.0:
      NEW   Module 14 - Remote catalog sync (JSON), default URL stored in the script
      NEW   Export full database (apps + packs); the same file can be published as catalog
      NEW   Import from JSON now uses the same engine: preview, validation, modes,
            remote-script vetting, automatic safety backup before destructive changes
      FIX   Initialize-Data loaded 0 apps at startup ($AppsConfig and $script:AppsConfig
            are the same variable, so it was emptied before being read) - the next save
            then overwrote the stored database with only the new entries
      FIX   Save-* wrote user text unescaped inside double quotes: a quote (e.g. the
            InstallShield template  /s /v"/qn" ) or a $( ) in any field corrupted or
            injected code into the script. Now single-quoted literals + parse check
            of the generated script BEFORE it is written (atomic write + .bak copy)
      FIX   Invoke-RemoteScript passed Params through Invoke-Expression (code injection
            from a catalog); it now runs the script in a child PowerShell via -File
      FIX   Edit app: "Cancel without saving" now really discards the changes
      FIX   Download-File leaked the probe stream; remote text now decoded as UTF-8
      FIX   Script file is saved as UTF-8 with BOM (5.1-safe) and is pure ASCII
#>

