$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$xamlPath = Join-Path $root 'GestureConfigWindow.xaml'
$codePath = Join-Path $root 'GestureConfigWindow.xaml.cs'

[xml]$xaml = Get-Content -LiteralPath $xamlPath -Raw
$ids = @(
    $xaml.SelectNodes("//*[@AutomationProperties.AutomationId]") |
        ForEach-Object { $_.GetAttribute('AutomationProperties.AutomationId') } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
)
foreach ($id in @(
    'GestureConfigWindow',
    'GestureEnabledCheckBox',
    'GestureTriggerButtonCombo',
    'GestureSensitivitySlider',
    'GestureStrictnessSlider',
    'GestureAllowDiagonalCheckBox',
    'GestureShowTrailCheckBox',
    'GestureShowDirectionsCheckBox',
    'GestureBindingsPanel',
    'GestureCancelButton',
    'GestureSaveButton'
)) {
    if ($ids -notcontains $id) {
        throw "GestureConfigWindow.xamlにAutomationIdがありません: $id"
    }
}
if (($ids | Group-Object | Where-Object { $_.Count -gt 1 }).Count -gt 0) {
    throw 'GestureConfigWindow.xamlの固定AutomationIdが重複しています。'
}

$code = Get-Content -LiteralPath $codePath -Raw
foreach ($required in @(
    'AutomationProperties.SetAutomationId(row, $"GestureBinding_{command.CommandId}_Row");',
    'AutomationProperties.SetAutomationId(field, $"GestureBinding_{command.CommandId}_TextBox");',
    'AutomationProperties.SetAutomationId(registerButton, $"GestureBinding_{command.CommandId}_RegisterButton");',
    'AutomationProperties.SetAutomationId(clearButton, $"GestureBinding_{command.CommandId}_ClearButton");',
    'AutomationProperties.SetName(field, command.DisplayName);'
)) {
    if (-not $code.Contains($required)) {
        throw "ジェスチャー割り当ての動的AutomationId/Nameがありません: $required"
    }
}
Write-Host "[成功] GestureConfigWindowの固定AutomationId $($ids.Count) 件とコマンド別動的AutomationIdを確認"
