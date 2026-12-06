# ============================================================================
# MODULE 1: INITIAL CONFIGURATION AND GLOBAL VARIABLES
# ============================================================================
try { Set-ExecutionPolicy Bypass -Scope Process -Force -ErrorAction Stop } catch {}

# Windows PowerShell 5.1 may default to TLS 1.0/1.1: make sure TLS 1.2 is enabled
try {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

# PS7 compatibility: setting the background color can fail in some terminals
try { $Host.UI.RawUI.BackgroundColor = "Black" } catch {}
Clear-Host

$SCRIPT_VERSION    = "4.37.0"
$script:CliArgs    = @($args)                # command line (-UI -Port N -Lan -NoBrowser -UISelfTest), read by Module 16
$ScriptPath        = $PSCommandPath          # Path to this script (for self-modification)
$script:AppsConfig = @()                     # App database (in memory)
$script:AppLists   = @()                     # Predefined packs (in memory)
$script:ExtraCategories = @()                 # empty categories (Module 2b, in memory)
$script:SyncSettings = @{}                   # Remote-catalog settings (in memory)
$script:Scripts = @()                        # PowerShell script library (in memory)
$script:HttpSrv     = $null                  # running Local HTTP Sync server (native ittoolbox-httpd since 4.14.0)
$script:HttpSrvLast = $null                  # server whose window was closed (to restore the default)
$script:ScriptTrustCache = @{}               # remote-script URL -> trusted? (this session)

# Factory default catalog source (used by "reset" and as fallback if the block is empty)
$BUILTIN_CATALOG_URL = "https://drive.google.com/file/d/1Fq0cGvECuCEs7pEQYED1YyoUEIT7u9ry/view?usp=drive_link"
$CATALOG_MAX_BYTES   = 5MB                   # a catalog larger than this is rejected
$CATALOG_TIMEOUT_SEC = 20                    # network timeout for the catalog download
$VALID_APP_TYPES     = @("Winget", "MSStore", "Download", "Script", "GitHub")
$VALID_ENGINES       = @("Any", "5.1", "7")
$SCRIPT_MAX_CHARS    = 262144                 # max size of one stored script (characters)
$CATALOG_MAX_SCRIPTS = 500

