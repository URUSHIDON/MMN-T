# キー・マウス操作設定画面のUI Automation

`KeyConfigWindow` には安定したAutomationIdを付与し、総合UIスモークから表示名に依存せず識別する。ホイール上下・Ctrl+ホイール上下・マウス5ボタンの9項目には固定AutomationIdがある。キーボード割り当て欄はコマンド数に応じて動的生成されるため、このスモークでは9個の選択欄を対象とする。

## Windows UI Automationスモーク

Release版をビルドした後、アプリを終了した状態で総合UIスモークを実行する。

```powershell
.\tools\windows-ui-tests\Invoke-MangaMeeyaNextUiSmokeTest.ps1
```

総合UIスモークはテスト前の `%APPDATA%\MangaMeeyaNext` 設定フォルダー全体を退避・復元する。キー・マウス設定では9項目を変更して保存し、`keyconfig.json` と再表示時の選択状態を照合する。さらに別の値へ変更してキャンセルし、再表示後も保存済みの9項目とJSONが維持されることを確認する。

キーボード割り当て欄への実キー入力、重複キーの警告ダイアログ、実際のマウス操作によるコマンド実行はこのスモークの対象外。これらは既存の単体テスト・UI契約テストと、必要に応じたWindows実機確認で扱う。UIスモークは設定保存・キャンセル・JSON復元経路の自動検証であり、物理PCでの実機確認済みを意味しない。
