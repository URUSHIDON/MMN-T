[CmdletBinding(DefaultParameterSetName='Observe')]
param(
    [Parameter(Mandatory,ParameterSetName='Observe')][string]$ZipPath,
    [Parameter(ParameterSetName='Observe')][switch]$LayoutSweep,
    [Parameter(Mandatory,ParameterSetName='SelfTest')][switch]$SelfTest
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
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
function New-ProbePages([string]$Directory, [int]$FifthWidth = 360) {
    [void][IO.Directory]::CreateDirectory($Directory)
    for ($i=0; $i -lt $colors.Count; $i++) {
        $width, $height = 300, 420
        if ($i -eq 3) { $width, $height = 600, 300 }
        if ($i -eq 4) { $width, $height = $FifthWidth, 360 }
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

function Get-PageHints([Drawing.Bitmap]$Image) {
    $lookup = @{}
    for ($i=0; $i -lt $colors.Count; $i++) {
        $lookup[[Drawing.Color]::FromName($colors[$i]).ToArgb()] = $i+1
    }
    $hits = @{}
    for ($x=5; $x -lt $Image.Width; $x+=12) {
        for ($y=5; $y -lt $Image.Height; $y+=12) {
            $page = $lookup[$Image.GetPixel($x,$y).ToArgb()]
            if ($null -eq $page) { continue }
            if (!$hits.ContainsKey($page)) { $hits[$page] = @{Samples=0; Sum=0} }
            $hits[$page].Samples++
            $hits[$page].Sum += $x
        }
    }
    ($hits.Keys | Where-Object { $hits[$_].Samples -ge 12 } |
        Sort-Object { $hits[$_].Sum / $hits[$_].Samples }) -join ','
}

function Save-Frame([IntPtr]$Window,[string]$Path) {
    $rect = New-Object OriginalProbe+Rect
    if ([OriginalProbe]::GetForegroundWindow() -ne $Window -or
        ![OriginalProbe]::GetWindowRect($Window,[ref]$rect)) { throw 'Viewer lost focus' }
    $image = [Drawing.Bitmap]::new(($rect.Right-$rect.Left),($rect.Bottom-$rect.Top))
    $canvas = [Drawing.Graphics]::FromImage($image)
    try {
        $canvas.CopyFromScreen($rect.Left,$rect.Top,0,0,$image.Size)
        if ([OriginalProbe]::GetForegroundWindow() -ne $Window) { throw 'Focus changed' }
        $image.Save($Path,[Drawing.Imaging.ImageFormat]::Png)
        Get-PageHints $image
    } finally { $canvas.Dispose(); $image.Dispose() }
}

# Each hint is one frame, in left-to-right screen order. Never sort the pair.
function Get-SweepAction([string]$Key, [string]$Hint, [string]$Previous) {
    if ($Hint -notmatch '^[1-7](,[1-7])?$') { return 'Review' }
    if ($Key -eq 'Start') { return 'Space' }
    if ($Key -eq 'Space') {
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
        Write-Host 'PASS'
    } finally { if (Test-Path $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    return
}

if (Get-Process -Name MangaMeeya -ErrorAction SilentlyContinue) { throw 'Close MangaMeeya first' }
if ($root -match '[^\x00-\x7f]') { throw 'Use an ASCII TEMP path in the VM' }
$zip = (Get-Item -LiteralPath $ZipPath).FullName
$expected = '0be3202b20b0f2930d98efe3f716ecc5215012dc24e9c24b345824a89a44b2de'
if ((Get-FileHash -LiteralPath $zip).Hash -ne $expected) { throw 'Unexpected original ZIP' }
if (!$LayoutSweep) { New-ProbePages $pages }
$keys = @{Start=0; Right=39; Left=37; Home=36; End=35; Space=32; Down=40; Up=38; PgDn=34; PgUp=33}
$steps = 'Start','Right','Right','Left','Home','Down','Up','Home','PgDn','PgUp','Home','Space','Right','Right','Right','Left','End','Home'
$cases = foreach ($name in 'standard','manga') {
    if ($LayoutSweep) {
        foreach ($w in 359,360,361) { [pscustomobject]@{Name=$name; Width=$w} }
    } else { [pscustomobject]@{Name=$name; Width=360} }
}
foreach ($case in $cases) {
    $profile = $case.Name
    $out = Join-Path $root $profile
    if ($LayoutSweep) {
        $out = Join-Path $out ([string]$case.Width)
        $pages = Join-Path $out 'pages'
        New-ProbePages $pages $case.Width
        $forward = @()
        $backward = @()
        $previous = ''
        $result = 'Review'
        $action = 'Start'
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
                if ($key -in 'Space','Right') { $forward += $hint }
                if ($action -eq 'Left' -or $action -eq 'Done') { $backward += $hint }
                $previous = $hint
                if ($action -eq 'Done') {
                    $result = Get-SweepResult $forward $backward
                    break
                }
                if ($action -eq 'Review' -or ($action -eq 'Right' -and $forward.Count -ge 7)) { break }
            }
            if (!$hint) { throw "No page color detected in $file" }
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
            Profile=$profile; Width=$case.Width; Height=360
            Forward=$forward -join ' / '; Backward=$backward -join ' / '; Result=$result
        } | Export-Csv (Join-Path $root 'layout.csv') -NoTypeInformation -Append -Encoding UTF8
    }
}
if ($LayoutSweep) { Write-Host 'Review layout.csv with frames.csv and PNGs.' }
else { Write-Host 'Captured both profiles. Review frames.csv and PNGs.' }
