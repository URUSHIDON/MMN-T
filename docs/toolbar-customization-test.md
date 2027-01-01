# ツールバー設定画面の統合テスト

## WPF統合テスト

`MangaMeeyaNext.IntegrationTests` はSTA Dispatcher上で実際の `ToolbarCustomizationWindow` を表示し、表示形式を「文字のみ」に変更し、`ShowThumbnails` のチェックをONにしてOK操作を実行する。結果として `DialogResult=true`、返却された `ToolbarSettings` の変更値、入力元設定が編集前のまま維持され、表示形式・表示状態の変更だけではボタン順が変わらないことを検証する。

このテストは設定ダイアログの編集・確定・入力オブジェクト非破壊を対象とする。MainWindowによるAppSettingsへの反映、settings.json保存、再起動後の復元、UI Automationによる実画面操作は別のWindows UIスモークテストで確認する。
