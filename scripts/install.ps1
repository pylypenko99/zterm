# One-command installer for zterm on Windows 10/11 (x86_64).
# Usage:
#   irm https://raw.githubusercontent.com/pylypenko99/zterm/main/scripts/install.ps1 | iex
# Optional environment variables:
#   ZTERM_VERSION=0.1.3          Install a specific release version (defaults to latest)
#   ZTERM_INSTALL_DIR=C:\path    Target directory (defaults to %LOCALAPPDATA%\Programs\zterm)
#   ZTERM_NO_PATH=1              Skip adding install directory to user PATH
#   ZTERM_NO_SHORTCUT=1          Skip creating Start Menu shortcut

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Get-LatestZtermVersion {
    $latestUrl = 'https://github.com/pylypenko99/zterm/releases/latest'
    try {
        $req = [System.Net.HttpWebRequest]::Create($latestUrl)
        $req.Method = 'HEAD'
        $req.AllowAutoRedirect = $false
        $req.UserAgent = 'zterm-installer'
        $resp = $req.GetResponse()
        try {
            $loc = $resp.Headers['Location']
        } finally {
            $resp.Close()
        }
        if ($loc -and $loc -match '/tag/v?([^/?#]+)$') {
            return $Matches[1]
        }
    } catch {
        # Fall back to GitHub REST API below.
    }
    $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/pylypenko99/zterm/releases/latest' -Headers @{ 'User-Agent' = 'zterm-installer' }
    if (-not $rel.tag_name) {
        throw 'Could not determine latest zterm release version.'
    }
    return $rel.tag_name.TrimStart('v')
}

$Repo = 'pylypenko99/zterm'
$Version = if ($env:ZTERM_VERSION) { $env:ZTERM_VERSION.Trim().TrimStart('v') } else { Get-LatestZtermVersion }
if (-not $Version) { throw 'Empty zterm version.' }

$Dest = if ($env:ZTERM_INSTALL_DIR) { $env:ZTERM_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA 'Programs\zterm' }
$PkgName = "zterm-$Version-windows-x86_64"
$ZipName = "$PkgName.zip"
$ShaName = "$ZipName.sha256"
$BaseUrl = "https://github.com/$Repo/releases/download/v$Version"

$TempDir = Join-Path $env:TEMP ("zterm-install-$PID-" + [System.Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $TempDir | Out-Null

try {
    $ZipPath = Join-Path $TempDir $ZipName
    $ShaPath = Join-Path $TempDir $ShaName
    $ExtractDir = Join-Path $TempDir 'extract'

    Write-Host "Downloading zterm v$Version ($ZipName)..."
    Invoke-WebRequest -Uri "$BaseUrl/$ZipName" -OutFile $ZipPath -UseBasicParsing
    Invoke-WebRequest -Uri "$BaseUrl/$ShaName" -OutFile $ShaPath -UseBasicParsing

    $Expected = (Get-Content -Path $ShaPath -Raw).Trim().Split(" `t`r`n", [System.StringSplitOptions]::RemoveEmptyEntries)[0].ToLowerInvariant()
    $Actual = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($Actual -ne $Expected) {
        throw "SHA-256 mismatch for ${ZipName}! Expected $Expected, got $Actual."
    }
    Write-Host "SHA-256 verified ($($Actual.Substring(0, 12))...)."

    Expand-Archive -Path $ZipPath -DestinationPath $ExtractDir -Force
    $SourceDir = Join-Path $ExtractDir $PkgName
    if (-not (Test-Path $SourceDir)) {
        $SourceDir = $ExtractDir
    }

    New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    try {
        Copy-Item -Path (Join-Path $SourceDir '*') -Destination $Dest -Recurse -Force
    } catch [System.IO.IOException] {
        throw "Could not overwrite files in '$Dest'. Close any running zterm window from that folder and try again. Details: $($_.Exception.Message)"
    }

    Get-ChildItem -Path $Dest -Recurse -File | Unblock-File -ErrorAction SilentlyContinue

    if ($env:ZTERM_NO_PATH -ne '1') {
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $parts = @()
        if ($userPath) { $parts = $userPath -split ';' | Where-Object { $_ -ne '' } }
        $normalizedDest = $Dest.TrimEnd('\')
        $exists = $false
        foreach ($part in $parts) {
            if ($part.TrimEnd('\') -ieq $normalizedDest) {
                $exists = $true
                break
            }
        }
        if (-not $exists) {
            $newPath = if ($parts.Count -gt 0) { ($parts + $Dest) -join ';' } else { $Dest }
            [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
            Write-Host "Added '$Dest' to user PATH (open a new terminal to pick it up)."
        }
        if (($env:Path -split ';') -notcontains $Dest) {
            $env:Path = "$env:Path;$Dest"
        }
    }

    if ($env:ZTERM_NO_SHORTCUT -ne '1') {
        $shortcutDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
        if (Test-Path $shortcutDir) {
            $lnkPath = Join-Path $shortcutDir 'zterm.lnk'
            $wsh = New-Object -ComObject WScript.Shell
            $sc = $wsh.CreateShortcut($lnkPath)
            $sc.TargetPath = Join-Path $Dest 'zterm.exe'
            $sc.WorkingDirectory = $env:USERPROFILE
            $sc.Description = 'zterm terminal emulator'
            $sc.Save()
            Write-Host "Created Start Menu shortcut: $lnkPath"
        }
    }

    Write-Host ""
    Write-Host "Installed zterm v$Version to $Dest"
    Write-Host "Run 'zterm' to start."
} finally {
    if (Test-Path $TempDir) {
        Remove-Item -Path $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
