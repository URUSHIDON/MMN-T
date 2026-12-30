[CmdletBinding()]
param(
    [string]$AppPath = (Join-Path $PSScriptRoot '..\..\bin\Release\net10.0-windows\MangaMeeyaNext.exe'),
    [ValidateRange(200, 10000)]
    [int]$PageCount = 1200,
    [switch]$KeepArtifacts
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# Win32のウィンドウ外形を取得・変更し、WPFのSizeChangedイベントを実際に発生させる。
if (-not ('MangaMeeyaNextUiSmokeNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class MangaMeeyaNextUiSmokeNative
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(
        IntPtr hWnd, IntPtr hWndInsertAfter,
        int X, int Y, int cx, int cy, uint uFlags);
}
'@
}

function Wait-For {
    param([scriptblock]$Condition, [int]$TimeoutSeconds = 20, [string]$Description = 'UI condition')
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $result = & $Condition
        if ($null -ne $result) { return $result }
        Start-Sleep -Milliseconds 100
    }
    throw "タイムアウト: $Description"
}

function Find-ByAutomationId {
    param([System.Windows.Automation.AutomationElement]$Parent, [string]$AutomationId)
    $condition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $AutomationId)
    return $Parent.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Find-MenuItemByAutomationId {
    param(
        [System.Windows.Automation.AutomationElement]$Parent,
        [string]$AutomationId,
        [int]$TimeoutSeconds = 8
    )

    # MenuItemのControlTypeで先に絞ると、WPF UIAツリーの再構築中に候補が
    # 0件になることがある。AutomationId単独で検索し、取得後に型を検証する。
    # MenuItemはサブメニューPopupの別HWNDに現れる場合がある。
    # 各試行でRootElementから同一プロセスのWindowを列挙し直し、
    # MainMenu配下と各Window配下を検索する。古いAutomationElementは使い回さない。
    $processId = [int]$script:UiSmokeProcessId
    if ($processId -le 0) { $processId = $Parent.Current.ProcessId }
    $menuRootCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty,
        'MainMenu')
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty,
        $AutomationId)
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $lastLookupError = $null
    $lastSearchRoot = $null
    $lastWindowCount = 0

    while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        try {
            $freshWindows = (Get-ProcessWindows -ProcessId $processId)
            $lastWindowCount = $freshWindows.Count
            foreach ($freshWindow in $freshWindows) {
                $lastSearchRoot = $freshWindow
                $freshMenuRoot = $freshWindow.FindFirst(
                    [System.Windows.Automation.TreeScope]::Descendants,
                    $menuRootCondition)
                if ($null -ne $freshMenuRoot) {
                    $lastSearchRoot = $freshMenuRoot
                    $candidate = $freshMenuRoot.FindFirst(
                        [System.Windows.Automation.TreeScope]::Descendants,
                        $idCondition)
                    if ($null -ne $candidate) {
                        if ($candidate.Current.ControlType -ne [System.Windows.Automation.ControlType]::MenuItem) {
                            throw "AutomationId '$AutomationId' はMenuItemではありません: $($candidate.Current.ControlType)"
                        }
                        return $candidate
                    }
                }

                # Popup等でMainMenu配下に現れない要素も、同一プロセスWindow内で検索する。
                $candidate = $freshWindow.FindFirst(
                    [System.Windows.Automation.TreeScope]::Descendants,
                    $idCondition)
                if ($null -ne $candidate) {
                    if ($candidate.Current.ControlType -ne [System.Windows.Automation.ControlType]::MenuItem) {
                        throw "AutomationId '$AutomationId' はMenuItemではありません: $($candidate.Current.ControlType)"
                    }
                    return $candidate
                }
            }
            if ($freshWindows.Count -eq 0) {
                throw "ProcessId $processId のWindowをUIA RootElementから取得できません。"
            }
        }
        catch {
            $lastLookupError = $_.Exception.Message
        }
        Start-Sleep -Milliseconds 100
    }

    # 失敗時も最新のRootElementから再取得した各Windowを診断する。
    $diagnostics = @()
    $candidateCount = 0
    $searchScope = 'ProcessWindows'
    try {
        $freshWindows = (Get-ProcessWindows -ProcessId $processId)
        $lastWindowCount = $freshWindows.Count
        foreach ($freshWindow in $freshWindows) {
            $allElements = $freshWindow.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            $candidateCount += $allElements.Count
            for ($i = 0; $i -lt $allElements.Count; $i++) {
                $element = $allElements.Item($i)
                $actualId = [string]$element.Current.AutomationId
                $actualType = $element.Current.ControlType
                if (-not [string]::IsNullOrWhiteSpace($actualId) -or
                    $actualType -eq [System.Windows.Automation.ControlType]::MenuItem) {
                    $diagnostics += ('Type="{0}" Id="{1}" Name="{2}"' -f
                        $actualType.ProgrammaticName, $actualId, $element.Current.Name)
                }
                if ($diagnostics.Count -ge 80) { break }
            }
            if ($diagnostics.Count -ge 80) { break }
        }
    }
    catch {
        $diagnostics += "診断ツリー取得エラー: $($_.Exception.Message)"
    }

    $lastErrorText = if ($null -eq $lastLookupError) { 'なし' } else { $lastLookupError }
    throw ("AutomationId '{0}' のMenuItemを{1}秒以内に取得できませんでした。" +
        "ProcessId={2}, Window数={3}, 検索範囲={4}, UIA要素数={5}, 最終検索エラー={6}, 検出項目: {7}" -f
        $AutomationId, $TimeoutSeconds, $processId, $lastWindowCount,
        $searchScope, $candidateCount, $lastErrorText, ($diagnostics -join ' | '))
}

function Get-ProcessWindows {
    param([int]$ProcessId)
    $windows = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $windowMatches = @()
    for ($i = 0; $i -lt $windows.Count; $i++) {
        $window = $windows.Item($i)
        if ($window.Current.ProcessId -eq $ProcessId -and
            $window.Current.ControlType -eq [System.Windows.Automation.ControlType]::Window) {
            $windowMatches += $window
        }
    }
    return ,$windowMatches
}

function Find-ProcessWindowByName {
    param([int]$ProcessId, [string]$Name)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $nameCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::NameProperty, $Name)
    $processAndName = New-Object System.Windows.Automation.AndCondition($processCondition, $nameCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndName)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Expand-MenuItem {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)
    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($pattern.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $pattern.Expand()
        Wait-For -TimeoutSeconds 8 -Description "メニュー展開: $AutomationId" -Condition {
            try {
                $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
                $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
                if ($currentPattern.Current.ExpandCollapseState -eq [System.Windows.Automation.ExpandCollapseState]::Expanded) {
                    return $true
                }
            }
            catch { }
            return $null
        } | Out-Null
    }
}

function Invoke-MenuItem {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)
    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Invoke-NestedMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$TopLevelAutomationId,
        [string]$ParentAutomationId,
        [string]$ChildAutomationId
    )

    # WPFの階層メニューは展開直後にPopup HWND/UIAツリーが非同期で構築される。
    # Expandを呼ぶだけで次の階層を探さず、各階層のExpanded状態を再取得して確認する。
    Expand-MenuItem -MainWindow $MainWindow -AutomationId $TopLevelAutomationId
    Expand-MenuItem -MainWindow $MainWindow -AutomationId $ParentAutomationId

    # 子項目がUIAツリーへ現れ、操作可能になるまで最新のWindow群から再検索する。
    $child = Wait-For -TimeoutSeconds 8 -Description "サブメニュー項目の準備: $ChildAutomationId" -Condition {
        try {
            $candidate = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $ChildAutomationId
            if ($null -ne $candidate -and $candidate.Current.IsEnabled) {
                return $candidate
            }
        }
        catch { }
        return $null
    }

    try {
        $invokePattern = $child.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $invokePattern.Invoke()
    }
    catch {
        throw "サブメニュー項目 '$ChildAutomationId' を実行できませんでした。IsEnabled=$($child.Current.IsEnabled), Name='$($child.Current.Name)'。原因: $($_.Exception.Message)"
    }
}

function Read-FixedMoveCounts {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'PerformanceSettingsMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description "ページ移動設定ダイアログ" -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name "ページ移動・先読み・キャッシュ設定"
    }

    try {
        $values = @{}
        foreach ($entry in @(@{ Key = "Small"; Id = "FixedMoveSmallPages" }, @{ Key = "Medium"; Id = "FixedMoveMediumPages" }, @{ Key = "Large"; Id = "FixedMoveLargePages" })) {
            $field = Find-ByAutomationId -Parent $dialog -AutomationId $entry.Id
            if ($null -eq $field) { throw "固定移動設定欄が見つかりません: $($entry.Id)" }
            $raw = $field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
            $count = 0
            if (-not [int]::TryParse($raw, [ref]$count) -or $count -lt 1 -or $count -gt 1000) {
                throw "固定移動設定値が不正です: $($entry.Id)"
            }
            $values[$entry.Key] = $count
        }
        return [pscustomobject]$values
    }
    finally {
        $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button)
        $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
        for ($i = 0; $i -lt $buttons.Count; $i++) {
            $button = $buttons.Item($i)
            if ($button.Current.Name -eq "キャンセル") {
                $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                break
            }
        }
    }
}

function Set-FixedMoveCounts {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$Small,
        [int]$Medium,
        [int]$Large
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'PerformanceSettingsMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description "ページ移動設定ダイアログ" -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name "ページ移動・先読み・キャッシュ設定"
    }

    $saved = $false
    try {
        foreach ($entry in @(@{ Id = "FixedMoveSmallPages"; Value = $Small }, @{ Id = "FixedMoveMediumPages"; Value = $Medium }, @{ Id = "FixedMoveLargePages"; Value = $Large })) {
            $field = Find-ByAutomationId -Parent $dialog -AutomationId $entry.Id
            if ($null -eq $field) { throw "固定移動設定欄が見つかりません: $($entry.Id)" }
            $field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$entry.Value)
        }

        $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button)
        $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
        $okButton = $null
        for ($i = 0; $i -lt $buttons.Count; $i++) {
            $button = $buttons.Item($i)
            if ($button.Current.Name -eq "OK") { $okButton = $button; break }
        }
        if ($null -eq $okButton) { throw "設定画面のOKボタンが見つかりません。" }
        $okButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Wait-For -TimeoutSeconds 15 -Description "ページ移動設定の保存完了" -Condition {
            if ($null -eq (Find-ProcessWindowByName -ProcessId $ProcessId -Name "ページ移動・先読み・キャッシュ設定")) { return $true }
            return $null
        } | Out-Null
        $saved = $true
    }
    finally {
        if (-not $saved) {
            $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                [System.Windows.Automation.ControlType]::Button)
            $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
            for ($i = 0; $i -lt $buttons.Count; $i++) {
                $button = $buttons.Item($i)
                if ($button.Current.Name -eq "キャンセル") {
                    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                    break
                }
            }
        }
    }
}

function Get-CurrentPageStatusText {
    param([int]$ProcessId)

    # UIA要素は画面遷移後に古くなる場合があるため、呼び出しごとにRootElementから再取得する。
    $window = $null
    foreach ($candidateWindow in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidateWindow.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidateWindow
            break
        }
    }
    if ($null -eq $window) { return $null }
    $status = Find-ByAutomationId -Parent $window -AutomationId 'PageStatusText'
    if ($null -eq $status) { return $null }
    return [string]$status.Current.Name
}

function Get-CurrentZoomStatusText {
    param([int]$ProcessId)

    # ページ状態と同様、画面遷移後の古いUIA要素を使い回さず毎回取得する。
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -ne 'MangaMeeya Next') { continue }
        $status = Find-ByAutomationId -Parent $window -AutomationId 'ZoomStatusText'
        if ($null -ne $status) { return [string]$status.Current.Name }
    }
    return $null
}

function Wait-ForZoomStatus {
    param([int]$ProcessId, [string]$Pattern, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $status = Get-CurrentZoomStatusText -ProcessId $ProcessId
        if ($null -ne $status -and $status -match $Pattern) { return $status }
        return $null
    }
}

function Get-CurrentZoomPercent {
    param([int]$ProcessId)

    $status = Get-CurrentZoomStatusText -ProcessId $ProcessId
    if ($null -eq $status) { return $null }
    $match = [regex]::Match($status, '^倍率:\s*([0-9]+)%    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
)
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value
}

function Get-CurrentWindowBounds {
    param([int]$ProcessId)

    $window = $null
    foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidate.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidate
            break
        }
    }
    if ($null -eq $window) { throw 'リサイズ対象のメインウィンドウが見つかりません。' }

    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'メインウィンドウのHWNDを取得できません。' }
    $rect = New-Object MangaMeeyaNextUiSmokeNative+RECT
    if (-not [MangaMeeyaNextUiSmokeNative]::GetWindowRect($handle, [ref]$rect)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "GetWindowRectに失敗しました。Win32Error=$code"
    }

    return [pscustomobject]@{
        Handle = $handle
        Left = $rect.Left
        Top = $rect.Top
        Width = $rect.Right - $rect.Left
        Height = $rect.Bottom - $rect.Top
    }
}

function Set-ProcessWindowSize {
    param([int]$ProcessId, [int]$Width, [int]$Height)

    $window = Wait-For -TimeoutSeconds 8 -Description 'リサイズ対象ウィンドウ' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $windowPattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    if ($windowPattern.Current.WindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $windowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description '通常ウィンドウへの復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Normal) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }

    $bounds = Get-CurrentWindowBounds -ProcessId $ProcessId
    # SWP_NOZORDER | SWP_NOACTIVATE。既存の位置・Z順・フォーカスを変えず外形だけ変更する。
    $flags = [uint32](0x0004 -bor 0x0010)
    if (-not [MangaMeeyaNextUiSmokeNative]::SetWindowPos(
            $bounds.Handle, [IntPtr]::Zero,
            $bounds.Left, $bounds.Top, $Width, $Height, $flags)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPosに失敗しました。Win32Error=$code"
    }

    return Wait-For -TimeoutSeconds 8 -Description ("ウィンドウサイズ {0}x{1}" -f $Width, $Height) -Condition {
        try {
            $current = Get-CurrentWindowBounds -ProcessId $ProcessId
            if ($current.Width -eq $Width -and $current.Height -eq $Height) { return $current }
        }
        catch { }
        return $null
    }
}

function Wait-ForZoomChange {
    param([int]$ProcessId, [int]$PreviousPercent, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $current = Get-CurrentZoomPercent -ProcessId $ProcessId
        if ($null -ne $current -and [Math]::Abs($current - $PreviousPercent) -ge 2) {
            return $current
        }
        return $null
    }
}

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%$' }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
 },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
)
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value
}

function Get-CurrentWindowBounds {
    param([int]$ProcessId)

    $window = $null
    foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidate.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidate
            break
        }
    }
    if ($null -eq $window) { throw 'リサイズ対象のメインウィンドウが見つかりません。' }

    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'メインウィンドウのHWNDを取得できません。' }
    $rect = New-Object MangaMeeyaNextUiSmokeNative+RECT
    if (-not [MangaMeeyaNextUiSmokeNative]::GetWindowRect($handle, [ref]$rect)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "GetWindowRectに失敗しました。Win32Error=$code"
    }

    return [pscustomobject]@{
        Handle = $handle
        Left = $rect.Left
        Top = $rect.Top
        Width = $rect.Right - $rect.Left
        Height = $rect.Bottom - $rect.Top
    }
}

function Set-ProcessWindowSize {
    param([int]$ProcessId, [int]$Width, [int]$Height)

    $window = Wait-For -TimeoutSeconds 8 -Description 'リサイズ対象ウィンドウ' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $windowPattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    if ($windowPattern.Current.WindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $windowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description '通常ウィンドウへの復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Normal) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }

    $bounds = Get-CurrentWindowBounds -ProcessId $ProcessId
    # SWP_NOZORDER | SWP_NOACTIVATE。既存の位置・Z順・フォーカスを変えず外形だけ変更する。
    $flags = [uint32](0x0004 -bor 0x0010)
    if (-not [MangaMeeyaNextUiSmokeNative]::SetWindowPos(
            $bounds.Handle, [IntPtr]::Zero,
            $bounds.Left, $bounds.Top, $Width, $Height, $flags)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPosに失敗しました。Win32Error=$code"
    }

    return Wait-For -TimeoutSeconds 8 -Description ("ウィンドウサイズ {0}x{1}" -f $Width, $Height) -Condition {
        try {
            $current = Get-CurrentWindowBounds -ProcessId $ProcessId
            if ($current.Width -eq $Width -and $current.Height -eq $Height) { return $current }
        }
        catch { }
        return $null
    }
}

function Wait-ForZoomChange {
    param([int]$ProcessId, [int]$PreviousPercent, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $current = Get-CurrentZoomPercent -ProcessId $ProcessId
        if ($null -ne $current -and [Math]::Abs($current - $PreviousPercent) -ge 2) {
            return $current
        }
        return $null
    }
}

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%$' }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
 },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
)
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value
}

function Get-CurrentWindowBounds {
    param([int]$ProcessId)

    $window = $null
    foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidate.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidate
            break
        }
    }
    if ($null -eq $window) { throw 'リサイズ対象のメインウィンドウが見つかりません。' }

    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'メインウィンドウのHWNDを取得できません。' }
    $rect = New-Object MangaMeeyaNextUiSmokeNative+RECT
    if (-not [MangaMeeyaNextUiSmokeNative]::GetWindowRect($handle, [ref]$rect)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "GetWindowRectに失敗しました。Win32Error=$code"
    }

    return [pscustomobject]@{
        Handle = $handle
        Left = $rect.Left
        Top = $rect.Top
        Width = $rect.Right - $rect.Left
        Height = $rect.Bottom - $rect.Top
    }
}

function Set-ProcessWindowSize {
    param([int]$ProcessId, [int]$Width, [int]$Height)

    $window = Wait-For -TimeoutSeconds 8 -Description 'リサイズ対象ウィンドウ' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $windowPattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    if ($windowPattern.Current.WindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $windowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description '通常ウィンドウへの復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Normal) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }

    $bounds = Get-CurrentWindowBounds -ProcessId $ProcessId
    # SWP_NOZORDER | SWP_NOACTIVATE。既存の位置・Z順・フォーカスを変えず外形だけ変更する。
    $flags = [uint32](0x0004 -bor 0x0010)
    if (-not [MangaMeeyaNextUiSmokeNative]::SetWindowPos(
            $bounds.Handle, [IntPtr]::Zero,
            $bounds.Left, $bounds.Top, $Width, $Height, $flags)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPosに失敗しました。Win32Error=$code"
    }

    return Wait-For -TimeoutSeconds 8 -Description ("ウィンドウサイズ {0}x{1}" -f $Width, $Height) -Condition {
        try {
            $current = Get-CurrentWindowBounds -ProcessId $ProcessId
            if ($current.Width -eq $Width -and $current.Height -eq $Height) { return $current }
        }
        catch { }
        return $null
    }
}

function Wait-ForZoomChange {
    param([int]$ProcessId, [int]$PreviousPercent, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $current = Get-CurrentZoomPercent -ProcessId $ProcessId
        if ($null -ne $current -and [Math]::Abs($current - $PreviousPercent) -ge 2) {
            return $current
        }
        return $null
    }
}

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%$' }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
 },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
)
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value
}

function Get-CurrentWindowBounds {
    param([int]$ProcessId)

    $window = $null
    foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidate.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidate
            break
        }
    }
    if ($null -eq $window) { throw 'リサイズ対象のメインウィンドウが見つかりません。' }

    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'メインウィンドウのHWNDを取得できません。' }
    $rect = New-Object MangaMeeyaNextUiSmokeNative+RECT
    if (-not [MangaMeeyaNextUiSmokeNative]::GetWindowRect($handle, [ref]$rect)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "GetWindowRectに失敗しました。Win32Error=$code"
    }

    return [pscustomobject]@{
        Handle = $handle
        Left = $rect.Left
        Top = $rect.Top
        Width = $rect.Right - $rect.Left
        Height = $rect.Bottom - $rect.Top
    }
}

function Set-ProcessWindowSize {
    param([int]$ProcessId, [int]$Width, [int]$Height)

    $window = Wait-For -TimeoutSeconds 8 -Description 'リサイズ対象ウィンドウ' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $windowPattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    if ($windowPattern.Current.WindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $windowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description '通常ウィンドウへの復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Normal) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }

    $bounds = Get-CurrentWindowBounds -ProcessId $ProcessId
    # SWP_NOZORDER | SWP_NOACTIVATE。既存の位置・Z順・フォーカスを変えず外形だけ変更する。
    $flags = [uint32](0x0004 -bor 0x0010)
    if (-not [MangaMeeyaNextUiSmokeNative]::SetWindowPos(
            $bounds.Handle, [IntPtr]::Zero,
            $bounds.Left, $bounds.Top, $Width, $Height, $flags)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPosに失敗しました。Win32Error=$code"
    }

    return Wait-For -TimeoutSeconds 8 -Description ("ウィンドウサイズ {0}x{1}" -f $Width, $Height) -Condition {
        try {
            $current = Get-CurrentWindowBounds -ProcessId $ProcessId
            if ($current.Width -eq $Width -and $current.Height -eq $Height) { return $current }
        }
        catch { }
        return $null
    }
}

function Wait-ForZoomChange {
    param([int]$ProcessId, [int]$PreviousPercent, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $current = Get-CurrentZoomPercent -ProcessId $ProcessId
        if ($null -ne $current -and [Math]::Abs($current - $PreviousPercent) -ge 2) {
            return $current
        }
        return $null
    }
}

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%$' }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
 }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindowBounds = Get-CurrentWindowBounds -ProcessId $process.Id
    $smallerWindowWidth = [Math]::Max(240, [int][Math]::Floor($initialWindowBounds.Width * 0.70))
    $smallerWindowHeight = [Math]::Max(240, [int][Math]::Floor($initialWindowBounds.Height * 0.70))
    if ($smallerWindowWidth -ge $initialWindowBounds.Width -or
        $smallerWindowHeight -ge $initialWindowBounds.Height) {
        throw "A-10のリサイズ幅を確保できません。初期サイズ=$($initialWindowBounds.Width)x$($initialWindowBounds.Height)"
    }

    foreach ($resizeCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Width = $smallerWindowWidth; Height = $smallerWindowHeight },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Width = $initialWindowBounds.Width; Height = $initialWindowBounds.Height },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Width = $smallerWindowWidth; Height = $smallerWindowHeight }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $resizeCase.Id
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9]+%    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
)
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value
}

function Get-CurrentWindowBounds {
    param([int]$ProcessId)

    $window = $null
    foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidate.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidate
            break
        }
    }
    if ($null -eq $window) { throw 'リサイズ対象のメインウィンドウが見つかりません。' }

    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'メインウィンドウのHWNDを取得できません。' }
    $rect = New-Object MangaMeeyaNextUiSmokeNative+RECT
    if (-not [MangaMeeyaNextUiSmokeNative]::GetWindowRect($handle, [ref]$rect)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "GetWindowRectに失敗しました。Win32Error=$code"
    }

    return [pscustomobject]@{
        Handle = $handle
        Left = $rect.Left
        Top = $rect.Top
        Width = $rect.Right - $rect.Left
        Height = $rect.Bottom - $rect.Top
    }
}

function Set-ProcessWindowSize {
    param([int]$ProcessId, [int]$Width, [int]$Height)

    $window = Wait-For -TimeoutSeconds 8 -Description 'リサイズ対象ウィンドウ' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $windowPattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    if ($windowPattern.Current.WindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $windowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description '通常ウィンドウへの復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Normal) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }

    $bounds = Get-CurrentWindowBounds -ProcessId $ProcessId
    # SWP_NOZORDER | SWP_NOACTIVATE。既存の位置・Z順・フォーカスを変えず外形だけ変更する。
    $flags = [uint32](0x0004 -bor 0x0010)
    if (-not [MangaMeeyaNextUiSmokeNative]::SetWindowPos(
            $bounds.Handle, [IntPtr]::Zero,
            $bounds.Left, $bounds.Top, $Width, $Height, $flags)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPosに失敗しました。Win32Error=$code"
    }

    return Wait-For -TimeoutSeconds 8 -Description ("ウィンドウサイズ {0}x{1}" -f $Width, $Height) -Condition {
        try {
            $current = Get-CurrentWindowBounds -ProcessId $ProcessId
            if ($current.Width -eq $Width -and $current.Height -eq $Height) { return $current }
        }
        catch { }
        return $null
    }
}

function Wait-ForZoomChange {
    param([int]$ProcessId, [int]$PreviousPercent, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $current = Get-CurrentZoomPercent -ProcessId $ProcessId
        if ($null -ne $current -and [Math]::Abs($current - $PreviousPercent) -ge 2) {
            return $current
        }
        return $null
    }
}

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%$' }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
 -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9]+(?=%$)').Value)

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
)
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value
}

function Get-CurrentWindowBounds {
    param([int]$ProcessId)

    $window = $null
    foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidate.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidate
            break
        }
    }
    if ($null -eq $window) { throw 'リサイズ対象のメインウィンドウが見つかりません。' }

    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'メインウィンドウのHWNDを取得できません。' }
    $rect = New-Object MangaMeeyaNextUiSmokeNative+RECT
    if (-not [MangaMeeyaNextUiSmokeNative]::GetWindowRect($handle, [ref]$rect)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "GetWindowRectに失敗しました。Win32Error=$code"
    }

    return [pscustomobject]@{
        Handle = $handle
        Left = $rect.Left
        Top = $rect.Top
        Width = $rect.Right - $rect.Left
        Height = $rect.Bottom - $rect.Top
    }
}

function Set-ProcessWindowSize {
    param([int]$ProcessId, [int]$Width, [int]$Height)

    $window = Wait-For -TimeoutSeconds 8 -Description 'リサイズ対象ウィンドウ' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $windowPattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    if ($windowPattern.Current.WindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $windowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description '通常ウィンドウへの復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Normal) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }

    $bounds = Get-CurrentWindowBounds -ProcessId $ProcessId
    # SWP_NOZORDER | SWP_NOACTIVATE。既存の位置・Z順・フォーカスを変えず外形だけ変更する。
    $flags = [uint32](0x0004 -bor 0x0010)
    if (-not [MangaMeeyaNextUiSmokeNative]::SetWindowPos(
            $bounds.Handle, [IntPtr]::Zero,
            $bounds.Left, $bounds.Top, $Width, $Height, $flags)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPosに失敗しました。Win32Error=$code"
    }

    return Wait-For -TimeoutSeconds 8 -Description ("ウィンドウサイズ {0}x{1}" -f $Width, $Height) -Condition {
        try {
            $current = Get-CurrentWindowBounds -ProcessId $ProcessId
            if ($current.Width -eq $Width -and $current.Height -eq $Height) { return $current }
        }
        catch { }
        return $null
    }
}

function Wait-ForZoomChange {
    param([int]$ProcessId, [int]$PreviousPercent, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $current = Get-CurrentZoomPercent -ProcessId $ProcessId
        if ($null -ne $current -and [Math]::Abs($current - $PreviousPercent) -ge 2) {
            return $current
        }
        return $null
    }
}

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%$' }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
 -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
)
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value
}

function Get-CurrentWindowBounds {
    param([int]$ProcessId)

    $window = $null
    foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidate.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidate
            break
        }
    }
    if ($null -eq $window) { throw 'リサイズ対象のメインウィンドウが見つかりません。' }

    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'メインウィンドウのHWNDを取得できません。' }
    $rect = New-Object MangaMeeyaNextUiSmokeNative+RECT
    if (-not [MangaMeeyaNextUiSmokeNative]::GetWindowRect($handle, [ref]$rect)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "GetWindowRectに失敗しました。Win32Error=$code"
    }

    return [pscustomobject]@{
        Handle = $handle
        Left = $rect.Left
        Top = $rect.Top
        Width = $rect.Right - $rect.Left
        Height = $rect.Bottom - $rect.Top
    }
}

function Set-ProcessWindowSize {
    param([int]$ProcessId, [int]$Width, [int]$Height)

    $window = Wait-For -TimeoutSeconds 8 -Description 'リサイズ対象ウィンドウ' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $windowPattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    if ($windowPattern.Current.WindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $windowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description '通常ウィンドウへの復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Normal) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }

    $bounds = Get-CurrentWindowBounds -ProcessId $ProcessId
    # SWP_NOZORDER | SWP_NOACTIVATE。既存の位置・Z順・フォーカスを変えず外形だけ変更する。
    $flags = [uint32](0x0004 -bor 0x0010)
    if (-not [MangaMeeyaNextUiSmokeNative]::SetWindowPos(
            $bounds.Handle, [IntPtr]::Zero,
            $bounds.Left, $bounds.Top, $Width, $Height, $flags)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPosに失敗しました。Win32Error=$code"
    }

    return Wait-For -TimeoutSeconds 8 -Description ("ウィンドウサイズ {0}x{1}" -f $Width, $Height) -Condition {
        try {
            $current = Get-CurrentWindowBounds -ProcessId $ProcessId
            if ($current.Width -eq $Width -and $current.Height -eq $Height) { return $current }
        }
        catch { }
        return $null
    }
}

function Wait-ForZoomChange {
    param([int]$ProcessId, [int]$PreviousPercent, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $current = Get-CurrentZoomPercent -ProcessId $ProcessId
        if ($null -ne $current -and [Math]::Abs($current - $PreviousPercent) -ge 2) {
            return $current
        }
        return $null
    }
}

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%$' }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
 -Description '原寸表示のリサイズ後倍率' | Out-Null
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズへ復元'

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
)
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value
}

function Get-CurrentWindowBounds {
    param([int]$ProcessId)

    $window = $null
    foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($candidate.Current.Name -eq 'MangaMeeya Next') {
            $window = $candidate
            break
        }
    }
    if ($null -eq $window) { throw 'リサイズ対象のメインウィンドウが見つかりません。' }

    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ($handle -eq [IntPtr]::Zero) { throw 'メインウィンドウのHWNDを取得できません。' }
    $rect = New-Object MangaMeeyaNextUiSmokeNative+RECT
    if (-not [MangaMeeyaNextUiSmokeNative]::GetWindowRect($handle, [ref]$rect)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "GetWindowRectに失敗しました。Win32Error=$code"
    }

    return [pscustomobject]@{
        Handle = $handle
        Left = $rect.Left
        Top = $rect.Top
        Width = $rect.Right - $rect.Left
        Height = $rect.Bottom - $rect.Top
    }
}

function Set-ProcessWindowSize {
    param([int]$ProcessId, [int]$Width, [int]$Height)

    $window = Wait-For -TimeoutSeconds 8 -Description 'リサイズ対象ウィンドウ' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $windowPattern = $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    if ($windowPattern.Current.WindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $windowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description '通常ウィンドウへの復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $ProcessId)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Normal) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }

    $bounds = Get-CurrentWindowBounds -ProcessId $ProcessId
    # SWP_NOZORDER | SWP_NOACTIVATE。既存の位置・Z順・フォーカスを変えず外形だけ変更する。
    $flags = [uint32](0x0004 -bor 0x0010)
    if (-not [MangaMeeyaNextUiSmokeNative]::SetWindowPos(
            $bounds.Handle, [IntPtr]::Zero,
            $bounds.Left, $bounds.Top, $Width, $Height, $flags)) {
        $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "SetWindowPosに失敗しました。Win32Error=$code"
    }

    return Wait-For -TimeoutSeconds 8 -Description ("ウィンドウサイズ {0}x{1}" -f $Width, $Height) -Condition {
        try {
            $current = Get-CurrentWindowBounds -ProcessId $ProcessId
            if ($current.Width -eq $Width -and $current.Height -eq $Height) { return $current }
        }
        catch { }
        return $null
    }
}

function Wait-ForZoomChange {
    param([int]$ProcessId, [int]$PreviousPercent, [string]$Description)

    return Wait-For -TimeoutSeconds 10 -Description $Description -Condition {
        $current = Get-CurrentZoomPercent -ProcessId $ProcessId
        if ($null -ne $current -and [Math]::Abs($current - $PreviousPercent) -ge 2) {
            return $current
        }
        return $null
    }
}

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    # Toggle()の呼び出し成功だけでは、WPF側のClick処理と表示再配置の完了を保証しない。
    # 古いAutomationElementを再利用せず、最新WindowからToggleStateを再取得する。
    Wait-For -TimeoutSeconds 8 -Description "メニュー選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Ensure-MenuItemUnchecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$AutomationId)

    $item = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }

    Wait-For -TimeoutSeconds 8 -Description "メニュー未選択状態: $AutomationId" -Condition {
        try {
            $current = Find-MenuItemByAutomationId -Parent $MainWindow -AutomationId $AutomationId
            $currentPattern = $current.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
            if ($currentPattern.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::Off) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Invoke-PageNavigationMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$AutomationId
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId $AutomationId
}

function Set-PageNumber {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageNumber
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    $dialog = Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'ページ番号を指定'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edit = $dialog.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    if ($null -eq $edit) { throw 'ページ番号入力欄が見つかりません。' }
    try {
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue([string]$PageNumber)
    }
    catch {
        $edit.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('^a')
        $shell.SendKeys([string]$PageNumber)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $moveButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        if ($buttons.Item($i).Current.Name -eq '移動') {
            $moveButton = $buttons.Item($i)
            break
        }
    }
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-ForPageStatus {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description
    )
    $result = Wait-For -TimeoutSeconds 20 -Description $Description -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -match $Pattern) { return $status }
        return $null
    }
    return $result
}

function Assert-PageStatusStable {
    param(
        [int]$ProcessId,
        [string]$Pattern,
        [string]$Description,
        [int]$DurationMilliseconds = 1200
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt $DurationMilliseconds) {
        $status = Get-CurrentPageStatusText -ProcessId $ProcessId
        if ($status -notmatch $Pattern) {
            throw "$Description のページ位置が後から上書きされました: $status"
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Host "[成功] $Description のページ位置を維持: $(Get-CurrentPageStatusText -ProcessId $ProcessId)"
}

function New-TestBitmapBytes {
    $stream = New-Object System.IO.MemoryStream
    $writer = New-Object System.IO.BinaryWriter($stream)
    # 2x3 pixel, 24-bit uncompressed BMP: 54-byte header + 24-byte pixel data.
    $writer.Write([byte]0x42)
    $writer.Write([byte]0x4D)
    $writer.Write([int]78)
    $writer.Write([int16]0)
    $writer.Write([int16]0)
    $writer.Write([int]54)
    $writer.Write([int]40)
    $writer.Write([int]2)
    $writer.Write([int]3)
    $writer.Write([int16]1)
    $writer.Write([int16]24)
    $writer.Write([int]0)
    $writer.Write([int]24)
    $writer.Write([int]2835)
    $writer.Write([int]2835)
    $writer.Write([int]0)
    $writer.Write([int]0)
    $writer.Write([byte[]]@(0,0,0,40,40,40,0,0,80,80,80,120,120,120,0,0,160,160,160,200,200,200,0,0))
    $writer.Flush()
    $bytes = $stream.ToArray()
    $writer.Dispose()
    $stream.Dispose()
    if ($bytes.Length -ne 78) { throw 'テストBMPの生成サイズが不正です。' }
    return ,$bytes
}

function New-TestArchive {
    param([string]$Path, [int]$Count)
    $bitmapBytes = New-TestBitmapBytes
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        for ($i = 1; $i -le $Count; $i++) {
            $entry = $archive.CreateEntry(
                ('page-{0:D5}.bmp' -f $i),
                [System.IO.Compression.CompressionLevel]::Fastest)
            $entryStream = $entry.Open()
            try { $entryStream.Write($bitmapBytes, 0, $bitmapBytes.Length) }
            finally { $entryStream.Dispose() }
        }
    }
    finally { $archive.Dispose() }
}

function Open-TestArchive {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$ArchivePath
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'FileMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'OpenFileMenuItem'

    $dialog = Wait-For -TimeoutSeconds 15 -Description 'ファイル選択ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name '画像ファイル・書庫を開く'
    }

    $editCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $edits = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $editCondition)
    $fileNameEdit = $null
    for ($i = 0; $i -lt $edits.Count; $i++) {
        $candidate = $edits.Item($i)
        if ($candidate.Current.AutomationId -eq '1148' -or
            $candidate.Current.Name -match 'ファイル名|File name') {
            $fileNameEdit = $candidate
            break
        }
    }
    if ($null -eq $fileNameEdit -and $edits.Count -gt 0) {
        $fileNameEdit = $edits.Item($edits.Count - 1)
    }

    if ($null -ne $fileNameEdit) {
        try {
            $fileNameEdit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($ArchivePath)
        }
        catch {
            $fileNameEdit.SetFocus()
            $shell = New-Object -ComObject WScript.Shell
            $shell.SendKeys('^a')
            $shell.SendKeys($ArchivePath)
        }
    }
    else {
        $dialog.SetFocus()
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('%n')
        $shell.SendKeys($ArchivePath)
    }

    $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $buttons = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    $openButton = $null
    for ($i = 0; $i -lt $buttons.Count; $i++) {
        $candidate = $buttons.Item($i)
        if ($candidate.Current.Name -match '^(開く|Open)') {
            $openButton = $candidate
            break
        }
    }
    if ($null -ne $openButton) {
        $openButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    else {
        $shell = New-Object -ComObject WScript.Shell
        $shell.SendKeys('{ENTER}')
    }
}

function Assert-NoErrorDialog {
    param([int]$ProcessId, [string]$Stage)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.Name -match 'エラー|失敗|Error|Failed') {
            throw "$Stage でエラーダイアログを検出しました。"
        }
    }
}


function Find-ThumbnailWindow {
    param([int]$ProcessId)
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Window)
    $processCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $idCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ThumbnailWindow')
    $processAndId = New-Object System.Windows.Automation.AndCondition($processCondition, $idCondition)
    $condition = New-Object System.Windows.Automation.AndCondition($typeCondition, $processAndId)
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Wait-ThumbnailItemsLoaded {
    param([int]$ProcessId, [int]$FirstIndex, [int]$Count)
    Wait-For -TimeoutSeconds 45 -Description "サムネイル画像の読み込み（$FirstIndex～$($FirstIndex + $Count - 1)）" -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            for ($index = $FirstIndex; $index -lt ($FirstIndex + $Count); $index++) {
                $automationId = 'ThumbnailItem_{0:D4}' -f $index
                $item = Find-ByAutomationId -Parent $window -AutomationId $automationId
                if ($null -eq $item) { return $null }
                $status = [string]$item.Current.HelpText
                if ($status -eq '読み込み失敗') { throw "サムネイルの読み込みに失敗しました: $automationId" }
                if ($status -ne '読み込み完了') { return $null }
            }
            return $true
        }
        catch {
            if ($_.Exception.Message -match 'サムネイルの読み込みに失敗しました') { throw }
            return $null
        }
    } | Out-Null
}

function Invoke-ThumbnailSelectionSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $MainWindow -AutomationId 'SinglePageMenuItem'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ThumbnailMenuItem'

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧ウィンドウ' -Condition {
        return Find-ThumbnailWindow -ProcessId $ProcessId
    } | Out-Null

    $expectedFirstRange = "1～12 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の先頭12件' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedFirstRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 0 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $nextButton = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailNextPageButton'
    if ($null -eq $nextButton -or -not $nextButton.Current.IsEnabled) {
        throw 'サムネイル一覧の次ページボタンが有効ではありません。'
    }
    $nextButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    $expectedSecondRange = "13～24 / $PageCount枚"
    Wait-For -TimeoutSeconds 15 -Description 'サムネイル一覧の2ページ目' -Condition {
        try {
            $window = Find-ThumbnailWindow -ProcessId $ProcessId
            if ($null -eq $window) { return $null }
            $range = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailPageRangeText'
            if ($null -ne $range -and $range.Current.Name -eq $expectedSecondRange) { return $true }
        }
        catch { }
        return $null
    } | Out-Null
    Wait-ThumbnailItemsLoaded -ProcessId $ProcessId -FirstIndex 12 -Count 12

    $window = Find-ThumbnailWindow -ProcessId $ProcessId
    $target = Find-ByAutomationId -Parent $window -AutomationId 'ThumbnailItem_0012'
    if ($null -eq $target -or -not $target.Current.IsEnabled) {
        throw '13ページ目のサムネイル項目が見つからないか、操作できません。'
    }
    $target.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

    Wait-For -TimeoutSeconds 15 -Description 'サムネイル選択後の一覧ウィンドウ終了' -Condition {
        if ($null -eq (Find-ThumbnailWindow -ProcessId $ProcessId)) {
            return $true
        }
        return $null
    } | Out-Null

    $expectedPagePattern = '^ページ:\s*13\s*/\s*' + $PageCount + [char]36
    $status = Wait-ForPageStatus -ProcessId $ProcessId -Pattern $expectedPagePattern -Description '13ページ目サムネイル選択後の表示位置'
    Assert-NoErrorDialog -ProcessId $ProcessId -Stage 'サムネイル選択'
    return $status
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$alternateArchivePath = Join-Path $workDirectory 'ui-smoke-source-switch.zip'
$alternatePageCount = 240
$process = $null
$script:UiSmokeProcessId = 0
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false
$appDataRoot = $env:APPDATA
if ([string]::IsNullOrWhiteSpace($appDataRoot)) { throw 'APPDATA環境変数が設定されていません。' }
$settingsDirectory = Join-Path $appDataRoot 'MangaMeeyaNext'
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    Write-Host "[成功] $PageCount ページと $alternatePageCount ページのテスト書庫を生成"

    $runningInstances = @(Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue)
    if ($runningInstances.Count -gt 0) {
        throw 'テスト開始前にMangaMeeya Nextを終了してください。設定ファイルの一時変更と既存プロセスの競合を防ぐため、実行中インスタンスがある場合は中止します。'
    }

    if ($settingsDirectoryExisted) {
        $backupParent = Split-Path -Parent $settingsBackupDirectory
        New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
        Copy-Item -LiteralPath $settingsDirectory -Destination $settingsBackupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true

    if ($settingsFileExisted) {
        $settingsJson = [System.IO.File]::ReadAllText($settingsFilePath, [System.Text.Encoding]::UTF8)
        try { $settingsObject = $settingsJson | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "既存settings.jsonを解析できないため、テストを中止します: $($_.Exception.Message)" }
        if ($null -eq $settingsObject -or $settingsObject -is [System.Array]) {
            throw '既存settings.jsonのルートがJSONオブジェクトではないため、テストを中止します。'
        }
    }
    else {
        $settingsObject = [pscustomobject]@{}
    }
    $menuVisibleProperty = $settingsObject.PSObject.Properties['MenuBarVisible']
    if ($null -eq $menuVisibleProperty) {
        $settingsObject | Add-Member -NotePropertyName MenuBarVisible -NotePropertyValue $true
    }
    else {
        $settingsObject.MenuBarVisible = $true
    }
    $settingsDirectory = Split-Path -Parent $settingsFilePath
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null
    $settingsJson = ConvertTo-Json -InputObject $settingsObject -Depth 100
    [System.IO.File]::WriteAllText(
        $settingsFilePath,
        $settingsJson,
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] テスト中のメニューバー表示を保証（終了後に設定ファイルを原状復帰）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $archivePath
    $pageStatus = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageStatusText'
    if ($null -eq $pageStatus) { throw 'ページ状態表示が見つかりません。' }

    $loadedStatus = Wait-For -TimeoutSeconds 45 -Description 'テスト書庫の読み込み' -Condition {
        $name = $pageStatus.Current.Name
        if ($name -match ('/ ' + $PageCount + '$')) { return $name }
        return $null
    }
    Write-Host "[成功] 書庫読み込み: $loadedStatus"

    # ズームメニューの実コマンド経路をUIAから実行し、倍率表示がモードに応じて更新されることを確認する。
    # テスト画像は2x3 BMPのため、FitWindow/FitWidth/FitHeightはいずれも100%を超える。
    $zoomStatusElement = Find-ByAutomationId -Parent $mainWindow -AutomationId 'ZoomStatusText'
    if ($null -eq $zoomStatusElement) { throw '倍率状態表示(ZoomStatusText)が見つかりません。' }
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%$' },
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%$' }
    )) {
        Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
        Invoke-MenuItem -MainWindow $mainWindow -AutomationId $zoomCase.Id
        $zoomStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern $zoomCase.Pattern -Description "$($zoomCase.Name)の倍率表示更新"
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    $thumbnailSelectionStatus = Invoke-ThumbnailSelectionSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
    Write-Host "[成功] MainWindow/GetImageAsync経由のサムネイル一覧・2ページ目選択: $thumbnailSelectionStatus"

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'

    # 設定メニューのToggleStateだけでなく、アプリが見開きレイアウトへ反映したことも確認する。
    # テスト画像はすべて縦長BMPなので、ページ状態が「N-N / 1200」にならなければ
    # 固定移動の期待値（設定値×2ページ）を評価してはいけない。
    $spreadStatus = Wait-For -TimeoutSeconds 15 -Description '見開き表示への切り替え' -Condition {
        $status = Get-CurrentPageStatusText -ProcessId $process.Id
        $expectedPattern = "^ページ:\s*\d+-\d+\s*/\s*$PageCount$"
        if ($status -match $expectedPattern) { return $status }
        return $null
    }
    Write-Host "[成功] 見開き表示を確認: $spreadStatus"

    # ページ送りのUIイベント経路をUI Automationから通し、表示状態まで確認する。
    # 表紙単独をOFFに固定し、全ページ縦長のテスト書庫で2ページ単位の移動を検証する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    $firstPagePattern = '^ページ:\s*1-2\s*/\s*' + $PageCount + '$'
    $secondPagePattern = '^ページ:\s*3-4\s*/\s*' + $PageCount + '$'
    $gotoFiftyPattern = '^ページ:\s*49-50\s*/\s*' + $PageCount + '$'
    $gotoFiftyTwoPattern = '^ページ:\s*51-52\s*/\s*' + $PageCount + '$'
    if (($PageCount % 2) -eq 0) {
        $lastPagePattern = '^ページ:\s*' + ($PageCount - 1) + '-' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }
    else {
        $lastPagePattern = '^ページ:\s*' + $PageCount + '\s*/\s*' + $PageCount + '$'
    }

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '表紙単独OFF後の先頭ページ'
    Write-Host "[成功] 表紙単独OFF後の先頭ページ: $firstNavigationStatus"
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $nextNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $secondPagePattern -Description '次ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $previousNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '前ページ移動'
    Write-Host "[成功] 先頭／次／前ページ移動: $firstNavigationStatus → $nextNavigationStatus → $previousNavigationStatus"

    # 最終ページ判定中に表示モードを切り替え、古い要求が後から表示位置を上書きしないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SinglePageMenuItem'
    $singlePagePattern = '^ページ:\s*\d+\s*/\s*' + $PageCount + '$'
    $singlePageStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $singlePagePattern -Description 'ページ移動中の単ページ表示への切替'
    $singlePageExactPattern = '^' + [regex]::Escape($singlePageStatus) + '$'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $singlePageExactPattern -Description '単ページ表示切替後のページ位置'

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemChecked -MainWindow $mainWindow -AutomationId 'SpreadPageMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ViewMenuItem'
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'PageDisplayMenuItem'
    Ensure-MenuItemUnchecked -MainWindow $mainWindow -AutomationId 'CoverAloneMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '見開き表示への復帰' | Out-Null

    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber 50
    $gotoFiftyStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ番号指定'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'NextPageMenuItem'
    $gotoNextStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyTwoPattern -Description 'ページ指定後の次ページ'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'PreviousPageMenuItem'
    $gotoPreviousStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $gotoFiftyPattern -Description 'ページ指定後の前ページ'
    Write-Host "[成功] ページ番号指定・前後移動: $gotoFiftyStatus → $gotoNextStatus → $gotoPreviousStatus"

    # 全ページ判定を伴うページ指定・最終ページ要求へ、すぐに先頭ページ要求を重ねる。
    # 古い非同期要求が遅れて完了しても、最新の先頭ページ位置を上書きしないことを確認する。
    Set-PageNumber -MainWindow $mainWindow -ProcessId $process.Id -PageNumber $PageCount
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（ページ番号指定のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $firstPagePattern -Description '後続の先頭ページ要求（最終ページ移動のキャンセル）'

    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    $lastNavigationStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $lastPagePattern -Description '最終ページ移動'
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'FirstPageMenuItem'
    $firstAfterLastStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $firstPagePattern -Description '最終ページ移動後の先頭ページ'
    Write-Host "[成功] 最終ページ移動: $lastNavigationStatus → $firstAfterLastStatus"

    $slider = Find-ByAutomationId -Parent $mainWindow -AutomationId 'PageSeekSlider'
    if ($null -eq $slider) { throw 'ページシークスライダーが見つかりません。' }
    $range = $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    if ($range.Current.IsReadOnly) { throw 'ページシークスライダーが読み取り専用です。' }

    $seekValues = @(
        [int]($PageCount * 0.18),
        [int]($PageCount * 0.82),
        [int]($PageCount * 0.34),
        [int]($PageCount * 0.91),
        [int]($PageCount * 0.75)
    )
    foreach ($value in $seekValues) {
        $range.SetValue([double][Math]::Max(2, [Math]::Min($PageCount, $value)))
    }

    $finalStatus = Wait-For -TimeoutSeconds 30 -Description '連続シーク後のページ位置更新' -Condition {
        $name = Get-CurrentPageStatusText -ProcessId $process.Id
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }
    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; ParentId = "FixedMoveSmallMenuItem"; ForwardId = "FixedMoveSmallForwardMenuItem"; BackwardId = "FixedMoveSmallBackwardMenuItem"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; ParentId = "FixedMoveMediumMenuItem"; ForwardId = "FixedMoveMediumForwardMenuItem"; BackwardId = "FixedMoveMediumBackwardMenuItem"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; ParentId = "FixedMoveLargeMenuItem"; ForwardId = "FixedMoveLargeForwardMenuItem"; BackwardId = "FixedMoveLargeBackwardMenuItem"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforeStatus = Wait-For -TimeoutSeconds 8 -Description "$($level.Name) 実行前のページ状態" -Condition {
            $currentStatus = Get-CurrentPageStatusText -ProcessId $process.Id
            if (-not [string]::IsNullOrWhiteSpace($currentStatus)) { return $currentStatus }
            return $null
        }
        $beforePage = Get-PageStartNumber -StatusText $beforeStatus
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.ForwardId
        $expectedForwardPage = $beforePage + $pageDelta
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の進む動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$expectedForwardPage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelAutomationId 'NavigationMenuItem' -ParentAutomationId $level.ParentId -ChildAutomationId $level.BackwardId
        $script:UiSmokeLastObservedStatus = '(未取得)'
        try {
            $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
                $name = Get-CurrentPageStatusText -ProcessId $process.Id
                if (-not [string]::IsNullOrWhiteSpace($name)) { $script:UiSmokeLastObservedStatus = $name }
                $match = [regex]::Match([string]$name, "^ページ:\s*(\d+)")
                if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
                return $null
            }
        }
        catch {
            throw "$($level.Name) の戻る動作を確認できませんでした。開始=$beforeStatus / 期待ページ=$beforePage / 最終観測=$script:UiSmokeLastObservedStatus。UIA操作またはページ移動処理を確認してください。原因: $($_.Exception.Message)"
        }
        Write-Host "[成功] $($level.Name) の進む／戻る（$($level.Pages)表示単位）: $forwardStatus → $returnedStatus"
    }

    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
    $fixedMoveCountsChanged = $false
    $restoredFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($restoredFixedMoveCounts.Small -ne $originalFixedMoveCounts.Small -or
        $restoredFixedMoveCounts.Medium -ne $originalFixedMoveCounts.Medium -or
        $restoredFixedMoveCounts.Large -ne $originalFixedMoveCounts.Large) {
        throw "元の固定移動設定を復元できませんでした。"
    }
    Write-Host "[成功] 元の固定移動設定を復元"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage "固定移動"
    Write-Host "[成功] 固定移動・小中大の進む／戻る"

    Assert-NoErrorDialog -ProcessId $process.Id -Stage '連続シーク'
    Write-Host "[成功] 見開き表示と高速連続シーク: $finalStatus"
    Write-Host '[成功] ページ移動エラーダイアログなし'

    # 最終ページ判定中に別書庫を開き、旧書庫の遅延結果が新書庫へ混入しないことを確認する。
    Invoke-PageNavigationMenuItem -MainWindow $mainWindow -AutomationId 'LastPageMenuItem'
    Open-TestArchive -MainWindow $mainWindow -ProcessId $process.Id -ArchivePath $alternateArchivePath
    $alternateFirstPagePattern = '^ページ:\s*1-2\s*/\s*' + $alternatePageCount + '$'
    $alternateLoadedStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description 'ページ移動中の別書庫への切替'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $alternateFirstPagePattern -Description '別書庫切替後のページ位置'
    Write-Host "[成功] 最終ページ移動中の書庫切替: $alternateLoadedStatus"

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'
}
catch {
    $testFailed = $true
    throw
}
finally {
    if ($fixedMoveCountsChanged -and $null -ne $originalFixedMoveCounts -and $null -ne $process) {
        try {
            if (-not $process.HasExited) {
                Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small $originalFixedMoveCounts.Small -Medium $originalFixedMoveCounts.Medium -Large $originalFixedMoveCounts.Large
                $fixedMoveCountsChanged = $false
                Write-Host "[復元] 元の固定移動設定へ戻しました"
            }
        }
        catch { Write-Warning "元の固定移動設定を自動復元できませんでした。設定画面から元の値へ戻してください: $($_.Exception.Message)" }
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                $process.WaitForExit(5000) | Out-Null
            }
        }
        catch { }
        $process.Dispose()
    }

    if ($settingsSnapshotCaptured) {
        $settingsRestoreSucceeded = $false
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                $appDataRoot = Split-Path -Parent $settingsDirectory
                New-Item -ItemType Directory -Path $appDataRoot -Force | Out-Null
                if (-not (Test-Path -LiteralPath $settingsBackupDirectory -PathType Container)) {
                    throw "設定バックアップが見つかりません: $settingsBackupDirectory"
                }
                Copy-Item -LiteralPath $settingsBackupDirectory -Destination $appDataRoot -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] MangaMeeyaNextの設定フォルダー全体をテスト開始前の状態へ復元'
        }
        catch {
            $testFailed = $true
            Write-Warning "設定フォルダーの自動復元に失敗しました。バックアップを削除せず保持します: $settingsBackupDirectory"
            throw "設定フォルダーの復元に失敗しました。バックアップを手動で確認してください: $settingsBackupDirectory。原因: $($_.Exception.Message)"
        }
        finally {
            if ($settingsRestoreSucceeded) {
                $backupParent = Split-Path -Parent $settingsBackupDirectory
                if (Test-Path -LiteralPath $backupParent) {
                    Remove-Item -LiteralPath $backupParent -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
