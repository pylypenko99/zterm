param(
    [string]$Version = "",
    [string]$OutDir = "dist",
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
Push-Location $RepoRoot
try {
    if (-not $Version) {
        $termSrc = Get-Content -Raw (Join-Path $RepoRoot "src\core\terminal.zig")
        if ($termSrc -match 'pub const version\s*=\s*"([^"]+)"') {
            $Version = $Matches[1]
        } else {
            throw "Could not determine version from src\core\terminal.zig"
        }
    }
    $Version = $Version.TrimStart('v')

    if (-not $SkipBuild) {
        Write-Host "Building zterm ($Version) for Windows x86_64..."
        & zig build -Doptimize=fast
        if ($LASTEXITCODE -ne 0) { throw "zig build failed ($LASTEXITCODE)" }
    }

    $BinDir = Join-Path $RepoRoot "zig-out\bin"
    $NeedOc = (-not (Test-Path (Join-Path $BinDir "conpty.dll"))) -or (-not (Test-Path (Join-Path $BinDir "OpenConsole.exe")))
    if ((-not $SkipBuild) -or $NeedOc) {
        Write-Host "Fetching latest Microsoft OpenConsole..."
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $RepoRoot "scripts\fetch-openconsole.ps1") -OutDir $BinDir
        if ($LASTEXITCODE -ne 0) { throw "fetch-openconsole.ps1 failed ($LASTEXITCODE)" }
    }

    foreach ($req in @("zterm.exe", "zterm-client.exe", "conpty.dll", "OpenConsole.exe")) {
        $p = Join-Path $BinDir $req
        if (-not (Test-Path $p)) { throw "Missing required binary: $p" }
    }

    $OutPath = if ([System.IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $RepoRoot $OutDir }
    New-Item -ItemType Directory -Force -Path $OutPath | Out-Null

    $PkgName = "zterm-$Version-windows-x86_64"
    $StageDir = Join-Path $OutPath $PkgName
    $ZipPath = Join-Path $OutPath "$PkgName.zip"
    $ShaPath = "$ZipPath.sha256"

    if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir }
    if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
    if (Test-Path $ShaPath) { Remove-Item -Force $ShaPath }

    New-Item -ItemType Directory -Force -Path $StageDir | Out-Null
    Copy-Item (Join-Path $BinDir "zterm.exe") $StageDir
    Copy-Item (Join-Path $BinDir "zterm-client.exe") $StageDir
    Copy-Item (Join-Path $BinDir "conpty.dll") $StageDir
    Copy-Item (Join-Path $BinDir "OpenConsole.exe") $StageDir
    Copy-Item -Recurse (Join-Path $RepoRoot "extra\shell-integration") (Join-Path $StageDir "shell-integration")
    Copy-Item (Join-Path $RepoRoot "docs\zterm.example.toml") (Join-Path $StageDir "zterm.example.toml")
    Copy-Item (Join-Path $RepoRoot "README.md") (Join-Path $StageDir "README.md")
    Copy-Item (Join-Path $RepoRoot "LICENSE") (Join-Path $StageDir "LICENSE")

    Write-Host "Creating $ZipPath..."
    Compress-Archive -Path $StageDir -DestinationPath $ZipPath -Force

    $Hash = (Get-FileHash -Algorithm SHA256 -Path $ZipPath).Hash.ToLowerInvariant()
    "$Hash  $PkgName.zip" | Set-Content -Encoding ASCII -NoNewline -Path $ShaPath
    Add-Content -Encoding ASCII -Path $ShaPath -Value ""

    Remove-Item -Recurse -Force $StageDir
    $SizeMB = [Math]::Round((Get-Item $ZipPath).Length / 1MB, 2)
    Write-Host "Done: $ZipPath ($SizeMB MiB)"
    Write-Host "SHA256: $Hash"
} finally {
    Pop-Location
}
