param()
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
[xml]$xaml = Get-Content -LiteralPath (Join-Path $root 'MainWindow.xaml') -Raw
$menuItems = $xaml.SelectNodes("//*[local-name()='MenuItem']")
if ($menuItems.Count -eq 0) { throw 'MainWindow.xaml に MenuItem がありません。' }
$menuIds = @{}
foreach ($item in $menuItems) {
    $header = $item.GetAttribute('Header')
    $id = $item.GetAttribute('AutomationProperties.AutomationId')
    if ([string]::IsNullOrWhiteSpace($id)) { throw "AutomationId が未設定の MenuItem: $header" }
    if ($menuIds.ContainsKey($id)) { throw "MenuItem AutomationId 重複: $id" }
    $menuIds[$id] = $true
}
$script = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MangaMeeyaNextUiSmokeTest.ps1') -Raw
$singleQuotedIds = [regex]::Matches($script, '\x27([A-Za-z][A-Za-z0-9]*MenuItem)\x27')
$doubleQuotedIds = [regex]::Matches($script, '"([A-Za-z][A-Za-z0-9]*MenuItem)"')
$references = @(
    $singleQuotedIds | ForEach-Object { $_.Groups[1].Value }
    $doubleQuotedIds | ForEach-Object { $_.Groups[1].Value }
) | Select-Object -Unique
if ($references.Count -eq 0) { throw 'AutomationId参照が見つかりません。' }
foreach ($id in $references) {
    if (-not $menuIds.ContainsKey($id)) { throw "XAMLに存在しないMenuItem AutomationIdを参照: $id" }
}
if ($script -match 'Find-MenuItemByName|Invoke-NestedMenuItem[^\r\n]*-(TopLevelName|ParentName|ChildName)') {
    throw '表示名を使ったメニュー検索が残っています。'
}
$menuRoots = $xaml.SelectNodes("//*[local-name()='Menu']")
$mainMenuIds = @($menuRoots | ForEach-Object { $_.GetAttribute('AutomationProperties.AutomationId') })
if ($mainMenuIds -notcontains 'MainMenu') { throw 'MainMenuに安定したAutomationIdが設定されていません。' }
$finderMatch = [regex]::Match($script, '(?s)function Find-MenuItemByAutomationId\s*\{(.*?)\n\}')
if (-not $finderMatch.Success) { throw 'AutomationId検索関数が見つかりません。' }
$finderBody = $finderMatch.Groups[1].Value
# コメント内の説明文を実コードの禁止API判定に含めない。
$finderBody = [regex]::Replace($finderBody, '(?m)^\s*#.*(?:\r?\n|$)', '')
if ($finderBody -match 'AndCondition|ControlTypeProperty') { throw 'AutomationId検索でControlType条件による事前絞り込み／複合条件検索を使用しています。' }
if ($finderBody -notmatch 'AutomationIdProperty' -or $finderBody -notmatch 'FindFirst') {
    throw 'AutomationId検索はAutomationId単独のFindFirstを使用する必要があります。'
}
if ($finderBody -notmatch 'Stopwatch' -or $finderBody -notmatch 'Start-Sleep') {
    throw 'AutomationId検索にはUIAツリー再構築を考慮した再試行が必要です。'
}
if ($script -match '@\(Get-ProcessWindows' -or
    $finderBody -notmatch 'Get-ProcessWindows' -or $finderBody -notmatch 'RootElement' -or
    $finderBody -notmatch 'freshWindows' -or $finderBody -notmatch 'freshWindow' -or
    $finderBody -notmatch 'freshMenuRoot' -or $script -notmatch '\$script:UiSmokeProcessId\s*=\s*\$process\.Id') {
    throw 'AutomationId検索の各試行でUIA RootElementからWindow/MainMenuを再取得する必要があります。'
}
if ($finderBody -notmatch 'ControlType\]::MenuItem') {
    throw 'AutomationId取得後にMenuItem型を検証する必要があります。'
}
if ($script -notmatch 'MenuBarVisible\s*=\s*\$true' -or
    $script -notmatch 'Copy-Item -LiteralPath \$settingsDirectory -Destination \$settingsBackupDirectory -Recurse' -or
    $script -notmatch 'Copy-Item -LiteralPath \$settingsBackupDirectory -Destination \$appDataRoot -Recurse' -or
    $script -notmatch 'Remove-Item -LiteralPath \$settingsDirectory -Recurse -Force' -or
    $script -notmatch 'if \(\$settingsRestoreSucceeded\)' -or
    $script -notmatch '復元に失敗しました。バックアップを手動で確認してください') {
    throw 'UIスモークテストはメニューバー表示を保証し、設定フォルダー全体を完全復元する必要があります。'
}
$nestedStart = $script.IndexOf('function Invoke-NestedMenuItem')
$nestedEnd = $script.IndexOf('function Read-FixedMoveCounts', $nestedStart)
if ($nestedStart -lt 0 -or $nestedEnd -le $nestedStart) { throw '階層メニュー操作関数が見つかりません。' }
$nestedBody = $script.Substring($nestedStart, $nestedEnd - $nestedStart)
if (-not $nestedBody.Contains('Expand-MenuItem -MainWindow $MainWindow -AutomationId $TopLevelAutomationId') -or
    -not $nestedBody.Contains('Expand-MenuItem -MainWindow $MainWindow -AutomationId $ParentAutomationId') -or
    -not $nestedBody.Contains('サブメニュー項目の準備') -or
    -not $nestedBody.Contains('candidate.Current.IsEnabled') -or
    -not $script.Contains('function Get-CurrentPageStatusText') -or
    -not $script.Contains('Get-ProcessWindows -ProcessId $ProcessId') -or
    -not $script.Contains("Current.Name -eq 'MangaMeeya Next'")) {
    throw '階層メニューは各階層の展開完了・子項目の操作可能状態を待ち、ページ状態は最新のUIA要素から取得する必要があります。'
}

$thumbnailXamlPath = Join-Path $root 'ThumbnailWindow.xaml'
[xml]$thumbnailXaml = Get-Content -LiteralPath $thumbnailXamlPath -Raw
$thumbnailIds = @(
    'ThumbnailWindow',
    'ThumbnailPageRangeText',
    'ThumbnailPreviousPageButton',
    'ThumbnailNextPageButton',
    'ThumbnailCloseButton'
)
$thumbnailRootId = $thumbnailXaml.DocumentElement.GetAttribute('AutomationProperties.AutomationId')
if ($thumbnailRootId -ne 'ThumbnailWindow') { throw 'ThumbnailWindowに安定したAutomationIdが設定されていません。' }
$thumbnailStaticIds = @(
    $thumbnailXaml.SelectNodes("//*[@AutomationProperties.AutomationId]") |
        ForEach-Object { $_.GetAttribute('AutomationProperties.AutomationId') } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne '{Binding AutomationId}' }
)
foreach ($id in $thumbnailIds) {
    if ($thumbnailStaticIds -notcontains $id) { throw "ThumbnailWindow.xamlにAutomationIdがありません: $id" }
}
if (($thumbnailStaticIds | Group-Object | Where-Object { $_.Count -gt 1 }).Count -gt 0) {
    throw 'ThumbnailWindow.xamlの固定AutomationIdが重複しています。'
}
$thumbnailCodePath = Join-Path $root 'ThumbnailWindow.xaml.cs'
$thumbnailCode = Get-Content -LiteralPath $thumbnailCodePath -Raw
if (-not $thumbnailCode.Contains('public string AutomationId => $"ThumbnailItem_{Index:D4}";') -or
    $thumbnailCode -notmatch 'public string AutomationStatusText' -or
    -not $thumbnailCode.Contains('OnPropertyChanged(nameof(AutomationStatusText))')) {
    throw 'サムネイル項目の読み込み状態は変更通知付きでUI Automationへ公開する必要があります。'
}
$thumbnailXamlText = Get-Content -LiteralPath $thumbnailXamlPath -Raw
if ($thumbnailXamlText -notmatch 'AutomationProperties\.AutomationId="\{Binding AutomationId\}"' -or
    $thumbnailXamlText -notmatch 'AutomationProperties\.Name="\{Binding Caption\}"' -or
    $thumbnailXamlText -notmatch 'AutomationProperties\.HelpText="\{Binding AutomationStatusText\}"') {
    throw 'サムネイル項目には安定ID・名前・読み込み状態をUI Automationへ公開する必要があります。'
}
if ($script -notmatch 'function Find-ThumbnailWindow' -or
    $script -notmatch 'function Wait-ThumbnailItemsLoaded' -or
    $script -notmatch 'function Invoke-ThumbnailSelectionSmokeTest' -or
    $script -notmatch 'Find-ThumbnailWindow -ProcessId \$ProcessId' -or
    $script -notmatch 'ThumbnailPageRangeText' -or
    $script -notmatch 'ThumbnailNextPageButton' -or
    $script -notmatch 'ThumbnailItem_0012') {
    throw 'UIスモークテストにサムネイル一覧のページ切替・13ページ目選択検証がありません。'
}

Write-Host "[成功] MenuItem $($menuItems.Count) 件のAutomationIdが設定され、重複がありません"

$pluginManagerXamlPath = Join-Path $root 'PluginManagerWindow.xaml'
[xml]$pluginManagerXaml = Get-Content -LiteralPath $pluginManagerXamlPath -Raw
$pluginManagerIds = @(
    $pluginManagerXaml.SelectNodes("//*[@AutomationProperties.AutomationId]") |
        ForEach-Object { $_.GetAttribute('AutomationProperties.AutomationId') }
)
foreach ($id in @(
    'PluginManagerWindow',
    'PluginGrid',
    'PluginPriorityMoveUpButton',
    'PluginPriorityMoveDownButton',
    'PluginManagerCloseButton'
)) {
    if ($pluginManagerIds -notcontains $id) {
        throw "PluginManagerWindow.xamlにAutomationIdがありません: $id"
    }
}
if (($pluginManagerIds | Group-Object | Where-Object { $_.Count -gt 1 }).Count -gt 0) {
    throw 'PluginManagerWindow.xamlのAutomationIdが重複しています。'
}
$pluginManagerCode = Get-Content -LiteralPath (Join-Path $root 'PluginManagerWindow.xaml.cs') -Raw
foreach ($required in @(
    'function Invoke-SinglePluginPrioritySmokeTest',
    'Invoke-SinglePluginPrioritySmokeTest -MainWindow',
    'PluginPriorityMoveUpButton',
    'PluginPriorityMoveDownButton',
    'Priority = 13',
    '単独プラグインでは優先順位ボタンを無効化する必要があります'
)) {
    if (-not $script.Contains($required)) {
        throw "単独プラグイン優先順位UIスモークに必要な要素がありません: $required"
    }
}
if (-not $pluginManagerCode.Contains('PluginGrid_SelectionChanged') -or
    -not $pluginManagerCode.Contains('UpdatePriorityButtons') -or
    -not $pluginManagerCode.Contains('_settings.Plugins.Count > 1')) {
    throw '単独プラグイン選択時に優先順位ボタンを無効化する処理がありません。'
}
Write-Host "[成功] PluginManagerWindowのAutomationId $($pluginManagerIds.Count) 件と単独優先順位UIスモークを確認"

$goToPageXamlPath = Join-Path $root 'GoToPageWindow.xaml'
[xml]$goToPageXaml = Get-Content -LiteralPath $goToPageXamlPath -Raw
$goToPageIds = @(
    $goToPageXaml.SelectNodes("//*[@AutomationProperties.AutomationId]") |
        ForEach-Object { $_.GetAttribute('AutomationProperties.AutomationId') }
)
foreach ($id in @(
    'GoToPageWindow',
    'PageRangeText',
    'PageNumberTextBox',
    'GoToPageCancelButton',
    'GoToPageConfirmButton'
)) {
    if ($goToPageIds -notcontains $id) {
        throw "GoToPageWindow.xamlにAutomationIdがありません: $id"
    }
}
if (($goToPageIds | Group-Object | Where-Object { $_.Count -gt 1 }).Count -gt 0) {
    throw 'GoToPageWindow.xamlのAutomationIdが重複しています。'
}
foreach ($required in @(
    'function Invoke-InvalidPageNumberAndCancel',
    'Invoke-InvalidPageNumberAndCancel -MainWindow',
    "AutomationId 'GoToPageWindow'",
    'GoToPageCancelButton',
    'GoToPageConfirmButton',
    'PageCount + 1',
    '入力エラー後もページ番号指定ダイアログが維持されること'
)) {
    if (-not $script.Contains($required)) {
        throw "ページ番号指定の入力検証UIスモークに必要な要素がありません: $required"
    }
}
Write-Host "[成功] GoToPageWindowのAutomationId $($goToPageIds.Count) 件と不正入力・キャンセルUIスモークを確認"

$imageLoadXamlPath = Join-Path $root 'ImageLoadSettingsWindow.xaml'
[xml]$imageLoadXaml = Get-Content -LiteralPath $imageLoadXamlPath -Raw
$imageLoadIds = @(
    $imageLoadXaml.SelectNodes("//*[@AutomationProperties.AutomationId]") |
        ForEach-Object { $_.GetAttribute('AutomationProperties.AutomationId') }
)
foreach ($id in @('SkipExtensionsTextBox', 'ImageLoadSettingsOkButton', 'ImageLoadSettingsCancelButton')) {
    if ($imageLoadIds -notcontains $id) { throw "ImageLoadSettingsWindow.xamlにAutomationIdがありません: $id" }
}
if ($script -notmatch 'function Invoke-ImageLoadSettingsSmokeTest' -or
    $script -notmatch 'Invoke-ImageLoadSettingsSmokeTest -MainWindow') {
    throw '画像読み込み設定UIの保存・復元スモークテストが登録されていません。'
}

Write-Host "[成功] ImageLoadSettingsWindowのAutomationIdと保存・復元テスト参照を確認"
Write-Host "[成功] UIスモークテストのAutomationId $($references.Count) 件がXAMLに存在します"

$toolbarXamlPath = Join-Path $root 'ToolbarCustomizationWindow.xaml'
[xml]$toolbarXaml = Get-Content -LiteralPath $toolbarXamlPath -Raw
$toolbarStaticIds = @(
    $toolbarXaml.SelectNodes("//*[@AutomationProperties.AutomationId]") |
        ForEach-Object { $_.GetAttribute('AutomationProperties.AutomationId') } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne '{Binding AutomationId}' }
)
foreach ($id in @(
    'ToolbarCustomizationWindow',
    'ToolbarDisplayModeComboBox',
    'ToolbarButtonListBox',
    'ToolbarMoveUpButton',
    'ToolbarMoveDownButton',
    'ToolbarCancelButton',
    'ToolbarOkButton'
)) {
    if ($toolbarStaticIds -notcontains $id) {
        throw "ToolbarCustomizationWindow.xamlにAutomationIdがありません: $id"
    }
}
if (($toolbarStaticIds | Group-Object | Where-Object { $_.Count -gt 1 }).Count -gt 0) {
    throw 'ToolbarCustomizationWindow.xamlの固定AutomationIdが重複しています。'
}
$toolbarXamlText = Get-Content -LiteralPath $toolbarXamlPath -Raw
if ($toolbarXamlText -notmatch 'AutomationProperties\.AutomationId="{Binding AutomationId}"' -or
    $toolbarXamlText -notmatch 'AutomationProperties\.Name="{Binding DisplayName}"') {
    throw 'ツールバーの各コマンドチェックボックスに動的AutomationIdと表示名が必要です。'
}
$toolbarCodePath = Join-Path $root 'ToolbarCustomizationWindow.xaml.cs'
$toolbarCode = Get-Content -LiteralPath $toolbarCodePath -Raw
if (-not $toolbarCode.Contains('public string AutomationId => $"ToolbarCommand_{CommandId}";')) {
    throw 'ツールバーコマンド項目のAutomationIdはCommandIdから安定生成する必要があります。'
}
Write-Host "[成功] ToolbarCustomizationWindowの固定AutomationId $($toolbarStaticIds.Count) 件とコマンド別動的AutomationIdを確認"

foreach ($required in @(
    'function Invoke-ToolbarCustomizationSmokeTest',
    'Invoke-ToolbarCustomizationSmokeTest -MainWindow',
    'ToolbarDisplayModeComboBox',
    'ToolbarOkButton',
    'ToolbarCancelButton',
    'settings.json'
)) {
    if (-not $script.Contains($required)) {
        throw "ツールバー設定の保存・キャンセルUIスモークに必要な要素がありません: $required"
    }
}
if (-not $script.Contains('ToolbarCommand_$CommandId') -or
    $script -notmatch "CommandId 'ShowThumbnails'") {
    throw 'ツールバーのShowThumbnails表示状態を動的AutomationIdで操作する必要があります。'
}
Write-Host '[成功] ツールバー設定の保存・キャンセルUIスモークが登録されています'



$keyConfigXamlPath = Join-Path $root 'KeyConfigWindow.xaml'
[xml]$keyConfigXaml = Get-Content -LiteralPath $keyConfigXamlPath -Raw
if ($keyConfigXaml.DocumentElement.GetAttribute('AutomationProperties.AutomationId') -ne 'KeyConfigWindow') {
    throw 'KeyConfigWindowに安定したAutomationIdが設定されていません。'
}
$keyConfigIds = @(
    'WheelUpCombo', 'WheelDownCombo', 'CtrlWheelUpCombo', 'CtrlWheelDownCombo',
    'LeftButtonCombo', 'RightButtonCombo', 'MiddleButtonCombo', 'XButton1Combo', 'XButton2Combo',
    'KeyConfigSaveButton', 'KeyConfigCancelButton'
)
$keyConfigStaticIds = @(
    $keyConfigXaml.SelectNodes("//*[@AutomationProperties.AutomationId]") |
        ForEach-Object { $_.GetAttribute('AutomationProperties.AutomationId') } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
)
foreach ($id in $keyConfigIds) {
    if ($keyConfigStaticIds -notcontains $id) {
        throw "KeyConfigWindow.xamlにAutomationIdがありません: $id"
    }
}
if (($keyConfigStaticIds | Group-Object | Where-Object { $_.Count -gt 1 }).Count -gt 0) {
    throw 'KeyConfigWindow.xamlのAutomationIdが重複しています。'
}
$keyConfigSmoke = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MangaMeeyaNextUiSmokeTest.ps1') -Raw
foreach ($required in @(
    'function Find-ProcessWindowByAutomationId',
    'function Invoke-KeyConfigSettingsSmokeTest',
    "AutomationId 'KeyConfigWindow'",
    'KeyConfigSaveButton',
    'KeyConfigCancelButton',
    'keyconfig.json',
    '$cancelValues',
    'キャンセル後に保存済み設定が変化しました',
    'SelectionContainer.Current.AutomationId -eq $AutomationId'
)) {
    if (-not $keyConfigSmoke.Contains($required)) {
        throw "キー・マウス設定の保存・キャンセルUIスモークに必要な要素がありません: $required"
    }
}
Write-Host "[成功] KeyConfigWindowのAutomationId $($keyConfigStaticIds.Count) 件と既存UIスモークの保存・キャンセル検証を確認"
