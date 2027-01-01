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

function Find-ProcessWindowByAutomationId {
    param([int]$ProcessId, [string]$AutomationId)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.AutomationId -eq $AutomationId) { return $window }
    }
    return $null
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

function Get-KeyConfigSelectedItemName {
    param(
        [System.Windows.Automation.AutomationElement]$Dialog,
        [string]$AutomationId
    )
    $combo = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $combo) { throw "キー・マウス設定の選択欄が見つかりません: $AutomationId" }
    $selection = $combo.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern)
    $selectedItems = $selection.Current.GetSelection()
    if ($selectedItems.Count -ne 1) {
        throw "キー・マウス設定の選択状態が不正です: $AutomationId / 件数=$($selectedItems.Count)"
    }
    return [string]$selectedItems.Item(0).Current.Name
}

function Set-KeyConfigSelection {
    param(
        [System.Windows.Automation.AutomationElement]$Dialog,
        [int]$ProcessId,
        [string]$AutomationId,
        [string]$ItemName
    )
    $combo = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $combo) { throw "キー・マウス設定の選択欄が見つかりません: $AutomationId" }
    $expand = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($expand.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $expand.Expand()
    }

    $item = Wait-For -TimeoutSeconds 8 -Description "$AutomationId の選択肢 '$ItemName'" -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
            $elements = $window.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            for ($i = 0; $i -lt $elements.Count; $i++) {
                $candidate = $elements.Item($i)
                if ($candidate.Current.Name -ne $ItemName) { continue }
                try {
                    $selection = $candidate.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
                    if ($selection.Current.SelectionContainer.Current.AutomationId -eq $AutomationId) {
                        return $candidate
                    }
                }
                catch { }
            }
        }
        return $null
    }
    $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()

    Wait-For -TimeoutSeconds 8 -Description "$AutomationId の選択反映 '$ItemName'" -Condition {
        try {
            $currentDialog = Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'KeyConfigWindow'
            if ($null -eq $currentDialog) { return $null }
            if ((Get-KeyConfigSelectedItemName -Dialog $currentDialog -AutomationId $AutomationId) -eq $ItemName) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Get-PerformanceComboSelectedItemName {
    param(
        [System.Windows.Automation.AutomationElement]$Dialog,
        [string]$AutomationId
    )
    $combo = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $combo) { throw "先読み・キャッシュ設定の選択欄が見つかりません: $AutomationId" }
    $selection = $combo.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern)
    $selectedItems = $selection.Current.GetSelection()
    if ($selectedItems.Count -ne 1) {
        throw "先読み・キャッシュ設定の選択状態が不正です: $AutomationId / 件数=$($selectedItems.Count)"
    }
    return [string]$selectedItems.Item(0).Current.Name
}

function Set-PerformanceComboSelection {
    param(
        [int]$ProcessId,
        [string]$AutomationId,
        [string]$ItemName
    )
    $dialogName = 'ページ移動・先読み・キャッシュ設定'
    $dialog = Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
    if ($null -eq $dialog) { throw '先読み・キャッシュ設定ダイアログが見つかりません。' }
    $combo = Find-ByAutomationId -Parent $dialog -AutomationId $AutomationId
    if ($null -eq $combo) { throw "先読み・キャッシュ設定の選択欄が見つかりません: $AutomationId" }
    $expand = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($expand.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $expand.Expand()
    }

    $item = Wait-For -TimeoutSeconds 8 -Description "$AutomationId の選択肢 '$ItemName'" -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
            $elements = $window.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            for ($i = 0; $i -lt $elements.Count; $i++) {
                $candidate = $elements.Item($i)
                if ($candidate.Current.Name -ne $ItemName) { continue }
                try {
                    $candidate.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern) | Out-Null
                    return $candidate
                }
                catch { }
            }
        }
        return $null
    }
    $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()

    Wait-For -TimeoutSeconds 8 -Description "$AutomationId の選択反映 '$ItemName'" -Condition {
        try {
            $currentDialog = Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
            if ($null -eq $currentDialog) { return $null }
            if ((Get-PerformanceComboSelectedItemName -Dialog $currentDialog -AutomationId $AutomationId) -eq $ItemName) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Set-PerformanceTextBoxValue {
    param(
        [System.Windows.Automation.AutomationElement]$Dialog,
        [string]$AutomationId,
        [string]$Value
    )
    $field = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $field) { throw "先読み・キャッシュ設定欄が見つかりません: $AutomationId" }
    $field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($Value)
}

function Get-PerformanceTextBoxValue {
    param(
        [System.Windows.Automation.AutomationElement]$Dialog,
        [string]$AutomationId
    )
    $field = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $field) { throw "先読み・キャッシュ設定欄が見つかりません: $AutomationId" }
    return [string]$field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
}

function Invoke-PerformanceDialogButton {
    param(
        [System.Windows.Automation.AutomationElement]$Dialog,
        [string]$AutomationId
    )
    $button = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $button) { throw "先読み・キャッシュ設定ボタンが見つかりません: $AutomationId" }
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Invoke-PerformanceSettingsSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$SettingsFilePath,
        [string]$TemporaryDirectory
    )

    $dialogName = 'ページ移動・先読み・キャッシュ設定'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'PerformanceSettingsMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description '先読み・キャッシュ設定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
    }

    $saved = $false
    try {
        # 割合値を入力してから固定容量モードへ切り替える。非選択側の値も保持されることを確認する。
        Set-PerformanceComboSelection -ProcessId $ProcessId -AutomationId 'CacheModeComboBox' -ItemName '物理メモリ容量に対する割合'
        $dialog = Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
        Set-PerformanceTextBoxValue -Dialog $dialog -AutomationId 'CacheMemoryPercentTextBox' -Value '37.5'
        Set-PerformanceComboSelection -ProcessId $ProcessId -AutomationId 'CacheModeComboBox' -ItemName '固定容量（MB）'
        $dialog = Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
        Set-PerformanceTextBoxValue -Dialog $dialog -AutomationId 'CacheLimitMegabytesTextBox' -Value '768'
        Set-PerformanceTextBoxValue -Dialog $dialog -AutomationId 'PrefetchForwardTextBox' -Value '0'
        Set-PerformanceTextBoxValue -Dialog $dialog -AutomationId 'PrefetchBackwardTextBox' -Value '3'
        Set-PerformanceTextBoxValue -Dialog $dialog -AutomationId 'DecodeTemporaryDirectoryTextBox' -Value $TemporaryDirectory

        $doublePrefetch = Find-ByAutomationId -Parent $dialog -AutomationId 'DoublePrefetchCheckBox'
        if ($null -eq $doublePrefetch) { throw '見開き時2倍設定のチェック欄が見つかりません。' }
        $toggle = $doublePrefetch.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
        if ($toggle.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::Off) {
            $toggle.Toggle()
        }
        if ($toggle.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::Off) {
            throw '見開き時2倍設定をOFFにできませんでした。'
        }

        Invoke-PerformanceDialogButton -Dialog $dialog -AutomationId 'PerformanceSettingsSaveButton'
        Wait-For -TimeoutSeconds 15 -Description '先読み・キャッシュ設定の保存完了' -Condition {
            if ($null -eq (Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName)) { return $true }
            return $null
        } | Out-Null
        $saved = $true
    }
    finally {
        if (-not $saved) {
            $currentDialog = Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
            if ($null -ne $currentDialog) {
                try { Invoke-PerformanceDialogButton -Dialog $currentDialog -AutomationId 'PerformanceSettingsCancelButton' }
                catch { }
            }
        }
    }

    if (-not (Test-Path -LiteralPath $SettingsFilePath -PathType Leaf)) {
        throw '先読み・キャッシュ設定の保存後にsettings.jsonが見つかりません。'
    }
    $settings = [System.IO.File]::ReadAllText($SettingsFilePath, [System.Text.Encoding]::UTF8) |
        ConvertFrom-Json -ErrorAction Stop
    $expectedTemporaryDirectory = [System.IO.Path]::GetFullPath($TemporaryDirectory)
    if (-not $settings.UseFixedCacheLimit -or
        [math]::Abs([double]$settings.CacheMemoryPercent - 37.5) -gt 0.001 -or
        [int]$settings.CacheLimitMegabytes -ne 768 -or
        [int]$settings.PrefetchForwardPages -ne 0 -or
        [int]$settings.PrefetchBackwardPages -ne 3 -or
        $settings.DoublePrefetchInSpreadMode -or
        -not [string]::Equals([string]$settings.DecodeTemporaryDirectory, $expectedTemporaryDirectory, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw '先読み・キャッシュ設定のsettings.json保存値が期待値と一致しません。'
    }

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'PerformanceSettingsMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description '先読み・キャッシュ設定の再表示' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
    }
    try {
        if ((Get-PerformanceComboSelectedItemName -Dialog $dialog -AutomationId 'CacheModeComboBox') -ne '固定容量（MB）') {
            throw 'キャッシュ上限モードが再表示時に復元されません。'
        }
        $checks = @(
            @{ Id = 'CacheMemoryPercentTextBox'; Expected = 37.5 },
            @{ Id = 'CacheLimitMegabytesTextBox'; Expected = 768 },
            @{ Id = 'PrefetchForwardTextBox'; Expected = 0 },
            @{ Id = 'PrefetchBackwardTextBox'; Expected = 3 }
        )
        foreach ($check in $checks) {
            $actual = 0.0
            if (-not [double]::TryParse((Get-PerformanceTextBoxValue -Dialog $dialog -AutomationId $check.Id),
                    [System.Globalization.NumberStyles]::Float,
                    [System.Globalization.CultureInfo]::CurrentCulture,
                    [ref]$actual) -or [math]::Abs($actual - [double]$check.Expected) -gt 0.001) {
                throw "先読み・キャッシュ設定の再表示値が一致しません: $($check.Id)"
            }
        }
        $doublePrefetch = Find-ByAutomationId -Parent $dialog -AutomationId 'DoublePrefetchCheckBox'
        $toggle = $doublePrefetch.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
        if ($toggle.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::Off) {
            throw '見開き時2倍設定のOFF状態が再表示時に復元されません。'
        }
        $actualTemporaryDirectory = Get-PerformanceTextBoxValue -Dialog $dialog -AutomationId 'DecodeTemporaryDirectoryTextBox'
        if (-not [string]::Equals($actualTemporaryDirectory, $expectedTemporaryDirectory, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw '一時ファイル保存先が再表示時に復元されません。'
        }
    }
    finally {
        $currentDialog = Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
        if ($null -ne $currentDialog) {
            Invoke-PerformanceDialogButton -Dialog $currentDialog -AutomationId 'PerformanceSettingsCancelButton'
        }
    }

    Write-Host '[成功] 先読み・キャッシュ設定のUI保存・JSON値・再表示復元（割合/固定MB/先読み0枚/見開き2倍OFF/一時保存先）'
}


function Invoke-ImageLoadSettingsSmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$SettingsFilePath
    )

    $dialogName = '画像読み込み設定'
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ImageLoadSettingsMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description '画像読み込み設定ダイアログ' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
    }

    $expected = @('.exe', '.msi', '.txt')
    $saved = $false
    try {
        $textBox = Find-ByAutomationId -Parent $dialog -AutomationId 'SkipExtensionsTextBox'
        if ($null -eq $textBox) { throw '読み込みスキップ拡張子の入力欄が見つかりません。' }
        $valuePattern = $textBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $valuePattern.SetValue("EXE`r`n.msi`r`ntxt`r`n.TXT")

        $ok = Find-ByAutomationId -Parent $dialog -AutomationId 'ImageLoadSettingsOkButton'
        if ($null -eq $ok) { throw '画像読み込み設定のOKボタンが見つかりません。' }
        $ok.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Wait-For -TimeoutSeconds 15 -Description '画像読み込み設定の保存完了' -Condition {
            if ($null -eq (Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName)) { return $true }
            return $null
        } | Out-Null
        $saved = $true
    }
    finally {
        if (-not $saved) {
            $currentDialog = Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
            if ($null -ne $currentDialog) {
                try {
                    $cancel = Find-ByAutomationId -Parent $currentDialog -AutomationId 'ImageLoadSettingsCancelButton'
                    if ($null -ne $cancel) {
                        $cancel.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                    }
                }
                catch { }
            }
        }
    }

    if (-not (Test-Path -LiteralPath $SettingsFilePath -PathType Leaf)) {
        throw '画像読み込み設定の保存後にsettings.jsonが見つかりません。'
    }
    $settings = [System.IO.File]::ReadAllText($SettingsFilePath, [System.Text.Encoding]::UTF8) |
        ConvertFrom-Json -ErrorAction Stop
    $actual = @($settings.SkipImageExtensions)
    if ($actual.Count -ne $expected.Count) {
        throw "読み込みスキップ拡張子の保存件数が一致しません: $($actual.Count)"
    }
    for ($index = 0; $index -lt $expected.Count; $index++) {
        if (-not [string]::Equals([string]$actual[$index], $expected[$index], [System.StringComparison]::Ordinal)) {
            throw "読み込みスキップ拡張子の正規化・保存値が一致しません: index=$index"
        }
    }

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'ImageLoadSettingsMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description '画像読み込み設定の再表示' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
    }
    try {
        $textBox = Find-ByAutomationId -Parent $dialog -AutomationId 'SkipExtensionsTextBox'
        if ($null -eq $textBox) { throw '再表示した読み込みスキップ拡張子の入力欄が見つかりません。' }
        $restored = [string]$textBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
        $restoredLines = @($restored -split '\r?\n' | Where-Object { $_.Length -gt 0 })
        if ($restoredLines.Count -ne $expected.Count) {
            throw '読み込みスキップ拡張子の再表示件数が一致しません。'
        }
        for ($index = 0; $index -lt $expected.Count; $index++) {
            if (-not [string]::Equals([string]$restoredLines[$index], $expected[$index], [System.StringComparison]::Ordinal)) {
                throw "読み込みスキップ拡張子の再表示値が一致しません: index=$index"
            }
        }

        # 編集してキャンセルした場合は保存済み設定を変更しないことも確認する。
        $valuePattern.SetValue('.cancelled')
        $cancel = Find-ByAutomationId -Parent $dialog -AutomationId 'ImageLoadSettingsCancelButton'
        if ($null -eq $cancel) { throw '画像読み込み設定のキャンセルボタンが見つかりません。' }
        $cancel.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Wait-For -TimeoutSeconds 15 -Description '画像読み込み設定のキャンセル完了' -Condition {
            if ($null -eq (Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName)) { return $true }
            return $null
        } | Out-Null
    }
    finally {
        $currentDialog = Find-ProcessWindowByName -ProcessId $ProcessId -Name $dialogName
        if ($null -ne $currentDialog) {
            $cancel = Find-ByAutomationId -Parent $currentDialog -AutomationId 'ImageLoadSettingsCancelButton'
            if ($null -ne $cancel) {
                $cancel.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            }
        }
    }

    $afterCancel = [System.IO.File]::ReadAllText($SettingsFilePath, [System.Text.Encoding]::UTF8) |
        ConvertFrom-Json -ErrorAction Stop
    $afterCancelValues = @($afterCancel.SkipImageExtensions)
    if ($afterCancelValues.Count -ne $expected.Count) {
        throw 'キャンセル操作で保存済み拡張子設定が変更されました。'
    }
    for ($index = 0; $index -lt $expected.Count; $index++) {
        if (-not [string]::Equals([string]$afterCancelValues[$index], $expected[$index], [System.StringComparison]::Ordinal)) {
            throw 'キャンセル操作で保存済み拡張子設定が変更されました。'
        }
    }

    Write-Host '[成功] 画像読み込み設定のUI保存・JSON値・再表示復元・キャンセル（拡張子正規化・重複除去）'
}

function Invoke-KeyConfigSettingsSmokeTest {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [int]$ProcessId)

    $expected = @(
        [pscustomobject]@{ Id = 'WheelUpCombo'; Name = '何もしない'; Property = 'WheelUpAction' },
        [pscustomobject]@{ Id = 'WheelDownCombo'; Name = '最初のページ'; Property = 'WheelDownAction' },
        [pscustomobject]@{ Id = 'CtrlWheelUpCombo'; Name = '縮小'; Property = 'CtrlWheelUpAction' },
        [pscustomobject]@{ Id = 'CtrlWheelDownCombo'; Name = '拡大'; Property = 'CtrlWheelDownAction' },
        [pscustomobject]@{ Id = 'LeftButtonCombo'; Name = '最後のページ'; Property = 'LeftButtonAction' },
        [pscustomobject]@{ Id = 'RightButtonCombo'; Name = '最初のページ'; Property = 'RightButtonAction' },
        [pscustomobject]@{ Id = 'MiddleButtonCombo'; Name = '原寸表示'; Property = 'MiddleButtonAction' },
        [pscustomobject]@{ Id = 'XButton1Combo'; Name = '次のページ'; Property = 'XButton1Action' },
        [pscustomobject]@{ Id = 'XButton2Combo'; Name = '前のページ'; Property = 'XButton2Action' }
    )
    $cancelValues = @(
        [pscustomobject]@{ Id = 'WheelUpCombo'; Name = '前のページ' },
        [pscustomobject]@{ Id = 'WheelDownCombo'; Name = '次のページ' },
        [pscustomobject]@{ Id = 'CtrlWheelUpCombo'; Name = '拡大' },
        [pscustomobject]@{ Id = 'CtrlWheelDownCombo'; Name = '縮小' },
        [pscustomobject]@{ Id = 'LeftButtonCombo'; Name = '次のページ' },
        [pscustomobject]@{ Id = 'RightButtonCombo'; Name = '前のページ' },
        [pscustomobject]@{ Id = 'MiddleButtonCombo'; Name = 'ウィンドウを最小化' },
        [pscustomobject]@{ Id = 'XButton1Combo'; Name = '最後のページ' },
        [pscustomobject]@{ Id = 'XButton2Combo'; Name = '最初のページ' }
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'KeyConfigMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description 'キー・マウス操作設定ダイアログ' -Condition {
        return Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'KeyConfigWindow'
    }
    foreach ($entry in $expected) {
        Set-KeyConfigSelection -Dialog $dialog -ProcessId $ProcessId -AutomationId $entry.Id -ItemName $entry.Name
    }

    $saveButton = Find-ByAutomationId -Parent $dialog -AutomationId 'KeyConfigSaveButton'
    if ($null -eq $saveButton) { throw 'キー・マウス設定の保存ボタンが見つかりません。' }
    $saveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-For -TimeoutSeconds 15 -Description 'キー・マウス操作設定の保存完了' -Condition {
        if ($null -eq (Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'KeyConfigWindow')) { return $true }
        return $null
    } | Out-Null

    $keyConfigPath = Join-Path $script:UiSmokeSettingsDirectory 'keyconfig.json'
    $saved = Get-Content -LiteralPath $keyConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    foreach ($entry in $expected) {
        $actual = [string]$saved.($entry.Property)
        $expectedId = switch ($entry.Name) {
            '何もしない' { 'None' }
            '最初のページ' { 'FirstPage' }
            '縮小' { 'ZoomOut' }
            '拡大' { 'ZoomIn' }
            '最後のページ' { 'LastPage' }
            '原寸表示' { 'OriginalSize' }
            '次のページ' { 'NextPage' }
            '前のページ' { 'PreviousPage' }
            default { throw "未定義のキー・マウス設定テスト値: $($entry.Name)" }
        }
        if ($actual -ne $expectedId) {
            throw "キー・マウス設定のJSON保存値が一致しません: $($entry.Property) / 期待=$expectedId / 実際=$actual"
        }
    }

    # 保存結果を再度UIへ読み戻し、ComboBoxの選択状態まで確認する。
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'KeyConfigMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description 'キー・マウス操作設定の再読込ダイアログ' -Condition {
        return Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'KeyConfigWindow'
    }
    foreach ($entry in $expected) {
        $actualName = Get-KeyConfigSelectedItemName -Dialog $dialog -AutomationId $entry.Id
        if ($actualName -ne $entry.Name) {
            throw "キー・マウス設定の再読込結果が一致しません: $($entry.Id) / 期待=$($entry.Name) / 実際=$actualName"
        }
    }

    # 別の値へ変更してキャンセルし、保存済みの値が変化しないことを確認する。
    foreach ($entry in $cancelValues) {
        Set-KeyConfigSelection -Dialog $dialog -ProcessId $ProcessId -AutomationId $entry.Id -ItemName $entry.Name
    }
    $cancelButton = Find-ByAutomationId -Parent $dialog -AutomationId 'KeyConfigCancelButton'
    if ($null -eq $cancelButton) { throw 'キー・マウス設定のキャンセルボタンが見つかりません。' }
    $cancelButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-For -TimeoutSeconds 15 -Description 'キー・マウス操作設定のキャンセル完了' -Condition {
        if ($null -eq (Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'KeyConfigWindow')) { return $true }
        return $null
    } | Out-Null

    # キャンセル後に再表示し、保存済みの9項目が維持されていることを確認する。
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'KeyConfigMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description 'キャンセル後のキー・マウス設定再読込' -Condition {
        return Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'KeyConfigWindow'
    }
    foreach ($entry in $expected) {
        $actualName = Get-KeyConfigSelectedItemName -Dialog $dialog -AutomationId $entry.Id
        if ($actualName -ne $entry.Name) {
            throw "キャンセル後に保存済み設定が変化しました: $($entry.Id) / 期待=$($entry.Name) / 実際=$actualName"
        }
    }
    $cancelButton = Find-ByAutomationId -Parent $dialog -AutomationId 'KeyConfigCancelButton'
    if ($null -eq $cancelButton) { throw 'キー・マウス設定のキャンセルボタンが見つかりません。' }
    $cancelButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-For -TimeoutSeconds 15 -Description 'キー・マウス操作設定の最終終了' -Condition {
        if ($null -eq (Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'KeyConfigWindow')) { return $true }
        return $null
    } | Out-Null

    # キャンセル後もJSONが保存済みの値のままであることを再確認する。
    $savedAfterCancel = Get-Content -LiteralPath $keyConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    foreach ($entry in $expected) {
        $actual = [string]$savedAfterCancel.($entry.Property)
        $expectedId = switch ($entry.Name) {
            '何もしない' { 'None' }
            '最初のページ' { 'FirstPage' }
            '縮小' { 'ZoomOut' }
            '拡大' { 'ZoomIn' }
            '最後のページ' { 'LastPage' }
            '原寸表示' { 'OriginalSize' }
            '次のページ' { 'NextPage' }
            '前のページ' { 'PreviousPage' }
            default { throw "未定義のキー・マウス設定テスト値: $($entry.Name)" }
        }
        if ($actual -ne $expectedId) {
            throw "キャンセル後にkeyconfig.jsonが変更されました: $($entry.Property) / 期待=$expectedId / 実際=$actual"
        }
    }
    Write-Host '[成功] キー・マウス設定UIの9項目保存・JSON往復・変更キャンセル・保存値維持'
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
    $match = [regex]::Match($status, '^倍率:\s*([0-9,]+)%$')
    if (-not $match.Success) { return $null }
    return [int]$match.Groups[1].Value.Replace(',', '')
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
        return Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GoToPageWindow'
    }

    $edit = Find-ByAutomationId -Parent $dialog -AutomationId 'PageNumberTextBox'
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

    $moveButton = Find-ByAutomationId -Parent $dialog -AutomationId 'GoToPageConfirmButton'
    if ($null -eq $moveButton) { throw 'ページ番号指定ダイアログの「移動」ボタンが見つかりません。' }
    $moveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Invoke-InvalidPageNumberAndCancel {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [int]$PageCount
    )

    $before = Get-CurrentPageStatusText -ProcessId $ProcessId
    if ([string]::IsNullOrWhiteSpace($before)) { throw '不正入力テスト前のページ状態を取得できません。' }

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'NavigationMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'GoToPageMenuItem'
    Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログ' -Condition {
        return Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GoToPageWindow'
    } | Out-Null

    foreach ($invalidValue in @('abc', '0', [string]($PageCount + 1))) {
        $dialog = Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GoToPageWindow'
        if ($null -eq $dialog) { throw '入力エラー後にページ番号指定ダイアログが閉じています。' }
        $edit = Find-ByAutomationId -Parent $dialog -AutomationId 'PageNumberTextBox'
        $confirm = Find-ByAutomationId -Parent $dialog -AutomationId 'GoToPageConfirmButton'
        if ($null -eq $edit -or $null -eq $confirm) { throw 'ページ番号指定ダイアログの入力欄または移動ボタンが見つかりません。' }
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($invalidValue)
        $confirm.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()

        $errorDialog = Wait-For -TimeoutSeconds 8 -Description "ページ番号の入力エラー: $invalidValue" -Condition {
            return Find-ProcessWindowByName -ProcessId $ProcessId -Name '入力エラー'
        }
        $textCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Text)
        $texts = $errorDialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $textCondition)
        $messageFound = $false
        for ($index = 0; $index -lt $texts.Count; $index++) {
            if ($texts.Item($index).Current.Name -like '*ページ番号を正しく入力してください。*') {
                $messageFound = $true
                break
            }
        }
        if (-not $messageFound) { throw 'ページ番号の入力エラー理由が表示されていません。' }

        $buttonCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button)
        $buttons = $errorDialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
        $okButton = $null
        for ($index = 0; $index -lt $buttons.Count; $index++) {
            if ($buttons.Item($index).Current.Name -eq 'OK') { $okButton = $buttons.Item($index); break }
        }
        if ($null -eq $okButton) { throw '入力エラーダイアログのOKボタンが見つかりません。' }
        $okButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Wait-For -TimeoutSeconds 8 -Description 'ページ番号入力エラーダイアログを閉じる' -Condition {
            if ($null -eq (Find-ProcessWindowByName -ProcessId $ProcessId -Name '入力エラー')) { return $true }
            return $null
        } | Out-Null
        Wait-For -TimeoutSeconds 8 -Description '入力エラー後もページ番号指定ダイアログが維持されること' -Condition {
            return Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GoToPageWindow'
        } | Out-Null
    }

    $dialog = Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GoToPageWindow'
    $cancel = Find-ByAutomationId -Parent $dialog -AutomationId 'GoToPageCancelButton'
    if ($null -eq $cancel) { throw 'ページ番号指定ダイアログのキャンセルボタンが見つかりません。' }
    $cancel.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-For -TimeoutSeconds 8 -Description 'ページ番号指定ダイアログのキャンセル' -Condition {
        if ($null -eq (Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GoToPageWindow')) { return $true }
        return $null
    } | Out-Null

    $expected = '^' + [regex]::Escape($before) + '$'
    Assert-PageStatusStable -ProcessId $ProcessId -Pattern $expected -Description '不正入力後のキャンセルによるページ位置維持'
    Write-Host '[成功] ページ番号の不正文字・下限外・上限外入力はエラー表示し、ダイアログを維持。キャンセル後もページ位置を保持'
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

function Find-ToolbarCustomizationWindow {
    param([int]$ProcessId)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.AutomationId -eq 'ToolbarCustomizationWindow') {
            return $window
        }
    }
    return $null
}

function Get-ToolbarComboSelectedItemName {
    param([System.Windows.Automation.AutomationElement]$Dialog)
    $combo = Find-ByAutomationId -Parent $Dialog -AutomationId 'ToolbarDisplayModeComboBox'
    if ($null -eq $combo) { throw 'ツールバー表示形式の選択欄が見つかりません。' }
    $selected = $combo.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if ($selected.Count -ne 1) { throw "ツールバー表示形式の選択状態が不正です: $($selected.Count)" }
    return [string]$selected.Item(0).Current.Name
}

function Set-ToolbarComboSelection {
    param([int]$ProcessId, [System.Windows.Automation.AutomationElement]$Dialog, [string]$ItemName)
    $combo = Find-ByAutomationId -Parent $Dialog -AutomationId 'ToolbarDisplayModeComboBox'
    if ($null -eq $combo) { throw 'ツールバー表示形式の選択欄が見つかりません。' }
    $expand = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($expand.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $expand.Expand()
    }

    $item = Wait-For -TimeoutSeconds 8 -Description "ツールバー表示形式 '$ItemName'" -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
            $elements = $window.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            for ($index = 0; $index -lt $elements.Count; $index++) {
                $candidate = $elements.Item($index)
                if ($candidate.Current.Name -ne $ItemName) { continue }
                try {
                    $candidate.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern) | Out-Null
                    return $candidate
                }
                catch { }
            }
        }
        return $null
    }
    $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()

    Wait-For -TimeoutSeconds 8 -Description "ツールバー表示形式の反映 '$ItemName'" -Condition {
        try {
            $currentDialog = Find-ToolbarCustomizationWindow -ProcessId $ProcessId
            if ($null -ne $currentDialog -and
                (Get-ToolbarComboSelectedItemName -Dialog $currentDialog) -eq $ItemName) {
                return $true
            }
        }
        catch { }
        return $null
    } | Out-Null
}

function Get-ToolbarCommandChecked {
    param([System.Windows.Automation.AutomationElement]$Dialog, [string]$CommandId)
    $checkbox = Find-ByAutomationId -Parent $Dialog -AutomationId "ToolbarCommand_$CommandId"
    if ($null -eq $checkbox) { throw "ツールバーコマンドのチェック項目が見つかりません: $CommandId" }
    return ($checkbox.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -eq
        [System.Windows.Automation.ToggleState]::On)
}

function Set-ToolbarCommandChecked {
    param(
        [System.Windows.Automation.AutomationElement]$Dialog,
        [string]$CommandId,
        [bool]$IsChecked
    )
    $checkbox = Find-ByAutomationId -Parent $Dialog -AutomationId "ToolbarCommand_$CommandId"
    if ($null -eq $checkbox) { throw "ツールバーコマンドのチェック項目が見つかりません: $CommandId" }
    $toggle = $checkbox.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    $current = $toggle.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On
    if ($current -ne $IsChecked) { $toggle.Toggle() }
    if ((Get-ToolbarCommandChecked -Dialog $Dialog -CommandId $CommandId) -ne $IsChecked) {
        throw "ツールバーコマンドのチェック状態を変更できません: $CommandId"
    }
}

function Open-ToolbarCustomizationDialog {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [int]$ProcessId)
    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'CustomizeToolBarMenuItem'
    return (Wait-For -TimeoutSeconds 10 -Description 'ツールバーのカスタマイズ画面' -Condition {
        $dialog = Find-ToolbarCustomizationWindow -ProcessId $ProcessId
        if ($null -ne $dialog) { return $dialog }
        return $null
    })
}

function Invoke-ToolbarCustomizationSmokeTest {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [int]$ProcessId)

    $dialog = Open-ToolbarCustomizationDialog -MainWindow $MainWindow -ProcessId $ProcessId
    Set-ToolbarComboSelection -ProcessId $ProcessId -Dialog $dialog -ItemName '文字のみ'
    Set-ToolbarCommandChecked -Dialog $dialog -CommandId 'ShowThumbnails' -IsChecked $true
    (Find-ByAutomationId -Parent $dialog -AutomationId 'ToolbarOkButton').GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-For -TimeoutSeconds 10 -Description 'ツールバー設定画面の確定終了' -Condition {
        if ($null -eq (Find-ToolbarCustomizationWindow -ProcessId $ProcessId)) { return $true }
        return $null
    } | Out-Null

    $dialog = Open-ToolbarCustomizationDialog -MainWindow $MainWindow -ProcessId $ProcessId
    if ((Get-ToolbarComboSelectedItemName -Dialog $dialog) -ne '文字のみ' -or
        -not (Get-ToolbarCommandChecked -Dialog $dialog -CommandId 'ShowThumbnails')) {
        throw '確定したツールバー表示形式・表示コマンドが再表示時に復元されません。'
    }

    # 変更後にキャンセルし、確定済み設定が巻き戻らないことを次の再表示で確認する。
    Set-ToolbarComboSelection -ProcessId $ProcessId -Dialog $dialog -ItemName 'アイコン＋文字'
    Set-ToolbarCommandChecked -Dialog $dialog -CommandId 'ShowThumbnails' -IsChecked $false
    (Find-ByAutomationId -Parent $dialog -AutomationId 'ToolbarCancelButton').GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-For -TimeoutSeconds 10 -Description 'ツールバー設定画面のキャンセル終了' -Condition {
        if ($null -eq (Find-ToolbarCustomizationWindow -ProcessId $ProcessId)) { return $true }
        return $null
    } | Out-Null

    $dialog = Open-ToolbarCustomizationDialog -MainWindow $MainWindow -ProcessId $ProcessId
    if ((Get-ToolbarComboSelectedItemName -Dialog $dialog) -ne '文字のみ' -or
        -not (Get-ToolbarCommandChecked -Dialog $dialog -CommandId 'ShowThumbnails')) {
        throw 'キャンセルしたツールバー設定が確定済み設定へ反映されています。'
    }
    (Find-ByAutomationId -Parent $dialog -AutomationId 'ToolbarCancelButton').GetCurrentPattern(
        [System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-For -TimeoutSeconds 10 -Description 'ツールバー設定画面の最終終了' -Condition {
        if ($null -eq (Find-ToolbarCustomizationWindow -ProcessId $ProcessId)) { return $true }
        return $null
    } | Out-Null

    Write-Host '[成功] ツールバー表示形式・コマンド表示の確定／再表示／キャンセル'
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

function Invoke-SinglePluginPrioritySmokeTest {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId,
        [string]$PluginsFilePath,
        [string]$PluginPath
    )

    Expand-MenuItem -MainWindow $MainWindow -AutomationId 'ToolsMenuItem'
    Invoke-MenuItem -MainWindow $MainWindow -AutomationId 'PluginManagerMenuItem'
    $dialog = Wait-For -TimeoutSeconds 15 -Description 'Susieプラグイン管理画面' -Condition {
        return Find-ProcessWindowByName -ProcessId $ProcessId -Name 'Susieプラグイン管理'
    }
    try {
        $grid = Find-ByAutomationId -Parent $dialog -AutomationId 'PluginGrid'
        if ($null -eq $grid) { throw 'プラグイン一覧が見つかりません。' }
        $dataItemCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::DataItem)
        $item = Wait-For -TimeoutSeconds 10 -Description '単独プラグインの一覧行' -Condition {
            $candidate = $grid.FindFirst(
                [System.Windows.Automation.TreeScope]::Descendants,
                $dataItemCondition)
            if ($null -ne $candidate) { return $candidate }
            return $null
        }
        $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()

        foreach ($id in @('PluginPriorityMoveUpButton', 'PluginPriorityMoveDownButton')) {
            $button = Find-ByAutomationId -Parent $dialog -AutomationId $id
            if ($null -eq $button) { throw "優先順位ボタンが見つかりません: $id" }
            if ($button.Current.IsEnabled) {
                throw "単独プラグインでは優先順位ボタンを無効化する必要があります: $id"
            }
        }
        $close = Find-ByAutomationId -Parent $dialog -AutomationId 'PluginManagerCloseButton'
        if ($null -eq $close) { throw 'プラグイン管理画面の閉じるボタンが見つかりません。' }
        $close.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    finally {
        Wait-For -TimeoutSeconds 10 -Description 'Susieプラグイン管理画面の終了' -Condition {
            if ($null -eq (Find-ProcessWindowByName -ProcessId $ProcessId -Name 'Susieプラグイン管理')) {
                return $true
            }
            return $null
        } | Out-Null
    }

    $catalog = Get-Content -LiteralPath $PluginsFilePath -Raw | ConvertFrom-Json
    $entry = @($catalog.Plugins | Where-Object { $_.Path -eq $PluginPath })
    if ($entry.Count -ne 1 -or [int]$entry[0].Priority -ne 0) {
        throw "単独プラグインの優先順位が0へ正規化されていません: $($entry | ConvertTo-Json -Compress)"
    }
    Write-Host '[成功] 単独Susieプラグインの優先順位を0へ正規化し、上下移動ボタンを無効化'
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
$script:UiSmokeSettingsDirectory = $settingsDirectory
$settingsFilePath = Join-Path $settingsDirectory 'settings.json'
$settingsFileExisted = Test-Path -LiteralPath $settingsFilePath -PathType Leaf
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsBackupDirectory = Join-Path (Join-Path $workDirectory 'profile-backup') 'MangaMeeyaNext'
$settingsSnapshotCaptured = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    New-TestArchive -Path $alternateArchivePath -Count $alternatePageCount
    $testPluginPath = Join-Path $workDirectory 'single-priority-test.spi'
    [System.IO.File]::WriteAllBytes($testPluginPath, [byte[]]@())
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

    # 実DLLをロードせず、単独登録の古い優先順位だけを管理UIで検証する。
    $pluginsFilePath = Join-Path $settingsDirectory 'plugins.json'
    $pluginCatalog = [pscustomobject]@{
        SchemaVersion = 1
        RegisteredDirectories = @()
        IgnoredPluginPaths = @()
        Plugins = @([pscustomobject]@{
            Path = $testPluginPath
            Architecture = 0
            IsEnabled = $false
            IsAutoDisabled = $false
            Priority = 13
            SourceDirectory = $workDirectory
            LastError = ''
            DefaultExtension = ''
            PluginName = ''
            PluginFormatName = ''
            IsPresent = $true
            IsPresenceKnown = $true
        })
    }
    [System.IO.File]::WriteAllText(
        $pluginsFilePath,
        (ConvertTo-Json -InputObject $pluginCatalog -Depth 10),
        (New-Object System.Text.UTF8Encoding($false)))
    Write-Host '[成功] 単独プラグイン優先順位13のUI検証データを準備（空のテストファイル・無効状態）'

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
    $script:UiSmokeProcessId = $process.Id
    $mainWindow = Wait-For -TimeoutSeconds 30 -Description 'アプリのメインウィンドウ' -Condition {
        foreach ($window in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($window.Current.Name -eq 'MangaMeeya Next') { return $window }
        }
        return $null
    }
    Write-Host '[成功] アプリ起動'

    Invoke-SinglePluginPrioritySmokeTest -MainWindow $mainWindow -ProcessId $process.Id -PluginsFilePath $pluginsFilePath -PluginPath $testPluginPath
    Invoke-KeyConfigSettingsSmokeTest -MainWindow $mainWindow -ProcessId $process.Id
    Invoke-PerformanceSettingsSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -SettingsFilePath $settingsFilePath -TemporaryDirectory $workDirectory
    Invoke-ImageLoadSettingsSmokeTest -MainWindow $mainWindow -ProcessId $process.Id -SettingsFilePath $settingsFilePath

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
    $singlePageFitWidthPercent = $null
    $singlePageFitHeightPercent = $null
    foreach ($zoomCase in @(
        [pscustomobject]@{ Name = 'ウィンドウに合わせる'; Id = 'FitWindowMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    # A-09/A-10: 見開き時は左右2ページの合成寸法で倍率を計算し、リサイズにも追従する。
    # 2x3 BMPを2枚並べるため、FitWidthは単ページ時の約1/2、FitHeightは同倍率になる。
    if ($null -eq $singlePageFitWidthPercent -or $null -eq $singlePageFitHeightPercent) {
        throw '単ページ表示の幅/高さフィット基準倍率を取得できませんでした。'
    }

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'FitWidthMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%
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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        if ($zoomCase.Id -eq 'FitWidthMenuItem') {
            $singlePageFitWidthPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        elseif ($zoomCase.Id -eq 'FitHeightMenuItem') {
            $singlePageFitHeightPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
 -Description '見開きFitWidth倍率' | Out-Null
    $spreadFitWidthPercent = Get-CurrentZoomPercent -ProcessId $process.Id
    $expectedSpreadFitWidthPercent = [int][Math]::Round($singlePageFitWidthPercent / 2.0)
    if ([Math]::Abs($spreadFitWidthPercent - $expectedSpreadFitWidthPercent) -gt 2) {
        throw "見開きFitWidthが左右合成幅に一致しません。単ページ=$singlePageFitWidthPercent% / 見開き=$spreadFitWidthPercent% / 期待=$expectedSpreadFitWidthPercent%"
    }

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'FitHeightMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%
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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        if ($zoomCase.Id -eq 'FitWidthMenuItem') {
            $singlePageFitWidthPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        elseif ($zoomCase.Id -eq 'FitHeightMenuItem') {
            $singlePageFitHeightPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
 -Description '見開きFitHeight倍率' | Out-Null
    $spreadFitHeightPercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ([Math]::Abs($spreadFitHeightPercent - $singlePageFitHeightPercent) -gt 2) {
        throw "見開きFitHeightがページ高さに一致しません。単ページ=$singlePageFitHeightPercent% / 見開き=$spreadFitHeightPercent%"
    }

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'FitWindowMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%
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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        if ($zoomCase.Id -eq 'FitWidthMenuItem') {
            $singlePageFitWidthPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        elseif ($zoomCase.Id -eq 'FitHeightMenuItem') {
            $singlePageFitHeightPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
 -Description '見開きFitWindow倍率' | Out-Null
    $spreadFitWindowPercent = Get-CurrentZoomPercent -ProcessId $process.Id
    $expectedSpreadFitWindowPercent = [Math]::Min($spreadFitWidthPercent, $spreadFitHeightPercent)
    if ([Math]::Abs($spreadFitWindowPercent - $expectedSpreadFitWindowPercent) -gt 2) {
        throw "見開きFitWindowが合成領域の内接倍率に一致しません。幅=$spreadFitWidthPercent% / 高さ=$spreadFitHeightPercent% / 実際=$spreadFitWindowPercent%"
    }
    Write-Host "[成功] 見開き倍率: FitWidth=$spreadFitWidthPercent% / FitHeight=$spreadFitHeightPercent% / FitWindow=$spreadFitWindowPercent%"

    # 見開きのFitWidthでウィンドウを縮小し、サイズ変更イベント後に倍率が変化することを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'FitWidthMenuItem'
    $spreadFitWidthBeforeResize = Get-CurrentZoomPercent -ProcessId $process.Id
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $spreadFitWidthAfterResize = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $spreadFitWidthBeforeResize -Description '見開きFitWidthのリサイズ後倍率再計算'
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    $spreadFitWidthRestored = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $spreadFitWidthAfterResize -Description '見開きFitWidthの元サイズ復帰'
    if ([Math]::Abs($spreadFitWidthRestored - $expectedSpreadFitWidthPercent) -gt 2) {
        throw "見開きFitWidthの元サイズ復帰倍率が一致しません。期待=$expectedSpreadFitWidthPercent% / 実際=$spreadFitWidthRestored%"
    }
    Write-Host "[成功] 見開きFitWidthリサイズ: $spreadFitWidthBeforeResize% → $spreadFitWidthAfterResize% → $spreadFitWidthRestored%"

    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%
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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        if ($zoomCase.Id -eq 'FitWidthMenuItem') {
            $singlePageFitWidthPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        elseif ($zoomCase.Id -eq 'FitHeightMenuItem') {
            $singlePageFitHeightPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
 -Description '見開き倍率テスト後の原寸復帰' | Out-Null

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '幅に合わせる'; Id = 'FitWidthMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '高さに合わせる'; Id = 'FitHeightMenuItem'; Pattern = '^倍率:\s*(?!100%$).+%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        [pscustomobject]@{ Name = '原寸表示'; Id = 'OriginalSizeMenuItem'; Pattern = '^倍率:\s*100%

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
        if ($zoomCase.Id -eq 'FitWidthMenuItem') {
            $singlePageFitWidthPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        elseif ($zoomCase.Id -eq 'FitHeightMenuItem') {
            $singlePageFitHeightPercent = Get-CurrentZoomPercent -ProcessId $process.Id
        }
        Write-Host "[成功] $($zoomCase.Name): $zoomStatus"
    }

    # A-10: 実ウィンドウ外形を変更し、ImageViewport_SizeChanged経由で倍率が再計算されることを確認する。
    # 2x3テスト画像を使い、フィット3方式は十分なサイズ差で倍率表示が変化することを検証する。
    $initialWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の初期ウィンドウ状態' -Condition {
        foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
            if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
        }
        return $null
    }
    $initialWindowPattern = $initialWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
    $initialWindowVisualState = $initialWindowPattern.Current.WindowVisualState
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Minimized) {
        throw 'A-10の自動テスト開始時にメインウィンドウが最小化されています。通常表示で起動してください。'
    }
    if ($initialWindowVisualState -ne [System.Windows.Automation.WindowVisualState]::Normal) {
        $initialWindowPattern.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の通常ウィンドウ復帰' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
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
    # 最大化状態からの復帰後に取得した通常矩形を基準とし、最後に元の表示状態へ戻す。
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
        $beforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description "$($resizeCase.Name)のリサイズ前倍率"
        $beforePercent = [int]([regex]::Match($beforeStatus, '[0-9,]+(?=%$)').Value.Replace(',', ''))

        $resizedBounds = Set-ProcessWindowSize -ProcessId $process.Id -Width $resizeCase.Width -Height $resizeCase.Height
        $afterPercent = Wait-ForZoomChange -ProcessId $process.Id -PreviousPercent $beforePercent -Description "$($resizeCase.Name)のリサイズ後倍率再計算"
        Write-Host "[成功] A-10 $($resizeCase.Name): $beforePercent% → $afterPercent% ($($resizedBounds.Width)x$($resizedBounds.Height))"
    }

    # 原寸表示はウィンドウサイズを変えても100%を維持し、最後に初期サイズへ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ前倍率' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '原寸表示のリサイズ後倍率' | Out-Null

    # 指定倍率（拡大/縮小で設定したCustom）はリサイズ後も維持されることを確認する。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomInMenuItem'
    $customBeforeStatus = Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*[0-9,]+%$' -Description '指定倍率のリサイズ前表示'
    $customBeforePercent = Get-CurrentZoomPercent -ProcessId $process.Id
    if ($null -eq $customBeforePercent -or $customBeforePercent -le 100) {
        throw "拡大コマンドで指定倍率へ移行しませんでした。表示=$customBeforeStatus"
    }
    Set-ProcessWindowSize -ProcessId $process.Id -Width $smallerWindowWidth -Height $smallerWindowHeight | Out-Null
    $customExpectedPattern = '^倍率:\s*' + [regex]::Escape($customBeforePercent.ToString()) + '%$'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の縮小リサイズ後維持' | Out-Null
    Set-ProcessWindowSize -ProcessId $process.Id -Width $initialWindowBounds.Width -Height $initialWindowBounds.Height | Out-Null
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern $customExpectedPattern -Description '指定倍率の元サイズ復帰後維持' | Out-Null
    Write-Host "[成功] A-10 指定倍率はリサイズ後も$customBeforePercent%を維持"

    # 後続のサムネイル・ページ移動テストに影響しないよう倍率を原寸へ戻す。
    Expand-MenuItem -MainWindow $mainWindow -AutomationId 'ZoomMenuItem'
    Invoke-MenuItem -MainWindow $mainWindow -AutomationId 'OriginalSizeMenuItem'
    Wait-ForZoomStatus -ProcessId $process.Id -Pattern '^倍率:\s*100%$' -Description '指定倍率テスト後の原寸復帰' | Out-Null
    if ($initialWindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
        $restoreWindow = Wait-For -TimeoutSeconds 8 -Description 'A-10の表示状態復元対象' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                if ($candidate.Current.Name -eq 'MangaMeeya Next') { return $candidate }
            }
            return $null
        }
        $restoreWindow.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState(
            [System.Windows.Automation.WindowVisualState]::Maximized)
        Wait-For -TimeoutSeconds 8 -Description 'A-10の最大化状態復元' -Condition {
            foreach ($candidate in (Get-ProcessWindows -ProcessId $process.Id)) {
                try {
                    $pattern = $candidate.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
                    if ($candidate.Current.Name -eq 'MangaMeeya Next' -and
                        $pattern.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized) {
                        return $true
                    }
                }
                catch { }
            }
            return $null
        } | Out-Null
    }
    Write-Host '[成功] A-10 原寸表示はリサイズ後も100%を維持'
    Write-Host '[成功] A-10 初期ウィンドウサイズ・表示状態へ復元'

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

    Invoke-InvalidPageNumberAndCancel -MainWindow $mainWindow -ProcessId $process.Id -PageCount $PageCount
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

    # 最後の75%指定はページ番号へ正規化され、見開きではそのページを含む表示単位へ移動する。
    # 縦長画像・表紙単独OFFなので、偶数ページ指定なら直前の奇数ページからの見開きになる。
    $seekTargetPage = [int]($PageCount * 0.75)
    $seekTargetPage = [Math]::Max(2, [Math]::Min($PageCount, $seekTargetPage))
    $expectedSeekStartPage = if (($seekTargetPage % 2) -eq 0) {
        $seekTargetPage - 1
    }
    else {
        $seekTargetPage
    }
    $expectedSeekEndPage = [Math]::Min($expectedSeekStartPage + 1, $PageCount)
    $expectedSeekPattern = '^ページ:\s*{0}-{1}\s*/\s*{2}$' -f $expectedSeekStartPage, $expectedSeekEndPage, $PageCount
    $finalStatus = Wait-ForPageStatus -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '連続シーク後の最終指定ページを含む表示単位'
    Assert-PageStatusStable -ProcessId $process.Id -Pattern $expectedSeekPattern -Description '高速連続シーク後の最終表示位置'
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

    Invoke-ToolbarCustomizationSmokeTest -MainWindow $mainWindow -ProcessId $process.Id

    if (-not $process.CloseMainWindow()) { throw 'メインウィンドウへ終了要求を送信できませんでした。' }
    if (-not $process.WaitForExit(20000)) { throw 'アプリが20秒以内に終了しませんでした。' }
    Write-Host '[成功] アプリ正常終了'

    if (-not (Test-Path -LiteralPath $settingsFilePath -PathType Leaf)) {
        throw "終了時にsettings.jsonが保存されていません: $settingsFilePath"
    }
    $savedSettings = Get-Content -LiteralPath $settingsFilePath -Raw | ConvertFrom-Json
    if ($savedSettings.Toolbar.DisplayMode -ne 'TextOnly') {
        throw "ツールバー表示形式がsettings.jsonへ保存されていません: $($savedSettings.Toolbar.DisplayMode)"
    }
    $savedThumbnailButton = @($savedSettings.Toolbar.Buttons | Where-Object { $_.CommandId -eq 'ShowThumbnails' })
    if ($savedThumbnailButton.Count -ne 1 -or -not [bool]$savedThumbnailButton[0].IsVisible) {
        throw 'ShowThumbnailsの表示状態がsettings.jsonへ保存されていません。'
    }
    Write-Host '[成功] ツールバー設定をsettings.jsonへ保存'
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
