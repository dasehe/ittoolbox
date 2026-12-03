# ============================================================================
# ITToolBox NetAgent module (loaded on demand by ITToolBox.ps1 since v4.34.0)
#
# Not a standalone script: ITToolBox downloads this file from the GitHub tag of its own version,
# checks its SHA-256 against the value built into ITToolBox.ps1 and loads it when NetAgent is opened.
# Source: modules/netagent/*.ps1 -> tools/build.ps1 -> modules/ITToolBox.NetAgent.ps1. Pure ASCII.
# ============================================================================
if (-not (Get-Command Update-ScriptSection -ErrorAction SilentlyContinue)) { throw 'This file is the NetAgent module of ITToolBox.ps1: open ITToolBox and choose NetAgent.' }
