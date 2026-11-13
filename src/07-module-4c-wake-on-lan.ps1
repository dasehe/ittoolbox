# ============================================================================
# MODULE 4c: WAKE ON LAN (WolConfig)
# IMPORTANT: The <<WOL_START>> and <<WOL_END>> markers are used by
# Save-WolToScript to automatically rewrite this section.
# DO NOT move or remove them.
#   Devices : @{Name; MAC; Broadcast ('' = automatic, every local network); Port}
#   Packs   : @{Name; Devices = @(device names)}  (named groups of devices)
# ============================================================================
# <<WOL_START>>

$WolConfig = @{
    Devices = @(
        @{Name='PC-ADMIN01'; MAC='AA:BB:CC:11:22:33'; Broadcast='192.168.1.255'; Port=9; IP='192.168.1.21'}
    )
    Packs = @(
    )
}
# <<WOL_END>>

