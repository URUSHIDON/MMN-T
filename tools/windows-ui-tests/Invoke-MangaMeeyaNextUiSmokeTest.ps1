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

function Normalize-MenuName {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    $normalized = $Value.Trim()
    # "表示(&V)" / "表示(V)" のような末尾アクセラレーター表記を除去。
    $normalized = $normalized -replace '\s*\(&?[A-Za-z0-9]\)\s*    param(
        [System.Windows.Automation.AutomationElement]$Parent,
        [string]$Name
    )
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::MenuItem)
    $items = $Parent.FindAll([System.Windows.Automation.TreeScope]::Descendants, $typeCondition)
    for ($i = 0; $i -lt $items.Count; $i++) {
        $item = $items.Item($i)
        $actualName = [string]$item.Current.Name
        # WPFのAccessText/アクセラレーター表記は環境やUIAプロバイダーにより
        # "_" / "&" や末尾の "(&V)" / "(V)" がNameへ残る場合がある。
        $normalizedActualName = Normalize-MenuName -Value $actualName
        $normalizedExpectedName = Normalize-MenuName -Value $Name
        if ([string]::Equals($normalizedActualName, $normalizedExpectedName,
                [System.StringComparison]::OrdinalIgnoreCase)) {
            return $item
        }
    }
    return $null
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
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$Name)
    $item = Find-MenuItemByName -Parent $MainWindow -Name $Name
    if ($null -eq $item) {
        $availableNames = @()
        $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::MenuItem)
        $items = $MainWindow.FindAll([System.Windows.Automation.TreeScope]::Descendants, $typeCondition)
        for ($i = 0; $i -lt $items.Count; $i++) {
            $candidateName = [string]$items.Item($i).Current.Name
            if (-not [string]::IsNullOrWhiteSpace($candidateName)) { $availableNames += $candidateName }
        }
        $menuDump = ($availableNames | Select-Object -Unique) -join ' / '
        throw "メニュー項目が見つかりません: $Name`nUI Automationで検出したメニュー: $menuDump"
    }
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($pattern.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $pattern.Expand()
    }
}

function Invoke-MenuItem {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$Name)
    $item = Find-MenuItemByName -Parent $MainWindow -Name $Name
    if ($null -eq $item) { throw "メニュー項目が見つかりません: $Name" }
    $item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Invoke-NestedMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$TopLevelName,
        [string]$ParentName,
        [string]$ChildName
    )
    $topLevel = Find-MenuItemByName -Parent $MainWindow -Name $TopLevelName
    if ($null -eq $topLevel) { throw "メニュー項目が見つかりません: $TopLevelName" }
    $topPattern = $topLevel.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($topPattern.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) { $topPattern.Expand() }

    $parent = Find-MenuItemByName -Parent $topLevel -Name $ParentName
    if ($null -eq $parent) { throw "サブメニュー項目が見つかりません: $ParentName" }
    $parentPattern = $parent.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($parentPattern.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) { $parentPattern.Expand() }

    $child = Find-MenuItemByName -Parent $parent -Name $ChildName
    if ($null -eq $child) { throw "サブメニュー操作が見つかりません: $ParentName / $ChildName" }
    $child.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Read-FixedMoveCounts {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId
    )
    Expand-MenuItem -MainWindow $MainWindow -Name "ツール"
    Invoke-MenuItem -MainWindow $MainWindow -Name "ページ移動・先読み・キャッシュ設定..."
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
    Expand-MenuItem -MainWindow $MainWindow -Name "ツール"
    Invoke-MenuItem -MainWindow $MainWindow -Name "ページ移動・先読み・キャッシュ設定..."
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

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$Name)
    $item = Find-MenuItemByName -Parent $MainWindow -Name $Name
    if ($null -eq $item) { throw "メニュー項目が見つかりません: $Name" }
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }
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
    Expand-MenuItem -MainWindow $MainWindow -Name 'ファイル'
    Invoke-MenuItem -MainWindow $MainWindow -Name 'ファイルを開く...'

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

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$process = $null
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    Write-Host "[成功] $PageCount ページのテスト書庫を生成"

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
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

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -Name '表示'
    Expand-MenuItem -MainWindow $mainWindow -Name 'ページ表示'
    Ensure-MenuItemChecked -MainWindow $mainWindow -Name '見開き'
    Start-Sleep -Milliseconds 300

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
        $name = $pageStatus.Current.Name
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }

    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforePage = Get-PageStartNumber -StatusText $pageStatus.Current.Name
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelName "移動" -ParentName $level.Name -ChildName "進む"
        $expectedForwardPage = $beforePage + $pageDelta
        $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
            $name = $pageStatus.Current.Name
            $match = [regex]::Match($name, "^ページ:\s*(\d+)")
            if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
            return $null
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelName "移動" -ParentName $level.Name -ChildName "戻る"
        $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
            $name = $pageStatus.Current.Name
            $match = [regex]::Match($name, "^ページ:\s*(\d+)")
            if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
            return $null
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

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
, ''
    return ($normalized -replace '[_&]', '').Trim()
}

function Find-MenuItemByName {
    param(
        [System.Windows.Automation.AutomationElement]$Parent,
        [string]$Name
    )
    $typeCondition = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::MenuItem)
    $items = $Parent.FindAll([System.Windows.Automation.TreeScope]::Descendants, $typeCondition)
    for ($i = 0; $i -lt $items.Count; $i++) {
        $item = $items.Item($i)
        $actualName = [string]$item.Current.Name
        # WPFのAccessText/アクセラレーター表記は環境やUIAプロバイダーにより
        # Nameへ "_" が残る場合があるため、表示名を正規化して照合する。
        $normalizedActualName = ($actualName -replace '[_&]', '').Trim()
        $normalizedExpectedName = ($Name -replace '[_&]', '').Trim()
        if ([string]::Equals($normalizedActualName, $normalizedExpectedName,
                [System.StringComparison]::OrdinalIgnoreCase)) {
            return $item
        }
    }
    return $null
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
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$Name)
    $item = Find-MenuItemByName -Parent $MainWindow -Name $Name
    if ($null -eq $item) { throw "メニュー項目が見つかりません: $Name" }
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($pattern.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $pattern.Expand()
    }
}

function Invoke-MenuItem {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$Name)
    $item = Find-MenuItemByName -Parent $MainWindow -Name $Name
    if ($null -eq $item) { throw "メニュー項目が見つかりません: $Name" }
    $item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Invoke-NestedMenuItem {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [string]$TopLevelName,
        [string]$ParentName,
        [string]$ChildName
    )
    $topLevel = Find-MenuItemByName -Parent $MainWindow -Name $TopLevelName
    if ($null -eq $topLevel) { throw "メニュー項目が見つかりません: $TopLevelName" }
    $topPattern = $topLevel.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($topPattern.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) { $topPattern.Expand() }

    $parent = Find-MenuItemByName -Parent $topLevel -Name $ParentName
    if ($null -eq $parent) { throw "サブメニュー項目が見つかりません: $ParentName" }
    $parentPattern = $parent.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($parentPattern.Current.ExpandCollapseState -ne [System.Windows.Automation.ExpandCollapseState]::Expanded) { $parentPattern.Expand() }

    $child = Find-MenuItemByName -Parent $parent -Name $ChildName
    if ($null -eq $child) { throw "サブメニュー操作が見つかりません: $ParentName / $ChildName" }
    $child.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Read-FixedMoveCounts {
    param(
        [System.Windows.Automation.AutomationElement]$MainWindow,
        [int]$ProcessId
    )
    Expand-MenuItem -MainWindow $MainWindow -Name "ツール"
    Invoke-MenuItem -MainWindow $MainWindow -Name "ページ移動・先読み・キャッシュ設定..."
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
    Expand-MenuItem -MainWindow $MainWindow -Name "ツール"
    Invoke-MenuItem -MainWindow $MainWindow -Name "ページ移動・先読み・キャッシュ設定..."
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

function Get-PageStartNumber {
    param([string]$StatusText)
    $match = [regex]::Match($StatusText, "^ページ:\s*(\d+)")
    if (-not $match.Success) { throw "ページ状態表示を解析できません: $StatusText" }
    return [int]$match.Groups[1].Value
}

function Ensure-MenuItemChecked {
    param([System.Windows.Automation.AutomationElement]$MainWindow, [string]$Name)
    $item = Find-MenuItemByName -Parent $MainWindow -Name $Name
    if ($null -eq $item) { throw "メニュー項目が見つかりません: $Name" }
    $pattern = $item.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) {
        $pattern.Toggle()
    }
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
    Expand-MenuItem -MainWindow $MainWindow -Name 'ファイル'
    Invoke-MenuItem -MainWindow $MainWindow -Name 'ファイルを開く...'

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

if (-not (Test-Path -LiteralPath $AppPath -PathType Leaf)) {
    throw 'MangaMeeyaNext.exe が見つかりません。-AppPath でRelease版の実行ファイルを指定してください。'
}

$resolvedAppPath = (Resolve-Path -LiteralPath $AppPath).Path
$workDirectory = Join-Path $env:TEMP ('MangaMeeyaNext-UiSmoke-' + [guid]::NewGuid().ToString('N'))
$archivePath = Join-Path $workDirectory 'ui-smoke.zip'
$process = $null
$testFailed = $false
$originalFixedMoveCounts = $null
$fixedMoveCountsChanged = $false

try {
    New-Item -ItemType Directory -Path $workDirectory -Force | Out-Null
    New-TestArchive -Path $archivePath -Count $PageCount
    Write-Host "[成功] $PageCount ページのテスト書庫を生成"

    $process = Start-Process -FilePath $resolvedAppPath -WorkingDirectory (Split-Path -Parent $resolvedAppPath) -PassThru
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

    $originalFixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    $fixedMoveCountsChanged = $true
    Set-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id -Small 2 -Medium 4 -Large 6
    $fixedMoveCounts = Read-FixedMoveCounts -MainWindow $mainWindow -ProcessId $process.Id
    if ($fixedMoveCounts.Small -ne 2 -or $fixedMoveCounts.Medium -ne 4 -or $fixedMoveCounts.Large -ne 6) {
        throw "固定移動設定の保存・再読込結果が一致しません。"
    }
    Write-Host "[成功] 固定移動設定の保存・再読込: 小=2 / 中=4 / 大=6"

    Expand-MenuItem -MainWindow $mainWindow -Name '表示'
    Expand-MenuItem -MainWindow $mainWindow -Name 'ページ表示'
    Ensure-MenuItemChecked -MainWindow $mainWindow -Name '見開き'
    Start-Sleep -Milliseconds 300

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
        $name = $pageStatus.Current.Name
        if ($name -match '^ページ:\s*(\d+)' -and
            [int]$matches[1] -gt [int]($PageCount * 0.5) -and
            $name -match ('/ ' + $PageCount + '$')) {
            return $name
        }
        return $null
    }

    $fixedMoveLevels = @(
        [pscustomobject]@{ Name = "固定移動・小"; Pages = $fixedMoveCounts.Small },
        [pscustomobject]@{ Name = "固定移動・中"; Pages = $fixedMoveCounts.Medium },
        [pscustomobject]@{ Name = "固定移動・大"; Pages = $fixedMoveCounts.Large }
    )
    foreach ($level in $fixedMoveLevels) {
        $beforePage = Get-PageStartNumber -StatusText $pageStatus.Current.Name
        $pageDelta = [int]$level.Pages * 2
        if ($beforePage + $pageDelta -gt $PageCount) {
            Write-Warning "$($level.Name) は設定枚数が大きく、テスト書庫の末尾を越えるため移動確認をスキップ"
            continue
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelName "移動" -ParentName $level.Name -ChildName "進む"
        $expectedForwardPage = $beforePage + $pageDelta
        $forwardStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の進む動作" -Condition {
            $name = $pageStatus.Current.Name
            $match = [regex]::Match($name, "^ページ:\s*(\d+)")
            if ($match.Success -and [int]$match.Groups[1].Value -eq $expectedForwardPage) { return $name }
            return $null
        }

        Invoke-NestedMenuItem -MainWindow $mainWindow -TopLevelName "移動" -ParentName $level.Name -ChildName "戻る"
        $returnedStatus = Wait-For -TimeoutSeconds 30 -Description "$($level.Name) の戻る動作" -Condition {
            $name = $pageStatus.Current.Name
            $match = [regex]::Match($name, "^ページ:\s*(\d+)")
            if ($match.Success -and [int]$match.Groups[1].Value -eq $beforePage) { return $name }
            return $null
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

    if (-not $KeepArtifacts -and -not $testFailed -and (Test-Path -LiteralPath $workDirectory)) {
        Remove-Item -LiteralPath $workDirectory -Recurse -Force
    }
    elseif (Test-Path -LiteralPath $workDirectory) {
        Write-Host 'テスト用書庫を調査用に残しました。'
    }
}
