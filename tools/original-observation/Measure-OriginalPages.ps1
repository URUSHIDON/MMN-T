[CmdletBinding(DefaultParameterSetName='Observe')]
param(
    [Parameter(Mandatory,ParameterSetName='Observe')][string]$ZipPath,
    [Parameter(ParameterSetName='Observe')][switch]$LayoutSweep,
    [Parameter(ParameterSetName='Observe')][switch]$DistanceSweep,
    [Parameter(ParameterSetName='Observe')][switch]$NextBatch,
    [Parameter(ParameterSetName='Observe')][switch]$LayoutBatch,
    [Parameter(ParameterSetName='Observe')][switch]$LayoutRetry,
    [Parameter(ParameterSetName='Observe')][switch]$StartupLayout,
    [Parameter(ParameterSetName='Observe')][switch]$WheelSweep,
    [Parameter(ParameterSetName='Observe')][switch]$WheelTiming,
    [Parameter(ParameterSetName='Observe')][switch]$FourthInput,
    [Parameter(ParameterSetName='Observe')][switch]$SmoothBoundary,
    [Parameter(ParameterSetName='Observe')][switch]$ReturnSweep,
    [Parameter(ParameterSetName='Observe')][switch]$SpreadRetry,
    [Parameter(ParameterSetName='Observe')][switch]$SpreadSteps,
    [Parameter(ParameterSetName='Observe')][switch]$GestureSweep,
    [Parameter(ParameterSetName='Observe')][switch]$FollowUp,
    [Parameter(ParameterSetName='Observe')][switch]$AllStudies,
    [Parameter(Mandatory,ParameterSetName='SelfTest')][switch]$SelfTest
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$selected = @($LayoutRetry,$LayoutBatch,$NextBatch,$DistanceSweep,$FollowUp,$SpreadSteps,$SpreadRetry,$ReturnSweep,$SmoothBoundary,$FourthInput,$WheelTiming,$WheelSweep,$LayoutSweep,$StartupLayout,$GestureSweep,$AllStudies) | Where-Object { $_ }
if (@($selected).Count -gt 1) { throw 'Choose one sweep or AllStudies' }
if ($NextBatch) { $DistanceSweep = $true }
if ($SpreadSteps -or $SpreadRetry) { $ReturnSweep = $true }
if ($SmoothBoundary) { $FourthInput = $true }
if ($FourthInput) { $WheelTiming = $true }
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
if (-not ('OriginalProbe' -as [type])) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class OriginalProbe {
    [StructLayout(LayoutKind.Sequential)]
    public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr w, out Rect rect);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr w);
    [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint key, uint type);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr w, uint msg, IntPtr key, IntPtr data);
    public static IntPtr WheelParam(int delta) {
        if (delta != -120 && delta != 120) throw new ArgumentOutOfRangeException("delta");
        return (IntPtr)(delta << 16);
    }
    public static void Wheel(IntPtr window, int delta) {
        Rect area;
        if (GetForegroundWindow() != window || !GetWindowRect(window, out area))
            throw new InvalidOperationException("Viewer lost focus");
        int x = (area.Left + area.Right) / 2, y = (area.Top + area.Bottom) / 2;
        int point = (x & 65535) | (y << 16);
        if (!PostMessage(window, 0x020A, WheelParam(delta), (IntPtr)point))
            throw new InvalidOperationException("Wheel message failed");
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct Point { public int X, Y; }
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr w, uint flag);
    [DllImport("user32.dll")] private static extern bool ScreenToClient(IntPtr w, ref Point point);
    private static IntPtr Pack(Point point) {
        return (IntPtr)((point.X & 65535) | (point.Y << 16));
    }
    // Report the measured interval between the middle two move messages.
    // No global mouse injection or cursor repositioning.
    public static int DelayBeforeMove(int step, int pauseMs) {
        return step == 11 && pauseMs > 0 ? pauseMs : 10;
    }
    public static double DragRight(IntPtr window, int pauseMs) {
        Rect rect;
        if (GetForegroundWindow() != window || !GetWindowRect(window, out rect))
            throw new InvalidOperationException("Viewer lost focus");
        Point point = new Point { X = (rect.Left + rect.Right) / 2 - 80, Y = (rect.Top + rect.Bottom) / 2 };
        IntPtr target = WindowFromPoint(point);
        Point end = new Point { X = point.X + 160, Y = point.Y };
        if (target == IntPtr.Zero || GetAncestor(target, 2) != window ||
            WindowFromPoint(end) != target || !ScreenToClient(target, ref point))
            throw new InvalidOperationException("Drag must stay inside the viewer");
        var clock = System.Diagnostics.Stopwatch.StartNew();
        double middle = 0, gap = 0;
        if (!PostMessage(target, 0x204, (IntPtr)2, Pack(point)))
            throw new InvalidOperationException("Right press failed");
        try {
            for (int step = 1; step <= 20; step++) {
                System.Threading.Thread.Sleep(DelayBeforeMove(step, pauseMs));
                if (GetForegroundWindow() != window || GetAncestor(target, 2) != window)
                    throw new InvalidOperationException("Drag target changed");
                point.X += 8;
                if (!PostMessage(target, 0x200, (IntPtr)2, Pack(point)))
                    throw new InvalidOperationException("Mouse move failed");
                if (step == 10) middle = clock.Elapsed.TotalMilliseconds;
                if (step == 11) gap = clock.Elapsed.TotalMilliseconds - middle;
            }
        } finally {
            if (GetAncestor(target, 2) == window && !PostMessage(target, 0x205, IntPtr.Zero, Pack(point)))
                throw new InvalidOperationException("Right release failed");
        }
        return Math.Round(gap, 2);
    }
    public static bool CenterInput(IntPtr window, bool click, int delta) {
        Rect rect;
        if (GetForegroundWindow() != window || !GetWindowRect(window, out rect))
            throw new InvalidOperationException("Viewer lost focus");
        Point p = new Point { X=(rect.Left+rect.Right)/2, Y=(rect.Top+rect.Bottom)/2 };
        IntPtr target = WindowFromPoint(p);
        if (target == IntPtr.Zero || GetAncestor(target, 2) != window)
            throw new InvalidOperationException("Center outside viewer");
        if (click) {
            if (!ScreenToClient(target, ref p) ||
                !PostMessage(target, 0x204, (IntPtr)2, Pack(p)) ||
                !PostMessage(target, 0x205, IntPtr.Zero, Pack(p)))
                throw new InvalidOperationException("Click failed");
        } else if (!PostMessage(target, 0x20A, WheelParam(delta), Pack(p))) {
            throw new InvalidOperationException("Wheel failed");
        }
        return target != window;
    }
    public static void Press(IntPtr window, int key) {
        int data = 1 | ((int)MapVirtualKey((uint)key, 0) << 16);
        if (key >= 33 && key <= 40) data |= 1 << 24;
        if (!PostMessage(window, 256, (IntPtr)key, (IntPtr)data) ||
            !PostMessage(window, 257, (IntPtr)key, (IntPtr)(data | unchecked((int)0xc0000000))))
            throw new InvalidOperationException("Key message failed");
    }
}
'@
}

$colors = @('Crimson','RoyalBlue','SeaGreen','DarkOrange','DarkViolet','Teal','DeepPink')
function New-ProbePages([string]$Directory, [int]$FifthWidth = 360, [int]$SixthWidth = 0) {
    [void][IO.Directory]::CreateDirectory($Directory)
    for ($i=0; $i -lt $colors.Count; $i++) {
        $width, $height = 300, 420
        if ($i -eq 3) { $width, $height = 600, 300 }
        if ($i -eq 4) { $width, $height = $FifthWidth, 360 }
        if ($i -eq 5 -and $SixthWidth) { $width, $height = $SixthWidth, 360 }
        $image = [Drawing.Bitmap]::new($width,$height)
        $canvas = [Drawing.Graphics]::FromImage($image)
        $font = [Drawing.Font]::new('Arial',48)
        try {
            $canvas.Clear([Drawing.Color]::FromName($colors[$i]))
            $canvas.DrawString([string]($i+1),$font,[Drawing.Brushes]::White,80,100)
            $image.Save((Join-Path $Directory ('{0:D2}.bmp' -f ($i+1))),[Drawing.Imaging.ImageFormat]::Bmp)
        } finally { $font.Dispose(); $canvas.Dispose(); $image.Dispose() }
    }
}

function Get-PageHints([Drawing.Bitmap]$Image,[Drawing.Color[]]$Palette,[hashtable]$Bounds) {
    if (!$Palette) { $Palette = @($colors | ForEach-Object { [Drawing.Color]::FromName($_) }) }
    $lookup = @{}
    for ($i=0; $i -lt $Palette.Count; $i++) {
        $lookup[$Palette[$i].ToArgb()] = $i+1
    }
    $hits = @{}
    for ($x=5; $x -lt $Image.Width; $x+=12) {
        for ($y=5; $y -lt $Image.Height; $y+=12) {
            $page = $lookup[$Image.GetPixel($x,$y).ToArgb()]
            if ($null -eq $page) { continue }
            if (!$hits.ContainsKey($page)) { $hits[$page] = @{Samples=0; Sum=0; Left=$x; Right=$x} }
            $hits[$page].Right = $x
            $hits[$page].Samples++
            $hits[$page].Sum += $x
        }
    }
    $ids = @($hits.Keys | Where-Object { $hits[$_].Samples -ge 12 } |
        Sort-Object { $hits[$_].Sum / $hits[$_].Samples })
    if ($null -ne $Bounds) {
        $Bounds.Width = $Image.Width
        $Bounds.Samples = @($ids | ForEach-Object { '{0}:{1}-{2}' -f $_,$hits[$_].Left,$hits[$_].Right }) -join '/'
    }
    $ids -join ','
}

function Save-Frame([IntPtr]$Window,[string]$Path,[switch]$Wheel,[switch]$Multi,[switch]$Distance,[hashtable]$Bounds) {
    $rect = New-Object OriginalProbe+Rect
    if ([OriginalProbe]::GetForegroundWindow() -ne $Window -or
        ![OriginalProbe]::GetWindowRect($Window,[ref]$rect)) { throw 'Viewer lost focus' }
    $image = [Drawing.Bitmap]::new(($rect.Right-$rect.Left),($rect.Bottom-$rect.Top))
    $canvas = [Drawing.Graphics]::FromImage($image)
    try {
        $canvas.CopyFromScreen($rect.Left,$rect.Top,0,0,$image.Size)
        if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Focus changed' }
        $image.Save($Path,[Drawing.Imaging.ImageFormat]::Png)
        if ($Wheel) { Get-WheelPosition $image -Multi:$Multi }
        elseif ($Distance) { Get-PageHints $image (Get-DistancePalette) $Bounds }
        else { Get-PageHints $image }
    } finally { $canvas.Dispose(); $image.Dispose() }
}

# Independent synthetic images: 42 exact RGB markers, distinct from ordinary UI backgrounds.
function Get-DistancePalette {
    foreach ($index in 0..41) {
        [Drawing.Color]::FromArgb((32 + ($index % 7)*28),(32 + [int][Math]::Floor($index/7)*28),173)
    }
}

function New-DistancePages([string]$Directory,[int]$Count,[bool]$Mixed=$false) {
    if ($Count -notin 2,3,4,8,9,39,40,41,42) { throw 'Unsupported page count' }
    [void][IO.Directory]::CreateDirectory($Directory)
    $palette = @(Get-DistancePalette)
    foreach ($page in 1..$Count) {
        $image = if ($Mixed -and $page -in 3,6) { [Drawing.Bitmap]::new(480,300) }
                 else { [Drawing.Bitmap]::new(300,420) }
        $canvas = [Drawing.Graphics]::FromImage($image)
        $font = [Drawing.Font]::new('Arial',48)
        try {
            $canvas.Clear($palette[$page-1])
            $canvas.DrawString([string]$page,$font,[Drawing.Brushes]::White,80,100)
            $image.Save((Join-Path $Directory ('{0:D2}.bmp' -f $page)),[Drawing.Imaging.ImageFormat]::Bmp)
        } finally { $font.Dispose(); $canvas.Dispose(); $image.Dispose() }
    }
}

function Get-LayoutRetryCases {
    # One setting per trial, with the same standard profile and command swaps as 08.
    foreach ($row in @(
        'shift1,9,2,3,DoorPage,1','shift2,9,2,3,DoorPage,2',
        'evenBase,8,2,1,none,0','even1,8,2,1,DoorPage,1','even2,8,2,1,DoorPage,2',
        'mixedSingle,9,2,1,Auto1Page,1','mixedShift,9,2,3,Auto1Page,1',
        'mixedRatio,9,2,9,Auto1Page,1',
        'tiny2,2,1,9,Distance4,2','tiny3,3,1,9,Distance4,3',
        'tinySpread,3,2,9,Distance4,3','tiny4,4,1,9,Distance4,5'
    )) {
        $label,$count,$size,$id,$setting,$value = $row.Split(',')
        [pscustomobject]@{
            Name='standard'; Mode="layout09-$label"; Count=[int]$count; Size=[int]$size
            Forward=[int]$id; Backward=([int]$id+1); Setting=$setting; Value=[int]$value
            Mixed=($label -like 'mixed*')
        }
    }
}

function Test-RangeShift([string]$Pages,[string]$Before,[string]$After) {
    $ids = $Pages.Split(',')
    $old = $Before.Split('/')
    $new = $After.Split('/')
    if ($old.Count -ne $ids.Count -or $new.Count -ne $ids.Count) { return $false }
    $moved = $false
    for ($i=0; $i -lt $ids.Count; $i++) {
        $pattern = '^' + [regex]::Escape($ids[$i]) + ':(\d+)-(\d+)$'
        if ($old[$i] -notmatch $pattern) { return $false }
        $left = [int]$Matches[1]
        $right = [int]$Matches[2]
        if ($new[$i] -notmatch $pattern) { return $false }
        # Ignore jitter of one sample (12px).
        if ([Math]::Abs($left - [int]$Matches[1]) -ge 24 -or
            [Math]::Abs($right - [int]$Matches[2]) -ge 24) { $moved = $true }
    }
    return $moved
}

function Test-LayoutRetry([string]$Directory,[string]$Sample) {
    $cases = @(Get-LayoutRetryCases)
    if ($cases.Count -ne 12 -or @($cases.Mode | Sort-Object -Unique).Count -ne 12) { throw 'Retry cases' }
    $dir = Join-Path $Directory 'layout09'
    New-DistancePages $dir 8
    if (@(Get-ChildItem -LiteralPath $dir -Filter '*.bmp').Count -ne 8) { throw 'Even pages' }
    $ini = Join-Path $dir 'trial.ini'
    foreach ($case in $cases) {
        [IO.File]::WriteAllText($ini,($Sample + "`r`nDoorPage=0`r`nAuto1Page=0`r`n"),[Text.Encoding]::ASCII)
        Set-DistanceProfile $ini $case
        $lines = [IO.File]::ReadAllLines($ini)
        foreach ($key in 'DoorPage','Auto1Page','Distance4') {
            $value = if ($key -eq $case.Setting) { $case.Value } elseif ($key -eq 'Distance4') { 4 } else { 0 }
            if ("$key=$value" -notin $lines) { throw "Retry profile: $key" }
        }
        if ("PageMode=$($case.Size)" -notin $lines -or "CMD$($case.Forward)=39" -notin $lines -or
            "CMD$($case.Backward)=37" -notin $lines) { throw 'Retry commands' }
    }
    $door = $cases[1]
    $mixed = $cases[5]
    $a = '4:65-209/3:221-641'
    $b = '4:209-365/3:377-641'
    if ((Get-DistanceStatus $door Start '1' '') -ne 'Continue' -or
        (Get-DistanceStatus $door Forward '2,1' '1') -ne 'Regrouped' -or
        (Get-DistanceStatus $door Forward '3,2' '2,1') -ne 'Continue' -or
        (Get-DistanceStatus $door Backward '2,1' '3,2') -ne 'Boundary' -or
        (Get-DistanceStatus $mixed Forward '4,3' '4,3' $a $b) -ne 'Repositioned' -or
        (Get-DistanceStatus $mixed Backward '4,3' '4,3' $b $a) -ne 'Repositioned' -or
        (Get-DistanceStatus $mixed Forward '4,3' '4,3' $a $a) -ne 'Review' -or
        (Get-DistanceStatus $mixed Forward '4,3' '4,3' $a '4:77-209/3:221-641') -ne 'Review' -or
        (Get-DistanceStatus $mixed Forward '4,3' '4,3' $a '4:221-641') -ne 'Review' -or
        (Get-DistanceStatus $mixed Forward '4,3' '6,5' $a $b) -ne 'Review' -or
        (Get-DistanceStatus $cases[-1] Forward '1' '1') -ne 'NoChange') { throw 'Retry transitions' }
    @('Mode,Phase,LeftToRight,Status,SampleX','layout09-shift2,Start,1,Continue,1:29-317',
        'layout09-shift2,Forward,"2,1",Regrouped,2:29-317/1:329-617',
        'layout09-shift2,Backward,"2,1",Boundary,2:29-317/1:329-617') |
        Set-Content -LiteralPath (Join-Path $dir 'distance.csv') -Encoding UTF8
    $path = Join-Path $dir 'test.zip'
    Save-BatchReport $dir $path -RetryLayout
    $summary = @(Import-Csv -LiteralPath (Join-Path $dir 'summary.csv'))
    if ($summary.Count -ne 12 -or $summary[1].Result -ne 'FirstVisible' -or
        $summary[1].LayoutChanges -ne '1' -or $summary[0].Result -ne 'Missing') { throw 'Retry results' }
    $archive = [IO.Compression.ZipFile]::OpenRead($path)
    try {
        if (($archive.Entries.FullName -join '/') -ne 'summary.csv/distance.csv') { throw 'Retry ZIP' }
    } finally { $archive.Dispose() }
}

function Get-LayoutBatchCases {
    # Keep each change isolated. DoorPage=2 also occurs in the manga profile.
    foreach ($row in @(
        'tiny2,2,1,9,none,0','tiny3,3,1,9,none,0','tinySpread,3,2,9,none,0','tiny4,4,1,9,none,0',
        'base,9,2,1,none,0','door1,9,2,1,DoorPage,1','door2,9,2,1,DoorPage,2',
        'blank,9,2,1,FirstHalfInsert,1','doorShift,9,2,3,DoorPage,2','doorRatio,9,2,9,DoorPage,2',
        'mixed,9,2,1,none,0','mixedAuto,9,2,1,AutoPageChange,1',
        'mixedSingle,9,2,1,Auto1Page,1','mixedShift,9,2,3,none,0','mixedRatio,9,2,9,none,0',
        'left,9,2,1,CMD83,220','leftShift,9,2,3,CMD83,220','leftRatio,9,2,9,CMD83,220'
    )) {
        $label,$count,$size,$id,$setting,$value = $row.Split(',')
        [pscustomobject]@{
            Name='standard'; Mode="layout08-$label"; Count=[int]$count; Size=[int]$size
            Forward=[int]$id; Backward=([int]$id+1); Setting=$setting; Value=[int]$value
            Mixed=($label -like 'mixed*')
        }
    }
}

function Get-LeftWheelCases {
    foreach ($width in 320,240) {
        [pscustomobject]@{ Name='standard'; Mode="steps-left-$width"; Size=2; Width=$width
            Setting='CMD83'; Value=220 }
    }
}

function Test-LayoutBatch([string]$Directory,[string]$Sample) {
    $cases = @(Get-LayoutBatchCases)
    $wheel = @(Get-LeftWheelCases)
    if ($cases.Count -ne 18 -or $wheel.Count -ne 2 -or
        @(($cases + $wheel) | Select-Object -ExpandProperty Mode -Unique).Count -ne 20) { throw 'Layout cases' }
    $dir = Join-Path $Directory 'layout08'
    [void][IO.Directory]::CreateDirectory($dir)
    $ini = Join-Path $dir 'private.ini'
    foreach ($case in $cases) {
        $data = $Sample + "`r`nDoorPage=0`r`nFirstHalfInsert=0`r`nAutoPageChange=0`r`nAuto1Page=0`r`nCMD83=220`r`n"
        [IO.File]::WriteAllText($ini,$data,[Text.Encoding]::ASCII)
        Set-DistanceProfile $ini $case
        $lines = [IO.File]::ReadAllLines($ini)
        foreach ($key in 'DoorPage','FirstHalfInsert','AutoPageChange','Auto1Page') {
            $value = if ($case.Setting -eq $key) { $case.Value } else { 0 }
            if ("$key=$value" -notin $lines) { throw 'Layout profile isolation' }
        }
        if ('CMD83=220' -notin $lines -or "CMD$($case.Forward)=39" -notin $lines -or
            "CMD$($case.Backward)=37" -notin $lines -or "PageMode=$($case.Size)" -notin $lines) {
            throw 'Layout bindings'
        }
    }
    foreach ($count in 2,3,4,9) {
        $pages = Join-Path $dir "pages-$count"
        New-DistancePages $pages $count ($count -eq 9)
        foreach ($i in 1..$count) {
            $bmp = [Drawing.Bitmap]::new((Join-Path $pages "0$i.bmp"))
            try {
                $bounds = @{}
                $hint = Get-PageHints $bmp (Get-DistancePalette) $bounds
                if ($bounds.Width -ne $bmp.Width -or $bounds.Samples -notlike "$i`:5-*" -or
                    ($bmp.Width -gt $bmp.Height) -ne ($count -eq 9 -and $i -in 3,6) -or
                    $hint -ne "$i") { throw 'Layout image' }
            } finally { $bmp.Dispose() }
        }
    }
    $door = $cases | Where-Object Mode -eq 'layout08-door2'
    $left = $cases | Where-Object Mode -eq 'layout08-left'
    if ((Get-DistanceStatus $door Start '1' '') -ne 'Continue' -or
        (Get-DistanceStatus $door Backward '1' '3,2') -ne 'Boundary' -or
        (Get-DistanceStatus $left Start '2,1' '2,1') -ne 'Review' -or
        (Get-DistanceStatus $left Start '1,2' '2,1') -ne 'Continue' -or
        (Get-DistanceStatus $cases[0] Forward '1' '1') -ne 'NoChange' -or
        (Get-DistanceStatus $cases[0] Forward '2' '1') -ne 'Boundary') { throw 'Layout status' }
    $plan = @(Get-ReturnPlan $wheel[0])
    $pos = @([pscustomobject]@{Page=1; First=0; Last=57},[pscustomobject]@{Page=2; First=0; Last=57})
    if ((Get-ReturnStatus $wheel[0] $plan[0] 0 $pos 58) -ne 'Continue' -or
        (Get-ReturnStatus $wheel[0] $plan[0] 0 @($pos[1],$pos[0]) 58) -ne 'Review') { throw 'Left order' }
    @('Mode,Phase,LeftToRight,Status','layout08-tiny2,Start,1,Continue','layout08-tiny2,Forward,1,NoChange') |
        Set-Content -LiteralPath (Join-Path $dir 'distance.csv') -Encoding UTF8
    @('Mode,Phase,LeftToRight,Status','steps-left-320,TraceUp,test,Observed') |
        Set-Content -LiteralPath (Join-Path $dir 'spread-steps.csv') -Encoding UTF8
    $path = Join-Path $dir 'test.zip'
    Save-BatchReport $dir $path -Layout
    $summary = @(Import-Csv -LiteralPath (Join-Path $dir 'summary.csv'))
    if ($summary.Count -ne 20 -or $summary[0].Result -ne 'NoChange' -or
        $summary[-2].Result -ne 'Observed' -or $summary[-1].Result -ne 'Missing') { throw 'Layout summary' }
    $archive = [IO.Compression.ZipFile]::OpenRead($path)
    try {
        if (($archive.Entries.FullName -join '/') -ne 'summary.csv/distance.csv/spread-steps.csv') { throw 'Layout ZIP' }
    } finally { $archive.Dispose() }
}

function Get-NextBatchCases {
    foreach ($size in 1,2) {
        foreach ($row in @(
            '39,9,4,4,4','40,9,4,4,4','41,9,4,4,3','42,9,4,4,5',
            '42,5,2,5,7','42,7,3,30,15'
        )) {
            $count,$id,$setting,$old,$value = [int[]]$row.Split(',')
            [pscustomobject]@{
                Name='standard'; Mode="batch-$count-$size-$id-$value"; Count=$count; Size=$size
                Forward=$id; Backward=($id+1); Setting="Distance$setting"; Old=$old; Value=$value
            }
        }
    }
}

function Save-BatchReport([string]$Directory,[string]$Destination,[switch]$Layout,[switch]$RetryLayout) {
    $names = @('summary.csv','distance.csv')
    $trials = @(Get-NextBatchCases)
    if ($RetryLayout) { $trials = @(Get-LayoutRetryCases) }
    if ($Layout) {
        $trials = @(Get-LayoutBatchCases) + @(Get-LeftWheelCases)
        $names += 'spread-steps.csv'
    }
    $log = Join-Path $Directory 'distance.csv'
    $records = @()
    if (Test-Path -LiteralPath $log -PathType Leaf) { $records = @(Import-Csv -LiteralPath $log) }
    $hash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
    if ($Layout) {
        $wheel = Join-Path $Directory 'spread-steps.csv'
        if (Test-Path -LiteralPath $wheel -PathType Leaf) { $records += @(Import-Csv -LiteralPath $wheel) }
    }
    $summary = foreach ($trial in $trials) {
        $rows = @($records | Where-Object { $_.Mode -eq $trial.Mode })
        $result = 'Missing'
        $first = ''
        if ($rows.Count) {
            $result = 'Incomplete'
            if ($rows.Count -gt 1 -and $rows[1].Phase -eq 'Forward') { $first = $rows[1].LeftToRight }
            if ($rows.Status -contains 'Review') { $result = 'Review' }
            elseif ($rows[-1].Status -in 'Observed','NoChange') { $result = $rows[-1].Status }
            elseif ($rows[0].Phase -eq 'Start' -and $rows[-1].Phase -eq 'Backward' -and
                $rows[-1].Status -eq 'Boundary' -and $rows[-1].LeftToRight -eq $rows[0].LeftToRight) {
                $result = 'Returned'
                if ($RetryLayout -and (Test-RangeShift $rows[0].LeftToRight $rows[0].SampleX $rows[-1].SampleX)) {
                    $result = 'FirstVisible'
                }
            }
            elseif ($RetryLayout -and $rows[-1].Phase -eq 'Backward' -and $rows[-1].Status -eq 'Boundary') {
                $result = 'FirstVisible'
            }
        }
        $entry = [pscustomobject]@{
            Mode=$trial.Mode; Setting=$trial.Setting; Value=$trial.Value; Rows=$rows.Count
            FirstForward=$first; Result=$result; ScriptSHA256=$hash
        }
        if ($RetryLayout) {
            $changes = @($rows | Where-Object { $_.Status -in 'Regrouped','Repositioned' })
            $entry | Add-Member -NotePropertyName LayoutChanges -NotePropertyValue $changes.Count
        }
        $entry
    }
    $summary | Export-Csv -LiteralPath (Join-Path $Directory 'summary.csv') -NoTypeInformation -Encoding UTF8
    $archive = [IO.Compression.ZipFile]::Open($Destination,[IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in $names) {
            $file = Join-Path $Directory $name
            if (Test-Path -LiteralPath $file -PathType Leaf) {
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive,$file,$name)
            }
        }
    } finally { $archive.Dispose() }
    $summary | Group-Object Result | ForEach-Object { Write-Host "$($_.Name): $($_.Count)" }
    Write-Host "Share only: $Destination"
}

function Test-NextBatch([string]$Directory,[string]$Sample) {
    $cases = @(Get-NextBatchCases)
    if ($cases.Count -ne 12 -or @($cases.Mode | Sort-Object -Unique).Count -ne 12) { throw 'Batch cases' }
    $dir = Join-Path $Directory 'batch-test'
    [void][IO.Directory]::CreateDirectory($dir)
    $ini = Join-Path $dir 'private.ini'
    foreach ($trial in $cases) {
        [IO.File]::WriteAllText($ini,$Sample,[Text.Encoding]::ASCII)
        Set-DistanceProfile $ini $trial
        $lines = [IO.File]::ReadAllLines($ini)
        foreach ($key in 1..4) {
            $value = if ("Distance$key" -eq $trial.Setting) { $trial.Value } else { @(0,1,5,30,4)[$key] }
            if ("Distance$key=$value" -notin $lines) { throw 'Unexpected distance change' }
        }
        if ("PageMode=$($trial.Size)" -notin $lines -or "CMD$($trial.Forward)=39" -notin $lines -or
            "CMD$($trial.Backward)=37" -notin $lines) { throw 'Batch binding' }
    }
    foreach ($count in 39,40) {
        $pages = Join-Path $dir "test-$count"
        New-DistancePages $pages $count
        if (@(Get-ChildItem -LiteralPath $pages -Filter '*.bmp').Count -ne $count) { throw 'Batch images' }
    }
    @('Mode,Phase,LeftToRight,Status',"$($cases[0].Mode),Start,1,Continue",
        "$($cases[0].Mode),Forward,10,Continue","$($cases[0].Mode),Backward,1,Boundary",
        "$($cases[1].Mode),Start,1,Review","$($cases[2].Mode),Start,1,Continue") |
        Set-Content -LiteralPath (Join-Path $dir 'distance.csv') -Encoding UTF8
    $path = Join-Path $dir 'test.zip'
    Save-BatchReport $dir $path
    $summary = @(Import-Csv -LiteralPath (Join-Path $dir 'summary.csv'))
    if ($summary.Count -ne 12 -or ($summary[0..3].Result -join '/') -ne 'Returned/Review/Incomplete/Missing' -or
        $summary[0].FirstForward -ne '10') { throw 'Batch summary' }
    $archive = [IO.Compression.ZipFile]::OpenRead($path)
    try {
        if (($archive.Entries.FullName -join '/') -ne 'summary.csv/distance.csv') { throw 'Unexpected report files' }
    } finally { $archive.Dispose() }
}

function Get-DistanceCases {
    foreach ($count in 41,42) {
        foreach ($size in 1,2) {
            foreach ($command in 1,3,5,7,9) {
                [pscustomobject]@{
                    Name='standard'; Mode="distance-$count-$size-$command"
                    Count=$count; Size=$size; Forward=$command; Backward=($command+1)
                }
            }
        }
    }
}

function Set-DistanceProfile([string]$Path,$Trial) {
    # Swap only the two command pairs with the observed vanilla arrow bindings.
    # No interpretation of the previous modifier-encoded values is needed.
    $raw = @(0,39,37,296,294,34,33,1063,1061,295,293)
    $changes = @{}
    if ($Trial.Size -eq 2) { $changes.PageMode = @(1,2) }
    if ($Trial.Mode -like 'layout09-*' -and $Trial.Setting -eq 'Distance4') {
        $changes.Distance4 = @(4,$Trial.Value)
    }
    if ($Trial.Mode -like 'layout0[89]-*' -and $Trial.Setting -in 'DoorPage','FirstHalfInsert','AutoPageChange','Auto1Page') {
        $changes[$Trial.Setting] = @(0,$Trial.Value)
    }
    if ($Trial.Mode -like 'batch-*' -and $Trial.Value -ne $Trial.Old) {
        $changes[$Trial.Setting] = @($Trial.Old,$Trial.Value)
    }
    if ($Trial.Forward -ne 1) {
        $changes.CMD1 = @(39,$raw[$Trial.Forward])
        $changes.CMD2 = @(37,$raw[$Trial.Backward])
        $changes["CMD$($Trial.Forward)"] = @($raw[$Trial.Forward],39)
        $changes["CMD$($Trial.Backward)"] = @($raw[$Trial.Backward],37)
    }
    if ($changes.Count) { Set-ProbeValues $Path $changes }
}

function Get-DistanceStatus($Trial,[string]$Phase,[string]$Hint,[string]$Previous,
    [string]$PreviousX='',[string]$CurrentX='') {
    if ($Hint -notmatch '^\d{1,2}(,\d{1,2})?$') { return 'Review' }
    $pages = @($Hint.Split(',') | ForEach-Object { [int]$_ } | Sort-Object)
    if ($pages.Count -gt $Trial.Size -or $pages[0] -lt 1 -or $pages[-1] -gt $Trial.Count -or
        ($pages.Count -eq 2 -and $pages[1]-$pages[0] -ne 1)) { return 'Review' }
    if ($Phase -eq 'Start') {
        if ($Trial.Mode -like 'layout08-left*' -and ($Previous -ne '2,1' -or $Hint -ne '1,2')) { return 'Review' }
        if ($Trial.Mode -like 'layout0[89]-*' -and $Trial.Setting -in 'DoorPage','FirstHalfInsert' -and $Hint -eq '1') {
            return 'Continue'
        }
        if ($pages[0] -eq 1 -and $pages.Count -eq $Trial.Size) { return 'Continue' }
        return 'Review'
    }
    if ($Trial.Mode -like 'layout08-left*' -and $pages.Count -eq 2 -and $Hint -ne ($pages -join ',')) { return 'Review' }
    if ($Previous -notmatch '^\d{1,2}(,\d{1,2})?$') { return 'Review' }
    $before = @($Previous.Split(',') | ForEach-Object { [int]$_ } | Sort-Object)
    if ($Trial.Mode -like 'layout09-shift*' -and $Phase -eq 'Forward' -and
        $Previous -eq '1' -and $Hint -eq '2,1') { return 'Regrouped' }
    if ($Trial.Mode -like 'layout09-mixed*' -and $Hint -eq $Previous -and
        (Test-RangeShift $Hint $PreviousX $CurrentX)) { return 'Repositioned' }
    if ($Trial.Mode -like 'layout0[89]-tiny*' -and $Hint -eq $Previous) { return 'NoChange' }
    # Stop on unchanged/ambiguous/opposite movement; never infer the movement formula.
    # At a known endpoint, stop before issuing another input (which could switch folders).
    if ($Phase -eq 'Forward') {
        if ($pages[0] -le $before[0]) { return 'Review' }
        if ($pages[-1] -eq $Trial.Count) { return 'Boundary' }
    } else {
        if ($pages[0] -ge $before[0]) { return 'Review' }
        if ($pages[0] -eq 1) { return 'Boundary' }
    }
    return 'Continue'
}

function Invoke-DistanceTrial([IntPtr]$Window,[string]$Directory,$Trial,[string]$Report) {
    $previous = ''
    $previousX = ''
    $step = 0
    if ($Trial.Mode -like 'layout08-left*') {
        $previous = Save-Frame $Window (Join-Path $Directory 'before-direction.png') -Distance
        if ($previous -eq '2,1') { [OriginalProbe]::Press($Window,220) }
    }
    foreach ($phase in 'Start','Forward','Backward') {
        $limit = if ($phase -eq 'Start') { 1 } elseif ($Trial.Mode -like 'layout09-*') { 16 }
                 elseif ($Trial.Mode -like 'batch-*' -or $Trial.Mode -like 'layout08-*') { 8 } else { 5 }
        foreach ($n in 1..$limit) {
            if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Viewer lost focus' }
            $key = if ($phase -eq 'Forward') { 39 } elseif ($phase -eq 'Backward') { 37 } else { 0 }
            $command = if ($phase -eq 'Forward') { $Trial.Forward } elseif ($phase -eq 'Backward') { $Trial.Backward } else { 0 }
            if ($key) { [OriginalProbe]::Press($Window,$key) }
            Start-Sleep -Milliseconds 800
            $file = '{0:D2}-{1}.png' -f $step,$phase
            $bounds = @{}
            $hint = Save-Frame $Window (Join-Path $Directory $file) -Distance -Bounds $bounds
            $status = Get-DistanceStatus $Trial $phase $hint $previous $previousX $bounds.Samples
            $previousX = $bounds.Samples
            [pscustomobject]@{
                Mode=$Trial.Mode; Count=$Trial.Count; Size=$Trial.Size; Step=$step; Phase=$phase
                Command=$command; Key=$key; Before=$previous; LeftToRight=$hint; Status=$status
                WindowWidth=$bounds.Width; SampleX=$bounds.Samples
                Dpi=[OriginalProbe]::GetDpiForWindow($Window)
            } | Export-Csv $Report -NoTypeInformation -Append -Encoding UTF8
            $previous = $hint
            $step++
            if ($status -in 'Review','NoChange') { return }
            if ($status -eq 'Boundary') { break }
        }
    }
}

function Test-DistanceProbe([string]$Directory) {
    $cases = @(Get-DistanceCases)
    if ($cases.Count -ne 20 -or @($cases.Mode | Sort-Object -Unique).Count -ne 20) { throw 'Distance cases' }
    $palette = @(Get-DistancePalette)
    if ($palette.Count -ne 42 -or @($palette | ForEach-Object { $_.ToArgb() } | Sort-Object -Unique).Count -ne 42) {
        throw 'Distance palette'
    }
    $pages = Join-Path $Directory 'distance-pages'
    New-DistancePages $pages 42
    $test = [Drawing.Bitmap]::new(600,420)
    $g = [Drawing.Graphics]::FromImage($test)
    try {
        if ((Get-PageHints $test $palette) -ne '') { throw 'Distance blank' }
        foreach ($page in 1..42) {
            $bmp = [Drawing.Bitmap]::new((Join-Path $pages ('{0:D2}.bmp' -f $page)))
            try {
                if ($bmp.Width -ne 300 -or $bmp.Height -ne 420 -or (Get-PageHints $bmp $palette) -ne "$page") {
                    throw "Distance page $page"
                }
                if ($page -ge 41) { $g.DrawImageUnscaled($bmp,((42-$page)*300),0) }
            } finally { $bmp.Dispose() }
        }
        if ((Get-PageHints $test $palette) -ne '42,41') { throw 'Distance spread order' }
    } finally { $g.Dispose(); $test.Dispose() }

    $sample = @'
[Config]
PageMode=1
Distance1=1
Distance2=5
Distance3=30
Distance4=4
[KeyBoardKeyConfig]
CMD1=39
CMD2=37
CMD3=296
CMD4=294
CMD5=34
CMD6=33
CMD7=1063
CMD8=1061
CMD9=295
CMD10=293
CMD11=35
CMD12=36
'@
    $raw = @(0,39,37,296,294,34,33,1063,1061,295,293)
    Test-NextBatch $Directory $sample
    Test-LayoutBatch $Directory $sample
    Test-LayoutRetry $Directory $sample
    $file = Join-Path $Directory 'distance.ini'
    foreach ($case in $cases) {
        [IO.File]::WriteAllText($file,$sample,[Text.Encoding]::ASCII)
        Set-DistanceProfile $file $case
        $lines = [IO.File]::ReadAllLines($file)
        if ($lines.Count -ne 19 -or
            "PageMode=$($case.Size)" -notin $lines -or
            "CMD$($case.Forward)=39" -notin $lines -or "CMD$($case.Backward)=37" -notin $lines) {
            throw "Distance profile $($case.Mode)"
        }
        foreach ($id in 1..10) {
            $expected = if ($id -eq $case.Forward) { 39 }
                elseif ($id -eq $case.Backward) { 37 }
                elseif ($id -eq 1) { $raw[$case.Forward] }
                elseif ($id -eq 2) { $raw[$case.Backward] }
                else { $raw[$id] }
            if ("CMD$id=$expected" -notin $lines) { throw "Distance binding $id" }
        }
        foreach ($line in 'Distance1=1','Distance2=5','Distance3=30','Distance4=4','CMD11=35','CMD12=36') {
            if ($line -notin $lines) { throw "Distance unrelated $line" }
        }
    }
    $single = $cases | Where-Object { $_.Mode -eq 'distance-41-1-9' }
    $spread = $cases | Where-Object { $_.Mode -eq 'distance-42-2-3' }
    if ((Get-DistanceStatus $single Start '1' '') -ne 'Continue' -or
        (Get-DistanceStatus $single Forward '41' '31') -ne 'Boundary' -or
        (Get-DistanceStatus $single Backward '1' '11') -ne 'Boundary' -or
        (Get-DistanceStatus $single Forward '42' '31') -ne 'Review' -or
        (Get-DistanceStatus $spread Start '2,1' '') -ne 'Continue' -or
        (Get-DistanceStatus $spread Start '1' '') -ne 'Review' -or
        (Get-DistanceStatus $spread Forward '3,2' '2,1') -ne 'Continue' -or
        (Get-DistanceStatus $spread Forward '42,41' '40,39') -ne 'Boundary' -or
        (Get-DistanceStatus $spread Backward '2,1' '3,2') -ne 'Boundary' -or
        (Get-DistanceStatus $spread Forward '2,1' '2,1') -ne 'Review' -or
        (Get-DistanceStatus $spread Forward '4,2' '2,1') -ne 'Review' -or
        (Get-DistanceStatus $spread Forward '' '2,1') -ne 'Review') { throw 'Distance status' }
}

# A 320 x 1536 page has 192 eight-pixel bands. Red identifies the page,
# green is the zero-based band, and blue is a marker. No OCR or window text.
$wheelReds = [int[]]@(97,177,217,57,137,237)
function New-WheelPages([string]$Directory,[int]$PageCount=2,[int]$Width=320) {
    [void][IO.Directory]::CreateDirectory($Directory)
    foreach ($page in 1..$PageCount) {
        $red = $wheelReds[$page-1]
        $bmp = [Drawing.Bitmap]::new($Width,1536)
        $g = [Drawing.Graphics]::FromImage($bmp)
        $brush = [Drawing.SolidBrush]::new([Drawing.Color]::Black)
        try {
            for ($band=0; $band -lt 192; $band++) {
                $brush.Color = [Drawing.Color]::FromArgb($red,$band,149)
                $g.FillRectangle($brush,0,($band*8),$Width,8)
            }
            $bmp.Save((Join-Path $Directory "0$page.bmp"),[Drawing.Imaging.ImageFormat]::Bmp)
        } finally { $brush.Dispose(); $g.Dispose(); $bmp.Dispose() }
    }
}

function Get-WheelPosition([Drawing.Bitmap]$Image,[switch]$Multi) {
    $extent = @{}
    $firstX = @{}
    $pages = @{}
    for ($y=0; $y -lt $Image.Height; $y+=4) {
        $counts = @{}
        for ($x=8; $x -lt $Image.Width; $x+=32) {
            $pixel = $Image.GetPixel($x,$y)
            if ($pixel.B -ne 149 -or $pixel.G -gt 191 -or $pixel.R -notin $wheelReds) { continue }
            $id = $pixel.ToArgb()
            if (!$counts.ContainsKey($id)) { $counts[$id] = 0 }
            $counts[$id]++
            if ($counts[$id] -eq 4) {
                $p = 1 + [Array]::IndexOf($wheelReds,[int]$pixel.R)
                if (!$Multi -and $p -gt 3) { return }
                if (!$firstX.ContainsKey($p)) {
                    $firstX[$p] = $x
                    # Report the visible run on the first qualifying scanline, in window pixels.
                    $left = $x
                    $right = $x
                    while ($left -gt 0 -and $Image.GetPixel(($left-1),$y).ToArgb() -eq $id) { $left-- }
                    while ($right+1 -lt $Image.Width -and $Image.GetPixel(($right+1),$y).ToArgb() -eq $id) { $right++ }
                    $extent[$p] = "$left-$right"
                }
                if (!$pages.ContainsKey($p)) { $pages[$p] = @{} }
                $pages[$p][[int]$pixel.G] = $true
            }
        }
    }
    if (!$Multi -and $pages.Count -ne 1) { return }
    foreach ($page in ($pages.Keys | Sort-Object { $firstX[$_] })) {
        $bands = @($pages[$page].Keys | Sort-Object)
        if ($bands.Count -lt 8 -or $bands.Count -ne ($bands[-1]-$bands[0]+1)) { continue }
        [pscustomobject]@{Page=$page; First=$bands[0]; Last=$bands[-1]; VisibleX=$extent[$page]}
    }
}

function Set-WheelProfile([string]$Path, [string]$Mode) {
    if ($Mode -eq 'standard') { return }
    $changes = @{Button_3_1=@(17,130); Button_4_1=@(19,128)}
    if ($Mode -in 'spool2','reverse') { $changes.ScrollSpool = @(0,2) }
    Set-ProbeValues $Path $changes
}

function Set-ProbeValues([string]$Path, [hashtable]$Changes) {
    # Keep every unrelated byte, including CP932 text, intact.
    $encoding = [Text.Encoding]::GetEncoding(28591)
    $data = $encoding.GetString([IO.File]::ReadAllBytes($Path))
    foreach ($k in $changes.Keys) {
        $pattern = "(?m)^$k=" + $changes[$k][0] + '(?=\r?$)'
        if ([regex]::Matches($data,$pattern).Count -ne 1) { throw "Unexpected setting: $k" }
        $data = $data -replace $pattern,("$k=" + $changes[$k][1])
    }
    [IO.File]::WriteAllBytes($Path,$encoding.GetBytes($data))
}

function Get-WheelAction($Position, [int]$Still, [bool]$ReversePending) {
    if (!$Position) { return 'Review' }
    if ($Position.Page -eq 2) { return 'Page2' }
    if ($Position.Last -eq 191 -and $Position.First -eq 0) { return 'Fits' }
    if ($ReversePending -and $Position.Last -eq 191 -and $Still -eq 1) { return 'Up' }
    if ($Still -ge 5) { return 'Stationary' }
    return 'Down'
}

function Get-ReturnCases {
    foreach ($gap in 0,100,180,220,260) {
        foreach ($size in 1,2) {
            [pscustomobject]@{ Name='standard'; Mode="back-$size-$gap"; Size=$size; Back=$true; Fourth=$gap }
        }
    }
    foreach ($gap in 180,220) {
        [pscustomobject]@{ Name='standard'; Mode="forward-2-$gap"; Size=2; Back=$false; Fourth=$gap }
    }
}

function Get-SpreadRetryCases {
    Get-ReturnCases | Where-Object { $_.Size -eq 2 }
}

function Set-ReturnProfile([string]$Path,[int]$Size) {
    Set-WheelProfile $Path 'spool2'
    if ($Size -eq 2) { Set-ProbeValues $Path @{PageMode=@(1,2)} }
}

function Get-SpreadStepCases {
    foreach ($width in 320,240) {
        [pscustomobject]@{ Name='standard'; Mode="steps-$width"; Size=2; Width=$width }
    }
}

function Get-ReturnPlan($Trial) {
    [pscustomobject]@{ Phase='Start'; Delta=0; Gaps=@() }
    $limit = if ($Trial.Size -eq 2) { 14 } else { 9 }
    foreach ($i in 1..$limit) {
        [pscustomobject]@{ Phase='Approach'; Delta=-120; Gaps=@(); Final=($i -eq $limit) }
    }
    if ($Trial.Mode -like 'steps-*') {
        foreach ($delta in -120,120) {
            $phase = if ($delta -lt 0) { 'TraceDown' } else { 'TraceUp' }
            foreach ($i in 1..28) {
                [pscustomobject]@{ Phase=$phase; Delta=$delta; Gaps=@(); Final=($i -eq 28) }
            }
        }
        return
    }
    $gaps = @(100,100)
    if (!$Trial.Back) { $gaps += $Trial.Fourth }
    [pscustomobject]@{ Phase='Forward'; Delta=-120; Gaps=$gaps }
    if ($Trial.Back) {
        if ($Trial.Fourth) { $gaps += $Trial.Fourth }
        [pscustomobject]@{ Phase='Back'; Delta=120; Gaps=$gaps }
    }
}

function Get-ReturnStatus($Trial,$Action,[int]$Step,[array]$Positions,[int]$Span=60) {
    if ($Positions.Count -ne $Trial.Size) { return 'Review' }
    if ($Trial.Mode -like 'steps-left-*' -and $Positions[0].Page -gt $Positions[1].Page) { return 'Review' }
    $forward = $Action.Phase -eq 'Forward'
    $firstPage = if ($forward) { 1 + $Trial.Size } else { 1 }
    $ids = @($Positions | ForEach-Object { $_.Page } | Sort-Object)
    $trace = $Action.Phase -in 'TraceDown','TraceUp'
    if ($trace -and $ids[0] -eq 3) { $firstPage = 3 }
    for ($i=0; $i -lt $Trial.Size; $i++) {
        if ($ids[$i] -ne ($firstPage + $i)) { return 'Review' }
    }
    foreach ($p in $Positions) {
        $height = 1 + $p.Last - $p.First
        if ($Trial.Size -eq 1) {
            if ($height -ne 60 -or ($Step -eq 9 -and $p.First -ne 132)) { return 'Review' }
        } else {
            # A partial band may become visible when scrolling between band boundaries.
            if ($Span -lt 56 -or $Span -gt 60 -or [Math]::Abs($height - $Span) -gt 1) { return 'Review' }
            if ($Step -eq 0 -and $height -ne $Span) { return 'Review' }
        }
        if ($Step -eq 0 -and $p.First -ne 0) { return 'Review' }
        if ($forward -and $Trial.Back -and $p.First -ne 0) { return 'Review' }
    }
    if ($trace) {
        if ($Action.Phase -eq 'TraceDown' -and $firstPage -eq 3) { return 'NextSpread' }
        if ($Action.Phase -eq 'TraceUp' -and $firstPage -eq 1) { return 'Observed' }
        if ($Action.Final) { return 'Review' }
        return 'Continue'
    }
    if ($Trial.Size -eq 2 -and $Action.Phase -eq 'Approach') {
        if ($Positions[0].Last -eq 191 -and $Positions[1].Last -eq 191) { return 'AtBottom' }
        if ($Action.Final) { return 'Review' }
    }
    if ($Action.Phase -eq 'Back' -or ($forward -and !$Trial.Back)) { return 'Observed' }
    return 'Continue'
}

function Get-NextReturnIndex([array]$Plan,[int]$Index,[string]$Status) {
    if ($Status -eq 'Continue') { return ($Index+1) }
    if ($Status -in 'AtBottom','NextSpread') {
        $phase = $Plan[$Index].Phase
        do { $Index++ } while ($Index -lt $Plan.Count -and $Plan[$Index].Phase -eq $phase)
        return $Index
    }
    return $Plan.Count
}

function Invoke-ReturnTrial([IntPtr]$Window,[string]$Directory,$Trial,[string]$Report) {
    if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Viewer lost focus' }
    [OriginalProbe]::Press($Window,67)
    $beforeDirection = ''
    if ($Trial.Mode -like 'steps-left-*') {
        Start-Sleep -Milliseconds 800
        $before = @(Save-Frame $Window (Join-Path $Directory 'before-direction.png') -Wheel -Multi)
        $beforeDirection = @($before | ForEach-Object { $_.Page }) -join ','
        if ($beforeDirection -eq '2,1') { [OriginalProbe]::Press($Window,220) }
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $step = 0
    $hash = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash
    $plan = @(Get-ReturnPlan $Trial)
    $index = 0
    $span = 60
    while ($index -lt $plan.Count) {
        $action = $plan[$index]
        $times = @()
        $child = $true
        if ($action.Delta) {
            for ($i=0; $i -le $action.Gaps.Count; $i++) {
                if ($i -gt 0) {
                    $left = $action.Gaps[$i-1] - ($clock.ElapsedMilliseconds - $times[-1])
                    if ($left -gt 0) { Start-Sleep -Milliseconds $left }
                }
                $times += $clock.ElapsedMilliseconds
                if (![OriginalProbe]::CenterInput($Window,$false,$action.Delta)) {
                    $child = $false
                    break
                }
            }
        }
        Start-Sleep -Milliseconds 800
        $file = '{0:D2}.png' -f $step
        $pos = @(Save-Frame $Window (Join-Path $Directory $file) -Wheel -Multi)
        if ($step -eq 0 -and $pos.Count -eq 2) { $span = 1 + $pos[0].Last - $pos[0].First }
        $status = Get-ReturnStatus $Trial $action $step $pos $span
        if ($Trial.Mode -like 'steps-left-*' -and $beforeDirection -ne '2,1') { $status = 'Review' }
        if (!$child) { $status = 'Review' }
        $bands = @($pos | ForEach-Object { '{0}:{1}-{2}' -f $_.Page,$_.First,$_.Last })
        [pscustomobject]@{
            Mode=$Trial.Mode; Step=$step; Phase=$action.Phase; Delta=$action.Delta
            SentMs=($times -join '/'); LeftToRight=($bands -join '/'); Status=$status
            VisibleX=(@($pos | ForEach-Object { $_.VisibleX }) -join '/'); ScriptSHA256=$hash
            BeforeDirection=$beforeDirection
            Dpi=[OriginalProbe]::GetDpiForWindow($Window); File=$file
        } | Export-Csv $Report -NoTypeInformation -Append -Encoding UTF8
        $index = Get-NextReturnIndex $plan $index $status
        $step++
    }
}

function Test-ReturnProbe([string]$Directory) {
    New-WheelPages $Directory 6
    $trials = @(Get-ReturnCases)
    if ($trials.Count -ne 12 -or @($trials.Mode | Sort-Object -Unique).Count -ne 12) { throw 'Return cases' }
    foreach ($t in $trials) {
        $plan = @(Get-ReturnPlan $t)
        $forward = if ($t.Size -eq 2) { 15 } else { 10 }
        if ($plan.Count -ne ($forward + 1 + [int]$t.Back) -or $plan[0].Delta -ne 0 -or
            $plan[$forward].Phase -ne 'Forward' -or $plan[$forward].Delta -ne -120 -or
            ($t.Back -and ($plan[$forward].Gaps.Count -ne 2 -or $plan[-1].Delta -ne 120))) {
            throw 'Return sequence'
        }
        $expected = if ($t.Fourth) { "100/100/$($t.Fourth)" } else { '100/100' }
        if (($plan[-1].Gaps -join '/') -ne $expected) { throw 'Return timing' }
    }
    $ini = Join-Path $Directory 'trial.ini'
    foreach ($size in 1,2) {
        [IO.File]::WriteAllLines($ini,[string[]]@('PageMode=1','ScrollSpool=0','Button_3_1=17','Button_4_1=19'))
        Set-ReturnProfile $ini $size
        if (([IO.File]::ReadAllLines($ini) -join '/') -ne "PageMode=$size/ScrollSpool=2/Button_3_1=130/Button_4_1=128") {
            throw 'Return settings'
        }
    }
    $trial = $trials[1]
    $steps = @(Get-ReturnPlan $trial)
    $retry = @(Get-SpreadRetryCases)
    if ($retry.Count -ne 7 -or ($retry.Size -contains 1)) { throw 'Spread retry cases' }
    $pair58 = @([pscustomobject]@{Page=2; First=0; Last=57},[pscustomobject]@{Page=1; First=0; Last=57})
    if ((Get-ReturnStatus $trial $steps[0] 0 $pair58 58) -ne 'Continue') { throw '58-band start' }
    foreach ($p in $pair58) { $p.First=130; $p.Last=188 }
    if ((Get-ReturnStatus $trial $steps[1] 9 $pair58 58) -ne 'Continue' -or
        (Get-ReturnStatus $trial $steps[14] 14 $pair58 58) -ne 'Review') { throw 'Partial bands or limit' }
    $pair58[0].First=134; $pair58[0].Last=191
    if ((Get-ReturnStatus $trial $steps[10] 10 $pair58 58) -ne 'Continue') { throw 'One side only' }
    $pair58[1].First=134; $pair58[1].Last=191
    if ((Get-ReturnStatus $trial $steps[10] 10 $pair58 58) -ne 'AtBottom') { throw 'Spread bottom' }
    if ((Get-ReturnStatus $trial $steps[-1] 12 $pair58 58) -ne 'Observed') { throw 'Spread back' }
    # Replay the captured positions through the same plan and index transitions as the VM.
    $cases = @(Get-SpreadStepCases)
    if (($cases.Width -join '/') -ne '320/240') { throw 'Trace widths' }
    foreach ($case in ($retry + $cases)) {
        $plan = @(Get-ReturnPlan $case)
        $index = 0
        foreach ($first in 0,14,28,43,57,72,86,100,115,129,134) {
            foreach ($p in $pair58) { $p.First=$first; $p.Last=$first+57 }
            $action = $plan[$index]
            $status = Get-ReturnStatus $case $action $index $pair58 58
            if ($index -gt 0 -and ($action.Phase -ne 'Approach' -or $action.Delta -ne -120)) { throw 'Early burst' }
            $index = Get-NextReturnIndex $plan $index $status
        }
        if ($status -ne 'AtBottom' -or $index -ne 15) { throw 'Approach exit' }
        if ($case.Mode -notlike 'steps-*') {
            if ($plan[$index].Phase -ne 'Forward') { throw 'Missing burst' }
            continue
        }
        $down = $plan[$index]
        if ($down.Phase -ne 'TraceDown' -or $down.Delta -ne -120 -or $down.Gaps.Count -ne 0 -or
            (Get-ReturnStatus $case $down 11 $pair58 58) -ne 'Continue' -or
            (Get-ReturnStatus $case $plan[42] 38 $pair58 58) -ne 'Review') { throw 'Trace down' }
        $next = @([pscustomobject]@{Page=4;First=0;Last=57},[pscustomobject]@{Page=3;First=0;Last=57})
        $status = Get-ReturnStatus $case $down 12 $next 58
        $index = Get-NextReturnIndex $plan $index $status
        $up = $plan[$index]
        if ($status -ne 'NextSpread' -or $up.Phase -ne 'TraceUp' -or $up.Delta -ne 120 -or $up.Gaps.Count -ne 0 -or
            (Get-ReturnStatus $case $up 13 $next 58) -ne 'Continue' -or
            (Get-ReturnStatus $case $up 14 $pair58 58) -ne 'Observed' -or
            (Get-ReturnStatus $case $plan[-1] 40 $next 58) -ne 'Review' -or
            (Get-ReturnStatus $case $up 13 @() 58) -ne 'Review' -or
            (Get-NextReturnIndex $plan $index 'Observed') -ne $plan.Count) { throw 'Trace up' }
    }
    $narrow = Join-Path $Directory 'narrow'
    New-WheelPages $narrow 2 240
    $sample = [Drawing.Bitmap]::new((Join-Path $narrow '01.bmp'))
    try {
        if ($sample.Width -ne 240 -or (Get-WheelPosition $sample).VisibleX -ne '0-239') { throw 'Narrow page' }
    } finally { $sample.Dispose() }
    $frame = [Drawing.Bitmap]::new(640,480)
    $g = [Drawing.Graphics]::FromImage($frame)
    try {
        foreach ($pair in 1,3,5) {
            foreach ($x in 0,1) {
                $id = $pair+1-$x
                $page = [Drawing.Bitmap]::new((Join-Path $Directory "0$id.bmp"))
                try { $g.DrawImageUnscaled($page,($x*320),(-1056+$x*120)) } finally { $page.Dispose() }
            }
            $pos = @(Get-WheelPosition $frame -Multi)
            if (($pos.VisibleX -join '/') -ne '0-319/320-639') { throw 'Visible bounds' }
            if ($pos.Count -ne 2 -or $pos[0].Page -ne ($pair+1) -or $pos[1].Page -ne $pair -or
                $pos[0].First -ne 132 -or $pos[1].First -ne 117 -or $pos[1].Last -ne 176) { throw 'Return pair' }
            if (Get-WheelPosition $frame) { throw 'Mixed pages accepted as single' }
            $expected = if ($pair -eq 1) { 'Observed' } else { 'Review' }
            if ((Get-ReturnStatus $trial $steps[-1] 11 $pos) -ne $expected -or
                (Get-ReturnStatus $trial $steps[9] 9 $pos) -ne $(if ($pair -eq 1) { 'Continue' } else { 'Review' })) { throw 'Return status' }
        }
    } finally { $g.Dispose(); $frame.Dispose() }
}

function Get-BoundaryCases {
    $delays = 180,195,205,220,260
    $settings = 1,0
    foreach ($pass in 1,2) {
        if ($pass -eq 2) {
            [Array]::Reverse($delays)
            [Array]::Reverse($settings)
        }
        foreach ($gap in (@(0) + $delays)) {
            foreach ($smooth in $settings) {
                $shots = if ($gap -eq 0) { 3 } else { 4 }
                [pscustomobject]@{
                    Name='standard'; Mode="smooth-$smooth-$pass-$gap"; Smooth=$smooth
                    Count=$shots; Gap=100; Fourth=$gap
                }
            }
        }
    }
}

function Set-BoundaryProfile([string]$Path,[int]$Smooth) {
    Set-WheelProfile $Path 'spool2'
    Set-ProbeValues $Path @{SmoothScroll=@(1,$Smooth)}
}

function Get-FourthCases {
    $delays = 100,140,180,220,260,500
    foreach ($pass in 1,2) {
        if ($pass -eq 2) { [Array]::Reverse($delays) }
        [pscustomobject]@{Name='standard'; Mode="control-$pass"; Gap=100; Count=3; Fourth=0}
        foreach ($delay in $delays) {
            [pscustomobject]@{Name='standard'; Mode="fourth-$pass-$delay"; Gap=100; Count=4; Fourth=$delay}
        }
    }
}

function Get-ShotGap($Trial,[int]$Index) {
    if ($Index -eq 3 -and $Trial.PSObject.Properties['Fourth']) { return $Trial.Fourth }
    return $Trial.Gap
}

function Get-TimingCases {
    foreach ($gap in 1000,5000,15000) {
        [pscustomobject]@{Name='standard'; Mode="hold-$gap"; Gap=$gap; Count=1}
    }
    foreach ($gap in 30,100,250) {
        foreach ($n in 3,4) {
            [pscustomobject]@{Name='standard'; Mode="burst-$gap-$n"; Gap=$gap; Count=$n}
        }
    }
}

function Get-TimingPhase($Position,[string]$Phase,[int]$Count) {
    if (!$Position -or $Position.Page -eq 3) { return 'Review' }
    if ($Phase -eq 'Back') {
        if ($Position.Page -eq 1) { return 'Returned' }
        if ($Count -ge 6) { return 'Limit' }
        return 'Back'
    }
    if ($Position.Page -eq 2) {
        if ($Phase -in 'Start','Approach') { return 'Review' }
        return 'Back'
    }
    if ($Phase -eq 'Start') {
        if ($Position.First -ne 0 -or $Position.Last -ne 59) { return 'Review' }
        return 'Approach'
    }
    if ($Position.First -ne 132 -or $Position.Last -ne 191) {
        if ($Phase -ne 'Approach' -or $Count -ge 14) { return 'Review' }
        return 'Approach'
    }
    if ($Phase -eq 'Approach') { return 'Edge' }
    if ($Count -ge 5) { return 'Limit' }
    return 'Probe'
}

function Invoke-TimingTrial([IntPtr]$Window,[string]$Directory,$Trial,[string]$Report) {
    if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Viewer lost focus' }
    [OriginalProbe]::Press($Window,67)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $phase = 'Start'
    $count = 0
    $lastSend = 0
    for ($step=0; $step -lt 30; $step++) {
        $times = @()
        $delta = if ($phase -eq 'Back') { 120 } elseif ($phase -eq 'Start') { 0 } else { -120 }
        $child = $true
        if ($delta) {
            $shots = if ($phase -eq 'Edge') { $Trial.Count } else { 1 }
            for ($shot=0; $shot -lt $shots; $shot++) {
                if ($shot -gt 0 -or ($phase -eq 'Probe' -and $Trial.Count -eq 1 -and $count -eq 1)) {
                    $remaining = (Get-ShotGap $Trial $shot) - ($clock.ElapsedMilliseconds - $lastSend)
                    if ($remaining -gt 0) { Start-Sleep -Milliseconds $remaining }
                }
                $lastSend = $clock.ElapsedMilliseconds
                $times += $lastSend
                if (![OriginalProbe]::CenterInput($Window,$false,$delta)) { $child = $false }
                $count++
            }
        }
        Start-Sleep -Milliseconds 800
        $file = '{0:D2}.png' -f $step
        $pos = Save-Frame $Window (Join-Path $Directory $file) -Wheel
        $next = Get-TimingPhase $pos $phase $count
        if (!$child) { $next = 'Review' }
        if ($FourthInput -and $phase -eq 'Edge' -and $next -ne 'Review') {
            $next = if ($next -eq 'Back') { 'Observed' } else { 'Review' }
        }
        if (!$pos) { $pos = [pscustomobject]@{Page=$null; First=$null; Last=$null} }
        [pscustomobject]@{
            Mode=$Trial.Mode; Step=$step; Phase=$phase; Delta=$delta; SentMs=($times -join '/')
            Inputs=$count; Page=$pos.Page; First=$pos.First; Last=$pos.Last; Next=$next
            File=$file; Dpi=[OriginalProbe]::GetDpiForWindow($Window)
        } | Export-Csv $Report -NoTypeInformation -Append -Encoding UTF8
        if ($next -in 'Returned','Review','Limit','Observed') { break }
        if ($next -eq 'Edge' -or ($next -eq 'Back' -and $phase -ne 'Back')) { $count = 0 }
        $phase = $next
    }
}

function Test-TimingProbe([string]$Root) {
    $dir = Join-Path $Root 'timing-test'
    New-WheelPages $dir 3
    $image = [Drawing.Bitmap]::new((Join-Path $dir '03.bmp'))
    try {
        $third = Get-WheelPosition $image
        if ($third.Page -ne 3) { throw 'Third page marker' }
    } finally { $image.Dispose() }
    $first = @{Page=1; First=0; Last=59}
    $edge = @{Page=1; First=132; Last=191}
    $second = @{Page=2; First=0; Last=59}
    if ((Get-TimingPhase $first Start 0) -ne 'Approach' -or
        (Get-TimingPhase $edge Approach 9) -ne 'Edge' -or
        (Get-TimingPhase $edge Edge 1) -ne 'Probe' -or
        (Get-TimingPhase $edge Probe 5) -ne 'Limit' -or
        (Get-TimingPhase $second Edge 3) -ne 'Back' -or
        (Get-TimingPhase $second Back 6) -ne 'Limit' -or
        (Get-TimingPhase $edge Back 3) -ne 'Returned' -or
        (Get-TimingPhase $third Edge 4) -ne 'Review' -or
        (Get-TimingPhase $null Probe 2) -ne 'Review') { throw 'Timing transitions' }
    $paired = @(Get-BoundaryCases)
    if ($paired.Length -ne 24 -or ($paired.Mode | Sort-Object -Unique).Length -ne 24) { throw 'Boundary cases' }
    $intervals = 0,180,195,205,220,260,0,260,220,205,195,180
    foreach ($j in 0..23) {
        $trial = $paired[$j]
        $gap = $intervals[($j -shr 1)]
        $setting = if ($j -lt 12) { 1-($j % 2) } else { $j % 2 }
        $shots = if ($gap -eq 0) { 3 } else { 4 }
        if ($trial.Smooth -ne $setting -or $trial.Count -ne $shots -or
            (Get-ShotGap $trial 3) -ne $gap -or $trial.Gap -ne 100) { throw "Boundary case $j" }
    }
    $ini = Join-Path $dir 'boundary.ini'
    foreach ($setting in 0,1) {
        [IO.File]::WriteAllText($ini,"SmoothScroll=1`r`nButton_3_1=17`r`nButton_4_1=19`r`nScrollSpool=0")
        Set-BoundaryProfile $ini $setting
        if ([IO.File]::ReadAllText($ini) -ne "SmoothScroll=$setting`r`nButton_3_1=130`r`nButton_4_1=128`r`nScrollSpool=2") {
            throw 'Boundary profile'
        }
    }
    $extra = @(Get-FourthCases)
    if ($extra.Length -ne 14 -or ($extra.Mode | Sort-Object -Unique).Length -ne 14) { throw 'Fourth cases' }
    $expected = 0,100,140,180,220,260,500,0,500,260,220,180,140,100
    for ($j=0; $j -lt $extra.Length; $j++) {
        $trial = $extra[$j]
        $shots = if ($expected[$j] -eq 0) { 3 } else { 4 }
        if ($trial.Count -ne $shots -or (Get-ShotGap $trial 1) -ne 100 -or
            (Get-ShotGap $trial 2) -ne 100 -or (Get-ShotGap $trial 3) -ne $expected[$j]) {
            throw "Fourth input schedule $j"
        }
    }
    $cases = @(Get-TimingCases)
    if ((Get-ShotGap $cases[-1] 3) -ne 250) { throw 'Original burst interval' }
    if ($cases.Length -ne 9 -or ($cases.Mode | Sort-Object -Unique).Length -ne 9) { throw 'Timing cases' }
}

function Invoke-WheelTrial([IntPtr]$Window,[string]$Directory,[string]$Mode,[string]$Report) {
    if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Viewer lost focus' }
    [OriginalProbe]::Press($Window,67) # C, command 27 (original size)
    Add-Type -AssemblyName System.Windows.Forms
    $lines = [Windows.Forms.SystemInformation]::MouseWheelScrollLines
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $reversePending = $Mode -eq 'reverse'
    $previous = $null
    $still = 0
    $delta = 0
    for ($i=0; $i -le 32; $i++) {
        $sent = $clock.ElapsedMilliseconds
        $child = $null
        if ($i) { $child = [OriginalProbe]::CenterInput($Window,$false,$delta) }
        Start-Sleep -Milliseconds 800
        $file = '{0:D2}.png' -f $i
        $pos = Save-Frame $Window (Join-Path $Directory $file) -Wheel
        if ($pos -and $previous -and $pos.Page -eq $previous.Page -and
            $pos.First -eq $previous.First -and $pos.Last -eq $previous.Last) {
            $still++
        } else { $still = 0 }
        $next = Get-WheelAction $pos $still $reversePending
        if ($i -eq 0 -and $next -eq 'Page2') { $next = 'Review' }
        if ($i -eq 32 -and $next -in 'Up','Down') { $next = 'Limit' }
        $rowPosition = $pos
        if (!$pos) { $rowPosition = [pscustomobject]@{Page=$null; First=$null; Last=$null} }
        [pscustomobject]@{
            Mode=$Mode; Lines=$lines; Step=$i; SentMs=$sent; Delta=$delta; File=$file
            CenterIsChild=$child
            Page=$rowPosition.Page; First=$rowPosition.First; Last=$rowPosition.Last
            Still=$still; Next=$next; Dpi=[OriginalProbe]::GetDpiForWindow($Window)
        } | Export-Csv $Report -NoTypeInformation -Append -Encoding UTF8
        if ($next -notin 'Up','Down') { break }
        $previous = $pos
        $delta = -120
        if ($next -eq 'Up') { $delta = 120; $reversePending = $false }
    }
}

function Test-WheelProbe([string]$Directory) {
    foreach ($delta in -120,120) {
        $packed = [OriginalProbe]::WheelParam($delta).ToInt32()
        if (($packed -shr 16) -ne $delta -or ($packed -band 65535) -ne 0) { throw 'Wheel encoding' }
    }
    New-WheelPages $Directory
    foreach ($page in 1,2) {
        $bmp = [Drawing.Bitmap]::new((Join-Path $Directory "0$page.bmp"))
        try {
            foreach ($top in 0,512,1152) {
                $crop = $bmp.Clone([Drawing.Rectangle]::new(0,$top,320,384),$bmp.PixelFormat)
                try {
                    $pos = Get-WheelPosition $crop
                    if (!$pos -or $pos.Page -ne $page -or $pos.First -ne ($top/8) -or
                        $pos.Last -ne ($top/8+47)) { throw 'Wheel crop' }
                } finally { $crop.Dispose() }
            }
            if ($page -eq 1) {
                if ((Get-WheelAction (Get-WheelPosition $bmp) 0 $false) -ne 'Fits' -or
                    (Get-WheelAction $pos 1 $true) -ne 'Up' -or
                    (Get-WheelAction $pos 1 $false) -ne 'Down' -or
                    (Get-WheelAction $pos 5 $false) -ne 'Stationary') { throw 'Wheel boundary' }
            } elseif ((Get-WheelAction $pos 0 $false) -ne 'Page2') { throw 'Page transition' }
        } finally { $bmp.Dispose() }
    }
    if ((Get-WheelAction $null 0 $false) -ne 'Review') { throw 'Missing marker' }
    $ini = Join-Path $Directory 'test.ini'
    $prefix = [byte[]](59,130,160,13,10)
    $sample = "ScrollSpool=0`r`nButton_3_1=17`r`nButton_4_1=19`r`nButton_4_10=19`r`n"
    foreach ($mode in 'standard','combined','spool2','reverse') {
        [IO.File]::WriteAllBytes($ini,($prefix + [Text.Encoding]::ASCII.GetBytes($sample)))
        Set-WheelProfile $ini $mode
        $expected = $sample
        if ($mode -ne 'standard') { $expected = $sample.Replace('=17','=130').Replace('4_1=19','4_1=128') }
        if ($mode -in 'spool2','reverse') { $expected = $expected.Replace('Spool=0','Spool=2') }
        if ([BitConverter]::ToString([IO.File]::ReadAllBytes($ini)) -ne
            [BitConverter]::ToString([byte[]]($prefix + [Text.Encoding]::ASCII.GetBytes($expected)))) {
            throw "Wheel profile $mode"
        }
    }
}

function Set-InputControl([string]$Path,[string]$Mode) {
    $changes = @{Button_4_1=@(19,1); Gesture_3=@(4210,4097)}
    if ($Mode -eq 'hookOff') { $changes.MouseHook = @(1,0) }
    Set-ProbeValues $Path $changes
}

function Get-ControlResult([string]$Action,[string]$Before,[string]$After) {
    if ($Before -ne '2') { return 'Review' }
    if ($After -eq '2') { return 'Unchanged' }
    if ($Action -eq 'Click') {
        if ($After -eq '1') { return 'Expected' }
    } elseif ($After -eq '3') { return 'Expected' }
    return 'Review'
}

function Invoke-InputControl([IntPtr]$Window,[string]$Directory,[string]$Mode,[string]$Report) {
    foreach ($action in 'Key','WheelMain','WheelCenter','Click','Drag') {
        foreach ($key in 36,39) {
            if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Viewer lost focus' }
            [OriginalProbe]::Press($Window,$key)
            Start-Sleep -Milliseconds 450
        }
        $before = Save-Frame $Window (Join-Path $Directory "$action-before.png")
        $child = $null
        $after = ''
        if ($before -eq '2') {
            if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Viewer lost focus' }
            switch ($action) {
                'Key' { [OriginalProbe]::Press($Window,39) }
                'WheelMain' { [OriginalProbe]::Wheel($Window,-120) }
                'WheelCenter' { $child = [OriginalProbe]::CenterInput($Window,$false,-120) }
                'Click' { $child = [OriginalProbe]::CenterInput($Window,$true,0) }
                'Drag' { [void][OriginalProbe]::DragRight($Window,0) }
            }
            Start-Sleep -Milliseconds 800
            $after = Save-Frame $Window (Join-Path $Directory "$action-after.png")
        }
        $result = Get-ControlResult $action $before $after
        [pscustomobject]@{
            Mode=$Mode; Action=$action; Before=$before; After=$after; CenterIsChild=$child; Result=$result
        } | Export-Csv $Report -NoTypeInformation -Append -Encoding UTF8
        if ($before -ne '2' -or ($action -eq 'Key' -and $result -ne 'Expected')) { break }
    }
}

function Test-FollowUp([string]$Directory) {
    foreach ($w in 359,360,361) {
        $dir = Join-Path $Directory "pair-$w"
        New-ProbePages $dir 359 $w
        foreach ($n in 5,6) {
            $image = [Drawing.Bitmap]::new((Join-Path $dir "0$n.bmp"))
            try {
                $width = if ($n -eq 5) { 359 } else { $w }
                if ($image.Width -ne $width -or $image.Height -ne 360 -or (Get-PageHints $image) -ne "$n") {
                    throw 'Second candidate dimensions'
                }
            } finally { $image.Dispose() }
        }
    }
    $file = Join-Path $Directory 'control.ini'
    foreach ($mode in 'hookOn','hookOff') {
        [IO.File]::WriteAllText($file,"Button_4_1=19`r`nGesture_3=4210`r`nMouseHook=1")
        Set-InputControl $file $mode
        $hook = [int]($mode -eq 'hookOn')
        if ([IO.File]::ReadAllText($file) -ne "Button_4_1=1`r`nGesture_3=4097`r`nMouseHook=$hook") { throw 'Control settings' }
    }
    if ((Get-ControlResult Click 2 1) -ne 'Expected' -or
        (Get-ControlResult Drag 2 1) -ne 'Review' -or
        (Get-ControlResult WheelMain 2 2) -ne 'Unchanged' -or
        (Get-ControlResult Key 1 3) -ne 'Review' -or
        (Get-ControlResult WheelCenter 2 3) -ne 'Expected') { throw 'Control results' }
}

function Set-GestureProfile([string]$Path,[string]$Mode) {
    # Test-only bindings: R -> Next, R>R -> Last. All trials start at 02.
    $changes = @{Gesture_3=@(4210,4097); Gesture_5=@(8199,8203)}
    if ($Mode -eq 'short') { $changes.GestureSplitTime = @(200,100) }
    if ($Mode -eq 'ignore') { $changes.GestureIgnoreSame = @(0,1) }
    Set-ProbeValues $Path $changes
}

function Get-DragHint([string]$Before,[string]$After) {
    if ($Before -ne '2') { return 'Review' }
    switch ($After) {
        '3' { return 'NextCandidate' }
        '7' { return 'LastCandidate' }
        '2' { return 'Unchanged' }
        '1' { return 'PreviousCandidate' }
        default { return 'Review' }
    }
}

function Invoke-GestureTrial([IntPtr]$Window,[string]$Directory,[string]$Mode,[string]$Report) {
    $gaps = 0,50,100,150,200,250,400
    foreach ($pass in 1,2) {
        if ($pass -eq 2) { [Array]::Reverse($gaps) }
        foreach ($gap in $gaps) {
            $id = "$pass-$gap"
            foreach ($key in 36,39) {
                if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Viewer lost focus' }
                [OriginalProbe]::Press($Window,$key)
                Start-Sleep -Milliseconds 450
            }
            $before = Save-Frame $Window (Join-Path $Directory "$id-before.png")
            $measured = $null
            $after = ''
            if ($before -eq '2') {
                $measured = [OriginalProbe]::DragRight($Window,$gap)
                Start-Sleep -Milliseconds 800
                $after = Save-Frame $Window (Join-Path $Directory "$id-after.png")
            }
            $hint = Get-DragHint $before $after
            [pscustomobject]@{
                Mode=$Mode; Pass=$pass; PauseMs=$gap; GapMs=$measured
                Before=$before; After=$after; Hint=$hint
                Dpi=[OriginalProbe]::GetDpiForWindow($Window)
            } | Export-Csv $Report -NoTypeInformation -Append -Encoding UTF8
            if ($before -ne '2') { return }
        }
    }
}

# Never archive the working directories: they contain original files and screen captures.
function New-ObservationReport([string]$Directory) {
    $sources = [ordered]@{
        'standard.csv'='basic\standard\frames.csv'
        'manga.csv'='basic\manga\frames.csv'
        'layout.csv'='layout\layout.csv'
        'wheel.csv'='wheel\wheel.csv'
        'gesture.csv'='gesture\gesture.csv'
    }
    $report = Join-Path $Directory 'observations.zip'
    $archive = [IO.Compression.ZipFile]::Open($report,[IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in $sources.Keys) {
            $file = Join-Path $Directory $sources[$name]
            if (Test-Path -LiteralPath $file -PathType Leaf) {
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive,$file,$name)
            } else { Write-Warning "Missing $name" }
        }
    } finally { $archive.Dispose() }
    Write-Host "CSV report: $report"
}

function Test-GestureProbe([string]$Directory) {
    foreach ($step in 1..20) {
        $expectedGap = if ($step -eq 11) { 250 } else { 10 }
        if ([OriginalProbe]::DelayBeforeMove($step,250) -ne $expectedGap -or
            [OriginalProbe]::DelayBeforeMove($step,0) -ne 10) { throw 'Drag pause' }
    }
    $file = Join-Path $Directory 'sample.ini'
    $sample = "Gesture_3=4210`r`nGesture_5=8199`r`nGestureSplitTime=200`r`nGestureIgnoreSame=0`r`n"
    foreach ($mode in 'base','short','ignore') {
        [IO.File]::WriteAllText($file,$sample,[Text.Encoding]::ASCII)
        Set-GestureProfile $file $mode
        $expected = $sample.Replace('4210','4097').Replace('8199','8203')
        if ($mode -eq 'short') { $expected = $expected.Replace('Time=200','Time=100') }
        if ($mode -eq 'ignore') { $expected = $expected.Replace('Same=0','Same=1') }
        if ([IO.File]::ReadAllText($file) -cne $expected) { throw "Gesture profile $mode" }
    }
    if ((Get-DragHint '2' '3') -ne 'NextCandidate' -or
        (Get-DragHint '2' '7') -ne 'LastCandidate' -or
        (Get-DragHint '2' '1') -ne 'PreviousCandidate' -or
        (Get-DragHint '2' '2') -ne 'Unchanged' -or
        (Get-DragHint '1' '3') -ne 'Review' -or
        (Get-DragHint '2' '3,4') -ne 'Review') { throw 'Gesture hint' }

    foreach ($path in 'basic\standard\frames.csv','basic\manga\frames.csv','layout\layout.csv',
                       'wheel\wheel.csv','gesture\gesture.csv','gesture\extra.csv','gesture\screen.png','basic\app\viewer.exe') {
        $target = Join-Path $Directory $path
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        [IO.File]::WriteAllText($target,'fixture')
    }
    New-ObservationReport $Directory
    $archive = [IO.Compression.ZipFile]::OpenRead((Join-Path $Directory 'observations.zip'))
    try {
        $entries = ($archive.Entries | ForEach-Object { $_.FullName } | Sort-Object) -join ','
        if ($entries -ne 'gesture.csv,layout.csv,manga.csv,standard.csv,wheel.csv') { throw 'Report allowlist' }
    } finally { $archive.Dispose() }
}

# Each hint is one frame, in left-to-right screen order. Never sort the pair.
function Get-SweepAction([string]$Key, [string]$Hint, [string]$Previous) {
    if ($Hint -notmatch '^[1-7](,[1-7])?$') { return 'Review' }
    if ($Key -eq 'Start') { return 'Space' }
    if ($Key -in 'Space','Opening') {
        if ($Hint.Split(',') -notcontains '1') { return 'Review' }
        return 'Right'
    }
    if ($Hint -eq $Previous) { return 'Review' }
    if ($Key -eq 'Right') {
        if ($Hint.Split(',') -contains '7') { return 'Left' }
        return 'Right'
    }
    if ($Hint.Split(',') -contains '1') { return 'Done' }
    return 'Left'
}

function Get-SweepResult([string[]]$Forward, [string[]]$Backward) {
    if ($Forward.Count -ne $Backward.Count) { return 'Different' }
    for ($i=0; $i -lt $Forward.Count; $i++) {
        if ($Forward[$i] -ne $Backward[$Backward.Count-1-$i]) { return 'Different' }
    }
    $seen = ($Forward -join ',').Split(',') | Sort-Object
    if (($seen -join ',') -ne '1,2,3,4,5,6,7') { return 'Review' }
    return 'SameHints'
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('MMN-Probe-' + [guid]::NewGuid().ToString('N'))
$pages = Join-Path $root 'pages'
Write-Host $root
if ($SelfTest) {
    try {
        New-ProbePages $pages
        $test = [Drawing.Bitmap]::new(600,420)
        $g = [Drawing.Graphics]::FromImage($test)
        try {
            if ((Get-PageHints $test) -ne '') { throw 'Blank frame' }
            foreach ($i in 1..7) {
                $bmp = [Drawing.Bitmap]::new((Join-Path $pages ('{0:D2}.bmp' -f $i)))
                try {
                    if ((Get-PageHints $bmp) -ne "$i") { throw "Page $i" }
                    if ($i -le 2) { $g.DrawImageUnscaled($bmp,((2-$i)*300),0) }
                } finally { $bmp.Dispose() }
            }
            if ((Get-PageHints $test) -ne '2,1') { throw 'Spread order' }
        } finally { $g.Dispose(); $test.Dispose() }
        foreach ($w in 359,360,361) {
            $dir = Join-Path $root "test-$w"
            New-ProbePages $dir $w
            $bmp = [Drawing.Bitmap]::new((Join-Path $dir '05.bmp'))
            try {
                if ($bmp.Width -ne $w -or $bmp.Height -ne 360 -or (Get-PageHints $bmp) -ne '5') {
                    throw "Boundary page $w"
                }
            } finally { $bmp.Dispose() }
        }
        if ((Get-SweepAction Start '1' '') -ne 'Space' -or
            (Get-SweepAction Opening '1' '') -ne 'Right' -or
            (Get-SweepAction Opening '3,2' '') -ne 'Review' -or
            (Get-SweepAction Space '2,1' '1') -ne 'Right' -or
            (Get-SweepAction Right '7,6' '5') -ne 'Left' -or
            (Get-SweepAction Left '2,1' '3') -ne 'Done' -or
            (Get-SweepAction Right '3' '3') -ne 'Review' -or
            (Get-SweepAction Left '' '3') -ne 'Review') { throw 'Sweep actions' }
        $fwd = '2,1','3','4','6,5','7'
        if ((Get-SweepResult $fwd @('7','6,5','4','3','2,1')) -ne 'SameHints' -or
            (Get-SweepResult $fwd @('7','5,6','4','3','2,1')) -ne 'Different' -or
            (Get-SweepResult $fwd @('7','2,1')) -ne 'Different' -or
            (Get-SweepResult @('1','7') @('7','1')) -ne 'Review') { throw 'Sweep results' }
        Test-DistanceProbe $root
        Test-WheelProbe (Join-Path $root 'wheel')
        Test-ReturnProbe (Join-Path $root 'return')
        Test-TimingProbe $root
        Test-FollowUp $root
        Test-GestureProbe $root
        Write-Host 'PASS'
    } finally { if (Test-Path $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    return
}

if (Get-Process -Name MangaMeeya -ErrorAction SilentlyContinue) { throw 'Close MangaMeeya first' }
if ($root -match '[^\x00-\x7f]') { throw 'Use an ASCII TEMP path in the VM' }
$zip = (Get-Item -LiteralPath $ZipPath).FullName
$expected = '0be3202b20b0f2930d98efe3f716ecc5215012dc24e9c24b345824a89a44b2de'
if ((Get-FileHash -LiteralPath $zip).Hash -ne $expected) { throw 'Unexpected original ZIP' }

function Invoke-OriginalStudy([string]$Root,[bool]$LayoutSweep,[bool]$WheelSweep,[bool]$GestureSweep,[bool]$Controls=$false) {
    $pages = Join-Path $Root 'pages'
    if ($ReturnSweep) {
        if (!$SpreadSteps) { New-WheelPages $pages 6 }
    }
    elseif ($WheelTiming) { New-WheelPages $pages 3 }
    elseif ($WheelSweep) { New-WheelPages $pages }
    elseif (!$LayoutSweep -and !$DistanceSweep) { New-ProbePages $pages }
    $keys = @{Start=0; Right=39; Left=37; Home=36; End=35; Space=32; Down=40; Up=38; PgDn=34; PgUp=33}
    $steps = 'Start','Right','Right','Left','Home','Down','Up','Home','PgDn','PgUp','Home','Space','Right','Right','Right','Left','End','Home'
    $variablePage = if ($FollowUp) { 6 } else { 5 }
    $opening = $StartupLayout -or $FollowUp
    $cases = if ($LayoutRetry) {
        Get-LayoutRetryCases
    } elseif ($LayoutBatch -and $DistanceSweep) {
        Get-LayoutBatchCases
    } elseif ($LayoutBatch -and $SpreadSteps) {
        Get-LeftWheelCases
    } elseif ($NextBatch) {
        Get-NextBatchCases
    } elseif ($DistanceSweep) {
        Get-DistanceCases
    } elseif ($SpreadSteps) {
        Get-SpreadStepCases
    } elseif ($SpreadRetry) {
        Get-SpreadRetryCases
    } elseif ($ReturnSweep) {
        Get-ReturnCases
    } elseif ($SmoothBoundary) {
        Get-BoundaryCases
    } elseif ($FourthInput) {
        Get-FourthCases
    } elseif ($WheelTiming) {
        Get-TimingCases
    } elseif ($Controls) {
        foreach ($mode in 'hookOn','hookOff') { [pscustomobject]@{Name='standard'; Mode=$mode} }
    } elseif ($GestureSweep) {
        foreach ($mode in 'base','short','ignore') {
            [pscustomobject]@{Name='standard'; Mode=$mode}
        }
    } elseif ($WheelSweep) {
        foreach ($mode in 'standard','combined','spool2','reverse') {
            [pscustomobject]@{Name='standard'; Mode=$mode}
        }
    } else {
        foreach ($name in 'standard','manga') {
            if ($opening -and $name -ne 'manga') { continue }
            if ($LayoutSweep) {
                foreach ($w in 359,360,361) { [pscustomobject]@{Name=$name; Width=$w} }
            } else { [pscustomobject]@{Name=$name; Width=360} }
        }
    }
    $completed = 0
    foreach ($case in $cases) {
        if ($NextBatch -or $LayoutBatch -or $LayoutRetry) {
            $completed++
            Write-Host "[$completed/$($cases.Count)] $($case.Mode)"
        }
        $profile = $case.Name
        $out = Join-Path $root $profile
        if ($DistanceSweep -or $Controls -or $WheelSweep -or $GestureSweep) { $out = Join-Path $root $case.Mode }
        if ($SpreadSteps) {
            $pages = Join-Path $out 'pages'
            New-WheelPages $pages 6 $case.Width
        }
        if ($DistanceSweep) {
            $mixed = ($LayoutBatch -or $LayoutRetry) -and $case.Mixed
            $pages = Join-Path $root "distance-pages-$($case.Count)"
            if ($mixed) { $pages += '-mixed' }
            if (!(Test-Path -LiteralPath $pages)) { New-DistancePages $pages $case.Count $mixed }
        }
        if ($LayoutSweep) {
            $out = Join-Path $out ([string]$case.Width)
            $pages = Join-Path $out 'pages'
            if ($FollowUp) { New-ProbePages $pages 359 $case.Width }
            else { New-ProbePages $pages $case.Width }
            $forward = @()
            $backward = @()
            $previous = ''
            $result = 'Review'
            $action = if ($opening) { 'Opening' } else { 'Start' }
            $limit = 14 # Start, Space, at most six moves each way
        } else { $limit = $steps.Length }
        $app = Join-Path $out 'app'
        [void][IO.Directory]::CreateDirectory($app)
        $archive = [IO.Compression.ZipFile]::Open($zip,[IO.Compression.ZipArchiveMode]::Read,[Text.Encoding]::GetEncoding(932))
        try {
            foreach ($entry in $archive.Entries) {
                if (!$entry.FullName.StartsWith('MangaMeeya v7.4b/') -or !$entry.Name) { continue }
                $relative = $entry.FullName.Substring('MangaMeeya v7.4b/'.Length)
                if ($relative -like '*.ini') {
                    if (($relative -eq 'MangaMeeya.ini') -ne ($profile -eq 'standard')) { continue }
                    $relative = 'MangaMeeya.ini'
                } elseif ($relative -like '*.txt') { continue }
                $target = Join-Path $app $relative
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry,$target)
            }
        } finally { $archive.Dispose() }
        $ini = Join-Path $app 'MangaMeeya.ini'
        Copy-Item $ini (Join-Path $out 'before.ini')
        $exe = Join-Path $app 'MangaMeeya.exe'
        $iniHash = (Get-FileHash $ini).Hash
        $expectedIni = if ($profile -eq 'standard') {
            '4114dedef971fb6925958debed5e8f4d5ebcf92d67d35ee162be0a3ca728411a'
        } else {
            '7526fc184980f412131ad476d1a89a77d1b1384e27c64736631fa8e9ebc1938e'
        }
        if ($iniHash -ne $expectedIni) { throw 'Wrong profile' }
        if ($DistanceSweep -or $Controls -or $WheelSweep -or $GestureSweep) {
            if ($DistanceSweep) { Set-DistanceProfile $ini $case }
            elseif ($Controls) { Set-InputControl $ini $case.Mode }
            elseif ($GestureSweep) { Set-GestureProfile $ini $case.Mode }
            elseif ($ReturnSweep) { Set-ReturnProfile $ini $case.Size }
            elseif ($SmoothBoundary) { Set-BoundaryProfile $ini $case.Smooth }
            elseif ($WheelTiming) { Set-WheelProfile $ini 'spool2' }
            else { Set-WheelProfile $ini $case.Mode }
            Copy-Item $ini (Join-Path $out 'trial.ini')
        }
        $process = Start-Process -FilePath $exe -WorkingDirectory $app -ArgumentList ('"' + (Join-Path $pages '01.bmp') + '"') -PassThru
        try {
            for ($n=0; $n -lt 100; $n++) {
                Start-Sleep -Milliseconds 100
                $process.Refresh()
                if ($process.HasExited) { throw 'Viewer exited' }
                if ($process.MainWindowHandle -ne [IntPtr]::Zero) { break }
            }
            $window = $process.MainWindowHandle
            if ($window -eq [IntPtr]::Zero) { throw 'Viewer did not open' }
            Start-Sleep -Milliseconds 1500
            if ($DistanceSweep) {
                Invoke-DistanceTrial $window $out $case (Join-Path $root 'distance.csv')
            } elseif ($Controls) {
                Invoke-InputControl $window $out $case.Mode (Join-Path $root 'controls.csv')
            } elseif ($GestureSweep) {
                Invoke-GestureTrial $window $out $case.Mode (Join-Path $root 'gesture.csv')
            } elseif ($ReturnSweep) {
                $reportName = if ($SpreadSteps) { 'spread-steps.csv' } elseif ($SpreadRetry) { 'spread.csv' } else { 'return.csv' }
                Invoke-ReturnTrial $window $out $case (Join-Path $root $reportName)
            } elseif ($WheelTiming) {
                $reportName = if ($SmoothBoundary) { 'boundary.csv' } elseif ($FourthInput) { 'fourth.csv' } else { 'timing.csv' }
                Invoke-TimingTrial $window $out $case (Join-Path $root $reportName)
            } elseif ($WheelSweep) {
                Invoke-WheelTrial $window $out $case.Mode (Join-Path $root 'wheel.csv')
            } else {
                for ($i=0; $i -lt $limit; $i++) {
                    $key = if ($LayoutSweep) { $action } else { $steps[$i] }
                    if ($process.HasExited -or [OriginalProbe]::GetForegroundWindow() -ne $window) { throw 'Viewer unavailable' }
                    if ($i) { [OriginalProbe]::Press($window,$keys[$key]) }
                    Start-Sleep -Milliseconds 800
                    $file = '{0:D2}-{1}.png' -f $i,$key
                    $hint = Save-Frame $window (Join-Path $out $file)
                    [pscustomobject]@{
                        Profile=$profile; Step=$i; Key=$key; File=$file; LeftToRight=$hint
                        Ini=$iniHash; Dpi=[OriginalProbe]::GetDpiForWindow($window); OS=[Environment]::OSVersion.VersionString
                    } | Export-Csv (Join-Path $out 'frames.csv') -NoTypeInformation -Append -Encoding UTF8
                    if ($LayoutSweep) {
                        $action = Get-SweepAction $key $hint $previous
                        if ($key -in 'Opening','Space','Right') { $forward += $hint }
                        if ($action -eq 'Left' -or $action -eq 'Done') { $backward += $hint }
                        $previous = $hint
                        if ($action -eq 'Done') {
                            $result = Get-SweepResult $forward $backward
                            break
                        }
                        if ($action -eq 'Review' -or ($action -eq 'Right' -and $forward.Count -ge 7)) { break }
                    }
                    if (!$hint) {
                        if (!$AllStudies) { throw "No page color detected in $file" }
                        Write-Warning "No page color detected in $profile/$file. Skipping remaining keys."
                        break
                    }
                }
            }
        } finally {
            if (!$process.HasExited) {
                [void]$process.CloseMainWindow()
                if (!$process.WaitForExit(5000)) { Write-Warning 'Close the viewer manually' }
            }
        }
        if (!$process.HasExited) { throw 'Viewer still running' }
        Copy-Item $ini (Join-Path $out 'after.ini')
        if ($LayoutSweep) {
            [pscustomobject]@{
                Profile=$profile; Width=$case.Width; Height=360; FromStartup=$opening; VariablePage=$variablePage
                Forward=$forward -join ' / '; Backward=$backward -join ' / '; Result=$result
            } | Export-Csv (Join-Path $root 'layout.csv') -NoTypeInformation -Append -Encoding UTF8
        }
    }
    if ($NextBatch -or $LayoutBatch -or $LayoutRetry) { return }
    elseif ($DistanceSweep) { Write-Host 'Review distance.csv and PNGs.' }
    elseif ($Controls) { Write-Host 'Review controls.csv and PNGs.' }
    elseif ($GestureSweep) { Write-Host 'Review gesture.csv and PNGs.' }
    elseif ($SpreadSteps) { Write-Host 'Review spread-steps.csv and PNGs.' }
    elseif ($SpreadRetry) { Write-Host 'Review spread.csv and PNGs.' }
    elseif ($ReturnSweep) { Write-Host 'Review return.csv and PNGs.' }
    elseif ($SmoothBoundary) { Write-Host 'Review boundary.csv and PNGs.' }
    elseif ($FourthInput) { Write-Host 'Review fourth.csv and PNGs.' }
    elseif ($WheelTiming) { Write-Host 'Review timing.csv and PNGs.' }
    elseif ($WheelSweep) { Write-Host 'Review wheel.csv and PNGs.' }
    elseif ($LayoutSweep) { Write-Host 'Review layout.csv with frames.csv and PNGs.' }
    else { Write-Host 'Captured both profiles. Review frames.csv and PNGs.' }
}

if ($NextBatch -or $LayoutBatch -or $LayoutRetry) {
    $DistanceSweep = $true
    $target = Join-Path $PSScriptRoot ('MMN-results-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        Invoke-OriginalStudy $root $false $false $false
        if ($LayoutBatch) {
            $DistanceSweep = $false
            $ReturnSweep = $true
            $SpreadSteps = $true
            Invoke-OriginalStudy $root $false $true $false
        }
    } finally {
        if (Test-Path -LiteralPath $root) { Save-BatchReport $root $target -Layout:$LayoutBatch -RetryLayout:$LayoutRetry }
    }
} elseif ($FollowUp) {
    Invoke-OriginalStudy $root $true $false $false
    Invoke-OriginalStudy $root $false $false $false $true
} elseif ($AllStudies) {
    try {
        foreach ($study in 'basic','layout','wheel','gesture') {
            Write-Host "Starting $study"
            Invoke-OriginalStudy (Join-Path $root $study) ($study -eq 'layout') ($study -eq 'wheel') ($study -eq 'gesture')
        }
    } finally {
        if (Test-Path -LiteralPath $root) { New-ObservationReport $root }
    }
} else {
    Invoke-OriginalStudy $root ($LayoutSweep.IsPresent -or $StartupLayout.IsPresent) ($SpreadSteps.IsPresent -or $SpreadRetry.IsPresent -or $ReturnSweep.IsPresent -or $WheelSweep.IsPresent -or $WheelTiming.IsPresent) $GestureSweep.IsPresent
}
