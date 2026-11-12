# ============================================================================
# MODULE 4: REMOTE CATALOG SETTINGS (SyncConfig)
# IMPORTANT: The <<SYNCCONFIG_START>> and <<SYNCCONFIG_END>> markers are used by
# Save-SyncConfigToScript to automatically rewrite this section.
# DO NOT move or remove them.
#   DefaultUrl : catalog used by "Sync from the default URL" (edit it from the
#                Sync menu -> [3], or right here)
#   LastUrl / LastSync / LastHash : result of the last successful sync (informational)
#   RecentUrls : up to 5 custom sources used before, offered again in Sync -> [2]
#   PinnedCerts: certificates you chose to trust ("host:port|sha256"), see Sync -> [5]
# ============================================================================
# <<SYNCCONFIG_START>>

$SyncConfig = @{
    DefaultUrl = 'https://drive.google.com/file/d/1Fq0cGvECuCEs7pEQYED1YyoUEIT7u9ry/view?usp=drive_link'
    LastUrl    = ''
    LastSync   = ''
    LastHash   = ''
    RecentUrls = @()
    PinnedCerts = @()
    StartupEnabled    = $false
    StartupMode       = 'Ask'
    StartupApps       = $true
    StartupScripts    = $false
    StartupWol        = $false
    StartupSourceMode = 'Shared'
    StartupSource     = ''
    StartupAppsUrl    = ''
    StartupScriptsUrl = ''
    StartupWolUrl     = ''
    StartupServeEnabled = $false
    StartupServeDir     = ''
    StartupLocalHosts   = ''
}
# <<SYNCCONFIG_END>>

