#requires -version 5.1
<#
  h4xmon :: conky-style live system monitor for Windows
  Pure PowerShell + WPF, nothing to install. Start it with h4xmon.cmd.

  left-drag   move            mouse wheel   opacity
  right-click menu (pin on top, sort, start with Windows, exit)
  click "TOP" header to toggle sort cpu/mem
  Settings: %APPDATA%\h4xmon\config.json   Errors: %APPDATA%\h4xmon\error.log

  -Glow auto|full|lite|off   auto = full on a GPU, lite under software rendering (RDP, VMs),
                             where a full-panel glow costs ~25% of a core
  -NoAnim                    no bar easing (cheapest)
#>
param([int]$IntervalMs = 1000, [int]$TopN = 8,
      [ValidateSet('auto', 'full', 'lite', 'off')][string]$Glow = 'auto', [switch]$NoAnim)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, Microsoft.VisualBasic

$mutex = New-Object System.Threading.Mutex($false, 'Local\h4xmon')
if (-not $mutex.WaitOne(0)) { return }   # already running

Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Diagnostics; using System.Runtime.InteropServices;
namespace H4x {
  public static class Native {
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern IntPtr GetWindowLongPtr(IntPtr h, int idx);
    [DllImport("user32.dll")] public static extern IntPtr SetWindowLongPtr(IntPtr h, int idx, IntPtr v);
  }
  public class ProcInfo { public int Id; public string Name; public double Cpu; public double Mem; }
  // per-process CPU% from TotalProcessorTime deltas; compiled because a PowerShell loop over ~400 processes is slow
  public static class Sampler {
    static Dictionary<int,double> prev = new Dictionary<int,double>();
    static HashSet<int> denied = new HashSet<int>();
    static Stopwatch sw = Stopwatch.StartNew(); static double last = 0;
    public static int Count;
    public static void ResetDenied() { denied.Clear(); }
    public static ProcInfo[] Top(int n, bool byMem) {
      double now = sw.Elapsed.TotalSeconds, dt = Math.Max(0.05, now - last); last = now;
      int ncpu = Environment.ProcessorCount;
      var next = new Dictionary<int,double>(); var list = new List<ProcInfo>();
      foreach (var p in Process.GetProcesses()) {
        try {
          if (p.Id == 0) continue;
          double pct = 0;
          if (!denied.Contains(p.Id)) {
            try {
              double t = p.TotalProcessorTime.TotalSeconds, o; next[p.Id] = t;
              if (prev.TryGetValue(p.Id, out o)) pct = Math.Max(0, (t - o) / dt / ncpu * 100);
            } catch { denied.Add(p.Id); }
          }
          list.Add(new ProcInfo { Id = p.Id, Name = p.ProcessName, Cpu = pct, Mem = p.WorkingSet64 });
        } catch { } finally { p.Dispose(); }
      }
      prev = next; Count = list.Count;
      if (byMem) list.Sort((a, b) => b.Mem.CompareTo(a.Mem)); else list.Sort((a, b) => b.Cpu.CompareTo(a.Cpu));
      return list.GetRange(0, Math.Min(n, list.Count)).ToArray();
    }
  }
}
'@

# ---------------------------------------------------------------- config
$AppDir  = Join-Path $env:APPDATA 'h4xmon'
[void](New-Item -ItemType Directory -Force -Path $AppDir)
$CfgPath = Join-Path $AppDir 'config.json'
$LogPath = Join-Path $AppDir 'error.log'
$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'h4xmon.lnk'

function Write-Log([string]$m) { try { Add-Content -Path $LogPath -Value ('{0:s}  {1}' -f (Get-Date), $m) } catch {} }

$Cfg = [ordered]@{ Left = $null; Top = $null; Topmost = $false; SortBy = 'cpu'; Opacity = 1.0 }
if (Test-Path $CfgPath) {
    try {
        $j = Get-Content $CfgPath -Raw | ConvertFrom-Json
        foreach ($k in @($Cfg.Keys)) { if ($null -ne $j.$k) { $Cfg[$k] = $j.$k } }
    } catch { Write-Log "config: $_" }
}
function Save-Config { try { $Cfg | ConvertTo-Json | Set-Content -Path $CfgPath -Encoding UTF8 } catch {} }

# ---------------------------------------------------------------- look
$W = 304   # content width in px

function New-Color([string]$hex) { [Windows.Media.ColorConverter]::ConvertFromString($hex) }
function New-Brush([string]$hex) { $b = New-Object Windows.Media.SolidColorBrush (New-Color $hex); $b.Freeze(); $b }
function Th([double]$l, [double]$t, [double]$r, [double]$b) { New-Object Windows.Thickness($l, $t, $r, $b) }

$Hex = @{ Green = '#00FF9C'; Dim = '#3F8F6C'; Faint = '#1B4535'; Cyan = '#00E5FF'; Amber = '#FFC400'
          Red = '#FF2A6D'; White = '#E8FFF6'; Pink = '#FF4FD8'; RowBg = '#2A00FF9C' }
$B = @{}; foreach ($k in $Hex.Keys) { $B[$k] = New-Brush $Hex[$k] }

function Get-Level([double]$p, [double]$warn = 60, [double]$crit = 85) {
    if ($p -ge $crit) { $B.Red } elseif ($p -ge $warn) { $B.Amber } else { $B.Green }
}

function Format-Bytes([double]$v) {
    $u = 'B', 'K', 'M', 'G', 'T'; $i = 0
    while ($v -ge 1024 -and $i -lt 4) { $v /= 1024; $i++ }
    if ($i -eq 0 -or $v -ge 100) { '{0:0}{1}' -f $v, $u[$i] } else { '{0:0.0}{1}' -f $v, $u[$i] }
}

# segmented "LED" look for bars and dashed rules
function New-SegMask([double]$period, [double]$duty) {
    $g = New-Object Windows.Media.LinearGradientBrush
    $g.MappingMode = 'Absolute'; $g.SpreadMethod = 'Repeat'
    $g.StartPoint = [Windows.Point]::new(0, 0); $g.EndPoint = [Windows.Point]::new($period, 0)
    $blk = [Windows.Media.Colors]::Black; $clr = [Windows.Media.Colors]::Transparent
    foreach ($s in @(@($blk, 0), @($blk, $duty), @($clr, $duty), @($clr, 1))) {
        $g.GradientStops.Add((New-Object Windows.Media.GradientStop($s[0], [double]$s[1])))
    }
    $g.Freeze(); $g
}
$SegMask  = New-SegMask 4 0.72
$DashMask = New-SegMask 5 0.5

function New-FadeBrush([string]$hex) {
    $c = New-Color $hex
    $g = New-Object Windows.Media.LinearGradientBrush(
        [Windows.Media.Color]::FromArgb(0x70, $c.R, $c.G, $c.B),
        [Windows.Media.Color]::FromArgb(0x03, $c.R, $c.G, $c.B), 90.0)
    $g.Freeze(); $g
}

$Ease = New-Object Windows.Media.Animation.QuadraticEase; $Ease.EasingMode = 'EaseOut'; $Ease.Freeze()
$AnimDur = [Windows.Duration]::new([TimeSpan]::FromMilliseconds(350))
function Start-Anim($el, $prop, [double]$to) {
    if ($NoAnim) { $el.BeginAnimation($prop, $null); $el.SetValue($prop, $to); return }
    $a = New-Object Windows.Media.Animation.DoubleAnimation($to, $AnimDur)
    $a.EasingFunction = $Ease
    [Windows.Media.Animation.Timeline]::SetDesiredFrameRate($a, 12)   # every frame re-renders the glow: keep it cheap
    $el.BeginAnimation($prop, $a)
}

# ---------------------------------------------------------------- window
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="h4xmon" Width="344" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ShowInTaskbar="False" ResizeMode="NoResize" ShowActivated="False"
        FontFamily="Cascadia Mono, Consolas, Courier New" FontSize="11"
        UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Grid Margin="6">
    <Border Background="#DA030907" BorderBrush="#5500FF9C" BorderThickness="1" CornerRadius="2"/>
    <StackPanel x:Name="Root" Margin="14,12,14,12">
      <StackPanel.Effect>
        <DropShadowEffect Color="#00FF9C" BlurRadius="8" ShadowDepth="0" Opacity="0.55"/>
      </StackPanel.Effect>
    </StackPanel>
    <Rectangle IsHitTestVisible="False" Margin="1">
      <Rectangle.Fill>
        <LinearGradientBrush MappingMode="Absolute" SpreadMethod="Repeat" StartPoint="0,0" EndPoint="0,3">
          <GradientStop Color="#00000000" Offset="0"/>
          <GradientStop Color="#00000000" Offset="0.62"/>
          <GradientStop Color="#2A000000" Offset="0.62"/>
          <GradientStop Color="#2A000000" Offset="1"/>
        </LinearGradientBrush>
      </Rectangle.Fill>
    </Rectangle>
    <Path Data="M0,14 L0,0 14,0"   Stroke="#00E5FF" StrokeThickness="2" HorizontalAlignment="Left"  VerticalAlignment="Top"    Margin="-1,-1,0,0"/>
    <Path Data="M0,0 L14,0 14,14"  Stroke="#00E5FF" StrokeThickness="2" HorizontalAlignment="Right" VerticalAlignment="Top"    Margin="0,-1,-1,0"/>
    <Path Data="M0,0 L0,14 14,14"  Stroke="#FF4FD8" StrokeThickness="2" HorizontalAlignment="Left"  VerticalAlignment="Bottom" Margin="-1,0,0,-1"/>
    <Path Data="M14,0 L14,14 0,14" Stroke="#FF4FD8" StrokeThickness="2" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,-1,-1"/>
  </Grid>
</Window>
'@
$win  = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$Root = $win.FindName('Root')
if ($Glow -eq 'auto') { $Glow = if (([Windows.Media.RenderCapability]::Tier -shr 16) -ge 2) { 'full' } else { 'lite' } }
$GlowFx = $Root.Effect.Clone(); $GlowFx.Freeze()
if ($Glow -ne 'full') { $Root.Effect = $null }
function Add-Glow($el) { if ($Glow -eq 'lite') { $el.Effect = $GlowFx } }

# ---------------------------------------------------------------- UI builders
function New-Text([string]$text = '', $brush = $B.Green, [double]$size = 11) {
    $t = New-Object Windows.Controls.TextBlock
    $t.Text = $text; $t.Foreground = $brush; $t.FontSize = $size; $t
}
function Add-Run($tb, [string]$text, $brush) {
    $r = New-Object Windows.Documents.Run($text)
    if ($brush) { $r.Foreground = $brush }
    $tb.Inlines.Add($r); $r
}
function Add-Cols($grid, [string[]]$widths) {
    foreach ($w in $widths) {
        $cd = New-Object Windows.Controls.ColumnDefinition
        $cd.Width = if ($w -eq '*') { New-Object Windows.GridLength(1, [Windows.GridUnitType]::Star) }
                    elseif ($w -eq 'auto') { [Windows.GridLength]::Auto }
                    else { New-Object Windows.GridLength([double]$w) }
        $grid.ColumnDefinitions.Add($cd)
    }
}
function Set-Col($el, [int]$c) { [Windows.Controls.Grid]::SetColumn($el, $c); $el }

# a left/right line: returns L and R textblocks
function New-Split($parent) {
    $g = New-Object Windows.Controls.Grid
    $l = New-Text ''; $r = New-Text ''; $r.HorizontalAlignment = 'Right'
    [void]$g.Children.Add($l); [void]$g.Children.Add($r); [void]$parent.Children.Add($g)
    [pscustomobject]@{ L = $l; R = $r; UI = $g }
}

function New-Section([string]$title) {
    $g = New-Object Windows.Controls.Grid; $g.Margin = Th 0 11 0 3
    Add-Cols $g 'auto', '*', 'auto'
    $t = New-Text ''; $t.FontWeight = [Windows.FontWeights]::Bold
    [void](Add-Run $t '>> ' $B.Pink); $tr = Add-Run $t $title $B.Cyan
    $line = New-Object Windows.Shapes.Rectangle
    $line.Height = 1; $line.Fill = $B.Dim; $line.OpacityMask = $DashMask
    $line.VerticalAlignment = 'Center'; $line.Margin = Th 8 1 8 0
    $v = New-Text '' $B.White; $v.FontWeight = [Windows.FontWeights]::Bold
    [void]$g.Children.Add($t); [void]$g.Children.Add((Set-Col $line 1)); [void]$g.Children.Add((Set-Col $v 2))
    [void]$Root.Children.Add($g); Add-Glow $g
    [pscustomobject]@{ Title = $t; TitleRun = $tr; Value = $v }
}

function New-Bar($parent, [double]$h = 6) {
    $g = New-Object Windows.Controls.Grid; $g.Height = $h; $g.Margin = Th 0 2 0 3
    $track = New-Object Windows.Shapes.Rectangle; $track.Fill = $B.Faint; $track.OpacityMask = $SegMask
    $fill  = New-Object Windows.Shapes.Rectangle; $fill.HorizontalAlignment = 'Left'; $fill.Width = 0
    $fill.OpacityMask = $SegMask; $fill.Fill = $B.Green
    [void]$g.Children.Add($track); [void]$g.Children.Add($fill); [void]$parent.Children.Add($g)
    [pscustomobject]@{ UI = $g; Fill = $fill }
}
function Set-Bar($bar, [double]$pct, $brush = $null) {
    $pct = [math]::Max(0, [math]::Min(100, $pct))
    $bar.Fill.Fill = if ($brush) { $brush } else { Get-Level $pct }
    Start-Anim $bar.Fill ([Windows.FrameworkElement]::WidthProperty) ($W * $pct / 100)
}

# scrolling graph with one or more series sharing a scale
function New-Graph($parent, [double]$h, [string[]]$colors, [int]$n = 60) {
    $c = New-Object Windows.Controls.Canvas
    $c.Width = $W; $c.Height = $h; $c.ClipToBounds = $true; $c.Margin = Th 0 3 0 2
    $c.Background = New-Brush '#0C00FF9C'
    for ($i = 1; $i -lt 4; $i++) {
        $l = New-Object Windows.Shapes.Line
        $l.X1 = 0; $l.X2 = $W; $l.Y1 = $l.Y2 = [math]::Round($h * $i / 4) + 0.5
        $l.Stroke = $B.Faint; $l.StrokeThickness = 1
        $l.StrokeDashArray = New-Object Windows.Media.DoubleCollection; $l.StrokeDashArray.Add(2); $l.StrokeDashArray.Add(3)
        [void]$c.Children.Add($l)
    }
    $series = foreach ($col in $colors) {
        $fill = New-Object Windows.Shapes.Polygon; $fill.Fill = New-FadeBrush $col
        $line = New-Object Windows.Shapes.Polyline
        $line.Stroke = New-Brush $col; $line.StrokeThickness = 1.4; $line.StrokeLineJoin = 'Round'
        [void]$c.Children.Add($fill); [void]$c.Children.Add($line)
        [pscustomobject]@{ Fill = $fill; Line = $line; Data = New-Object 'System.Collections.Generic.List[double]' }
    }
    [void]$parent.Children.Add($c)
    [pscustomobject]@{ UI = $c; Series = @($series); H = $h; N = $n }
}
function Push-Graph($g, [double[]]$vals, [double]$max = 0) {
    for ($i = 0; $i -lt $g.Series.Count; $i++) {
        $d = $g.Series[$i].Data; $d.Add($vals[$i]); if ($d.Count -gt $g.N) { $d.RemoveAt(0) }
    }
    if ($max -le 0) {   # autoscale
        foreach ($s in $g.Series) { foreach ($v in $s.Data) { if ($v -gt $max) { $max = $v } } }
        $max = [math]::Max($max * 1.15, 1024)
    }
    $step = $W / ($g.N - 1)
    foreach ($s in $g.Series) {
        $d = $s.Data; $cnt = $d.Count; if ($cnt -lt 2) { continue }
        $off = $g.N - $cnt
        $pts = New-Object Windows.Media.PointCollection($cnt + 2)
        for ($i = 0; $i -lt $cnt; $i++) {
            $y = $g.H - 1 - [math]::Min(1, [math]::Max(0, $d[$i] / $max)) * ($g.H - 3)
            $pts.Add([Windows.Point]::new(($off + $i) * $step, $y))
        }
        $s.Line.Points = $pts
        $poly = $pts.Clone()
        $poly.Add([Windows.Point]::new($W, $g.H)); $poly.Add([Windows.Point]::new($off * $step, $g.H))
        $s.Fill.Points = $poly
    }
    $max
}

# ---------------------------------------------------------------- static info
$S  = @{ Sw = [Diagnostics.Stopwatch]::StartNew(); LastT = 0.0; Tick = 0; NCpu = [Environment]::ProcessorCount
         Logged = New-Object 'System.Collections.Generic.HashSet[string]'; Rng = New-Object Random
         Boot = (Get-Date); MaxMhz = 0; NetPrev = $null; DiskRows = @{}; DiskKey = ''
         Cmd = 'watch -n1 ./sysmon --leet'; Typed = 0; Blink = 0 }
$UI = @{}

$osName = 'Windows'; $build = ''
try {
    $os = Get-CimInstance Win32_OperatingSystem
    $S.Boot = $os.LastBootUpTime
    $osName = $os.Caption -replace '^Microsoft\s+', ''
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $build = "$($cv.CurrentBuild).$($cv.UBR)"
} catch { Write-Log "os info: $_" }

$cpuName = 'cpu'; $cores = 0
try {
    $cpus = @(Get-CimInstance Win32_Processor)
    $S.MaxMhz = $cpus[0].MaxClockSpeed
    $cores = ($cpus | Measure-Object NumberOfCores -Sum).Sum
    $cpuName = ($cpus[0].Name -replace '\((R|TM)\)', '' -replace '@.*$', '' -replace '\d+-Core Processor', '' `
                -replace '\bCPU\b', '' -replace '\bProcessor\b', '' -replace '\s+', ' ').Trim()
} catch { Write-Log "cpu info: $_" }

# ---------------------------------------------------------------- counters
function New-Counter([string]$cat, [string]$name, [string]$inst = '') {
    try { $c = New-Object Diagnostics.PerformanceCounter($cat, $name, $inst, $true); [void]$c.NextValue(); $c }
    catch { Write-Log "counter $cat\$name\$inst : $($_.Exception.Message)"; $null }
}
function Read-Counter($c) { if ($c) { try { [double]$c.NextValue() } catch { 0.0 } } else { 0.0 } }

$K = @{}
$K.Cpu = New-Counter 'Processor Information' '% Processor Utility' '_Total'
if (-not $K.Cpu) { $K.Cpu = New-Counter 'Processor' '% Processor Time' '_Total' }
$K.Perf    = New-Counter 'Processor Information' '% Processor Performance' '_Total'
$K.Commit  = New-Counter 'Memory' 'Committed Bytes'
$K.Limit   = New-Counter 'Memory' 'Commit Limit'
$K.DRead   = New-Counter 'PhysicalDisk' 'Disk Read Bytes/sec' '_Total'
$K.DWrite  = New-Counter 'PhysicalDisk' 'Disk Write Bytes/sec' '_Total'
$K.DIdle   = New-Counter 'PhysicalDisk' '% Idle Time' '_Total'
$K.Threads = New-Counter 'System' 'Threads'
$K.Cores = @()
try {
    $inst = (New-Object Diagnostics.PerformanceCounterCategory('Processor')).GetInstanceNames() |
            Where-Object { $_ -ne '_Total' } | Sort-Object { [int]$_ }
    $K.Cores = @(foreach ($i in $inst) { New-Counter 'Processor' '% Processor Time' $i })
} catch { Write-Log "core counters: $_" }
$ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo

# ---------------------------------------------------------------- build UI
# header
$hdr = New-Object Windows.Controls.Grid; Add-Cols $hdr '*', 'auto'
$left = New-Object Windows.Controls.StackPanel
$UI.Clock = New-Text '--:--:--' $B.White 38; $UI.Clock.FontWeight = [Windows.FontWeights]::Light; $UI.Clock.Margin = Th -2 -8 0 -2
$UI.Date  = New-Text '' $B.Cyan 11
[void]$left.Children.Add($UI.Clock); [void]$left.Children.Add($UI.Date)
$right = New-Object Windows.Controls.StackPanel; $right.Margin = Th 0 2 0 0
$tag = New-Text ''; $tag.HorizontalAlignment = 'Right'; $tag.FontWeight = [Windows.FontWeights]::Bold
[void](Add-Run $tag '[' $B.Dim); [void](Add-Run $tag 'h4xmon' $B.Pink); [void](Add-Run $tag ']' $B.Dim)
$hostTb = New-Text $env:COMPUTERNAME.ToLower() $B.Green 15; $hostTb.FontWeight = [Windows.FontWeights]::Bold; $hostTb.HorizontalAlignment = 'Right'
$UI.Up = New-Text '' $B.Dim; $UI.Up.HorizontalAlignment = 'Right'
foreach ($e in $tag, $hostTb, $UI.Up) { [void]$right.Children.Add($e) }
[void]$hdr.Children.Add($left); [void]$hdr.Children.Add((Set-Col $right 1)); [void]$Root.Children.Add($hdr)
Add-Glow $hdr

$prompt = New-Text ''; $prompt.Margin = Th 0 8 0 0
[void](Add-Run $prompt "$($env:USERNAME.ToLower())@$($env:COMPUTERNAME.ToLower())" $B.Green)
[void](Add-Run $prompt ':~# ' $B.White)
$UI.CmdRun = Add-Run $prompt '' $B.Dim
$UI.Cursor = Add-Run $prompt ([string][char]0x2588) $B.Green
[void]$Root.Children.Add($prompt)
$osTb = New-Text ''
[void](Add-Run $osTb 'sys ' $B.Dim); [void](Add-Run $osTb $osName $B.Green); [void](Add-Run $osTb "  b$build" $B.Dim)
[void]$Root.Children.Add($osTb)

# cpu
$UI.CpuSec = New-Section 'CPU'
$l = New-Split $Root
[void](Add-Run $l.L $cpuName $B.Green)
[void](Add-Run $l.R ('{0}c/{1}t' -f $cores, $S.NCpu) $B.Dim)
$l = New-Split $Root
[void](Add-Run $l.L 'freq ' $B.Dim); $UI.Freq = Add-Run $l.L '' $B.Cyan
[void](Add-Run $l.L '  procs ' $B.Dim); $UI.NProcs = Add-Run $l.L '' $B.White
[void](Add-Run $l.R 'thr ' $B.Dim); $UI.Thr = Add-Run $l.R '' $B.White
$UI.CpuGraph = New-Graph $Root 44 @($Hex.Green)
$ug = New-Object Windows.Controls.Primitives.UniformGrid
$ug.Columns = [math]::Max(1, [math]::Min($K.Cores.Count, 16)); $ug.Margin = Th -1 2 -1 0
$coreH = if ($K.Cores.Count -gt 16) { 10 } else { 14 }
$UI.CoreBars = @(foreach ($c in $K.Cores) {
    $cell = New-Object Windows.Controls.Grid; $cell.Height = $coreH; $cell.Margin = Th 1 1 1 1
    $tr = New-Object Windows.Shapes.Rectangle; $tr.Fill = $B.Faint
    $f = New-Object Windows.Shapes.Rectangle; $f.VerticalAlignment = 'Bottom'; $f.Height = 0; $f.Fill = $B.Green
    [void]$cell.Children.Add($tr); [void]$cell.Children.Add($f); [void]$ug.Children.Add($cell); $f
})
[void]$Root.Children.Add($ug)

# memory
$UI.MemSec = New-Section 'MEM'
$l = New-Split $Root
[void](Add-Run $l.L 'used ' $B.Dim); $UI.MemUsed = Add-Run $l.L '' $B.White; $UI.MemTot = Add-Run $l.L '' $B.Dim
[void](Add-Run $l.R 'free ' $B.Dim); $UI.MemFree = Add-Run $l.R '' $B.Green
$UI.MemBar = New-Bar $Root 7
$l = New-Split $Root
[void](Add-Run $l.L 'commit ' $B.Dim); $UI.Commit = Add-Run $l.L '' $B.White
$UI.CommitPct = $l.R
$UI.MemGraph = New-Graph $Root 28 @($Hex.Cyan)

# disks
$UI.DiskSec = New-Section 'DISK'
$UI.Drives = New-Object Windows.Controls.StackPanel; [void]$Root.Children.Add($UI.Drives)
$l = New-Split $Root; $l.UI.Margin = Th 0 2 0 0
[void](Add-Run $l.L 'read ' $B.Dim); $UI.DRead = Add-Run $l.L '' $B.Cyan
[void](Add-Run $l.R 'write ' $B.Dim); $UI.DWrite = Add-Run $l.R '' $B.Pink
$UI.DiskGraph = New-Graph $Root 26 @($Hex.Cyan, $Hex.Pink)

# network
$UI.NetSec = New-Section 'NET'
$l = New-Split $Root
[void](Add-Run $l.L ([string][char]0x25BC + ' ') $B.Cyan); $UI.Down = Add-Run $l.L '' $B.White
[void](Add-Run $l.L ('   ' + [char]0x25B2 + ' ') $B.Pink); $UI.UpR = Add-Run $l.L '' $B.White
$UI.Ip = $l.R; $UI.Ip.Foreground = $B.Dim
$UI.NetGraph = New-Graph $Root 30 @($Hex.Cyan, $Hex.Pink)
$l = New-Split $Root
[void](Add-Run $l.L 'rx ' $B.Dim); $UI.RxTot = Add-Run $l.L '' $B.Green
[void](Add-Run $l.L '  tx ' $B.Dim); $UI.TxTot = Add-Run $l.L '' $B.Green
$UI.NetScale = $l.R; $UI.NetScale.Foreground = $B.Dim

# top processes
$UI.TopSec = New-Section 'TOP'
$UI.TopSec.Title.Cursor = [Windows.Input.Cursors]::Hand
$UI.TopSec.Title.ToolTip = 'click: sort by cpu / mem'
$tbl = New-Object Windows.Controls.Grid; Add-Cols $tbl '50', '*', '52', '58'
$UI.ProcRows = @()
for ($r = 0; $r -le $TopN; $r++) {
    $rd = New-Object Windows.Controls.RowDefinition; $rd.Height = [Windows.GridLength]::Auto; $tbl.RowDefinitions.Add($rd)
    $row = @{}
    if ($r -gt 0) {
        $bg = New-Object Windows.Shapes.Rectangle; $bg.Fill = $B.RowBg; $bg.HorizontalAlignment = 'Left'; $bg.Width = 0; $bg.Margin = Th 0 1 0 1
        [Windows.Controls.Grid]::SetRow($bg, $r); [Windows.Controls.Grid]::SetColumnSpan($bg, 4); [void]$tbl.Children.Add($bg)
        $row.Bg = $bg
    }
    $cells = 'Pid', 'Name', 'Cpu', 'Mem'
    for ($c = 0; $c -lt 4; $c++) {
        $t = New-Text '' $(if ($r -eq 0) { $B.Dim } else { $B.Green })
        $t.Margin = Th 2 1 2 1; $t.TextTrimming = 'CharacterEllipsis'
        if ($c -ge 2) { $t.TextAlignment = 'Right' }
        [Windows.Controls.Grid]::SetRow($t, $r); [void]$tbl.Children.Add((Set-Col $t $c))
        $row[$cells[$c]] = $t
    }
    if ($r -eq 0) { $row.Pid.Text = 'PID'; $row.Name.Text = 'NAME'; $row.Cpu.Text = 'CPU%'; $row.Mem.Text = 'MEM' }
    else { $row.Name.Foreground = $B.White; $UI.ProcRows += [pscustomobject]$row }
    if ($r -eq 0) { $UI.ProcHdr = [pscustomobject]$row }
}
[void]$Root.Children.Add($tbl)

# footer ticker
$foot = New-Split $Root; $foot.UI.Margin = Th 0 10 0 0
$UI.Hexes = $foot.L; $UI.Hexes.Foreground = $B.Faint
$foot.R.Foreground = $B.Dim; $foot.R.Text = '[rclick]'

# ---------------------------------------------------------------- updaters
function Invoke-Safe([string]$name, [scriptblock]$sb) {
    try { & $sb } catch { $m = "$name : $($_.Exception.Message)"; if ($S.Logged.Add($m)) { Write-Log $m } }
}

function Update-Sort {
    $UI.TopSec.TitleRun.Text = "TOP // $($Cfg.SortBy)"
    $UI.ProcHdr.Cpu.Foreground = if ($Cfg.SortBy -eq 'cpu') { $B.Cyan } else { $B.Dim }
    $UI.ProcHdr.Mem.Foreground = if ($Cfg.SortBy -eq 'mem') { $B.Cyan } else { $B.Dim }
}

function Update-Clock {
    $d = Get-Date
    $UI.Clock.Text = $d.ToString('HH:mm:ss')
    $UI.Date.Text = $d.ToString('ddd dd MMM yyyy').ToUpper()
    $u = $d - $S.Boot
    $UI.Up.Text = 'up {0}d {1:00}:{2:00}:{3:00}' -f $u.Days, $u.Hours, $u.Minutes, $u.Seconds
    $UI.Hexes.Text = '0x' + ((1..6 | ForEach-Object { '{0:x4}' -f $S.Rng.Next(65536) }) -join ':')
}

function Update-Cpu {
    $tot = [math]::Min(100, (Read-Counter $K.Cpu))
    $UI.CpuSec.Value.Text = '{0,5:0.0}%' -f $tot
    $UI.CpuSec.Value.Foreground = Get-Level $tot
    [void](Push-Graph $UI.CpuGraph @($tot) 100)
    for ($i = 0; $i -lt $K.Cores.Count; $i++) {
        $v = [math]::Min(100, (Read-Counter $K.Cores[$i]))
        $f = $UI.CoreBars[$i]; $f.Fill = Get-Level $v
        Start-Anim $f ([Windows.FrameworkElement]::HeightProperty) ($coreH * $v / 100)
    }
    if ($K.Perf -and $S.MaxMhz) { $UI.Freq.Text = '{0:0.00}GHz' -f ((Read-Counter $K.Perf) * $S.MaxMhz / 100000) }
    $th = Read-Counter $K.Threads
    $UI.Thr.Text = if ($th -ge 1000) { '{0:0.0}k' -f ($th / 1000) } else { '{0:0}' -f $th }
}

function Update-Mem {
    $tot = [double]$ci.TotalPhysicalMemory; $free = [double]$ci.AvailablePhysicalMemory
    $used = $tot - $free; $pct = 100 * $used / $tot
    $UI.MemSec.Value.Text = '{0,5:0.0}%' -f $pct; $UI.MemSec.Value.Foreground = Get-Level $pct
    $UI.MemUsed.Text = Format-Bytes $used; $UI.MemTot.Text = ' / ' + (Format-Bytes $tot); $UI.MemFree.Text = Format-Bytes $free
    Set-Bar $UI.MemBar $pct
    $cm = Read-Counter $K.Commit; $lim = Read-Counter $K.Limit
    if ($lim -gt 0) {
        $UI.Commit.Text = '{0} / {1}' -f (Format-Bytes $cm), (Format-Bytes $lim)
        $cp = 100 * $cm / $lim; $UI.CommitPct.Text = '{0:0}%' -f $cp; $UI.CommitPct.Foreground = Get-Level $cp
    }
    [void](Push-Graph $UI.MemGraph @($pct) 100)
}

function Update-DiskIo {
    $r = Read-Counter $K.DRead; $w = Read-Counter $K.DWrite
    $act = [math]::Max(0, [math]::Min(100, 100 - (Read-Counter $K.DIdle)))
    $UI.DiskSec.Value.Text = 'act {0,3:0}%' -f $act; $UI.DiskSec.Value.Foreground = Get-Level $act
    $UI.DRead.Text = (Format-Bytes $r) + '/s'; $UI.DWrite.Text = (Format-Bytes $w) + '/s'
    [void](Push-Graph $UI.DiskGraph @($r, $w))
}

function Update-Drives {
    $drives = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and $_.DriveType -in 'Fixed', 'Removable', 'Network' })
    $key = ($drives | ForEach-Object Name) -join '|'
    if ($key -ne $S.DiskKey) {     # drive set changed: rebuild rows
        $S.DiskKey = $key; $S.DiskRows = @{}; $UI.Drives.Children.Clear()
        foreach ($d in $drives) {
            $sp = New-Split $UI.Drives
            $nm = Add-Run $sp.L $d.Name.TrimEnd('\') $B.White; $nm.FontWeight = [Windows.FontWeights]::Bold
            [void](Add-Run $sp.L (' ' + $d.DriveFormat.ToLower() + ' ') $B.Dim)
            [void](Add-Run $sp.L $d.VolumeLabel $B.Green)
            $S.DiskRows[$d.Name] = [pscustomobject]@{ Info = $sp.R; Bar = (New-Bar $UI.Drives 5) }
        }
    }
    foreach ($d in $drives) {
        $row = $S.DiskRows[$d.Name]; if (-not $row) { continue }
        $used = [double]$d.TotalSize - $d.TotalFreeSpace; $pct = 100 * $used / [math]::Max(1.0, [double]$d.TotalSize)
        $row.Info.Inlines.Clear()
        [void](Add-Run $row.Info ('{0}/{1} ' -f (Format-Bytes $used), (Format-Bytes $d.TotalSize)) $B.Dim)
        [void](Add-Run $row.Info ('{0,3:0}%' -f $pct) (Get-Level $pct 75 90))
        Set-Bar $row.Bar $pct (Get-Level $pct 75 90)
    }
}

function Update-NetIfaces {
    $ifs = @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object {
        $_.OperationalStatus -eq 'Up' -and $_.NetworkInterfaceType -notin 'Loopback', 'Tunnel' })
    # count only adapters with an IPv4 gateway (skips Hyper-V/WSL internal switches that double-count)
    $gw = @($ifs | Where-Object { @($_.GetIPProperties().GatewayAddresses | Where-Object {
        $_.Address.AddressFamily -eq 'InterNetwork' -and $_.Address.ToString() -ne '0.0.0.0' }).Count -gt 0 })
    $S.Ifs = if ($gw.Count) { $gw } else { $ifs }
    $S.NetPrev = $null
    if ($S.Ifs.Count) {
        $p = $S.Ifs[0]
        $ip = $p.GetIPProperties().UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
        $UI.NetSec.Value.Text = $p.Name.ToLower()
        $UI.Ip.Text = if ($ip) { $ip.Address.ToString() } else { '' }
    } else { $UI.NetSec.Value.Text = 'offline'; $UI.Ip.Text = '' }
}

function Update-Net([double]$dt) {
    $rx = 0.0; $tx = 0.0
    foreach ($i in $S.Ifs) { $st = $i.GetIPStatistics(); $rx += $st.BytesReceived; $tx += $st.BytesSent }
    $dr = 0.0; $du = 0.0
    if ($S.NetPrev) { $dr = [math]::Max(0, ($rx - $S.NetPrev[0]) / $dt); $du = [math]::Max(0, ($tx - $S.NetPrev[1]) / $dt) }
    $S.NetPrev = @($rx, $tx)
    $UI.Down.Text = (Format-Bytes $dr) + '/s'; $UI.UpR.Text = (Format-Bytes $du) + '/s'
    $UI.RxTot.Text = Format-Bytes $rx; $UI.TxTot.Text = Format-Bytes $tx
    $max = Push-Graph $UI.NetGraph @($dr, $du)
    $UI.NetScale.Text = 'scale ' + (Format-Bytes $max) + '/s'
}

function Update-Procs {
    $key = $Cfg.SortBy
    $top = [H4x.Sampler]::Top($TopN, ($key -eq 'mem'))
    $n = [H4x.Sampler]::Count
    $UI.TopSec.Value.Text = "$n procs"; $UI.NProcs.Text = $n
    $maxv = if ($top.Count) { [math]::Max(1e-9, $top[0].$key) } else { 1 }
    for ($i = 0; $i -lt $TopN; $i++) {
        $r = $UI.ProcRows[$i]
        if ($i -lt $top.Count) {
            $p = $top[$i]
            $r.Pid.Text = $p.Id; $r.Name.Text = $p.Name
            $r.Cpu.Text = '{0:0.0}' -f $p.cpu; $r.Cpu.Foreground = Get-Level $p.cpu 10 25
            $r.Mem.Text = Format-Bytes $p.mem
            $r.Mem.Foreground = if ($p.mem -ge 2GB) { $B.Red } elseif ($p.mem -ge 512MB) { $B.Amber } else { $B.Green }
            Start-Anim $r.Bg ([Windows.FrameworkElement]::WidthProperty) ($W * $p.$key / $maxv)
        } else { $r.Pid.Text = ''; $r.Name.Text = ''; $r.Cpu.Text = ''; $r.Mem.Text = ''; $r.Bg.Width = 0 }
    }
}

function Invoke-Tick {
    $now = $S.Sw.Elapsed.TotalSeconds
    $dt = [math]::Max(0.05, $now - $S.LastT); $S.LastT = $now
    if ($S.Tick % 10 -eq 0) {
        Invoke-Safe 'drives' { Update-Drives }
        Invoke-Safe 'ifaces' { Update-NetIfaces }
        [H4x.Sampler]::ResetDenied()   # PIDs get reused
    }
    Invoke-Safe 'clock' { Update-Clock }
    Invoke-Safe 'cpu'   { Update-Cpu }
    Invoke-Safe 'mem'   { Update-Mem }
    Invoke-Safe 'disk'  { Update-DiskIo }
    Invoke-Safe 'net'   { Update-Net $dt }
    Invoke-Safe 'procs' { Update-Procs }
    $S.Tick++
}

# ---------------------------------------------------------------- window behaviour
$hwnd = [IntPtr]::Zero
function Send-ToBottom {
    if ($hwnd -ne [IntPtr]::Zero -and -not $win.Topmost) {
        [void][H4x.Native]::SetWindowPos($hwnd, [IntPtr]1, 0, 0, 0, 0, 0x13)   # HWND_BOTTOM, NOSIZE|NOMOVE|NOACTIVATE
    }
}
function Set-DefaultPos {
    $wa = [Windows.SystemParameters]::WorkArea
    $win.Left = $wa.Right - $win.Width - 16; $win.Top = $wa.Top + 16
}

$win.Add_SourceInitialized({
    $script:hwnd = (New-Object Windows.Interop.WindowInteropHelper($win)).Handle
    $ex = [H4x.Native]::GetWindowLongPtr($hwnd, -20).ToInt64()
    $ex = ($ex -bor 0x80) -band (-bnot 0x40000)          # WS_EX_TOOLWINDOW, drop APPWINDOW: hide from Alt+Tab
    [void][H4x.Native]::SetWindowLongPtr($hwnd, -20, [IntPtr]$ex)
    Send-ToBottom
})
$win.Add_Activated({ Send-ToBottom })
$win.Add_MouseLeftButtonDown({
    try { $win.DragMove() } catch {}
    $Cfg.Left = $win.Left; $Cfg.Top = $win.Top; Save-Config; Send-ToBottom
})
$win.Add_MouseWheel({
    param($s, $e)
    $win.Opacity = [math]::Round([math]::Max(0.25, [math]::Min(1, $win.Opacity + [math]::Sign($e.Delta) * 0.05)), 2)
    $Cfg.Opacity = $win.Opacity; Save-Config
})
$UI.TopSec.Title.Add_MouseLeftButtonDown({
    param($s, $e)
    $Cfg.SortBy = if ($Cfg.SortBy -eq 'cpu') { 'mem' } else { 'cpu' }
    Update-Sort; Save-Config; $e.Handled = $true
})

# context menu
$menu = New-Object Windows.Controls.ContextMenu
$menu.Background = New-Brush '#F0050C09'; $menu.Foreground = $B.Green; $menu.BorderBrush = $B.Dim
$menu.FontFamily = $win.FontFamily
function Add-MenuItem([string]$header, [scriptblock]$onClick, [bool]$checkable = $false, [bool]$checked = $false) {
    $mi = New-Object Windows.Controls.MenuItem
    $mi.Header = $header; $mi.IsCheckable = $checkable; $mi.IsChecked = $checked; $mi.Foreground = $B.Green
    $mi.Add_Click($onClick); [void]$menu.Items.Add($mi); $mi
}
[void](Add-MenuItem 'pin on top' { param($s) $win.Topmost = $s.IsChecked; $Cfg.Topmost = $s.IsChecked; Save-Config; Send-ToBottom } $true ([bool]$Cfg.Topmost))
[void](Add-MenuItem 'sort by cpu / mem' { $Cfg.SortBy = if ($Cfg.SortBy -eq 'cpu') { 'mem' } else { 'cpu' }; Update-Sort; Save-Config })
[void](Add-MenuItem 'start with windows' {
    param($s)
    try {
        if ($s.IsChecked) {
            $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($StartupLnk)
            $lnk.TargetPath = (Get-Process -Id $PID).Path
            $lnk.Arguments = "-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`""
            $lnk.WorkingDirectory = $PSScriptRoot; $lnk.WindowStyle = 7; $lnk.Save()
        } else { Remove-Item $StartupLnk -ErrorAction SilentlyContinue }
    } catch { Write-Log "autostart: $_" }
} $true (Test-Path $StartupLnk))
[void](Add-MenuItem 'reset position' { Set-DefaultPos; $Cfg.Left = $null; $Cfg.Top = $null; Save-Config })
[void]$menu.Items.Add((New-Object Windows.Controls.Separator))
[void](Add-MenuItem 'exit' { $win.Close() })
$win.ContextMenu = $menu

# placement
$win.Topmost = [bool]$Cfg.Topmost
$win.Opacity = [double]$Cfg.Opacity
$vs = @{ L = [Windows.SystemParameters]::VirtualScreenLeft; T = [Windows.SystemParameters]::VirtualScreenTop }
$vs.R = $vs.L + [Windows.SystemParameters]::VirtualScreenWidth; $vs.B = $vs.T + [Windows.SystemParameters]::VirtualScreenHeight
if ($null -ne $Cfg.Left -and $Cfg.Left -ge $vs.L -and $Cfg.Left -lt $vs.R - 40 -and $Cfg.Top -ge $vs.T -and $Cfg.Top -lt $vs.B - 40) {
    $win.Left = $Cfg.Left; $win.Top = $Cfg.Top
} else { Set-DefaultPos }

# ---------------------------------------------------------------- timers
$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds($IntervalMs)
$timer.Add_Tick({ Invoke-Tick })

$fx = New-Object Windows.Threading.DispatcherTimer      # typing prompt + blinking cursor
$fx.Interval = [TimeSpan]::FromMilliseconds(90)
$fx.Add_Tick({
    if ($S.Typed -lt $S.Cmd.Length) { $S.Typed++; $UI.CmdRun.Text = $S.Cmd.Substring(0, $S.Typed) }
    $S.Blink++
    if ($S.Blink % 6 -eq 0) { $UI.Cursor.Foreground = if ($UI.Cursor.Foreground -eq $B.Green) { [Windows.Media.Brushes]::Transparent } else { $B.Green } }
})

$win.Add_Closed({
    $timer.Stop(); $fx.Stop()
    foreach ($c in @($K.Values) + $K.Cores) { if ($c -is [Diagnostics.PerformanceCounter]) { $c.Dispose() } }
    $mutex.ReleaseMutex()
})

Update-Sort
Invoke-Tick
$timer.Start(); $fx.Start()
[void]$win.ShowDialog()
