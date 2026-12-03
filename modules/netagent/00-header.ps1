# ============================================================================
# ITToolBox NetAgent module (loaded on demand by ITToolBox.ps1 since v4.34.0)
#
# Not a standalone script: ITToolBox downloads this file from a version tag of the repository (by default
# the latest published), checks its SHA-256 and loads it when NetAgent is opened. NA_ModuleApi below must
# match the ITToolBox that loads it (raise it only when the module and the script stop being compatible).
# Source: modules/netagent/*.ps1 -> tools/build.ps1 -> modules/ITToolBox.NetAgent.ps1. Pure ASCII.
# ============================================================================
if (-not (Get-Command Update-ScriptSection -ErrorAction SilentlyContinue)) { throw 'This file is the NetAgent module of ITToolBox.ps1: open ITToolBox and choose NetAgent.' }
$script:NA_ModuleApi = 1
