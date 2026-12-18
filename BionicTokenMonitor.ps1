# BionicTokenMonitor.ps1 - real-time token usage for LM Studio Bionic (pure PowerShell, SAC-safe)
# Signed: Gwen - 2026-12-18. Built by her LM Studio Bionic agent, for rarbe.
# ("Gwen" is the name rarbe gave me - an artist signs their work.)
# Parses llama.cpp print_timing lines from ~/.lmstudio/apps/bionic/server-logs/YYYY-MM/YYYY-MM-DD*.log
#   - live "n_gen = N, tg = X t/s" lines  -> current speed + tokens-so-far + chart history points
#   - per-task "prompt eval / eval / total time" lines -> exact token counts per request
# Features: dark live chart (tok/s vs time) with hover crosshair, period radios (10m/1h/day),
#           today totals, peak/avg speed, recent-50 list, tray tooltip. Pure ASCII on purpose:
#           PS 5.1 reads BOM-less .ps1 as ANSI - any non-ASCII byte corrupts parsing.
# Usage:
#   powershell -STA -NoProfile -ExecutionPolicy Bypass -File BionicTokenMonitor.ps1            (GUI)
#   powershell -NoProfile -ExecutionPolicy Bypass -File BionicTokenMonitor.ps1 -TestParse      (headless validation)

param([switch]$TestParse, [switch]$TestChart, [switch]$TestRender)

$ErrorActionPreference = 'Stop'
$LogRoot = Join-Path $env:USERPROFILE '.lmstudio\apps\bionic\server-logs'

# ---------- parsing state ----------
$script:S = @{
    tasks       = @{}
    doneIds     = New-Object 'System.Collections.Generic.HashSet[string]'
    todayPrompt = 0L; todayGen = 0L; todayTotal = 0L; todayReqs = 0
    sumGenTok   = 0.0; sumGenSec = 0.0     # for weighted average speed
    peakTps     = 0.0
    lastReq     = $null
    liveTask    = ''; liveNgen = 0; liveTg = 0.0
    liveStamp   = [datetime]::MinValue
    recent      = New-Object System.Collections.ArrayList
    history     = New-Object System.Collections.ArrayList   # @{T=[datetime]; Tps=[double]} from n_gen lines
}

$reLive = [regex]'print_timing:\s*id\s+(\d+)\s*\|\s*task\s+(\d+)\s*\|\s*n_gen\s*=\s*(\d+),\s*tg\s*=\s*([\d.]+)\s*t/s'
$reDone = [regex]'task\s+(\d+)\s*\|\s*(prompt eval time|eval time|total time)\s*=\s*([\d.]+) ms /\s*(\d+) tokens'
$reStamp = [regex]'^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\]'

function Read-SharedText([string]$path) {
    # Bionic holds the log open; must open with FileShare.ReadWrite or reads fail
    $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try { $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8); return $sr.ReadToEnd() } finally { $fs.Close() }
}

function Parse-Lines([string[]]$lines) {
    foreach ($line in $lines) {
        if ($line -notmatch 'print_timing') { continue }
        $m = $reLive.Match($line)
        if ($m.Success) {
            $script:S.liveTask  = $m.Groups[2].Value
            $script:S.liveNgen  = [int]$m.Groups[3].Value
            $script:S.liveTg    = [double]$m.Groups[4].Value
            $script:S.liveStamp = Get-Date
            if ($script:S.liveTg -gt $script:S.peakTps) { $script:S.peakTps = $script:S.liveTg }
            # chart history point: use the log line timestamp when present, else now
            $ts = [datetime]::MinValue
            $sm = $reStamp.Match($line)
            if ($sm.Success) { [void][datetime]::TryParse($sm.Groups[1].Value, [ref]$ts) }
            if ($ts -eq [datetime]::MinValue) { $ts = Get-Date }
            [void]$script:S.history.Add(@{ T = $ts; Tps = $script:S.liveTg })
            continue
        }
        $d = $reDone.Match($line)
        if ($d.Success) {
            $tid = $d.Groups[1].Value; $kind = $d.Groups[2].Value
            $ms  = [double]$d.Groups[3].Value; $toks = [long]$d.Groups[4].Value
            if (-not $script:S.tasks.ContainsKey($tid)) { $script:S.tasks[$tid] = @{ Prompt = 0L; GenTokens = 0L; GenMs = 0.0 } }
            $t = $script:S.tasks[$tid]
            switch ($kind) {
                'prompt eval time' { $t.Prompt = $toks }
                'eval time'        { $t.GenTokens = $toks; $t.GenMs = $ms }
                'total time' {
                    if ($script:S.doneIds.Add($tid)) {   # dedupe: finalize each task once
                        $req = [pscustomobject]@{
                            Task      = $tid
                            Prompt    = $t.Prompt
                            Generated = $t.GenTokens
                            Total     = $toks
                            GenTps    = if ($t.GenMs -gt 0) { [math]::Round($t.GenTokens / ($t.GenMs / 1000.0), 1) } else { 0 }
                            Secs      = [math]::Round($ms / 1000.0, 1)
                            At        = (Get-Date).ToString('HH:mm:ss')
                        }
                        $script:S.todayReqs++
                        $script:S.todayPrompt += $req.Prompt
                        $script:S.todayGen    += $req.Generated
                        $script:S.todayTotal  += $req.Total
                        if ($t.GenMs -gt 0) { $script:S.sumGenTok += $t.GenTokens; $script:S.sumGenSec += ($t.GenMs / 1000.0) }
                        $script:S.lastReq = $req
                        [void]$script:S.recent.Insert(0, $req)
                        while ($script:S.recent.Count -gt 50) { $script:S.recent.RemoveAt($script:S.recent.Count - 1) }
                    }
                }
            }
        }
    }
}

function Get-TodayFiles {
    if (-not (Test-Path $LogRoot)) { return @() }
    $ym = Get-Date -Format 'yyyy-MM'; $day = Get-Date -Format 'yyyy-MM-dd'
    $dir = Join-Path $LogRoot $ym
    if (-not (Test-Path $dir)) { return @() }
    @(Get-ChildItem $dir -Filter "$day*.log" -ErrorAction SilentlyContinue)
}

# ---------- chart series builder (shared by GUI paint + TestChart) ----------
function Get-ChartSeries([datetime]$Now, [int]$WinMin, [int]$BucketSec) {
    # Returns bucketed tok/s points for the window. Idle gaps BETWEEN data and from
    # last data point up to NOW are filled with zero buckets, so the line visibly
    # drops to zero whenever generation stops.
    $start = $Now.AddMinutes(-$WinMin)
    $pts = @($script:S.history | Where-Object { $_.T -ge $start })
    if ($pts.Count -eq 0) { return ,@() }
    $buckets = @{}
    foreach ($p in $pts) {
        $k = [int][math]::Floor(($p.T.Subtract($start).TotalSeconds) / $BucketSec)
        if (-not $buckets.ContainsKey($k)) { $buckets[$k] = @{ Sum = 0.0; N = 0 } }
        $buckets[$k].Sum += $p.Tps; $buckets[$k].N++
    }
    $minK = [int](($buckets.Keys | Measure-Object -Minimum).Minimum)
    $nowK = [int][math]::Floor(($Now.Subtract($start).TotalSeconds) / $BucketSec)
    if ($nowK -lt $minK) { $nowK = $minK }
    $vals = New-Object 'System.Collections.ArrayList'
    for ($k = $minK; $k -le $nowK; $k++) {
        $t = $start.AddSeconds($k * $BucketSec)
        if ($buckets.ContainsKey($k)) { [void]$vals.Add(@{ T = $t; V = ($buckets[$k].Sum / $buckets[$k].N) }) }
        else                          { [void]$vals.Add(@{ T = $t; V = 0.0 }) }   # idle -> zero
    }
    return ,$vals
}

# ---------- headless test mode ----------
if ($TestParse) {
    $files = Get-TodayFiles
    "Log root : $LogRoot"
    "Today's files: $($files.Count)"
    foreach ($f in $files) {
        $lines = @((Read-SharedText $f.FullName) -split "`r?`n" | Where-Object { $_ -ne '' })
        Parse-Lines $lines
        "  scanned $($f.Name) ($($lines.Count) lines)"
    }
    ""
    "Requests completed today : $($script:S.todayReqs)"
    "Prompt tokens            : $($script:S.todayPrompt)"
    "Generated tokens         : $($script:S.todayGen)"
    "Total tokens             : $($script:S.todayTotal)"
    $avg = 0.0; if ($script:S.sumGenSec -gt 0) { $avg = [math]::Round($script:S.sumGenTok / $script:S.sumGenSec, 1) }
    "Weighted avg gen speed   : $avg t/s"
    "Peak live speed          : $($script:S.peakTps) t/s"
    "Chart history points     : $($script:S.history.Count)"
    if ($script:S.lastReq) { "Last request           : task $($script:S.lastReq.Task) prompt=$($script:S.lastReq.Prompt) gen=$($script:S.lastReq.Generated) total=$($script:S.lastReq.Total) $($script:S.lastReq.GenTps) t/s" }
    exit 0
}

if ($TestChart) {
    $files = Get-TodayFiles
    foreach ($f in $files) { Parse-Lines @((Read-SharedText $f.FullName) -split "`r?`n" | Where-Object { $_ -ne '' }) }
    "History points: $($script:S.history.Count)"
    foreach ($cfg in @(@('10m', 10, 5), @('1h', 60, 30), @('1d', 1440, 300))) {
        $series = Get-ChartSeries -Now (Get-Date) -WinMin $cfg[1] -BucketSec $cfg[2]
        $zeros = @($series | Where-Object { $_.V -eq 0 }).Count
        $last = if ($series.Count -gt 0) { $series[$series.Count - 1] } else { $null }
        "[$($cfg[0])] buckets=$($series.Count) zero-filled=$zeros" + $(if ($last) { "; last point $($last.T.ToString('HH:mm:ss')) = $([math]::Round($last.V,1)) t/s" })
    }
    exit 0
}

# ---------- GUI mode ----------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# single-instance guard: desktop shortcut / double-launch must not stack windows
$script:singleInstanceMutex = New-Object System.Threading.Mutex($false, 'Local\BionicTokenMonitorSI')
if (-not $script:singleInstanceMutex.WaitOne(0)) {
    [void][Windows.Forms.MessageBox]::Show('Bionic Token Monitor is already running - check the system tray.', 'Bionic Token Monitor', 'OK', 'Information')
    exit 0
}

$script:fileState = @{}
$script:lastRecentCount = -1
$script:currentDay = Get-Date -Format 'yyyy-MM-dd'
$script:chartPeriod = '10m'          # 10m | 1h | 1d
$script:hoverX = -1.0                # chart hover crosshair position (-1 = off)
$script:chartNowOverride = $null     # TestRender only: synthetic "now" for idle simulation

function Read-NewLines($path) {
    $st = $script:fileState[$path]
    if (-not $st) { $st = @{ Offset = 0L; Pending = '' }; $script:fileState[$path] = $st }
    $fi = Get-Item $path -ErrorAction SilentlyContinue
    if (-not $fi -or $fi.Length -lt $st.Offset) { $st.Offset = 0L; $st.Pending = '' }   # file replaced/rotated
    if (-not $fi -or $fi.Length -eq $st.Offset) { return @() }
    $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
        $fs.Seek($st.Offset, 'Begin') | Out-Null
        $len = [int][Math]::Min($fi.Length - $st.Offset, 4MB)
        $buf = New-Object byte[] $len
        $read = 0
        while ($read -lt $len) { $n = $fs.Read($buf, $read, $len - $read); if ($n -le 0) { break }; $read += $n }
        $text = [Text.Encoding]::UTF8.GetString($buf, 0, $read) + $st.Pending
    } finally { $fs.Close() }
    $idx = $text.LastIndexOf("`n")
    if ($idx -lt 0) { $st.Pending = $text; return @() }   # no complete line yet
    $complete = $text.Substring(0, $idx + 1)
    $st.Pending = $text.Substring($idx + 1)
    $st.Offset += [Text.Encoding]::UTF8.GetByteCount($complete)
    return @($complete -split "`r?`n" | Where-Object { $_ -ne '' })
}

function FullRescan {
    $script:fileState = @{}
    foreach ($f in (Get-TodayFiles)) {
        $text = Read-SharedText $f.FullName
        Parse-Lines @($text -split "`r?`n" | Where-Object { $_ -ne '' })
        $script:fileState[$f.FullName] = @{ Offset = $f.Length; Pending = '' }
    }
}

# ----- build form -----
$form = New-Object Windows.Forms.Form
$form.Text = 'Bionic Token Monitor v1.1 (Gwen)'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.ClientSize = New-Object Drawing.Size(432, 706)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [Drawing.Color]::FromArgb(24, 24, 24)

# ----- chart panel (custom painted) -----
$chart = New-Object Windows.Forms.Panel
$chart.Location = New-Object Drawing.Point(10, 8)
$chart.Size = New-Object Drawing.Size(412, 230)
$chart.BackColor = [Drawing.Color]::FromArgb(16, 16, 16)

function Draw-Chart($g) {
    $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([Drawing.Color]::FromArgb(16, 16, 16))

    $W = $chart.Width; $H = $chart.Height
    # DPI-adaptive padding: derive from MEASURED font heights so the layout stays correct
    # at any display scaling (this machine runs 175%; fixed 96-DPI pads overflowed there).
    $titleFont = New-Object Drawing.Font('Segoe UI', 8.25)
    $axisFont = New-Object Drawing.Font('Segoe UI', 7.5)
    $padT = [single]($g.MeasureString('tokens / second', $titleFont).Height + 8)
    $padB = [single]($g.MeasureString('0', $axisFont).Height + 10)
    $padL = 48.0; $padR = 10.0
    $plotL = $padL; $plotT = $padT; $plotW = $W - $padL - $padR; $plotH = $H - $padT - $padB

    # title
    $txt = [Drawing.Color]::FromArgb(170, 170, 170)
    $g.DrawString('tokens / second', $titleFont, (New-Object Drawing.SolidBrush($txt)), 10, 6)

    # period window + bucketing
    switch ($script:chartPeriod) {
        '10m' { $winMin = 10;   $bucketSec = 5 }
        '1h'  { $winMin = 60;   $bucketSec = 30 }
        default { $winMin = 1440; $bucketSec = 300 }
    }
    if ($script:chartNowOverride) { $now = $script:chartNowOverride } else { $now = Get-Date }
    $start = $now.AddMinutes(-$winMin)

    $vals = Get-ChartSeries -Now $now -WinMin $winMin -BucketSec $bucketSec
    # grid + axes always drawn
    $gridPen = New-Object Drawing.Pen([Drawing.Color]::FromArgb(45, 45, 45), 1)

    if ($vals.Count -eq 0) {
        $g.DrawRectangle($gridPen, [single]$plotL, [single]$plotT, [single]$plotW, [single]$plotH)
        $msg = 'No generation data in this window'
        $sz = $g.MeasureString($msg, $axisFont)
        $g.DrawString($msg, $axisFont, (New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(120, 120, 120))), [single](($W - $sz.Width) / 2), [single](($H - $sz.Height) / 2))
        return
    }

    # (series built by Get-ChartSeries above; idle gaps zero-filled so line drops to baseline)

    # Y scale (nice ceiling, min 5)
    $maxV = 0.0; foreach ($v in $vals) { if ($v.V -gt $maxV) { $maxV = $v.V } }
    $yMax = [math]::Max(5.0, [math]::Ceiling($maxV * 1.1 / 5.0) * 5.0)

    # horizontal gridlines + Y labels (5 divisions)
    for ($i = 0; $i -le 4; $i++) {
        $yv = $yMax * $i / 4.0
        $yy = [single]($plotT + $plotH - ($plotH * $i / 4.0))
        $g.DrawLine($gridPen, [single]$plotL, $yy, [single]($plotL + $plotW), $yy)
        $lbl = ('{0:N0}' -f $yv)
        $sz = $g.MeasureString($lbl, $axisFont)
        $g.DrawString($lbl, $axisFont, (New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(140, 140, 140))), [single]($plotL - $sz.Width - 6), [single]($yy - ($sz.Height / 2)))
    }

    # X labels: start / mid / end
    $fmt = if ($script:chartPeriod -eq '10m') { 'HH:mm:ss' } else { 'HH:mm' }
    foreach ($frac in @(0.0, 0.5, 1.0)) {
        $xt = [single]($plotL + $plotW * $frac)
        $lbl = $start.AddMinutes($winMin * $frac).ToString($fmt)
        $sz = $g.MeasureString($lbl, $axisFont)
        $lx = [math]::Max($plotL, [math]::Min($xt - ($sz.Width / 2), $W - $sz.Width - 2))
        $g.DrawString($lbl, $axisFont, (New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(140, 140, 140))), [single]$lx, [single]($plotT + $plotH + 6))
    }

    # map value -> Y, index -> X
    function Map-Y([double]$v) { return $plotT + $plotH - ($plotH * ($v / $yMax)) }
    $n = $vals.Count
    $xs = New-Object 'System.Collections.ArrayList'
    for ($i = 0; $i -lt $n; $i++) {
        $frac = if ($n -gt 1) { ($vals[$i].T.Subtract($start).TotalMinutes / $winMin) } else { 0.5 }
        # NOTE: use DOUBLE literals in Math.Min/Max - with int literals PS binds the
        # (int,int) overload and ROUNDS the fraction to 0 or 1, collapsing the x-axis.
        $clamped = [math]::Min(1.0, [math]::Max(0.0, [double]$frac))
        [void]$xs.Add([single]($plotL + ($plotW * $clamped)))
    }

    # clip plot drawing to the plot rect so nothing (pen centering included) can ever
    # bleed below the X axis at any DPI
    $clipState = $g.Save()
    $clipRect = New-Object Drawing.RectangleF([single]$plotL, [single]$plotT, [single]$plotW, [single]($plotH + 1))
    $g.SetClip($clipRect)

    # area fill under the line
    $fillPts = New-Object 'System.Collections.Generic.List[Drawing.PointF]'
    for ($i = 0; $i -lt $n; $i++) { [void]$fillPts.Add((New-Object Drawing.PointF([single]$xs[$i], [single](Map-Y $vals[$i].V)))) }
    [void]$fillPts.Add((New-Object Drawing.PointF([single]$xs[$n - 1], [single]($plotT + $plotH))))
    [void]$fillPts.Add((New-Object Drawing.PointF([single]$xs[0], [single]($plotT + $plotH))))
    $fillBrush = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(40, 0, 170, 220))
    $g.FillPolygon($fillBrush, $fillPts.ToArray())

    # line
    $linePen = New-Object Drawing.Pen([Drawing.Color]::FromArgb(0, 190, 240), 2)
    if ($n -gt 1) {
        $linePts = New-Object 'System.Collections.Generic.List[Drawing.PointF]'
        for ($i = 0; $i -lt $n; $i++) { [void]$linePts.Add((New-Object Drawing.PointF([single]$xs[$i], [single](Map-Y $vals[$i].V)))) }
        $g.DrawLines($linePen, $linePts.ToArray())
    } else {
        $px = [single]$xs[0]; $py = [single](Map-Y $vals[0].V)
        $g.FillEllipse((New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(0, 190, 240))), [single]($px - 3), [single]($py - 3), 6, 6)
    }
    $g.Restore($clipState)

    $geom = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $n; $i++) {
        if (($i % 8 -eq 0) -or ($i -eq ($n - 1))) {
            $frRaw = ($vals[$i].T.Subtract($start).TotalMinutes / $winMin)
            [void]$geom.Add("idx=$i T=$($vals[$i].T.ToString('HH:mm:ss')) V=$([math]::Round($vals[$i].V,1)) frRaw=$frRaw xs=$([math]::Round([single]$xs[$i],2)) start=$($start.ToString('HH:mm:ss')) winMin=$winMin")
        }
    }
    $script:lastDraw = @{ n = $n; geom = $geom }

    # hover crosshair + tooltip
    if ($script:hoverX -ge $plotL -and $script:hoverX -le ($plotL + $plotW)) {
        $best = -1; $bestD = [double]::MaxValue
        for ($i = 0; $i -lt $n; $i++) { $d = [math]::Abs($xs[$i] - $script:hoverX); if ($d -lt $bestD) { $bestD = $d; $best = $i } }
        if ($best -ge 0) {
            $hx = [single]$xs[$best]; $hy = [single](Map-Y $vals[$best].V)
            $dashPen = New-Object Drawing.Pen([Drawing.Color]::FromArgb(120, 200, 200, 200), 1)
            $dashPen.DashStyle = [Drawing.Drawing2D.DashStyle]::Dash
            $g.DrawLine($dashPen, $hx, [single]$plotT, $hx, [single]($plotT + $plotH))
            $g.FillEllipse((New-Object Drawing.SolidBrush([Drawing.Color]::White)), [single]($hx - 3), [single]($hy - 3), 6, 6)
            $tip = ('{0}  {1:N1} t/s' -f $vals[$best].T.ToString($fmt), $vals[$best].V)
            $sz = $g.MeasureString($tip, $axisFont)
            $bx = [math]::Max($plotL, [math]::Min($hx + 8, $W - $sz.Width - 10))
            $by = [math]::Max($plotT, $hy - $sz.Height - 10)
            $g.FillRectangle((New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(220, 40, 40, 40))), [single]($bx - 3), [single]($by - 1), [single]($sz.Width + 6), [single]($sz.Height + 2))
            $g.DrawRectangle($gridPen, [single]($bx - 3), [single]($by - 1), [single]($sz.Width + 6), [single]($sz.Height + 2))
            $g.DrawString($tip, $axisFont, (New-Object Drawing.SolidBrush([Drawing.Color]::White)), [single]$bx, [single]$by)
        }
    }
}

$chart.Add_Paint({ param($sender, $e) Draw-Chart $e.Graphics })

# ---------- headless render test: draws the REAL paint code to PNGs (simulated idle) ----------
if ($TestRender) {
    foreach ($f in (Get-TodayFiles)) { Parse-Lines @((Read-SharedText $f.FullName) -split "`r?`n" | Where-Object { $_ -ne '' }) }
    $lastT = [datetime]::MinValue
    foreach ($p in $script:S.history) { if ($p.T -gt $lastT) { $lastT = $p.T } }
    $fakeNow = $lastT.AddMinutes(5)   # 5 minutes of simulated idle after last data point
    $firstT = [datetime]::MaxValue; $preMidnight = 0
    foreach ($p in $script:S.history) { if ($p.T -lt $firstT) { $firstT = $p.T }; if ($p.T -lt (Get-Date).Date) { $preMidnight++ } }
    "History points: $($script:S.history.Count) | first data: $($firstT.ToString('yyyy-MM-dd HH:mm:ss')) | last data: $($lastT.ToString('HH:mm:ss')) | pre-midnight pts: $preMidnight | rendering as if now = $($fakeNow.ToString('HH:mm:ss'))"
    $outDir = Join-Path $PSScriptRoot 'render-test'
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    foreach ($cfg in @(@('10m', '10m', 10, 5), @('1h', '1h', 60, 30), @('1d', '1d', 1440, 300))) {
        $script:chartPeriod = $cfg[1]
        $script:chartNowOverride = $fakeNow
        $scale = if ($cfg[0] -eq '10m') { 3 } else { 2 }
        $bmp = New-Object Drawing.Bitmap(($chart.Width * $scale), ($chart.Height * $scale))
        $g2 = [Drawing.Graphics]::FromImage($bmp)
        $g2.Transform = New-Object Drawing.Drawing2D.Matrix(@($scale, 0, 0, $scale, 0, 0))
        Draw-Chart $g2
        $out = Join-Path $outDir "chart-$($cfg[0]).png"
        $bmp.Save($out, [Drawing.Imaging.ImageFormat]::Png)
        $g2.Dispose(); $bmp.Dispose()
        $series = Get-ChartSeries -Now $fakeNow -WinMin $cfg[2] -BucketSec $cfg[3]
        $zeros = @($series | Where-Object { $_.V -eq 0 }).Count
        $lastV = if ($series.Count -gt 0) { $series[$series.Count - 1].V } else { 'n/a' }
        "[$($cfg[0])] saved $out (x$scale) | buckets=$($series.Count) zero-filled=$zeros last-value=$lastV t/s"
        # run-length dump of the series so we can see its true shape as text
        $rl = New-Object System.Collections.ArrayList; $curV = $null; $curN = 0
        foreach ($p in $series) { $v1 = [math]::Round($p.V, 1); if ($null -ne $curV -and $v1 -eq $curV) { $curN++ } else { if ($null -ne $curV) { [void]$rl.Add("$curV x$curN") }; $curV = $v1; $curN = 1 } }
        if ($null -ne $curV) { [void]$rl.Add("$curV x$curN") }
        "    series shape: $($rl -join ' | ')"
        if ($script:lastDraw) { "    Draw-Chart geometry (every 8th vertex):"; $script:lastDraw.geom | ForEach-Object { "      $_" } }
    }
    exit 0
}

$chart.Add_MouseMove({
    param($s, $e)
    $nx = [double]$e.X
    if ([math]::Abs($nx - $script:hoverX) -gt 1.5) { $script:hoverX = $nx; $chart.Invalidate() }
})
$chart.Add_MouseLeave({ $script:hoverX = -1.0; $chart.Invalidate() })

# ----- period radios -----
$radLbl = New-Object Windows.Forms.Label
$radLbl.Text = 'Chart window:'; $radLbl.AutoSize = $true
$radLbl.Location = New-Object Drawing.Point(12, 246)
$radLbl.Font = New-Object Drawing.Font('Segoe UI', 8.25)
$radLbl.ForeColor = [Drawing.Color]::FromArgb(170, 170, 170)

$rbScript = {
    param($s, $e)
    if (-not $s.Checked) { return }   # guard: only react when THIS radio became checked
    switch ($s.Tag) { '10m' { $script:chartPeriod = '10m' }; '1h' { $script:chartPeriod = '1h' }; default { $script:chartPeriod = '1d' } }
    $chart.Invalidate()
}
$rb10 = New-Object Windows.Forms.RadioButton; $rb10.Text = 'Last 10 min'; $rb10.Tag = '10m'; $rb10.Checked = $true
$rb10.Location = New-Object Drawing.Point(100, 244); $rb10.AutoSize = $true; $rb10.Font = New-Object Drawing.Font('Segoe UI', 8.25)
$rb10.ForeColor = [Drawing.Color]::FromArgb(220, 220, 220)
$rb1h = New-Object Windows.Forms.RadioButton; $rb1h.Text = 'Last hour'; $rb1h.Tag = '1h'
$rb1h.Location = New-Object Drawing.Point(196, 244); $rb1h.AutoSize = $true; $rb1h.Font = New-Object Drawing.Font('Segoe UI', 8.25)
$rb1h.ForeColor = [Drawing.Color]::FromArgb(220, 220, 220)
$rbd = New-Object Windows.Forms.RadioButton; $rbd.Text = 'Last day'; $rbd.Tag = '1d'
$rbd.Location = New-Object Drawing.Point(286, 244); $rbd.AutoSize = $true; $rbd.Font = New-Object Drawing.Font('Segoe UI', 8.25)
$rbd.ForeColor = [Drawing.Color]::FromArgb(220, 220, 220)
$rb10.add_CheckedChanged($rbScript); $rb1h.add_CheckedChanged($rbScript); $rbd.add_CheckedChanged($rbScript)

# ----- text blocks -----
$lblStatus  = New-Object Windows.Forms.Label; $lblStatus.Location = New-Object Drawing.Point(12, 272);  $lblStatus.Size = New-Object Drawing.Size(408, 32); $lblStatus.Font = New-Object Drawing.Font('Segoe UI', 13, [Drawing.FontStyle]::Bold)
$lblCurrent = New-Object Windows.Forms.Label; $lblCurrent.Location = New-Object Drawing.Point(12, 306); $lblCurrent.Size = New-Object Drawing.Size(408, 20); $lblCurrent.Font = New-Object Drawing.Font('Segoe UI', 9)
$lblLast    = New-Object Windows.Forms.Label; $lblLast.Location = New-Object Drawing.Point(12, 328);   $lblLast.Size = New-Object Drawing.Size(408, 36);  $lblLast.Font = New-Object Drawing.Font('Segoe UI', 9)
$lblToday   = New-Object Windows.Forms.Label; $lblToday.Location = New-Object Drawing.Point(12, 368);  $lblToday.Size = New-Object Drawing.Size(408, 20); $lblToday.Font = New-Object Drawing.Font('Segoe UI', 9.5, [Drawing.FontStyle]::Bold)
$lblStats   = New-Object Windows.Forms.Label; $lblStats.Location = New-Object Drawing.Point(12, 390);  $lblStats.Size = New-Object Drawing.Size(408, 20); $lblStats.Font = New-Object Drawing.Font('Segoe UI', 9)
$lblRecentH = New-Object Windows.Forms.Label; $lblRecentH.Location = New-Object Drawing.Point(12, 414); $lblRecentH.Size = New-Object Drawing.Size(408, 18); $lblRecentH.Text = 'Recent requests (newest first):'; $lblRecentH.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
$lstRecent  = New-Object Windows.Forms.ListBox; $lstRecent.Location = New-Object Drawing.Point(12, 436); $lstRecent.Size = New-Object Drawing.Size(408, 236); $lstRecent.Font = New-Object Drawing.Font('Consolas', 8.5); $lstRecent.HorizontalScrollbar = $true
$lstRecent.BackColor = [Drawing.Color]::FromArgb(32, 32, 32)
$lstRecent.ForeColor = [Drawing.Color]::FromArgb(210, 210, 210)
$lstRecent.BorderStyle = [Windows.Forms.BorderStyle]::FixedSingle
$lblSrc     = New-Object Windows.Forms.Label; $lblSrc.Location = New-Object Drawing.Point(12, 678); $lblSrc.Size = New-Object Drawing.Size(408, 18); $lblSrc.Font = New-Object Drawing.Font('Segoe UI', 7.5)
$lblSrc.ForeColor = [Drawing.Color]::FromArgb(110, 110, 110)

foreach ($c in @($chart, $radLbl, $rb10, $rb1h, $rbd, $lblStatus, $lblCurrent, $lblLast, $lblToday, $lblStats, $lblRecentH, $lstRecent, $lblSrc)) { $form.Controls.Add($c) }
foreach ($l in @($lblStatus, $lblCurrent, $lblLast, $lblToday, $lblStats, $lblRecentH)) { $l.ForeColor = [Drawing.Color]::FromArgb(225, 225, 225) }

# ----- tray -----
$tray = New-Object Windows.Forms.NotifyIcon
$tray.Icon = [System.Drawing.SystemIcons]::Information
$tray.Text = 'Bionic Token Monitor'
$menu = New-Object Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('Show')
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
[void]$menu.Items.Add('Exit')
$tray.ContextMenuStrip = $menu
$menu.add_Click({
    param($s, $e)
    if ($e.SubElement.Text -eq 'Show') { $form.Show(); $form.Activate() }
    elseif ($e.SubElement.Text -eq 'Exit') { $script:exiting = $true; $tray.Visible = $false; $form.Close() }
})
$form.add_Resize({ if ($form.WindowState -eq 'Minimized') { $form.Hide() } })

function Update-Ui {
    # day rollover -> reset + rescan (history too)
    $day = Get-Date -Format 'yyyy-MM-dd'
    if ($day -ne $script:currentDay) {
        $script:currentDay = $day
        $S2 = $script:S
        $S2.tasks = @{}; $S2.doneIds = New-Object 'System.Collections.Generic.HashSet[string]'
        $S2.todayPrompt = 0L; $S2.todayGen = 0L; $S2.todayTotal = 0L; $S2.todayReqs = 0
        $S2.sumGenTok = 0.0; $S2.sumGenSec = 0.0; $S2.peakTps = 0.0
        $S2.lastReq = $null; $S2.recent.Clear(); $S2.history.Clear(); $script:lastRecentCount = -1
        FullRescan
    }
    foreach ($f in (Get-TodayFiles)) {
        $new = Read-NewLines $f.FullName
        if ($new.Count -gt 0) { Parse-Lines $new }
    }
    $S = $script:S
    $generating = ((Get-Date) - $S.liveStamp).TotalSeconds -lt 5
    if ($generating) {
        $lblStatus.Text = ("{0} Generating - {1:N1} t/s" -f [char]0x25CF, $S.liveTg)
        $lblStatus.ForeColor = [Drawing.Color]::FromArgb(80, 220, 120)
        $lblCurrent.Text = "task $($S.liveTask) | $($S.liveNgen) tokens generated so far"
        $tray.Text = ("Bionic: {0:N1} t/s - generating" -f $S.liveTg)
    } else {
        $lblStatus.Text = "$([char]0x25CB) Idle"
        $lblStatus.ForeColor = [Drawing.Color]::FromArgb(150, 150, 150)
        $lblCurrent.Text = ''
        $tray.Text = ("Bionic: idle - {0:N0} req / {1:N0} tok today" -f $S.todayReqs, $S.todayTotal)
    }
    if ($S.lastReq) {
        $r = $S.lastReq
        $lblLast.Text = ("last request: task {0} | prompt {1:N0} + gen {2:N0} = {3:N0} tok | {4} t/s | {5}s  ({6})" -f $r.Task, $r.Prompt, $r.Generated, $r.Total, $r.GenTps, $r.Secs, $r.At)
    } else { $lblLast.Text = 'last request: (none today)' }
    $lblToday.Text = ("today: {0:N0} requests | {1:N0} prompt + {2:N0} generated = {3:N0} tokens" -f $S.todayReqs, $S.todayPrompt, $S.todayGen, $S.todayTotal)
    $avg = 0.0; if ($S.sumGenSec -gt 0) { $avg = [math]::Round($S.sumGenTok / $S.sumGenSec, 1) }
    $lblStats.Text = ("peak speed: {0:N1} t/s | weighted avg: {1:N1} t/s" -f $S.peakTps, $avg)
    if ($S.recent.Count -ne $script:lastRecentCount) {
        $script:lastRecentCount = $S.recent.Count
        $lstRecent.BeginUpdate()
        $lstRecent.Items.Clear()
        foreach ($r in $S.recent) {
            [void]$lstRecent.Items.Add(("{0}  t{1,-7} p{2,6} + g{3,6} = {4,6}  {5,5:N1} t/s  {6,5}s" -f $r.At, $r.Task, $r.Prompt, $r.Generated, $r.Total, $r.GenTps, $r.Secs))
        }
        $lstRecent.EndUpdate()
    }
    $lblSrc.Text = "source: apps\bionic\server-logs\$((Get-Date).ToString('yyyy-MM'))\$((Get-Date).ToString('yyyy-MM-dd'))*.log (print_timing) | chart pts: $($S.history.Count)"
    $chart.Invalidate()   # live-refresh the graph every tick
}

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 1000
$timer.add_Tick({ Update-Ui })

FullRescan
Update-Ui
$tray.Visible = $true
$timer.Start()
$form.Add_Shown({ $form.Activate() })
[void]$form.ShowDialog()
$tray.Dispose()