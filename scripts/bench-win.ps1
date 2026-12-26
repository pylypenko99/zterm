param(
    [int]$Runs = 5,
    [string]$ZtermBin = "",
    [switch]$CompareConhost
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
if (-not $ZtermBin) { $ZtermBin = Join-Path $RepoRoot "zig-out\bin\zterm.exe" }
if (-not (Test-Path $ZtermBin)) { throw "zterm binary not found: $ZtermBin" }

$Work = Join-Path ([System.IO.Path]::GetTempPath()) ("zterm-bench-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $Work | Out-Null

function Get-Median([double[]]$Values) {
    $sorted = $Values | Sort-Object
    $n = $sorted.Count
    if ($n -eq 0) { return 0.0 }
    if (($n % 2) -eq 1) { return $sorted[[int]($n / 2)] }
    return ($sorted[$n / 2 - 1] + $sorted[$n / 2]) / 2.0
}

function Run-Zterm([string[]]$ArgList, [string]$Backend = "") {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ZtermBin
    $psi.Arguments = ($ArgList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' '
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $RepoRoot
    if ($Backend) {
        $psi.EnvironmentVariables["ZTERM_CONPTY_BACKEND"] = $Backend
    } elseif ($psi.EnvironmentVariables.ContainsKey("ZTERM_CONPTY_BACKEND")) {
        $psi.EnvironmentVariables.Remove("ZTERM_CONPTY_BACKEND")
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = [System.Diagnostics.Process]::Start($psi)
    if (-not $proc.WaitForExit(30000)) {
        try { $proc.Kill() } catch {}
        throw "zterm timed out: $($psi.Arguments)"
    }
    $sw.Stop()
    if ($proc.ExitCode -ne 0) {
        throw "zterm exited with $($proc.ExitCode): $($psi.Arguments)"
    }
    return $sw.Elapsed.TotalMilliseconds
}

try {
    # Generate payloads matching PLAN.md comparisons
    $plainFile = Join-Path $Work "plain.bin"
    $sgrFile = Join-Path $Work "sgr.bin"
    $shortFile = Join-Path $Work "short.bin"

    $plainLine = ("The quick brown fox jumps over the lazy dog 0123456789 abcdefghijklmnopqrstuvwxyz!`r`n")
    $plainChunk = [System.Text.Encoding]::ASCII.GetBytes($plainLine * 760) # ~60 KiB
    $fs = [System.IO.File]::Create($plainFile)
    try {
        while ($fs.Length -lt 6MB) { $fs.Write($plainChunk, 0, $plainChunk.Length) }
    } finally { $fs.Dispose() }

    $esc = [char]27
    $sgrLine = "${esc}[38;2;137;180;250mhello${esc}[0m ${esc}[38;2;166;227;161mworld${esc}[0m ${esc}[38;2;243;139;168m0123456789${esc}[0m`r`n"
    $sgrChunk = [System.Text.Encoding]::ASCII.GetBytes($sgrLine * 800)
    $fs = [System.IO.File]::Create($sgrFile)
    try {
        while ($fs.Length -lt 3.1MB) { $fs.Write($sgrChunk, 0, $sgrChunk.Length) }
    } finally { $fs.Dispose() }

    $shortChunk = [System.Text.Encoding]::ASCII.GetBytes("y`r`n" * 16384)
    $fs = [System.IO.File]::Create($shortFile)
    try {
        while ($fs.Length -lt 1MB) { $fs.Write($shortChunk, 0, $shortChunk.Length) }
    } finally { $fs.Dispose() }

    # Compile a tiny native C# console feeder with raw VT stdin + 64 KiB WriteFile + CSI 6n DSR barrier.
    $feederCs = Join-Path $Work "feeder.cs"
    $feederExe = Join-Path $Work "feeder.exe"
    $csCode = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;

class Feeder {
    const int STD_INPUT_HANDLE = -10;
    const int STD_OUTPUT_HANDLE = -11;
    const uint ENABLE_ECHO_INPUT = 0x0004;
    const uint ENABLE_LINE_INPUT = 0x0002;
    const uint ENABLE_PROCESSED_INPUT = 0x0001;
    const uint ENABLE_VIRTUAL_TERMINAL_INPUT = 0x0200;

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToWrite, out uint lpNumberOfBytesWritten, IntPtr lpOverlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToRead, out uint lpNumberOfBytesRead, IntPtr lpOverlapped);

    static int Main(string[] args) {
        if (args.Length < 2) return 2;
        byte[] data = File.ReadAllBytes(args[0]);
        string outPath = args[1];

        IntPtr hIn = GetStdHandle(STD_INPUT_HANDLE);
        IntPtr hOut = GetStdHandle(STD_OUTPUT_HANDLE);
        uint oldMode = 0;
        bool hasMode = GetConsoleMode(hIn, out oldMode);
        if (hasMode) {
            uint raw = (oldMode & ~(ENABLE_ECHO_INPUT | ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT)) | ENABLE_VIRTUAL_TERMINAL_INPUT;
            SetConsoleMode(hIn, raw);
        }

        const int chunkSize = 65536;
        byte[] chunk = new byte[chunkSize];
        var sw = Stopwatch.StartNew();
        int off = 0;
        while (off < data.Length) {
            int n = Math.Min(chunkSize, data.Length - off);
            Buffer.BlockCopy(data, off, chunk, 0, n);
            int sent = 0;
            while (sent < n) {
                uint written = 0;
                byte[] slice = (sent == 0 && n == chunkSize) ? chunk : SubArray(chunk, sent, n - sent);
                if (!WriteFile(hOut, slice, (uint)slice.Length, out written, IntPtr.Zero) || written == 0) break;
                sent += (int)written;
            }
            off += n;
        }
        double writeMs = sw.Elapsed.TotalMilliseconds;

        // DSR sync barrier (CSI 6n -> wait for 'R').
        byte[] dsr = new byte[] { 0x1b, (byte)'[', (byte)'6', (byte)'n' };
        uint dw = 0;
        WriteFile(hOut, dsr, (uint)dsr.Length, out dw, IntPtr.Zero);
        byte[] rbuf = new byte[64];
        int totalRead = 0;
        bool gotR = false;
        while (sw.Elapsed.TotalMilliseconds < 15000 && totalRead < rbuf.Length) {
            uint r = 0;
            if (!ReadFile(hIn, rbuf, 1, out r, IntPtr.Zero) || r == 0) break;
            totalRead++;
            if (rbuf[0] == (byte)'R') { gotR = true; break; }
        }
        double dsrMs = sw.Elapsed.TotalMilliseconds;

        if (hasMode) SetConsoleMode(hIn, oldMode);

        double mib = data.Length / (1024.0 * 1024.0);
        double writeMibS = writeMs > 0 ? mib / (writeMs / 1000.0) : 0;
        double dsrMibS = dsrMs > 0 ? mib / (dsrMs / 1000.0) : 0;
        File.WriteAllText(outPath, string.Format(
            System.Globalization.CultureInfo.InvariantCulture,
            "{0:F3} {1:F2} {2:F2} {3:F2} {4:F2} {5}",
            mib, writeMs, writeMibS, dsrMs, dsrMibS, gotR ? 1 : 0));
        return 0;
    }

    static byte[] SubArray(byte[] src, int offset, int len) {
        byte[] dst = new byte[len];
        Buffer.BlockCopy(src, offset, dst, 0, len);
        return dst;
    }
}
'@
    Set-Content -Encoding ASCII -Path $feederCs -Value $csCode
    Add-Type -Path $feederCs -OutputAssembly $feederExe -OutputType ConsoleApplication

    $configs = @(
        @{ Name = "opengl+openconsole"; Renderer = "opengl"; Backend = "openconsole" },
        @{ Name = "vulkan+openconsole"; Renderer = "vulkan"; Backend = "openconsole" }
    )
    if ($CompareConhost) {
        $configs += @{ Name = "opengl+conhost"; Renderer = "opengl"; Backend = "conhost" }
    }

    $payloads = @(
        @{ Name = "plain_6m"; File = $plainFile },
        @{ Name = "sgr_3.1m"; File = $sgrFile },
        @{ Name = "short_1m"; File = $shortFile }
    )

    Write-Host ("=== zterm Windows Benchmark ({0} runs, median) ===" -f $Runs)
    foreach ($cfg in $configs) {
        $cmdStartup = @()
        $psStartup = @()
        for ($i = 0; $i -lt $Runs; $i++) {
            $cmdStartup += Run-Zterm @("--renderer=$($cfg.Renderer)", "--", "cmd.exe", "/c", "exit") $cfg.Backend
            $psStartup += Run-Zterm @("--renderer=$($cfg.Renderer)", "--", "powershell.exe", "-NoProfile", "-Command", "exit") $cfg.Backend
        }
        Write-Host ("[{0}] startup cmd={1:F1}ms  ps5={2:F1}ms" -f $cfg.Name, (Get-Median $cmdStartup), (Get-Median $psStartup))

        foreach ($pl in $payloads) {
            $wMs = @(); $wRate = @(); $dMs = @(); $dRate = @(); $walls = @(); $gotRs = @()
            for ($i = 0; $i -lt $Runs; $i++) {
                $resFile = Join-Path $Work ("res_{0}_{1}_{2}.txt" -f $cfg.Name, $pl.Name, $i)
                $wall = Run-Zterm @("--renderer=$($cfg.Renderer)", "--", $feederExe, $pl.File, $resFile) $cfg.Backend
                $parts = (Get-Content -Raw $resFile).Trim() -split '\s+'
                $wMs += [double]$parts[1]
                $wRate += [double]$parts[2]
                $dMs += [double]$parts[3]
                $dRate += [double]$parts[4]
                $gotRs += [int]$parts[5]
                $walls += $wall
            }
            $dsrOk = ($gotRs | Where-Object { $_ -eq 1 }).Count
            Write-Host ("  {0,-9} write={1,6:F1}ms ({2,6:F1} MiB/s)  dsr={3,6:F1}ms ({4,6:F1} MiB/s)  wall={5,6:F1}ms  dsr_ok={6}/{7}" -f `
                $pl.Name, (Get-Median $wMs), (Get-Median $wRate), (Get-Median $dMs), (Get-Median $dRate), (Get-Median $walls), $dsrOk, $Runs)
        }
    }
} finally {
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}
