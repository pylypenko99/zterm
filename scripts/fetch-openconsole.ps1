param(
    [ValidateSet("x64", "arm64", "x86")]
    [string]$Arch = "x64",
    [string]$OutDir = "zig-out\bin",
    [string]$Version = ""
)

$ErrorActionPreference = "Stop"

$pkgUrl = if ($Version) {
    "https://www.nuget.org/api/v2/package/Microsoft.Windows.Console.ConPTY/$Version"
} else {
    "https://www.nuget.org/api/v2/package/Microsoft.Windows.Console.ConPTY"
}

$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("zterm-openconsole-" + [guid]::NewGuid().ToString("N"))
$nupkg = Join-Path $tmpRoot "conpty.zip"
$extract = Join-Path $tmpRoot "extract"

try {
    New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null
    Write-Host "Downloading $pkgUrl ..."
    Invoke-WebRequest -Uri $pkgUrl -OutFile $nupkg -UseBasicParsing
    Expand-Archive -Path $nupkg -DestinationPath $extract -Force

    $dllSrc = Join-Path $extract "runtimes\win-$Arch\native\conpty.dll"
    $exeSrc = Join-Path $extract "build\native\runtimes\$Arch\OpenConsole.exe"
    if (-not (Test-Path $exeSrc)) {
        $found = Get-ChildItem -Path $extract -Recurse -Filter "OpenConsole.exe" |
            Where-Object { $_.FullName -match [regex]::Escape($Arch) } |
            Select-Object -First 1
        if ($found) { $exeSrc = $found.FullName }
    }
    if (-not (Test-Path $dllSrc)) {
        $found = Get-ChildItem -Path $extract -Recurse -Filter "conpty.dll" |
            Where-Object { $_.FullName -match [regex]::Escape($Arch) } |
            Select-Object -First 1
        if ($found) { $dllSrc = $found.FullName }
    }

    if (-not (Test-Path $dllSrc) -or -not (Test-Path $exeSrc)) {
        throw "Could not locate conpty.dll and OpenConsole.exe for $Arch inside package."
    }

    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    Copy-Item -Path $dllSrc -Destination (Join-Path $OutDir "conpty.dll") -Force
    Copy-Item -Path $exeSrc -Destination (Join-Path $OutDir "OpenConsole.exe") -Force
    Write-Host "Installed OpenConsole ($Arch) into $OutDir"
} finally {
    if (Test-Path $tmpRoot) {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
