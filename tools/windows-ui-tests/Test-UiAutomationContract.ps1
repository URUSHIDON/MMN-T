param()
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
[xml]$xaml = Get-Content -LiteralPath (Join-Path $root 'MainWindow.xaml') -Raw
$menuItems = $xaml.SelectNodes("//*[local-name()='MenuItem']")
if ($menuItems.Count -eq 0) { throw 'MainWindow.xaml に MenuItem がありません。' }
$menuIds = @{}
$allIds = @{}
foreach ($element in $xaml.SelectNodes("//*")) {
    $id = $element.GetAttribute('AutomationProperties.AutomationId')
    if (-not [string]::IsNullOrWhiteSpace($id)) { $allIds[$id] = $true }
}
foreach ($item in $menuItems) {
    $header = $item.GetAttribute('Header')
    $id = $item.GetAttribute('AutomationProperties.AutomationId')
    if ([string]::IsNullOrWhiteSpace($id)) { throw "AutomationId が未設定の MenuItem: $header" }
    if ($menuIds.ContainsKey($id)) { throw "MenuItem AutomationId 重複: $id" }
    $menuIds[$id] = $true
}
$script = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Invoke-MangaMeeyaNextUiSmokeTest.ps1') -Raw
$matches = [regex]::Matches($script, "-(?:AutomationId|TopLevelAutomationId|ParentAutomationId|ChildAutomationId)\s+['\"]([^'\"]+)['\"]")
$references = @($matches | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
if ($references.Count -eq 0) { throw 'AutomationId参照が見つかりません。' }
foreach ($id in $references) {
    if (-not $allIds.ContainsKey($id)) { throw "XAMLに存在しないAutomationIdを参照: $id" }
}
if ($script -match 'Find-MenuItemByName|Invoke-NestedMenuItem[^\r\n]*-(TopLevelName|ParentName|ChildName)') {
    throw '表示名を使ったメニュー検索が残っています。'
}
Write-Host "[成功] MenuItem $($menuItems.Count) 件のAutomationIdが設定され、重複がありません"
Write-Host "[成功] UIスモークテストのAutomationId $($references.Count) 件がXAMLに存在します"
