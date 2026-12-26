param(
    [ValidateSet("opengl", "vulkan")]
    [string]$Renderer = "opengl",
    [int]$DurationSec = 20,
    [string]$ZtermBin = "",
    [string]$ClientBin = "",
    [switch]$VulkanValidation
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
if (-not $ZtermBin) { $ZtermBin = Join-Path $RepoRoot "zig-out\bin\zterm.exe" }
if (-not $ClientBin) { $ClientBin = Join-Path $RepoRoot "zig-out\bin\zterm-client.exe" }

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class GuiRes {
    [DllImport("user32.dll")]
    public static extern uint GetGuiResources(IntPtr hProcess, uint uiFlags);
}
"@

$pipeName = "zterm-soak-$Renderer-$PID"
$pipePath = "\\.\pipe\$pipeName"
$envPrevVk = $env:VK_INSTANCE_LAYERS
$envPrevSock = $env:ZTERM_LISTEN_SOCKET
$serverProc = $null
$clientProc = $null
$logErr = Join-Path ([System.IO.Path]::GetTempPath()) ("zterm-soak-$PID.err")

try {
    if ($VulkanValidation) { $env:VK_INSTANCE_LAYERS = "VK_LAYER_KHRONOS_validation" }
    $env:ZTERM_LISTEN_SOCKET = $pipePath

    $spsi = New-Object System.Diagnostics.ProcessStartInfo
    $spsi.FileName = $ZtermBin
    $spsi.Arguments = "--server=$pipeName --renderer=$Renderer"
    $spsi.UseShellExecute = $false
    $spsi.RedirectStandardError = $true
    $serverProc = [System.Diagnostics.Process]::Start($spsi)
    $errTask = $serverProc.StandardError.ReadToEndAsync()

    # Wait for server Named Pipe to respond to ping (stderr on initial retries is expected in PS 5.1)
    $ready = $false
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    for ($i = 0; $i -lt 40; $i++) {
        $out = & $ClientBin msg --socket=$pipeName ping 2>$null
        if ($LASTEXITCODE -eq 0 -and "$out".Trim() -eq "pong") { $ready = $true; break }
        Start-Sleep -Milliseconds 100
    }
    $ErrorActionPreference = $prevEap
    if (-not $ready) { throw "Server failed to respond to ping on $pipePath" }

    # Write stress script to a temp .ps1 file to avoid long EncodedCommand issues.
    $stressFile = Join-Path ([System.IO.Path]::GetTempPath()) ("zterm-soak-stress-$PID.ps1")
    $stressSrc = @"
`$esc = [char]27
`$bel = [char]7
`$end = (Get-Date).AddSeconds($($DurationSec + 5))
`$i = 0
`$zwj = [char]::ConvertFromUtf32(0x1F469) + [char]0x200D + [char]::ConvertFromUtf32(0x1F4BB)
while ((Get-Date) -lt `$end) {
    `$i++
    `$p = `$i % 101
    `$line = "`${esc}]133;A`${bel}`${esc}[38;2;137;180;250mline=`$i`${esc}[0m Cyrillic-Privit `$zwj -> != === `${esc}]8;;https://example.com/`$i`${bel}link`$i`${esc}]8;;`${bel}`${esc}]9;4;1;`$p`${bel}``r``n"
    [Console]::Write(`$line)
    if ((`$i % 20) -eq 0) { Start-Sleep -Milliseconds 15 }
}
[Console]::Write("`${esc}]9;4;0;0`${bel}")
"@
    Set-Content -Encoding UTF8 -Path $stressFile -Value $stressSrc

    $cpsi = New-Object System.Diagnostics.ProcessStartInfo
    $cpsi.FileName = $ClientBin
    $cpsi.Arguments = "--socket=$pipeName -- powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$stressFile`""
    $cpsi.UseShellExecute = $false
    $clientProc = [System.Diagnostics.Process]::Start($cpsi)

    Start-Sleep -Seconds 2
    $samples = @()
    $deadline = (Get-Date).AddSeconds($DurationSec)
    $cycle = 0
    Write-Host "=== Windows Soak Test: renderer=$Renderer duration=${DurationSec}s pipe=$pipeName ==="
    while ((Get-Date) -lt $deadline) {
        if ($serverProc.HasExited) { throw "Server exited prematurely with code $($serverProc.ExitCode)" }
        $cycle++
        # Exercise IPC operations every cycle while keeping stress pane alive
        $lsOut = & $ClientBin msg --socket=$pipeName ls
        if (-not $lsOut -or "$lsOut" -notmatch "renderer=$Renderer") { throw "Unexpected ls output at cycle ${cycle}: $lsOut" }
        $null = & $ClientBin msg --socket=$pipeName tabs
        if (($cycle % 2) -eq 1) {
            $null = & $ClientBin msg --socket=$pipeName split horizontal
            $null = & $ClientBin msg --socket=$pipeName set-theme light
        } else {
            $null = & $ClientBin msg --socket=$pipeName close-pane
            $null = & $ClientBin msg --socket=$pipeName set-theme dark
        }
        $null = & $ClientBin msg --socket=$pipeName reload-config

        $serverProc.Refresh()
        $wsMB = [Math]::Round($serverProc.WorkingSet64 / 1MB, 2)
        $hCnt = $serverProc.HandleCount
        $gdi = [GuiRes]::GetGuiResources($serverProc.Handle, 0)
        $usr = [GuiRes]::GetGuiResources($serverProc.Handle, 1)
        $samples += [pscustomobject]@{ Cycle = $cycle; WS_MB = $wsMB; Handles = $hCnt; GDI = $gdi; USER = $usr }
        Write-Host ("  t={0,2}s  WS={1,6:F2} MiB  Handles={2,4}  GDI={3,3}  USER={4,3}" -f ($cycle * 4), $wsMB, $hCnt, $gdi, $usr)
        Start-Sleep -Seconds 4
    }

    $null = & $ClientBin msg --socket=$pipeName quit
    if (-not $serverProc.WaitForExit(10000)) {
        try { $serverProc.Kill() } catch {}
        throw "Server hung on quit!"
    }
    if ($clientProc -and -not $clientProc.HasExited) {
        $null = $clientProc.WaitForExit(5000)
    }
    $errText = $errTask.GetAwaiter().GetResult()
    if ($errText -and $errText.Trim().Length -gt 0) {
        Write-Host "stderr:"
        Write-Host $errText
    }
    $first = $samples[0]
    $last = $samples[-1]
    $wsDelta = [Math]::Round($last.WS_MB - $first.WS_MB, 2)
    $hDelta = $last.Handles - $first.Handles
    $gdiDelta = $last.GDI - $first.GDI
    $usrDelta = $last.USER - $first.USER
    Write-Host ("Result [{0}]: exit={1} WS {2}->{3} MiB (d={4:+0.00;-0.00;0.00}) Handles {5}->{6} (d={7:+0;-0;0}) GDI {8}->{9} (d={10:+0;-0;0}) USER {11}->{12} (d={13:+0;-0;0})" -f `
        $Renderer, $serverProc.ExitCode, $first.WS_MB, $last.WS_MB, $wsDelta, $first.Handles, $last.Handles, $hDelta, $first.GDI, $last.GDI, $gdiDelta, $first.USER, $last.USER, $usrDelta)
    if ($serverProc.ExitCode -ne 0) { throw "Server exited with non-zero code $($serverProc.ExitCode)" }
    if ($VulkanValidation -and $errText -match 'VUID-|ERROR|Validation Error') {
        throw "Vulkan validation errors detected!"
    }
} finally {
    $env:VK_INSTANCE_LAYERS = $envPrevVk
    $env:ZTERM_LISTEN_SOCKET = $envPrevSock
    if ($serverProc -and -not $serverProc.HasExited) { try { $serverProc.Kill() } catch {} }
    if ($clientProc -and -not $clientProc.HasExited) { try { $clientProc.Kill() } catch {} }
    if ($stressFile -and (Test-Path $stressFile)) { Remove-Item -Force $stressFile -ErrorAction SilentlyContinue }
    if (Test-Path $logErr) { Remove-Item -Force $logErr -ErrorAction SilentlyContinue }
}
