[CmdletBinding()]
param(
    [string]$AppPath = (Join-Path $PSScriptRoot '..\..\bin\Release\net10.0-windows\MangaMeeyaNext.exe'),
    [ValidateRange(5, 60)]
    [int]$TimeoutSeconds = 20
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

function Wait-For {
    param([scriptblock]$Condition, [string]$Description, [int]$Timeout = $TimeoutSeconds)
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $Timeout) {
        try {
            $value = & $Condition
            if ($null -ne $value) { return $value }
        }
        catch { }
        Start-Sleep -Milliseconds 100
    }
    throw "タイムアウト: $Description"
}

function Get-ProcessWindows {
    param([int]$ProcessId)
    $roots = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $matches = @()
    for ($index = 0; $index -lt $roots.Count; $index++) {
        $window = $roots.Item($index)
        if ($window.Current.ProcessId -eq $ProcessId -and
            $window.Current.ControlType -eq [System.Windows.Automation.ControlType]::Window) {
            $matches += $window
        }
    }
    return ,$matches
}

function Find-ProcessElementByAutomationId {
    param([int]$ProcessId, [string]$AutomationId)
    $condition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $AutomationId)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        try {
            if ($window.Current.AutomationId -eq $AutomationId) { return $window }
            $candidate = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
            if ($null -ne $candidate) { return $candidate }
        }
        catch { }
    }
    return $null
}

function Find-ProcessWindowByAutomationId {
    param([int]$ProcessId, [string]$AutomationId)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        if ($window.Current.AutomationId -eq $AutomationId) { return $window }
    }
    return $null
}

function Find-ByAutomationId {
    param([System.Windows.Automation.AutomationElement]$Parent, [string]$AutomationId)
    $condition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $AutomationId)
    return $Parent.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Find-ProcessElementByName {
    param([int]$ProcessId, [string]$Name)
    foreach ($window in (Get-ProcessWindows -ProcessId $ProcessId)) {
        try {
            $elements = $window.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            for ($index = 0; $index -lt $elements.Count; $index++) {
                $candidate = $elements.Item($index)
                if ($candidate.Current.Name -ne $Name) { continue }
                try {
                    $candidate.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern) | Out-Null
                    return $candidate
                }
                catch { }
            }
        }
        catch { }
    }
    return $null
}

function Open-GestureConfig {
    param([int]$ProcessId)
    $tools = Wait-For -Description 'ツールメニュー' -Condition {
        Find-ProcessElementByAutomationId -ProcessId $ProcessId -AutomationId 'ToolsMenuItem'
    }
    $expand = $tools.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($expand.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $expand.Expand()
    }
    $menu = Wait-For -Description 'ジェスチャー設定メニュー' -Condition {
        Find-ProcessElementByAutomationId -ProcessId $ProcessId -AutomationId 'GestureConfigMenuItem'
    }
    $menu.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    return (Wait-For -Description 'ジェスチャー設定画面' -Condition {
        Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GestureConfigWindow'
    })
}

function Get-GestureCheckBox {
    param([System.Windows.Automation.AutomationElement]$Dialog, [string]$AutomationId)
    $element = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $element) { throw "ジェスチャー設定チェック項目がありません: $AutomationId" }
    return ($element.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -eq
        [System.Windows.Automation.ToggleState]::On)
}

function Set-GestureCheckBox {
    param([System.Windows.Automation.AutomationElement]$Dialog, [int]$ProcessId, [string]$AutomationId, [bool]$Value)
    $element = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $element) { throw "ジェスチャー設定チェック項目がありません: $AutomationId" }
    $toggle = $element.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    $current = $toggle.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On
    if ($current -ne $Value) { $toggle.Toggle() }
    Wait-For -Description "$AutomationId のチェック状態" -Condition {
        $currentDialog = Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GestureConfigWindow'
        if ($null -ne $currentDialog -and
            (Get-GestureCheckBox -Dialog $currentDialog -AutomationId $AutomationId) -eq $Value) { return $true }
        return $null
    } | Out-Null
}

function Get-GestureComboSelection {
    param([System.Windows.Automation.AutomationElement]$Dialog)
    $combo = Find-ByAutomationId -Parent $Dialog -AutomationId 'GestureTriggerButtonCombo'
    if ($null -eq $combo) { throw 'ジェスチャー開始ボタンの選択欄がありません。' }
    $selected = $combo.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if ($selected.Count -ne 1) { throw "開始ボタンの選択状態が不正です: $($selected.Count)" }
    return [string]$selected.Item(0).Current.Name
}

function Set-GestureComboSelection {
    param([System.Windows.Automation.AutomationElement]$Dialog, [int]$ProcessId, [string]$Name)
    $combo = Find-ByAutomationId -Parent $Dialog -AutomationId 'GestureTriggerButtonCombo'
    if ($null -eq $combo) { throw 'ジェスチャー開始ボタンの選択欄がありません。' }
    $expand = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($expand.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $expand.Expand()
    }
    $item = Wait-For -Description "開始ボタンの選択肢 '$Name'" -Condition {
        Find-ProcessElementByName -ProcessId $ProcessId -Name $Name
    }
    $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-For -Description "開始ボタンの選択反映 '$Name'" -Condition {
        $currentDialog = Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GestureConfigWindow'
        if ($null -ne $currentDialog -and (Get-GestureComboSelection -Dialog $currentDialog) -eq $Name) { return $true }
        return $null
    } | Out-Null
}

function Get-GestureSliderValue {
    param([System.Windows.Automation.AutomationElement]$Dialog, [string]$AutomationId)
    $slider = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $slider) { throw "ジェスチャー設定スライダーがありません: $AutomationId" }
    return [double]$slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern).Current.Value
}

function Set-GestureSliderValue {
    param([System.Windows.Automation.AutomationElement]$Dialog, [int]$ProcessId, [string]$AutomationId, [double]$Value)
    $slider = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $slider) { throw "ジェスチャー設定スライダーがありません: $AutomationId" }
    $slider.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern).SetValue($Value)
    Wait-For -Description "$AutomationId の値 $Value" -Condition {
        $currentDialog = Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GestureConfigWindow'
        if ($null -ne $currentDialog -and
            [Math]::Abs((Get-GestureSliderValue -Dialog $currentDialog -AutomationId $AutomationId) - $Value) -lt 0.01) {
            return $true
        }
        return $null
    } | Out-Null
}

function Invoke-GestureDialogButton {
    param([System.Windows.Automation.AutomationElement]$Dialog, [string]$AutomationId)
    $button = Find-ByAutomationId -Parent $Dialog -AutomationId $AutomationId
    if ($null -eq $button) { throw "ジェスチャー設定ボタンがありません: $AutomationId" }
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Wait-GestureDialogClosed {
    param([int]$ProcessId)
    Wait-For -Description 'ジェスチャー設定画面の終了' -Condition {
        if ($null -eq (Find-ProcessWindowByAutomationId -ProcessId $ProcessId -AutomationId 'GestureConfigWindow')) {
            return $true
        }
        return $null
    } | Out-Null
}

function Assert-GestureDialogValues {
    param([System.Windows.Automation.AutomationElement]$Dialog, [int]$ProcessId)
    if (-not (Get-GestureCheckBox -Dialog $Dialog -AutomationId 'GestureEnabledCheckBox') -or
        (Get-GestureComboSelection -Dialog $Dialog) -ne '中ボタン（ホイール押下）' -or
        (Get-GestureSliderValue -Dialog $Dialog -AutomationId 'GestureSensitivitySlider') -ne 55 -or
        (Get-GestureSliderValue -Dialog $Dialog -AutomationId 'GestureStrictnessSlider') -ne 80 -or
        -not (Get-GestureCheckBox -Dialog $Dialog -AutomationId 'GestureAllowDiagonalCheckBox') -or
        (Get-GestureCheckBox -Dialog $Dialog -AutomationId 'GestureShowTrailCheckBox') -or
        (Get-GestureCheckBox -Dialog $Dialog -AutomationId 'GestureShowDirectionsCheckBox')) {
        throw '保存済みのジェスチャー設定が再表示時に復元されません。'
    }
}

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。Release版の実行ファイルを指定してください。'
}
$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
if (Get-Process -Name 'MangaMeeyaNext' -ErrorAction SilentlyContinue) {
    throw '既にMangaMeeyaNextが起動しています。設定ファイルを安全に退避するため、先に終了してください。'
}
if ([string]::IsNullOrWhiteSpace($env:APPDATA)) { throw 'APPDATA環境変数が設定されていません。' }

$tempRoot = Join-Path $env:TEMP ('MangaMeeyaNext-GestureUi-' + [guid]::NewGuid().ToString('N'))
$settingsDirectory = Join-Path $env:APPDATA 'MangaMeeyaNext'
$settingsParent = Split-Path -Parent $settingsDirectory
$backupDirectory = Join-Path $tempRoot 'MangaMeeyaNext'
$settingsDirectoryExisted = Test-Path -LiteralPath $settingsDirectory -PathType Container
$settingsSnapshotCaptured = $false
$settingsRestoreSucceeded = $false
$process = $null
$testFailed = $false

try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    if ($settingsDirectoryExisted) {
        Copy-Item -LiteralPath $settingsDirectory -Destination $backupDirectory -Recurse -Force
    }
    $settingsSnapshotCaptured = $true
    if (Test-Path -LiteralPath $settingsDirectory) {
        Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
    }
    New-Item -ItemType Directory -Path $settingsDirectory -Force | Out-Null

    $process = Start-Process -FilePath $resolvedAppPath -PassThru
    Wait-For -Description 'メインウィンドウの起動' -Condition {
        $windows = Get-ProcessWindows -ProcessId $process.Id
        if ($windows.Count -gt 0) { return $windows[0] }
        return $null
    } | Out-Null

    $dialog = Open-GestureConfig -ProcessId $process.Id
    Set-GestureCheckBox -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureEnabledCheckBox' -Value $true
    Set-GestureComboSelection -Dialog $dialog -ProcessId $process.Id -Name '中ボタン（ホイール押下）'
    Set-GestureSliderValue -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureSensitivitySlider' -Value 55
    Set-GestureSliderValue -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureStrictnessSlider' -Value 80
    Set-GestureCheckBox -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureAllowDiagonalCheckBox' -Value $true
    Set-GestureCheckBox -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureShowTrailCheckBox' -Value $false
    Set-GestureCheckBox -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureShowDirectionsCheckBox' -Value $false
    Invoke-GestureDialogButton -Dialog $dialog -AutomationId 'GestureSaveButton'
    Wait-GestureDialogClosed -ProcessId $process.Id
    Write-Host '[成功] ジェスチャー設定の変更・保存'

    $dialog = Open-GestureConfig -ProcessId $process.Id
    Assert-GestureDialogValues -Dialog $dialog -ProcessId $process.Id

    Set-GestureCheckBox -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureEnabledCheckBox' -Value $false
    Set-GestureComboSelection -Dialog $dialog -ProcessId $process.Id -Name '右ボタン'
    Set-GestureSliderValue -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureSensitivitySlider' -Value 35
    Set-GestureSliderValue -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureStrictnessSlider' -Value 65
    Set-GestureCheckBox -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureAllowDiagonalCheckBox' -Value $false
    Set-GestureCheckBox -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureShowTrailCheckBox' -Value $true
    Set-GestureCheckBox -Dialog $dialog -ProcessId $process.Id -AutomationId 'GestureShowDirectionsCheckBox' -Value $true
    Invoke-GestureDialogButton -Dialog $dialog -AutomationId 'GestureCancelButton'
    Wait-GestureDialogClosed -ProcessId $process.Id

    $dialog = Open-GestureConfig -ProcessId $process.Id
    Assert-GestureDialogValues -Dialog $dialog -ProcessId $process.Id
    Invoke-GestureDialogButton -Dialog $dialog -AutomationId 'GestureCancelButton'
    Wait-GestureDialogClosed -ProcessId $process.Id

    if (-not $process.CloseMainWindow() -or -not $process.WaitForExit(20000)) {
        throw 'ジェスチャー設定スモーク後にアプリを正常終了できませんでした。'
    }
    $process.Dispose()
    $process = $null

    $gestureFile = Join-Path $settingsDirectory 'gestures.json'
    if (-not (Test-Path -LiteralPath $gestureFile -PathType Leaf)) {
        throw "gestures.jsonが保存されていません: $gestureFile"
    }
    $saved = Get-Content -LiteralPath $gestureFile -Raw | ConvertFrom-Json
    if (-not $saved.Enabled -or $saved.TriggerButton -ne 'Middle' -or
        [double]$saved.MinimumDistance -ne 55 -or [double]$saved.Strictness -ne 80 -or
        -not $saved.AllowDiagonal -or $saved.ShowTrail -or $saved.ShowRecognizedDirections) {
        throw 'gestures.jsonの保存値がUIで確定した内容と一致しません。'
    }
    Write-Host '[成功] gestures.jsonへの保存・UIキャンセル後の値保持'
}
catch {
    $testFailed = $true
    throw
}
finally {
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
        try {
            if (Test-Path -LiteralPath $settingsDirectory) {
                Remove-Item -LiteralPath $settingsDirectory -Recurse -Force
            }
            if ($settingsDirectoryExisted) {
                New-Item -ItemType Directory -Path $settingsParent -Force | Out-Null
                Copy-Item -LiteralPath $backupDirectory -Destination $settingsParent -Recurse -Force
            }
            $settingsRestoreSucceeded = $true
            Write-Host '[復元] テスト開始前のMangaMeeyaNext設定フォルダーへ復元'
        }
        catch {
            Write-Warning "設定フォルダーの復元に失敗しました。バックアップを保持します: $backupDirectory"
            throw
        }
    }

    if ($settingsRestoreSucceeded -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    elseif ($testFailed -and (Test-Path -LiteralPath $tempRoot)) {
        Write-Host "失敗調査用データを保持しました: $tempRoot"
    }
}
