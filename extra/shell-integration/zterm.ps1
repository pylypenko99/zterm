# zterm shell integration for PowerShell (Windows PowerShell 5.1 & PowerShell 7+)
# Emits OSC 133 prompt/command/output markers and OSC 7 current working directory.

if (-not [Environment]::UserInteractive) { return }
if ($global:__ZtermShellIntegrationLoaded) { return }
$global:__ZtermShellIntegrationLoaded = $true

$global:__ZtermCmdRunning = $false
$global:__ZtermOrigPrompt = $function:prompt

function global:__Zterm-EncodeOsc7Path {
    param([string]$Path)
    $norm = $Path -replace '\\', '/'
    $parts = $norm -split '/'
    $encoded = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $parts.Length; $i++) {
        $seg = $parts[$i]
        if ($i -eq 0 -and $seg -match '^[A-Za-z]:$') {
            $encoded.Add($seg)
        } else {
            $encoded.Add([System.Uri]::EscapeDataString($seg))
        }
    }
    return ($encoded -join '/')
}

function global:prompt {
    $lastOk = $?
    $lastCode = $global:LASTEXITCODE
    $esc = [char]27
    $bel = [char]7

    $finishSeq = ''
    if ($global:__ZtermCmdRunning) {
        $global:__ZtermCmdRunning = $false
        $code = 0
        if (-not $lastOk) {
            if ($null -ne $lastCode -and $lastCode -ne 0) {
                $code = [int]$lastCode
            } else {
                $code = 1
            }
        }
        $finishSeq = "$esc]133;D;$code$bel"
    }

    $osc7 = ''
    try {
        if ($PWD.Provider.Name -eq 'FileSystem') {
            $enc = __Zterm-EncodeOsc7Path -Path $PWD.ProviderPath
            $hostName = $env:COMPUTERNAME
            if (-not $hostName) { $hostName = '' }
            $osc7 = "$esc]7;file://$hostName/$enc$bel"
        }
    } catch {}

    $global:LASTEXITCODE = $lastCode
    $origText = ''
    try {
        if ($null -ne $global:__ZtermOrigPrompt) {
            $origText = & $global:__ZtermOrigPrompt
        } else {
            $origText = "PS $($executionContext.SessionState.Path.CurrentLocation)$('>' * ($nestedPromptLevel + 1)) "
        }
    } catch {
        $origText = "PS> "
    }
    $global:LASTEXITCODE = $lastCode

    return "$finishSeq$osc7$esc]133;A$bel$origText$esc]133;B$bel"
}

try {
    if (Get-Command -Name Set-PSReadLineKeyHandler -ErrorAction SilentlyContinue) {
        Set-PSReadLineKeyHandler -Chord Enter -ScriptBlock {
            $line = $null
            $cursor = $null
            [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
            if ($null -ne $line -and $line.Trim().Length -gt 0) {
                $esc = [char]27
                $bel = [char]7
                $global:__ZtermCmdRunning = $true
                [Console]::Write("$esc]133;C$bel")
            }
            [Microsoft.PowerShell.PSConsoleReadLine]::AcceptLine()
        }
    }
} catch {}
