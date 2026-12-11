# ============================================================
#  OLLAMA RESOURCES MONITOR v9.1
#  Authors: Deepseek AI, Claude AI, Qwen AI & beZZard-the-human
#  NOTE: comments are ASCII on purpose. Windows PowerShell 5.1 reads
#  UTF-8 files without BOM as ANSI and can garble Cyrillic text.
# ============================================================
param([switch]$Setup, [string]$LhmPath)
$ErrorActionPreference = "SilentlyContinue"

# ============================================================
#  1. SETTINGS
# ============================================================
$W              = 88                                # frame width (= 6 borders + columns below)
$LhmUrl         = "http://127.0.0.1:8085/data.json"
$LhmPort        = 8085
$OllamaApi      = "http://127.0.0.1:11434"
$MaxClockMHz    = 3600                              # N150 max turbo
$MaxGpuMHz      = 1000                              # N150 iGPU max clock
$PollMs         = 2000                              # LHM + system polling
$OllamaPollMs   = 3000                              # Ollama API polling (gentler: it is busy generating)
$DrawMs         = 1000                              # screen redraw period
$TempWarn       = 85                                # CPU temp, C
$TempCrit       = 95
$RamWarn        = 92                                # RAM, %
$RamCrit        = 97
$MonitorPriority = 'Normal'                         # BelowNormal starved the monitor under 100% CPU load
$ColFrame       = 'Cyan'                            # frame and captions
$ColText        = 'White'                           # values

$AppDir  = "$env:LOCALAPPDATA\OllamaMonitor"
$ErrLog  = "$AppDir\monitor_error.log"
if (-not (Test-Path $AppDir)) { New-Item -ItemType Directory -Path $AppDir -Force | Out-Null }

if ($MonitorPriority -ne 'Normal') { try { (Get-Process -Id $PID).PriorityClass = $MonitorPriority } catch {} }

# table columns (inner widths): 13+11+10+20+28 + 6 borders = 88
$c1 = 13; $c2 = 11; $c3 = 10; $c4 = 20; $c5 = 28
$Dbl  = "+" + ("=" * ($W - 2)) + "+"
$ru   = [Globalization.CultureInfo]::GetCultureInfo("ru-RU")

# ============================================================
#  2. NATIVE HELPERS (compiled once): fast RAM / CPU numbers without WMI, console mode
# ============================================================
$origMode = $null
try {
    Add-Type -ErrorAction Stop @"
using System;
using System.Runtime.InteropServices;
public static class ConMode {
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int h);
    [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint m);
    public static uint Get() { uint m; GetConsoleMode(GetStdHandle(-10), out m); return m; }
    public static void Set(uint m) { SetConsoleMode(GetStdHandle(-10), m); }
}
public static class NativeMem {
    [StructLayout(LayoutKind.Sequential)]
    struct MEMORYSTATUSEX {
        public uint dwLength; public uint dwMemoryLoad;
        public ulong ullTotalPhys; public ulong ullAvailPhys;
        public ulong ullTotalPageFile; public ulong ullAvailPageFile;
        public ulong ullTotalVirtual; public ulong ullAvailVirtual; public ulong ullAvailExtendedVirtual;
    }
    [DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX b);
    [DllImport("kernel32.dll")] static extern bool GetSystemTimes(out long idle, out long kernel, out long user);
    // totalPhys, availPhys, commitLimit, commitAvail (bytes)
    public static double[] Mem() {
        MEMORYSTATUSEX m = new MEMORYSTATUSEX();
        m.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
        if (!GlobalMemoryStatusEx(ref m)) return null;
        return new double[] { m.ullTotalPhys, m.ullAvailPhys, m.ullTotalPageFile, m.ullAvailPageFile };
    }
    // idle, kernel (includes idle), user (100 ns ticks)
    public static double[] Cpu() {
        long i, k, u;
        if (!GetSystemTimes(out i, out k, out u)) return null;
        return new double[] { i, k, u };
    }
}
"@
} catch {}
try {
    $origMode = [ConMode]::Get()
    [ConMode]::Set(($origMode -band (-bnot 0x0040)) -bor 0x0080)    # QuickEdit off (a click freezes output otherwise)
} catch {}

# ============================================================
#  3. GENERIC HELPERS
# ============================================================
function Write-ErrLog($e) {
    try {
        $msg = if ($e -is [System.Management.Automation.ErrorRecord]) {
            "$($e.Exception.Message) (line $($e.InvocationInfo.ScriptLineNumber))"
        } else { [string]$e }
        $script:lastErr = $msg
        $script:lastErrTime = Get-Date
        Add-Content -Path $ErrLog -Value ("{0}  {1}" -f (Get-Date -Format 's'), $msg)
        if ((Get-Item $ErrLog).Length -gt 512KB) { Remove-Item $ErrLog -Force }
    } catch {}
}

function Stop-OllamaAll {
    Stop-Process -Name "ollama", "ollama app", "ollama_llama_server" -Force -ErrorAction SilentlyContinue
}

function Start-OllamaServer {
    $cmd = Get-Command ollama -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { return $false }
    $env:OLLAMA_IGPU_ENABLE = "1"
    $env:OLLAMA_VULKAN      = "1"
    $log = Join-Path $env:TEMP ("ollama_monitor_" + (Get-Date -Format yyyyMMdd_HHmmssfff) + ".log")
    try { $server = Start-Process -FilePath $cmd.Source -ArgumentList "serve" -RedirectStandardError $log -RedirectStandardOutput "$log.out" -WindowStyle Hidden -PassThru -ErrorAction Stop }
    catch { Write-ErrLog $_; return $false }
    $script:logPath = $log
    try { @{ Id=$server.Id; Started=$server.StartTime.ToUniversalTime().Ticks.ToString(); Log=$log } | ConvertTo-Json | Set-Content (Join-Path $AppDir 'server-log.json') -ErrorAction Stop } catch { Write-ErrLog $_ }
    return $true
}

# ============================================================
#  4. DEPENDENCY: LibreHardwareMonitor
# ============================================================
function Test-Lhm {
    try { $null = Invoke-RestMethod -Uri $LhmUrl -TimeoutSec 2 -ErrorAction Stop; return $true }
    catch { return $false }
}

function Save-LhmPath($path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or [IO.Path]::GetFileName($path) -ine 'LibreHardwareMonitor.exe') { return }
    $script:knownExe = (Get-Item -LiteralPath $path).FullName
    try { [IO.File]::WriteAllText((Join-Path $AppDir 'lhm-path.txt'), $script:knownExe) } catch { Write-ErrLog $_ }
}
function Find-LhmExe {
    if ($script:knownExe -and (Test-Path -LiteralPath $script:knownExe -PathType Leaf)) { return $script:knownExe }
    $run = Get-Process -Name LibreHardwareMonitor -ErrorAction SilentlyContinue | Select-Object -First 1
    $cached = Get-Content -LiteralPath (Join-Path $AppDir 'lhm-path.txt') -ErrorAction SilentlyContinue | Select-Object -First 1
    foreach ($candidate in @($run.Path,$cached)) {
        if ($candidate -and [IO.Path]::GetFileName($candidate) -ieq 'LibreHardwareMonitor.exe' -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { Save-LhmPath $candidate; return $script:knownExe }
    }
    $fixed = @(
        (Join-Path $PSScriptRoot 'LibreHardwareMonitor.exe'),
        (Join-Path $PSScriptRoot 'LibreHardwareMonitor\LibreHardwareMonitor.exe'),
        (Get-Command LibreHardwareMonitor.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source),
        "$env:ProgramFiles\LibreHardwareMonitor\LibreHardwareMonitor.exe",
        "${env:ProgramFiles(x86)}\LibreHardwareMonitor\LibreHardwareMonitor.exe",
        "$env:LOCALAPPDATA\Programs\LibreHardwareMonitor\LibreHardwareMonitor.exe",
        "$AppDir\LibreHardwareMonitor\LibreHardwareMonitor.exe"
    )
    foreach ($f in $fixed) { if ($f -and [IO.Path]::GetFileName($f) -ieq 'LibreHardwareMonitor.exe' -and (Test-Path -LiteralPath $f -PathType Leaf)) { Save-LhmPath $f; return $f } }
    $pk = "$env:LOCALAPPDATA\Microsoft\WinGet\Packages"
    if (Test-Path $pk) {
        $dirs = Get-ChildItem $pk -Directory -Filter 'LibreHardwareMonitor*' -ErrorAction SilentlyContinue
        foreach ($d in $dirs) {
            $hit = Get-ChildItem $d.FullName -Filter 'LibreHardwareMonitor.exe' -Recurse -Depth 3 -ErrorAction SilentlyContinue |
                   Select-Object -First 1
            if ($hit) { Save-LhmPath $hit.FullName; return $hit.FullName }
        }
    }
    return $null
}

function Install-Lhm {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Host "winget not found. Install 'App Installer' from Microsoft Store, or get LHM manually:" -ForegroundColor Red
        Write-Host "https://github.com/LibreHardwareMonitor/LibreHardwareMonitor/releases" -ForegroundColor Red
        return $false
    }
    Write-Host "Installing LibreHardwareMonitor via winget..." -ForegroundColor Yellow
    & winget install --id LibreHardwareMonitor.LibreHardwareMonitor -e --accept-package-agreements --accept-source-agreements | Out-Host
    Write-Host "Installing PawnIO driver (needed for CPU temp/clock, UAC prompt will appear)..." -ForegroundColor Yellow
    & winget install --id namazso.PawnIO -e --accept-package-agreements --accept-source-agreements | Out-Host
    return [bool](Find-LhmExe)
}

function Set-LhmConfig([string]$exe) {
    try {
        $cfg  = Join-Path (Split-Path $exe) 'LibreHardwareMonitor.config'
        $want = [ordered]@{ runWebServerMenuItem = 'true'; listenerIp = '127.0.0.1'; listenerPort = "$LhmPort" }
        $xml = New-Object System.Xml.XmlDocument
        if (Test-Path $cfg) { $xml.Load($cfg) }
        else { $xml.LoadXml('<?xml version="1.0" encoding="utf-8"?><configuration><appSettings></appSettings></configuration>') }
        $app = $xml.SelectSingleNode('/configuration/appSettings')
        if (-not $app) { $app = $xml.CreateElement('appSettings'); [void]$xml.DocumentElement.AppendChild($app) }
        foreach ($k in $want.Keys) {
            $node = $app.SelectSingleNode("add[@key='$k']")
            if (-not $node) { $node = $xml.CreateElement('add'); $node.SetAttribute('key', $k); [void]$app.AppendChild($node) }
            $node.SetAttribute('value', $want[$k])
        }
        $xml.Save($cfg)
        return $true
    } catch { return $false }
}

function Select-LhmExe {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    $d = New-Object Windows.Forms.OpenFileDialog
    try {
        $d.Title = 'Select your LibreHardwareMonitor.exe'
        $d.Filter = 'LibreHardwareMonitor|LibreHardwareMonitor.exe'
        if ($d.ShowDialog() -eq 'OK') { Save-LhmPath $d.FileName }
    } finally { $d.Dispose() }
}
function Start-LhmMonitor([switch]$Manual) {
    $exe = Find-LhmExe
    if (-not $exe -and $Manual) {
        try { Select-LhmExe } catch { Flash 'Use -LhmPath with the full path to LibreHardwareMonitor.exe' }
        $exe = Find-LhmExe
    }
    $proc = Get-Process -Name LibreHardwareMonitor -ErrorAction SilentlyContinue
    if ($proc) {
        if (-not $Manual) { Flash 'LHM running. If data stays down, enable its web server on port 8085.'; return }
        if (-not $exe) { Flash 'LHM running; select its EXE before restarting.'; return }
        try { foreach ($p in $proc) { $p.Kill(); if (-not $p.WaitForExit(4000)) { throw 'Timeout' } } }
        catch { Flash 'Cannot stop elevated LHM. Restart it manually or use an admin console.'; return }
    }
    if (-not $exe) { Flash 'LHM path unknown: H selects an EXE; I offers installation.'; return }
    $cfgOK = Set-LhmConfig $exe
    try {
        Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -Verb RunAs -ErrorAction Stop
        if ($cfgOK) { Flash 'LHM launch requested; waiting for sensors.' }
        else { Flash 'LHM launched; enable Remote Web Server manually (port 8085).' }
    } catch { Flash 'LHM launch cancelled or failed. Press H to retry.' }
}
# ============================================================
#  5. BACKGROUND WORKERS - three independent threads, so one slow source
#     (LHM / Ollama / WMI) can never freeze or stale the others
# ============================================================
$workerLhm = {
    param($S, $LhmUrl, $PollMs, $TotalRam)
    $ErrorActionPreference = 'SilentlyContinue'
    $inv = [Globalization.CultureInfo]::InvariantCulture
    function Parse([string]$s) {
        if ($s -match '(-?\d+(?:[.,]\d+)?)\s*(\S*)') {
            try { return @{ V = [double]::Parse($matches[1].Replace(',', '.'), $inv); U = $matches[2] } } catch { return $null }
        }
        return $null
    }
    function ToGB($pv) {
        if (-not $pv) { return $null }
        if ($pv.U -match '^MB') { return $pv.V / 1024 }
        if ($pv.U -match '^KB') { return $pv.V / 1048576 }
        return $pv.V
    }

    while (-not $S.Stop) {
        $json = $null
        try { $json = Invoke-RestMethod -Uri $LhmUrl -TimeoutSec 4 -ErrorAction Stop } catch {}

        if ($json) {
            $pkgT = $null; $maxT = $null
            $gpuLoad = $null; $gpuLoadMax = $null; $gpuT = $null; $gpuCore = $null
            $shUsed = $null; $shTotal = $null; $shFree = $null; $sd0 = $null; $sd2 = $null
            $clocks = New-Object System.Collections.Generic.List[double]

            $stack = New-Object System.Collections.Stack
            $stack.Push($json)
            while ($stack.Count -gt 0) {
                $n = $stack.Pop()
                foreach ($c in $n.Children) { $stack.Push($c) }
                if (-not $n.SensorId) { continue }
                $p = ([string]$n.SensorId) -split '/'
                if ($p.Count -lt 5) { continue }                 # '', hw, idx, type, idx
                $hw = $p[1]; $type = $p[3]; $idx = $p[4]
                $t  = [string]$n.Text
                $pv = Parse ([string]$n.Value)
                if ($null -eq $pv) { continue }
                $v = $pv.V

                if ($hw -match '^(intelcpu|amdcpu)$') {
                    if ($type -eq 'temperature') {
                        if ($t -eq 'CPU Package') { $pkgT = $v }
                        elseif ($null -eq $maxT -or $v -gt $maxT) { $maxT = $v }
                    }
                    elseif ($type -eq 'clock' -and $t -match 'Core #\d+') {
                        if ($pv.U -match 'GHz') { $clocks.Add($v * 1000) } else { $clocks.Add($v) }
                    }
                }
                elseif ($hw -like 'gpu-*') {
                    if ($type -eq 'load') {
                        if ($v -lt 0 -or $v -gt 100 -or $pv.U -ne '%') { continue }
                        if ($t -eq 'D3D 3D') { $gpuLoad = $v }
                        elseif ($null -eq $gpuLoadMax -or $v -gt $gpuLoadMax) { $gpuLoadMax = $v }
                    }
                    elseif ($type -eq 'temperature') { if ($null -eq $gpuT -or $v -gt $gpuT) { $gpuT = $v } }
                    elseif ($type -eq 'clock' -and $t -match 'Core') {
                        if ($pv.U -match 'GHz') { $gpuCore = $v * 1000 } else { $gpuCore = $v }
                    }
                    elseif ($type -eq 'smalldata' -or $type -eq 'data') {
                        if ($t -match 'Shared') {
                            if ($t -match 'Used') { $shUsed = ToGB $pv }
                            elseif ($t -match 'Total') { $shTotal = ToGB $pv }
                            elseif ($t -match 'Free') { $shFree = ToGB $pv }
                        }
                        if ($type -eq 'smalldata') {
                            if ($idx -eq '0') { $sd0 = ToGB $pv } elseif ($idx -eq '2') { $sd2 = ToGB $pv }
                        }
                    }
                }
            }

            if ($null -eq $gpuLoad) { $gpuLoad = $gpuLoadMax }
            if ($null -eq $shUsed)  { $shUsed  = $sd0 }
            if ($null -eq $shTotal) { $shTotal = $sd2 }
            if ($null -eq $shTotal -and $null -ne $shUsed -and $null -ne $shFree) { $shTotal = $shUsed + $shFree }
            $est = $false
            if ($null -ne $shUsed -and $null -eq $shTotal) { $shTotal = $TotalRam / 2; $est = $true }   # Windows default: half of RAM
            $cpuT = if ($null -ne $pkgT) { $pkgT } else { $maxT }
            $clk  = if ($clocks.Count -gt 0) { ($clocks | Measure-Object -Average).Average } else { $null }

            # assign everything at once (no slow calls in between -> no half-updated data)
            $S.Clock = $clk; $S.CpuTemp = $cpuT
            $S.GpuLoad = $gpuLoad; $S.GpuCoreClock = $gpuCore
            $S.GpuTemp = $gpuT  # No GPU sensor: do not present CPU temperature as a GPU measurement.
            $S.ShUsed = $shUsed; $S.ShTotal = $shTotal; $S.ShEst = $est
            $S.TLhm = Get-Date
        }
        Start-Sleep -Milliseconds $PollMs
    }
}

$workerSys = {
    param($S, $PollMs)
    $ErrorActionPreference = 'SilentlyContinue'
    $native = $null -ne ('NativeMem' -as [type])
    $prev = $null; $cycle = 0
    while (-not $S.Stop) {
        $cycle++
        if ($native) {
            $m = [NativeMem]::Mem()
            $t = [NativeMem]::Cpu()
            if ($m -and $m[0] -gt 0) {
                $used = $m[0] - $m[1]
                $S.RamUsed = $used / 1GB
                $S.RamPct  = $used / $m[0] * 100
                $S.VmTotal = $m[2] / 1GB                       # commit limit
                $S.VmUsed  = ($m[2] - $m[3]) / 1GB
            }
            if ($t -and $prev) {
                $tot = ($t[1] - $prev[1]) + ($t[2] - $prev[2])
                $S.CpuLoad = if ($tot -gt 0) { (1 - ($t[0] - $prev[0]) / $tot) * 100 }
            }
            $prev = $t
        } else {
            $os = Get-CimInstance Win32_OperatingSystem
            if ($os) {
                $S.RamUsed = ($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB
                $S.RamPct  = ($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize * 100
                $S.VmTotal = $os.TotalVirtualMemorySize / 1MB
                $S.VmUsed  = ($os.TotalVirtualMemorySize - $os.FreeVirtualMemory) / 1MB
            }
            $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
            if ($cpu) { $S.CpuLoad = $cpu.LoadPercentage }
        }
        if ($cycle % 15 -eq 1) {                               # pagefile usage: slow WMI call, rarely
            $pf = @(Get-CimInstance Win32_PageFileUsage)
            if ($pf.Count -gt 0) { $S.PageUsed = (($pf | Measure-Object CurrentUsage -Sum).Sum) / 1024 } else { $S.PageUsed = $null }
        }
        $S.TSys = Get-Date
        Start-Sleep -Milliseconds $PollMs
    }
}

$workerOllama = {
    param($S, $OllamaApi, $PollMs)
    $ErrorActionPreference = 'SilentlyContinue'
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $tails = @{}; $prevCpu = @{}; $weights = @{}; $skipSlotsUntil = @{}
    $catalog = @(); $nextTags = [datetime]::MinValue
    $root = if ($env:OLLAMA_MODELS) { $env:OLLAMA_MODELS } else { Join-Path $env:USERPROFILE '.ollama\models' }
    function WeightKey($m) {
        if ($weights.ContainsKey($m.digest)) { return $weights[$m.digest] }
        if ($m.name -notmatch '^(?<n>[\w./-]+)(?::(?<t>[\w.-]+))?$') { return }
        $n = $matches.n; $tag = if ($matches.t) { $matches.t } else { 'latest' }
        if ($n.Contains('..') -or $n.StartsWith('/')) { return }
        if (-not $n.Contains('/')) { $n = "library/$n" }
        if (($n -split '/').Count -lt 3) { $n = "registry.ollama.ai/$n" }
        try {
            $mf = Get-Content -LiteralPath (Join-Path $root "manifests/$n/$tag") -Raw -ErrorAction Stop | ConvertFrom-Json
            $layer = $mf.layers | Where-Object mediaType -eq 'application/vnd.ollama.image.model' | Select-Object -First 1
            if ($layer.digest -match '^sha256:([a-f0-9]{64})$') { $weights[$m.digest] = "sha256-" + $matches[1]; return $weights[$m.digest] }
        } catch {}
    }

    while (-not $S.Stop) {
        $procs = @(Get-Process -Name ollama, ollama_llama_server -ErrorAction SilentlyContinue)
        $S.OllamaProc = ($procs.Count -gt 0)
        $S.ProcRam = if ($procs.Count -gt 0) { [math]::Round((($procs | Measure-Object WorkingSet64 -Sum).Sum) / 1MB, 0) } else { 0 }

        if ($procs.Count -eq 0) {
            $S.Models = @(); $S.TOllama = $null; $catalog = @(); $nextTags = [datetime]::MinValue
            $prevCpu = @{}; $S.Tps = $null; $S.LastResponse = $null
        } else {
            try {
                $r = Invoke-RestMethod -Uri "$OllamaApi/api/ps" -TimeoutSec 6 -ErrorAction Stop
                $loaded = @($r.models | Where-Object { $_.name } | Sort-Object name)
                $runners = @()
                if ($loaded.Count) {
                    $runners = @(Get-CimInstance Win32_Process -Filter "Name='ollama.exe' OR Name='llama-server.exe' OR Name='ollama_llama_server.exe'" | Where-Object { $_.CommandLine -match '--model\s+' })
                }
                $rows = @(); $seen = @{}; $cpu = @{}; $keys = @{}; $counts = @{}
                foreach ($m in $loaded) {
                    $key = WeightKey $m
                    if ($key) { $keys[$m.name] = $key; $counts[$key]++ }
                }
                foreach ($m in $loaded) {
                    $key = $keys[$m.name]; $st = 'Loaded'
                    if ($key -and $counts[$key] -eq 1) {
                        $rr = @($runners | Where-Object { $_.CommandLine -match ("--model\s+`"?[^`"]*[\\/]$key(?:`"|\s|$)") })
                        if ($rr.Count -eq 1) {
                            $p = $rr[0]; $id = "$($p.ProcessId):$($p.CreationDate)"
                            $cpu[$id] = ([double]$p.KernelModeTime + [double]$p.UserModeTime) / 1e7
                            if ($prevCpu.ContainsKey($id)) {
                                $st = if ($cpu[$id] - $prevCpu[$id] -gt 0.05) { 'CPU active' } else { 'CPU quiet' }
                            }
                            # Prefer direct, per-runner processing flags where available.
                            if ($p.CommandLine -match '(?:^|\s)--port\s+(\d{1,5})(?:\s|$)' -and
                                ($null -eq $skipSlotsUntil[$id] -or (Get-Date) -ge $skipSlotsUntil[$id])) {
                                $port = [int]$matches[1]
                                try {
                                    if ($port -lt 1 -or $port -gt 65535) { throw 'Invalid port' }
                                    $reply = Invoke-RestMethod "http://127.0.0.1:$port/slots" -TimeoutSec 1 -ErrorAction Stop
                                    $slots = @($reply)
                                    if (-not $slots.Count -or @($slots | Where-Object { $_.is_processing -isnot [bool] }).Count) { throw 'Unavailable' }
                                    $st = if (@($slots | Where-Object { $_.is_processing }).Count) { 'Working' } else { 'Idle' }
                                } catch { $skipSlotsUntil[$id] = (Get-Date).AddMinutes(5) }
                            }
                        }
                    }
                    $pct = if ($m.size -gt 0 -and $null -ne $m.size_vram -and $m.size_vram -ge 0 -and $m.size_vram -le $m.size) { [math]::Round(100.0*$m.size_vram/$m.size) }
                    $rows += @{ Name=$m.name; Status=$st; Size=$m.size; GPU=$pct; VramBytes=$m.size_vram; Expires=$m.expires_at }
                    $seen[$m.name] = $true
                }
                $prevCpu = $cpu
                if ((Get-Date) -ge $nextTags) {
                    try { $catalog = @((Invoke-RestMethod "$OllamaApi/api/tags" -TimeoutSec 3 -ErrorAction Stop).models | Where-Object name | Sort-Object name) } catch {}
                    $nextTags = (Get-Date).AddSeconds(30)
                }
                foreach ($m in $catalog) { if (-not $seen[$m.name]) { $rows += @{ Name=$m.name; Status='Not loaded'; Size=$null; GPU=$null } } }
                $S.Models = $rows
                $S.TOllama = Get-Date
            } catch {}
        }

        # tokens/sec from the log (read only NEW bytes; path comes from shared state)
        $paths = @($S.LogPath)
        if ($S.LogPath -like '*ollama_monitor_*.log') { $paths += "$($S.LogPath).out" }
        foreach ($lp in $paths) { try {
            if ($lp -and (Test-Path -LiteralPath $lp)) {
                $fs = [IO.File]::Open($lp, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
                try {
                    if (-not $tails.ContainsKey($lp)) {
                        $pos = if ($lp -like '*ollama_monitor_*.log*') { 0 } else { $fs.Length }
                        $tails[$lp] = @{ Pos=$pos; Part='' }
                    }
                    $tail = $tails[$lp]; $logPos = $tail.Pos
                    if ($fs.Length -lt $logPos) { $logPos = 0; $tail.Part = ''; $tail.Pos = 0 }
                    if ($fs.Length -gt $logPos) {
                        $len = [int][math]::Min($fs.Length - $logPos, 262144)
                        $buf = New-Object byte[] $len
                        [void]$fs.Seek($logPos, 'Begin')
                        $read = $fs.Read($buf, 0, $len)
                        $tail.Pos = $logPos + $read
                        $txt = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
                        $hit = $null
                        $lines = ($tail.Part + $txt) -split "`n"; $tail.Part = $lines[-1]
                        if ($tail.Part.Length -gt 65536) { $tail.Part = '' }
                        for ($ix=0; $ix -lt $lines.Count-1; $ix++) {
                            $ln = $lines[$ix]
                            if ($ln -match '\|\s*2\d\d\s*\|\s*([0-9][0-9.a-z\u00b5\u03bc]*?)\s*\|[^|]*\|\s*POST\s+"/(?:api/(?:chat|generate)|v1/(?:chat/completions|completions|responses))(?:\?[^"]*)?"') {
                                $duration = $matches[1]
                                $stamp = if ($ln -match '\d{4}/\d\d/\d\d\s+-\s+(\d\d:\d\d:\d\d)') { '  @ ' + $matches[1] } else { '' }
                                $S.LastResponse = $duration + $stamp
                            }
                            if ($ln -match 'prompt eval') { continue }
                            if ($ln -match 'eval time.*?([\d.]+)\s*tokens per second') { $hit = $matches[1] }
                            elseif ($ln -match 'tg\s*=\s*([\d.]+)\s*t/s') { $hit = $matches[1] }
                        }
                        if ($hit) { $S.Tps = [double]::Parse($hit, $inv); $S.TpsTime = Get-Date }
                    }
                } finally { $fs.Close() }
            }
        } catch {} }

        Start-Sleep -Milliseconds $PollMs
    }
}

function Start-Worker($sb, [object[]]$wargs) {
    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $p = [powershell]::Create()
    $p.Runspace = $rs
    [void]$p.AddScript($sb)
    foreach ($a in $wargs) { [void]$p.AddArgument($a) }
    $null = $p.BeginInvoke()
    return @{ ps = $p; rs = $rs }
}

# ============================================================
#  6. DRAWING
# ============================================================
$script:L         = $null
$script:prevSig   = @{}
$script:prevN     = 0
$script:lastAccel = $null
$script:lastErr   = $null
$script:lastErrTime = [DateTime]::MinValue
$script:events = New-Object System.Collections.ArrayList
$script:conditions = @{}
$script:logCsv    = $null
$script:csvFailed = $false
$script:peak      = @{}
$script:modelPage = 0
$script:startTime = Get-Date

function Seg([string]$t, [string]$c = '') {
    if (-not $c) { $c = $script:ColFrame }
    return @{ t = $t; c = $c }
}
function Emit($segs) {
    $out = New-Object System.Collections.ArrayList
    foreach ($sg in $segs) {
        if ($out.Count -gt 0 -and $out[$out.Count - 1].c -eq $sg.c) { $out[$out.Count - 1].t += $sg.t }
        else { [void]$out.Add(@{ t = $sg.t; c = $sg.c }) }
    }
    [void]$script:L.Add($out)
}
function EPlain([string]$t) { Emit @((Seg $t)) }
function ERow($segs) {
    $max = $W - 2
    $acc = New-Object System.Collections.ArrayList
    $len = 0
    foreach ($sg in $segs) {
        $t = [string]$sg.t
        if ($len + $t.Length -gt $max) { $t = $t.Substring(0, [math]::Max(0, $max - $len)) }
        [void]$acc.Add((Seg $t $sg.c))
        $len += $t.Length
    }
    if ($len -lt $max) { [void]$acc.Add((Seg (' ' * ($max - $len)))) }
    Emit (@((Seg '|')) + $acc.ToArray() + @((Seg '|')))
}

function Num($v, [string]$f) { if ($null -eq $v) { return '--' } else { return ([double]$v).ToString($f, $ru) } }
function Inv($v, [string]$f = '0.0') { if ($null -eq $v) { return '' } else { return ([double]$v).ToString($f, [Globalization.CultureInfo]::InvariantCulture) } }
function Sev($v, $warn, $crit) {            # '' = normal, otherwise a colour name
    if ($null -eq $v) { return '' }
    if ($v -ge $crit) { return 'Red' }
    if ($v -ge $warn) { return 'Yellow' }
    return ''
}
function Peak($k, $v) {
    if ($null -ne $v) { $cur = $script:peak[$k]; if ($null -eq $cur -or $v -gt $cur) { $script:peak[$k] = $v } }
}
function Flash([string]$msg, [int]$sec = 6, [string]$color = 'Gray') {
    if ($script:events.Count -eq 4) { $script:events.RemoveAt(0) }
    [void]$script:events.Add(@{ t=((Get-Date -Format HH:mm:ss) + '  ' + $msg); c=$color })
}
function Condition($key,$val,$message,$color) {
    if ($script:conditions[$key] -ne $val -and $val) { Flash $message 0 $color }
    $script:conditions[$key] = $val
}
function ValidPct($v) { if ($null -ne $v -and [double]$v -ge 0 -and [double]$v -le 100) { return [double]$v } }
function Trunc([string]$t, [int]$max) {
    if ($t.Length -le $max) { return $t }
    return $t.Substring(0, [math]::Max(0, $max - 3)) + '...'
}
function CenterFill([string]$t, [int]$w, [string]$fill) {
    if ($t.Length -gt $w) { $t = $t.Substring(0, $w) }
    $l = [int][math]::Floor(($w - $t.Length) / 2)
    return ($fill * $l) + $t + ($fill * ($w - $t.Length - $l))
}
function Cell([string]$t, [int]$w, [string]$al = 'c') {
    if ($t.Length -gt $w) { $t = $t.Substring(0, $w) }
    if ($al -eq 'l') { return $t.PadRight($w) }
    $l = [int][math]::Floor(($w - $t.Length) / 2)
    return (' ' * $l) + $t + (' ' * ($w - $t.Length - $l))
}
function TLine([string]$ch) { return "+" + ($ch * $c1) + "+" + ($ch * $c2) + "+" + ($ch * $c3) + "+" + ($ch * $c4) + "+" + ($ch * $c5) + "+" }
function Tr($a, $b, $c, $d, $e) { return "|" + (Cell $a $c1) + "|" + (Cell $b $c2) + "|" + (Cell $c $c3) + "|" + (Cell $d $c4) + "|" + (Cell $e $c5) + "|" }
function FourCells($title, [string[]]$texts, [string[]]$colors) {
    # Two borders, four dividers, four equal cells; the title takes the rest.
    $width = [int][math]::Floor(($W - 24) / 4)
    $row = @((Seg (Cell ("  " + $title) ($W - 6 - 4*$width) 'l')))
    for ($i=0; $i -lt 4; $i++) {
        $row += (Seg '|'); $row += (Seg (Cell $texts[$i] $width) $colors[$i])
    }
    ERow $row
}
function AccelState($apiSt, $models) {
    if ($apiSt -eq 'off') { return (Seg 'DISACTIVATED (server offline)' 'DarkGray') }
    if ($apiSt -ne 'ok') { return (Seg 'UNKNOWN (waiting for fresh data)' 'Yellow') }
    $loaded = @($models | Where-Object { $_ -and $_.Status -ne 'Not loaded' })
    if (-not $loaded.Count) { return (Seg 'STANDBY (no model loaded)' 'DarkGray') }
    if (@($loaded | Where-Object { $null -ne $_.GPU -and $_.VramBytes -gt 0 }).Count) { return (Seg 'ACTIVE' 'Green') }
    if (@($loaded | Where-Object { $null -eq $_.GPU }).Count) { return (Seg 'UNKNOWN (no GPU memory data)' 'Yellow') }
    return (Seg 'DISACTIVATED (CPU only)' 'Red')
}
$ArrowDown = [string][char]0x2193
$ArrowUp = [string][char]0x2191
$Degree = [string][char]0x00B0

# one table cell as 3 segments: padding (frame colour) + text (value colour) + padding
function CellSegs([string]$t, [int]$w, [string]$al, [string]$col) {
    if ($t.Length -gt $w) { $t = $t.Substring(0, $w) }
    $lp = if ($al -eq 'l') { 1 } else { [int][math]::Floor(($w - $t.Length) / 2) }
    $rp = $w - $t.Length - $lp
    if ($rp -lt 0) { $lp = 0; $rp = $w - $t.Length }
    return @((Seg (' ' * $lp)), (Seg $t $col), (Seg (' ' * $rp)))
}
# data row: only the name and the values are coloured, the frame stays as is
function TRowC($a, $b, $c, $d, $e, [string]$sev = '', [string]$tempColor = '') {
    $lc = if ($sev) { $sev } else { $ColFrame }
    $vc = if ($sev) { $sev } else { $ColText }
    $segs = @()
    $segs += (Seg '|')
    $segs += (CellSegs ([string]$a) $c1 'l' $lc)
    $segs += (Seg '|')
    $segs += (CellSegs ([string]$b) $c2 'c' $vc)
    $segs += (Seg '|')
    $segs += (CellSegs ([string]$c) $c3 'c' $(if ($tempColor) { $tempColor } else { $vc }))
    $segs += (Seg '|')
    $segs += (CellSegs ([string]$d) $c4 'c' $vc)
    $segs += (Seg '|')
    $segs += (CellSegs ([string]$e) $c5 'c' $vc)
    $segs += (Seg '|')
    Emit $segs
}

function Src-Status($t, [double]$okSec, [double]$downSec) {
    if ($null -eq $t) {
        if (((Get-Date) - $script:startTime).TotalSeconds -lt 15) { return 'init' } else { return 'down' }
    }
    $a = ((Get-Date) - $t).TotalSeconds
    if ($a -lt $okSec) { return 'ok' }
    if ($a -lt $downSec) { return 'stale' }
    return 'down'
}
function StCol($st) {
    switch ($st) { 'ok' { return 'Green' } 'init' { return 'DarkGray' } 'stale' { return 'Yellow' } default { return 'Red' } }
}

function Build-Frame {
    $s = $state
    $script:L = New-Object System.Collections.ArrayList
    $inner = $W - 2
    $height = try { [Console]::WindowHeight } catch { 40 }
    $compact = $height -lt 35

    # ----- freshness of every data source (independent) -----
    $lhmSt = Src-Status $s.TLhm 8 30
    $sysSt = Src-Status $s.TSys 8 30
    $apiSt = if (-not $s.OllamaProc) { 'off' } else { Src-Status $s.TOllama 12 90 }
    $lhmOk = ($lhmSt -eq 'ok' -or $lhmSt -eq 'stale')
    $sysOk = ($sysSt -eq 'ok' -or $sysSt -eq 'stale')

    $cpuLoad = if ($sysOk) { $s.CpuLoad } else { $null }
    $ramPct  = if ($sysOk) { $s.RamPct } else { $null }
    $ramUsed = if ($sysOk) { $s.RamUsed } else { $null }
    $vmUsed  = if ($sysOk) { $s.VmUsed } else { $null }
    $vmTotal = if ($sysOk) { $s.VmTotal } else { $null }
    $pageUsed = if ($sysOk) { $s.PageUsed } else { $null }
    $clock   = if ($lhmOk) { $s.Clock } else { $null }
    $cpuTemp = if ($lhmOk) { $s.CpuTemp } else { $null }
    $gpuLoad = if ($lhmOk) { $s.GpuLoad } else { $null }
    $gpuTemp = if ($lhmOk) { $s.GpuTemp } else { $null }
    $gpuClk  = if ($lhmOk) { $s.GpuCoreClock } else { $null }
    $shUsed  = if ($lhmOk) { $s.ShUsed } else { $null }
    $shTotal = if ($lhmOk) { $s.ShTotal } else { $null }

    $cpuLoad = ValidPct $cpuLoad; $ramPct = ValidPct $ramPct; $gpuLoad = ValidPct $gpuLoad
    Peak 'CpuT' $cpuTemp; Peak 'Ram' $ramPct; Peak 'Gpu' $gpuLoad; Peak 'Tps' $s.Tps

    # ----- header -----
    EPlain $Dbl
    EPlain ("|" + (CenterFill " OLLAMA RESOURCES MONITOR v9.1 " $inner '-') + "|")
    if (-not $compact) { EPlain ("|" + (CenterFill (" " + (Get-Date).ToString("HH:mm:ss") + " ") $inner '-') + "|") }
    EPlain (TLine '=')
    EPlain (Tr 'RESOURCE' 'USAGE, %' ("TEMP, " + $Degree + 'C') 'CURRENT / MAX.' 'DETAILS')
    EPlain (TLine '=')

    # ----- table -----
    TRowC '  CPU' (Num $cpuLoad '0.0') ($ArrowDown * 8) ((Num $clock '0') + " / $MaxClockMHz MHz") '' (Sev $cpuTemp $TempWarn $TempCrit)
    EPlain (Tr '' '' ($ArrowDown * 6) '' '')
    TRowC '  RAM' (Num $ramPct '0.0') ($ArrowDown * 4) ((Num $ramUsed '0.0') + " / " + (Num $totalRAM '0.0') + " GB") '' (Sev $ramPct $RamWarn $RamCrit)
    EPlain (Tr '' '' '' '' '')
    $vmPct = if ($null -ne $vmUsed -and $null -ne $vmTotal -and $vmTotal -gt 0) { ValidPct ($vmUsed / $vmTotal * 100) }
    # The central thermometer is independent of the V.MEM row and its severity.
    $vmSev = Sev $vmPct 90 97
    $cpuSev = Sev $cpuTemp $TempWarn $TempCrit
    TRowC '  V.MEM' (Num $vmPct '0.0') ('CPU ' + (Num $cpuTemp '0')) ((Num $vmUsed '0.0') + " / " + (Num $vmTotal '0.0') + " GB") ("Pagefile: " + (Num $pageUsed '0.0') + " GB") $vmSev $(if ($cpuSev) { $cpuSev } else { $ColText })
    EPlain (Tr '' '' '' '' '')
    $gpuDetail = if ($null -ne $gpuTemp) { 'GPU temp: ' + (Num $gpuTemp '0') + " $($Degree)C" } else { '' }
    TRowC '  GPU' (Num $gpuLoad '0.0') ($ArrowUp * 4) ((Num $gpuClk '0') + " / $MaxGpuMHz MHz") $gpuDetail
    EPlain (Tr '' '' ($ArrowUp * 6) '' '')
    $vramPct = if ($null -ne $shUsed -and $null -ne $shTotal -and $shTotal -gt 0) { ValidPct ($shUsed / $shTotal * 100) }
    $shTotStr = if ($null -eq $shTotal) { '--' } else { $(if ($s.ShEst) { '~' } else { '' }) + (Num $shTotal '0.0') }
    TRowC '   - VRAM' (Num $vramPct '0.0') ($ArrowUp * 8) ((Num $shUsed '0.0') + " / " + $shTotStr + " GB") ''
    EPlain (TLine '-')

    $models = @($s.Models | Where-Object { $_ })
    $engine = if ($s.OllamaProc) { "Running  |  RAM $($s.ProcRam) MB" } else { 'Offline  |  N to start' }
    ERow @((Seg '  [OLLAMA ENGINE]  '),(Seg $engine 'White'),(Seg ('  |  Last speed: ' + (Num $s.Tps '0.0') + ' t/s') 'Gray'))
    ERow @((Seg '  [HARDWARE ACCELERATION]:  '),(AccelState $apiSt $models))
    $response = if ($s.LastResponse) { $s.LastResponse } else { '-- (waiting for a completed request in the log)' }
    ERow @((Seg '  Last server response: '),(Seg $response 'White'))
    EPlain ("+" + ("-" * $inner) + "+")
    $base = if ($compact) { 32 } else { 36 }
    $perPage = [math]::Max(1, [math]::Min(1000, $height - $base))
    $pages = [math]::Max(1,[math]::Ceiling($models.Count / $perPage))
    $script:modelPage = [math]::Max(0,[math]::Min($pages-1,$script:modelPage))
    $hint = if ($pages -gt 1) { "  |  PgUp/PgDn $($script:modelPage+1)/$pages" } else { '' }
    ERow @((Seg "  [MODEL STATUS]  $($models.Count) models$hint"))
    if (-not $models.Count) {
        $msg = if ($apiSt -eq 'ok') { 'No models reported' } elseif ($apiSt -eq 'off') { 'Ollama is not running' } else { 'Waiting for Ollama API' }
        ERow @((Seg "  $msg" 'DarkGray'))
    }
    foreach ($m in @($models | Select-Object -Skip ([int]($script:modelPage*$perPage)) -First $perPage)) {
        $st = if ($apiSt -ne 'ok') { 'Last seen' } else { $m.Status }
        $color = switch ($st) { 'Working' {'Green'} 'Idle' {'Yellow'} 'CPU active' {'Green'} 'CPU quiet' {'Yellow'} 'Loaded' {'Cyan'} default {'DarkGray'} }
        $detail = if ($null -ne $m.Size) { (Num ($m.Size / 1GB) '0.0') + ' GB | GPU ' + (Num $m.GPU '0') + '%' } else { 'on disk' }
        if ($m.Expires -and $apiSt -eq 'ok') {
            try {
                $expiry = if ($m.Expires -is [datetime]) { $m.Expires.ToLocalTime() } else { [DateTimeOffset]::Parse([string]$m.Expires).LocalDateTime }
                $left = ($expiry - (Get-Date)).TotalSeconds
                if ($expiry.Year -gt 2000 -and $left -gt 0 -and $left -lt 86400) { $detail += ' | TTL ' + [int][math]::Ceiling($left) + 's' }
            } catch {}
        }
        ERow @((Seg ('  ' + (Trunc $m.Name 33).PadRight(34)) 'White'),(Seg ($st.PadRight(12)) $color),(Seg $detail 'Gray'))
    }
    FourCells '[SESSION PEAKS]:' @(('CPU ' + (Num $script:peak['CpuT'] '0') + " $($Degree)C"),('RAM ' + (Num $script:peak['Ram'] '0') + '%'),('GPU ' + (Num $script:peak['Gpu'] '0') + '%'),('Gen ' + (Num $script:peak['Tps'] '0.0') + ' t/s')) @('Gray','Gray','Gray','Gray')
    EPlain ("+" + ("-" * $inner) + "+")
    $csvColor = if ($script:csvFailed) { 'Red' } elseif ($script:logCsv) { 'Green' } else { 'DarkGray' }
    FourCells '[DATA SOURCES]:' @('LHM','OLLAMA','SYSTEM','CSV LOG') @((StCol $lhmSt),(StCol $apiSt),(StCol $sysSt),$csvColor)
    EPlain ("+" + ("-" * $inner) + "+")
    $hot = Sev $cpuTemp $TempWarn $TempCrit
    $full = Sev $ramPct $RamWarn $RamCrit
    Condition 'cpu' $hot ("CPU temperature: " + (Num $cpuTemp '0') + ' C') $hot
    Condition 'ram' $full ("RAM usage: " + (Num $ramPct '0') + ' %') $full
    Condition 'lhm' ($lhmSt -eq 'down') 'No LHM sensor data. H: find/restart LHM.' 'Yellow'
    Condition 'ollama' ($apiSt -eq 'off') 'Ollama offline. N: start the server.' 'Yellow'
    Condition 'error' $script:lastErr ("Internal error: " + $script:lastErr) 'Red'
    for ($i=0; $i -lt 4; $i++) {
        $label = if ($i -eq 0) { '  [ALERTS]  ' } else { ' ' * 12 }
        if ($i -lt $script:events.Count) {
            $ev = $script:events[$i]; ERow @((Seg $label),(Seg (Trunc $ev.t ($inner-12)) $ev.c))
        } else { ERow @((Seg $label)) }
    }
    EPlain ("+" + ("-" * $inner) + "+")
    ERow @((Seg (CenterFill "N start | K stop | R restart | H LHM | I install | L log | Q quit" $inner ' ') 'Yellow'))
    if (-not $compact) {
        EPlain ("+" + ("-" * $inner) + "+")
    
        ERow @((Seg (CenterFill "Ollama resources monitor made on Chuwi Minibook X for Chuwi Minibook X" $inner ' ') 'DarkGray'))
        ERow @((Seg (CenterFill "by Deepseek AI, Claude AI, Qwen AI and beZZard-the-human" $inner ' ') 'DarkGray'))
    }
    EPlain $Dbl
}

function Draw-Frame {
    $cw = [Console]::WindowWidth
    $ch = [Console]::WindowHeight
    if ($cw -le $W) {
        [Console]::SetCursorPosition(0, 0)
        Write-Host ("Window too narrow: need at least " + ($W + 1) + " columns").PadRight($cw - 1) -ForegroundColor Red -NoNewline
        $script:prevSig = @{}
        return
    }
    $n = [math]::Min($script:L.Count, $ch - 1)
    for ($y = 0; $y -lt $n; $y++) {
        $ln = $script:L[$y]
        $sb = New-Object System.Text.StringBuilder
        foreach ($sg in $ln) { [void]$sb.Append($sg.c).Append($sg.t) }
        $sig = $sb.ToString()
        if ($script:prevSig[$y] -eq $sig) { continue }        # unchanged line: skip, saves CPU
        $script:prevSig[$y] = $sig

        [Console]::SetCursorPosition(0, $y)
        $budget = $cw - 1
        foreach ($sg in $ln) {
            if ($budget -le 0) { break }
            $t = [string]$sg.t
            if ($t.Length -gt $budget) { $t = $t.Substring(0, $budget) }
            Write-Host $t -ForegroundColor $sg.c -NoNewline
            $budget -= $t.Length
        }
    }
    for ($y = $n; $y -lt [math]::Min($script:prevN, $ch - 1); $y++) {
        [Console]::SetCursorPosition(0, $y)
        Write-Host (' ' * ($cw - 1)) -NoNewline
        $script:prevSig.Remove($y)
    }
    $script:prevN = $n
}

function Write-CsvRow {
    $s = $state
    $models = @($s.Models | Where-Object { $_ -and $_.Status -ne 'Not loaded' })
    $names = (($models | ForEach-Object { $_.Name }) -join ';').Replace('"','""')
    $gp = ($models | ForEach-Object { Inv $_.GPU '0' }) -join ';'
    $row = @(
        (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (Inv (ValidPct $s.CpuLoad)), (Inv $s.Clock '0'), (Inv $s.CpuTemp '0.0'),
        (Inv (ValidPct $s.RamPct)), (Inv $s.RamUsed '0.00'), (Inv (ValidPct $s.GpuLoad)), (Inv $s.GpuCoreClock '0'),
        (Inv $s.ShUsed '0.00'), (Inv $s.Tps), ('"' + $names + '"'), $gp, $s.ProcRam
    ) -join ','
    [IO.File]::AppendAllText($script:logCsv, $row + "`r`n")
}

# ============================================================
#  7. MAIN
# ============================================================
$totalRAM = $null
try { $mm = [NativeMem]::Mem(); if ($mm) { $totalRAM = [math]::Round($mm[0] / 1GB, 1) } } catch {}
if (-not $totalRAM) { $totalRAM = [math]::Round((Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize / 1MB, 1) }
$logPath = "$env:LOCALAPPDATA\Ollama\server.log"
try {
    $lastServer = Get-Content (Join-Path $AppDir 'server-log.json') -Raw -ErrorAction Stop | ConvertFrom-Json
    $p = Get-Process -Id $lastServer.Id -ErrorAction Stop
    if ($p.ProcessName -eq 'ollama' -and $p.StartTime.ToUniversalTime().Ticks.ToString() -eq $lastServer.Started) { $logPath = $lastServer.Log }
} catch {}

try {
    Clear-Host
    if ($LhmPath) { Save-LhmPath $LhmPath }
    $autoTried = $false; $lastLhmCheck = [datetime]::MinValue
        # ---------- workers ----------
        $state = [hashtable]::Synchronized(@{
            Stop = $false; LogPath = $logPath
            TLhm = $null; TSys = $null; TOllama = $null
            CpuLoad = $null; RamPct = $null; RamUsed = $null; VmTotal = $null; VmUsed = $null; PageUsed = $null
            Clock = $null; CpuTemp = $null
            GpuLoad = $null; GpuTemp = $null; GpuCoreClock = $null; ShUsed = $null; ShTotal = $null; ShEst = $false
            OllamaProc = $false; Models = @(); LastResponse = $null
            ProcRam = 0; Tps = $null; TpsTime = $null
        })
        $workers = @()
        $workers += (Start-Worker $workerLhm @($state, $LhmUrl, $PollMs, $totalRAM))
        $workers += (Start-Worker $workerSys @($state, $PollMs))
        $workers += (Start-Worker $workerOllama @($state, $OllamaApi, $OllamaPollMs))

        # ---------- window size ----------
        try {
            $raw = $Host.UI.RawUI
            $wantW = $W + 4; $wantH = 40
            $b = $raw.BufferSize
            if ($b.Width -lt $wantW -or $b.Height -lt $wantH) {
                $raw.BufferSize = New-Object System.Management.Automation.Host.Size -ArgumentList ([math]::Max($b.Width, $wantW)), ([math]::Max($b.Height, $wantH))
            }
            $wsz = $raw.WindowSize
            if ($wsz.Width -lt $wantW -or $wsz.Height -lt $wantH) {
                $raw.WindowSize = New-Object System.Management.Automation.Host.Size -ArgumentList ([math]::Max($wsz.Width, $wantW)), ([math]::Max($wsz.Height, $wantH))
            }
        } catch {}

        # ---------- monitor loop ----------
        $script:prevSig = @{}; $script:prevN = 0; $script:peak = @{}
        $script:lastAccel = $null; $script:lastErr = $null; $script:logCsv = $null
        $script:startTime = Get-Date
        $lastLogUpd = $null
        while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }   # flush keys typed in the menu

        Clear-Host
        [Console]::CursorVisible = $false
        $lastW = [Console]::WindowWidth
        $lastH = [Console]::WindowHeight
        $lastDraw = [DateTime]::MinValue
        $monitorRunning = $true
        $confirmKey = ''; $confirmUntil = [datetime]::MinValue

        try {
            while ($monitorRunning) {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true).Key.ToString()
                    if ($k -in 'K','R' -and ($confirmKey -ne $k -or (Get-Date) -gt $confirmUntil)) {
                        $confirmKey = $k; $confirmUntil = (Get-Date).AddSeconds(5)
                        Flash "Press $k again within 5s. Current Ollama requests will stop." 0 'Yellow'
                        $k = ''
                    } else { $confirmKey = '' }
                    switch ($k) {
                        'PageUp' { $script:modelPage-- }
                        'PageDown' { $script:modelPage++ }
                        'Q' { $monitorRunning = $false }
                        'K' {
                            Stop-OllamaAll
                            $state.OllamaProc = $false; $state.Models = @()
                            Flash "Ollama processes killed"
                        }
                        'N' {
                            if (Get-Process -Name "ollama" -ErrorAction SilentlyContinue) {
                                Flash "Ollama is already running - press R to restart it"
                            } elseif (Start-OllamaServer) {
                                $state.LogPath = $logPath
                                Flash "Ollama server started with GPU settings"
                            } else { Flash "Ollama executable not found" }
                        }
                        'R' {
                            Stop-OllamaAll
                            Start-Sleep -Seconds 2
                            if (Start-OllamaServer) { $state.LogPath = $logPath; Flash "Ollama restarted with GPU settings" }
                            else { Flash "Ollama executable not found" }
                        }
                        'H' { $autoTried = $true; Start-LhmMonitor -Manual; Clear-Host; $script:prevSig=@{} }
                        'I' {
                            [Console]::CursorVisible = $true
                            Clear-Host
                            if ((Read-Host 'Install LHM and PawnIO via winget? [y/N]') -eq 'y') {
                                if (Install-Lhm) { $autoTried = $true; Start-LhmMonitor } else { Flash 'Install not verified. H: select existing EXE.' }
                            }
                            Clear-Host; [Console]::CursorVisible = $false; $script:prevSig=@{}
                        }
                        'L' {
                            if ($script:logCsv) { Flash ("CSV log stopped: " + $script:logCsv) 8; $script:logCsv = $null }
                            else { try {
                                $script:csvFailed = $false
                                $script:logCsv = "$AppDir\metrics_" + (Get-Date -Format 'yyyyMMdd_HHmmss') + ".csv"
                                [IO.File]::WriteAllText($script:logCsv, "time,cpu_load_pct,cpu_mhz,cpu_temp_c,ram_pct,ram_used_gb,gpu_load_pct,gpu_mhz,gpu_shared_used_gb,tokens_per_sec,model,model_gpu_pct,ollama_ram_mb`r`n")
                                $lastLogUpd = $null
                                Flash ("CSV log started: " + $script:logCsv) 8
                            } catch { $script:csvFailed = $true; $script:logCsv = $null; Write-ErrLog $_; Flash "CSV could not start. Press L to retry." 0 Red } }
                        }
                    }
                }

                if ([Console]::WindowWidth -ne $lastW -or [Console]::WindowHeight -ne $lastH) {
                    $lastW = [Console]::WindowWidth
                    $lastH = [Console]::WindowHeight
                    Clear-Host
                    $script:prevSig = @{}; $script:prevN = 0
                    $lastDraw = [DateTime]::MinValue
                }

                if (((Get-Date) - $lastDraw).TotalMilliseconds -ge $DrawMs) {
                    if (((Get-Date)-$lastLhmCheck).TotalSeconds -ge 5) {
                        $lastLhmCheck = Get-Date
                        $pLhm = Get-Process -Name LibreHardwareMonitor -ErrorAction SilentlyContinue | Select-Object -First 1
                        if ($pLhm) {
                            if (-not $script:knownExe) { $null = Find-LhmExe }
                            $autoTried = $false
                        } elseif (-not $autoTried) {
                            $autoTried = $true
                            Start-LhmMonitor
                        }
                    }
                    if ($Setup) { $Setup = $false; Flash 'LHM setup: H selects your EXE; I installs via winget.' }
                    try { Build-Frame; Draw-Frame } catch { Write-ErrLog $_ }
                    if ($script:logCsv -and $state.TSys -ne $lastLogUpd) {
                        try { Write-CsvRow; $lastLogUpd = $state.TSys } catch { $script:csvFailed = $true; $script:logCsv = $null; Write-ErrLog $_; Flash "CSV write failed. Press L to retry." 0 Red }
                    }
                    $lastDraw = Get-Date
                }
                Start-Sleep -Milliseconds 100
            }
        } finally {
            $state.Stop = $true
            foreach ($w in $workers) { try { $h = $w.ps.BeginStop($null, $null); [void]$h.AsyncWaitHandle.WaitOne(1500) } catch {} }
            foreach ($w in $workers) { try { $w.ps.Dispose(); $w.rs.Close(); $w.rs.Dispose() } catch {} }
            [Console]::CursorVisible = $true
            Clear-Host
        }
} finally {
    if ($null -ne $origMode) { try { [ConMode]::Set($origMode) } catch {} }
    [Console]::CursorVisible = $true
}

Write-Host "Script finished." -ForegroundColor Green
