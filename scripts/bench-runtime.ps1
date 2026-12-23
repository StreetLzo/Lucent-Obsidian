# 3-way real runtime benchmark on a throw-away Windows CI VM:
#   1. Lucent 2.1.6 (legacy Tauri / WebView2)
#   2. Lucent Obsidian v3.0.27 (upstream native Rust)
#   3. Lucent Obsidian Fork (StreetLzo optimized build)
#
# Measures real OS counters across Desktop Idle (75s, crossing IDLE_TRIM=60s)
# and Fullscreen Gameplay / Mode Jogo (35s, cursor at bottom edge).
param(
    [string]$SetupDir = "C:/BuildCache/lucent-optimized/dist/bundle/nsis",
    [string]$OutDir = "bench-out"
)
$ErrorActionPreference = "Stop"
if (-not $env:CI) { throw "CI throw-away VM only" }
New-Item -ItemType Directory -Force $OutDir | Out-Null

Add-Type -Namespace Bench -Name Win32 -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
[DllImport("user32.dll")] public static extern int GetSystemMetrics(int idx);
'@

# Build a borderless fullscreen dummy game matching is_game_path() (*\Binaries\Win64\*-Win64-Shipping.exe)
$gameDir = "C:\Temp\BenchGame\Binaries\Win64"
New-Item -ItemType Directory -Force $gameDir | Out-Null
$gameExe = Join-Path $gameDir "BenchGame-Win64-Shipping.exe"
$gameCs = Join-Path $gameDir "BenchGame.cs"
@'
using System;
using System.Drawing;
using System.Windows.Forms;
class BenchGame : Form {
    public BenchGame() {
        Text = "BenchGame";
        FormBorderStyle = FormBorderStyle.None;
        WindowState = FormWindowState.Maximized;
        TopMost = true;
        BackColor = Color.FromArgb(18, 22, 30);
        Bounds = Screen.PrimaryScreen.Bounds;
        ShowInTaskbar = true;
    }
    [STAThread]
    static void Main() {
        Application.EnableVisualStyles();
        Application.Run(new BenchGame());
    }
}
'@ | Set-Content -Path $gameCs -Encoding ascii
$csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
& $csc /target:winexe /out:$gameExe /reference:System.Windows.Forms.dll /reference:System.Drawing.dll $gameCs | Out-Null
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $gameExe)) { throw "Failed to compile dummy game helper" }
Write-Host "Compiled dummy game helper: $gameExe"

$screenW = [Bench.Win32]::GetSystemMetrics(0)
$screenH = [Bench.Win32]::GetSystemMetrics(1)
Write-Host "Runner screen: ${screenW}x${screenH}"

function Get-TreePids([int]$rootPid) {
    $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId)
    $children = @{}
    foreach ($p in $all) {
        $pp = [int]$p.ParentProcessId
        if (-not $children.ContainsKey($pp)) { $children[$pp] = New-Object System.Collections.Generic.List[int] }
        $children[$pp].Add([int]$p.ProcessId)
    }
    $visited = New-Object System.Collections.Generic.HashSet[int]
    $queue = New-Object System.Collections.Generic.Queue[int]
    [void]$visited.Add($rootPid)
    $queue.Enqueue($rootPid)
    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        if ($children.ContainsKey($cur)) {
            foreach ($ch in $children[$cur]) {
                if ($visited.Add($ch)) { $queue.Enqueue($ch) }
            }
        }
    }
    return @($visited)
}

function Sample-Tree([int]$rootPid) {
    $pids = Get-TreePids $rootPid
    $ws = [int64]0
    $priv = [int64]0
    $cpuMs = [double]0
    $handles = 0
    $threads = 0
    $procCount = 0
    $ctx = [int64]0
    $ctxOk = $false

    foreach ($id in $pids) {
        $p = Get-Process -Id $id -ErrorAction SilentlyContinue
        if ($null -eq $p) { continue }
        $procCount++
        $ws += $p.WorkingSet64
        $priv += $p.PrivateMemorySize64
        $cpuMs += $p.TotalProcessorTime.TotalMilliseconds
        $handles += $p.HandleCount
        $threads += $p.Threads.Count
    }

    try {
        $pidFilter = ($pids | ForEach-Object { "IDProcess=$_" }) -join " OR "
        if ($pidFilter) {
            $rows = @(Get-CimInstance Win32_PerfRawData_PerfProc_Thread -Filter $pidFilter -Property ContextSwitchesPersec -ErrorAction Stop)
            foreach ($r in $rows) { $ctx += [int64]$r.ContextSwitchesPersec }
            if ($rows.Count -gt 0) { $ctxOk = $true }
        }
    } catch {
        $ctxOk = $false
    }

    return [ordered]@{
        ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        proc_count = $procCount
        ws_mb = [math]::Round($ws / 1MB, 2)
        private_mb = [math]::Round($priv / 1MB, 2)
        cpu_ms = [math]::Round($cpuMs, 2)
        handles = $handles
        threads = $threads
        ctx_raw = $ctx
        ctx_ok = $ctxOk
    }
}

function Wait-For([int]$seconds, [scriptblock]$test) {
    for ($i = 0; $i -lt $seconds; $i++) {
        if (& $test) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Cleanup-All {
    foreach ($name in @("BenchGame-Win64-Shipping", "lucent-obsidian", "lucent")) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 2
    foreach ($u in @(
        "$env:LOCALAPPDATA\Lucent Obsidian\uninstall.exe",
        "$env:LOCALAPPDATA\Lucent\uninstall.exe"
    )) {
        if (Test-Path $u) {
            Start-Process $u "/S" -Wait -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2
        }
    }
    foreach ($name in @("lucent-obsidian", "lucent")) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    foreach ($d in @("$env:APPDATA\lucent", "$env:APPDATA\lucent-obsidian")) {
        if (Test-Path $d) { Remove-Item -Recurse -Force $d -ErrorAction SilentlyContinue }
    }
    Start-Sleep -Seconds 2
}

function Seed-Settings([string]$dbPath) {
    @"
import json, sqlite3, sys
db = sys.argv[1]
c = sqlite3.connect(db)
c.execute("CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value TEXT, updated_at INTEGER)")
row = c.execute("SELECT value FROM kv WHERE key='settings'").fetchone()
s = json.loads(row[0]) if row else {'schema': 8}
s.update(
    hasCompletedSetup=True,
    theme='obsidian',
    language='en',
    autoHideDock=False,
    hideOnFullscreen=True,
    gameMode=True,
    trayPinned=['explorer'],
    disabledModules=[]
)
c.execute("INSERT OR REPLACE INTO kv(key, value, updated_at) VALUES('settings', ?, 0)", (json.dumps(s),))
c.commit()
c.close()
"@ | Set-Content seed_bench.py -Encoding ascii
    python seed_bench.py $dbPath
    if ($LASTEXITCODE -ne 0) { throw "Failed to seed DB at $dbPath" }
}

function Run-Suite([string]$label, [string]$setupPath, [string]$exePath, [string]$dbPath, [string]$procName) {
    Write-Host "`n============================================================"
    Write-Host "BENCHMARKING: $label"
    Write-Host "============================================================"
    Cleanup-All

    $setupKb = [math]::Round((Get-Item $setupPath).Length / 1KB, 1)
    Start-Process $setupPath "/S" -Wait
    Start-Sleep -Seconds 3
    if (-not (Test-Path $exePath)) { throw "Install failed: $exePath not found" }
    $exeKb = [math]::Round((Get-Item $exePath).Length / 1KB, 1)
    Write-Host "Sizes: exe=${exeKb} KB | installer=${setupKb} KB"

    # Bootstrap once to create SQLite DB, then seed identical settings
    $env:LUCENT_PERF = "1"
    $boot = Start-Process $exePath -PassThru
    $hasDb = Wait-For 60 { Test-Path $dbPath }
    Write-Host "DB created=$hasDb ($dbPath)"
    Start-Sleep -Seconds 10
    Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    Seed-Settings $dbPath

    # Remove previous perf.log so this run is clean
    $perfLog = "$env:APPDATA\lucent-obsidian\perf.log"
    if (Test-Path $perfLog) { Remove-Item -Force $perfLog -ErrorAction SilentlyContinue }

    # Place cursor away from dock before starting
    [Bench.Win32]::SetCursorPos(200, 200) | Out-Null

    $proc = Start-Process $exePath -PassThru
    Start-Sleep -Seconds 10
    $rootPid = $proc.Id
    $pCheck = Get-Process -Id $rootPid -ErrorAction SilentlyContinue
    if ($null -eq $pCheck) {
        $pCheck = Get-Process -Name $procName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $pCheck) { throw "$label exited prematurely" }
        $rootPid = $pCheck.Id
    }

    # Phase 1: Desktop Idle (t=10s -> t=75s, crossing IDLE_TRIM=60s)
    Write-Host "Phase 1: Desktop Idle (sampling 65s, crosses 60s idle trim)..."
    $idleStart = Sample-Tree $rootPid
    $ramSeries = New-Object System.Collections.Generic.List[object]
    $wsInitial = $idleStart.ws_mb
    for ($sec = 5; $sec -le 65; $sec += 5) {
        Start-Sleep -Seconds 5
        $s = Sample-Tree $rootPid
        if ($sec -eq 5) { $wsInitial = $s.ws_mb }
        $ramSeries.Add([ordered]@{ t = 10 + $sec; ws_mb = $s.ws_mb; private_mb = $s.private_mb })
        Write-Host ("  t={0,2}s | procs={1} ws={2}MB priv={3}MB cpu={4}ms thr={5} hnd={6}" -f (10 + $sec), $s.proc_count, $s.ws_mb, $s.private_mb, $s.cpu_ms, $s.threads, $s.handles)
    }
    $idleEnd = Sample-Tree $rootPid
    $idleSec = ($idleEnd.ts - $idleStart.ts) / 1000.0
    $idleCpuPerMin = [math]::Round((($idleEnd.cpu_ms - $idleStart.cpu_ms) / $idleSec) * 60.0, 2)
    $idleCtxPerMin = if ($idleStart.ctx_ok -and $idleEnd.ctx_ok) {
        [math]::Round((($idleEnd.ctx_raw - $idleStart.ctx_raw) / $idleSec) * 60.0, 0)
    } else { -1 }

    # Phase 2: Fullscreen Gameplay / Mode Jogo (cursor at bottom edge simulating aim)
    Write-Host "Phase 2: Fullscreen Gameplay (35s, cursor at bottom edge)..."
    $gameProc = Start-Process $gameExe -PassThru
    Start-Sleep -Seconds 2
    $gameHwnd = $gameProc.MainWindowHandle
    if ($gameHwnd -ne [IntPtr]::Zero) {
        [Bench.Win32]::ShowWindow($gameHwnd, 3) | Out-Null
        [Bench.Win32]::SetForegroundWindow($gameHwnd) | Out-Null
    }
    [Bench.Win32]::SetCursorPos([int]($screenW / 2), [int]($screenH - 18)) | Out-Null
    Start-Sleep -Seconds 5
    $fgNow = [Bench.Win32]::GetForegroundWindow()
    $fgPid = [uint32]0
    [void][Bench.Win32]::GetWindowThreadProcessId($fgNow, [ref]$fgPid)
    Write-Host "  Foreground PID=$fgPid (dummy game PID=$($gameProc.Id))"

    $gameStart = Sample-Tree $rootPid
    Start-Sleep -Seconds 30
    $gameEnd = Sample-Tree $rootPid
    $gameSec = ($gameEnd.ts - $gameStart.ts) / 1000.0
    $gameCpuPerMin = [math]::Round((($gameEnd.cpu_ms - $gameStart.cpu_ms) / $gameSec) * 60.0, 2)
    $gameCtxPerMin = if ($gameStart.ctx_ok -and $gameEnd.ctx_ok) {
        [math]::Round((($gameEnd.ctx_raw - $gameStart.ctx_raw) / $gameSec) * 60.0, 0)
    } else { -1 }

    Write-Host ("  GAME | procs={0} ws={1}MB priv={2}MB cpu/min={3}ms ctx/min={4} thr={5}" -f $gameEnd.proc_count, $gameEnd.ws_mb, $gameEnd.private_mb, $gameCpuPerMin, $gameCtxPerMin, $gameEnd.threads)

    Stop-Process -Id $gameProc.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1

    if (Test-Path $perfLog) {
        Copy-Item $perfLog (Join-Path $OutDir "perf-$label.log") -Force
        Write-Host "Saved perf log: perf-$label.log ($((Get-Content $perfLog).Count) lines)"
    }

    $result = [ordered]@{
        label = $label
        exe_kb = $exeKb
        setup_kb = $setupKb
        proc_count = $idleEnd.proc_count
        idle_ws_initial_mb = $wsInitial
        idle_ws_post_trim_mb = $idleEnd.ws_mb
        idle_private_mb = $idleEnd.private_mb
        idle_threads = $idleEnd.threads
        idle_handles = $idleEnd.handles
        idle_cpu_ms_per_min = $idleCpuPerMin
        idle_ctx_switches_per_min = $idleCtxPerMin
        game_ws_mb = $gameEnd.ws_mb
        game_private_mb = $gameEnd.private_mb
        game_threads = $gameEnd.threads
        game_handles = $gameEnd.handles
        game_cpu_ms_per_min = $gameCpuPerMin
        game_ctx_switches_per_min = $gameCtxPerMin
        game_fg_matched = ($fgPid -eq [uint32]$gameProc.Id)
        ctx_counter_available = ($idleStart.ctx_ok -and $idleEnd.ctx_ok)
        ram_series = $ramSeries
    }

    Cleanup-All
    return $result
}

$dlDir = "bench-dl"
New-Item -ItemType Directory -Force $dlDir | Out-Null
$lucent216Setup = Join-Path $dlDir "Lucent_2.1.6_x64-setup.exe"
$upstreamSetup = Join-Path $dlDir "LucentObsidian_3.0.27_x64-setup.exe"
$forkSetup = (Get-ChildItem $SetupDir -Recurse -Filter "LucentObsidian_*_x64-setup.exe" | Select-Object -First 1).FullName
if (-not $forkSetup) { throw "Fork installer not found in $SetupDir" }

Write-Host "Downloading Lucent 2.1.6..."
Invoke-WebRequest "https://github.com/Ayoub-Yone/Lucent/releases/download/v2.1.6/Lucent_2.1.6_x64-setup.exe" -OutFile $lucent216Setup -UseBasicParsing
Write-Host "Downloading Lucent Obsidian upstream v3.0.27..."
Invoke-WebRequest "https://github.com/Ayoub-Yone/Lucent-Obsidian/releases/download/v3.0.27/LucentObsidian_3.0.27_x64-setup.exe" -OutFile $upstreamSetup -UseBasicParsing

$results = @()
$results += Run-Suite "lucent-2.1.6" $lucent216Setup "$env:LOCALAPPDATA\Lucent\lucent.exe" "$env:APPDATA\lucent\lucent.db" "lucent"
$results += Run-Suite "obsidian-upstream-3.0.27" $upstreamSetup "$env:LOCALAPPDATA\Lucent Obsidian\lucent-obsidian.exe" "$env:APPDATA\lucent-obsidian\lucent.db" "lucent-obsidian"
$results += Run-Suite "obsidian-fork-streetlzo" $forkSetup "$env:LOCALAPPDATA\Lucent Obsidian\lucent-obsidian.exe" "$env:APPDATA\lucent-obsidian\lucent.db" "lucent-obsidian"

$report = [ordered]@{
    runner_os = [Environment]::OSVersion.VersionString
    screen = "${screenW}x${screenH}"
    cpu_cores = [Environment]::ProcessorCount
    timestamp_utc = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ")
    commit = $env:GITHUB_SHA
    suites = $results
}
$jsonOut = Join-Path $OutDir "runtime-bench.json"
[IO.File]::WriteAllText($jsonOut, ($report | ConvertTo-Json -Depth 6))
Write-Host "`nSaved runtime benchmark JSON to $jsonOut"
