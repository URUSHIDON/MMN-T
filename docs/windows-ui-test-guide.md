# Windows UI自動スモークテスト

このスクリプトは、Hyper-V等の**ログイン済み・ロックされていないWindowsデスクトップ**上で、WPFアプリをUI Automation経由で操作するための補助ツールです。GitHub Actionsでは実行せず、Windows実機/VMで手動起動します。

## 対象範囲

`tools/windows-ui-tests/Invoke-MangaMeeyaNextUiSmokeTest.ps1` は、テスト専用の設定フォルダーと一時ZIP書庫を用意してアプリを起動し、実際のWPF UI Automationで次の操作・状態を確認します。

- 見開き表示、表紙単独OFF、先頭/次/前/最終ページへの移動。
- ページ番号指定（正常値・文字列・0・上限超過）と、入力エラー後のダイアログ維持・キャンセル。
- 最終ページ移動中の表示モード切替、書庫切替、先頭ページ要求などの競合ケース。
- 高速シークと固定移動・小/中/大。
- サムネイル一覧のページ切替・項目選択。
- キー設定、ページ移動/先読み/キャッシュ設定、画像読み込み設定の保存・復元。
- ツールバーの表示形式・コマンド構成の変更と復元。
- Susieプラグイン管理で、無効状態の空ダミーSPIを使った単独プラグインの優先順位13→0正規化、および上下ボタンの無効状態。
- FitWindow/FitWidth/FitHeight/OriginalSizeの倍率表示、実ウィンドウリサイズ後の再計算、指定倍率の維持。
- アプリの正常終了と、テスト前の設定フォルダー全体の復元。

このスクリプトは複数機能をまとめて確認するUI E2Eスモークテストです。ページ移動調停の内部状態、共有待機者、書庫ストリーム解放、倍率計算の全数値条件などは、別の単体/統合テストで検証します。テスト書庫や小さなBMP画像は、実画像の画質・クロップ・複数DPI環境の目視確認を代替しません。正式なWindows実機確認はチェックリストの各項目に従って別途記録してください。

### CIと実行環境の区別

- GitHub ActionsのWindows Buildワークフローは、PowerShell構文・XAML AutomationId・スクリプト参照の**静的契約テスト**を実行します。
- GitHub Actionsの非対話runnerでは、ログイン済みデスクトップを必要とする `Invoke-MangaMeeyaNextUiSmokeTest.ps1` と `Invoke-MangaMeeyaNextErrorUiTests.ps1` は実行しません。
- 実際のWPF UI操作は、ログイン済み・ロックされていないWindows VM/実機でスクリプトを手動起動して確認します。VMでの自動UIテスト成功と、ユーザーの物理Windows PCでの実機確認は別の状態です。

## 前提条件

- Windows 11の対話型デスクトップへサインイン済みであること。VMConnect画面を開き、ロック画面やOOBE画面ではない状態で実行します。
- .NET 10 Desktop Runtimeがインストールされていること。
- Releaseビルド一式が配置されていること。`MangaMeeyaNext.exe` だけでなく、同じ出力フォルダー内の `SusieBridge` ディレクトリも必要です。
- Windows PowerShell 5.1を使用します。PowerShell 7ではなく、Windows標準の `powershell.exe` を使用してください。
- テスト中はVMの画面をロックせず、他のアプリへフォーカスを移さないでください。

## 実行方法

リポジトリのルートで実行する場合：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\windows-ui-tests\Invoke-MangaMeeyaNextUiSmokeTest.ps1
```

アプリを別の場所へ配置した場合：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\windows-ui-tests\Invoke-MangaMeeyaNextUiSmokeTest.ps1 -AppPath "C:\MMN-Test\MangaMeeyaNext.exe"
```

ページ数を増やす場合：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\windows-ui-tests\Invoke-MangaMeeyaNextUiSmokeTest.ps1 -PageCount 3000
```

`-KeepArtifacts` を付けると、テスト用ZIPを調査用に残します。通常は成功時に一時フォルダーを自動削除します。失敗時は調査できるよう一時フォルダーを残します。

## VMへ配置する場合

ホストでReleaseビルドした後、次をVMへコピーします。

- `bin\Release\net10.0-windows` フォルダー全体（SusieBridgeサブフォルダーを含む）
- `tools\windows-ui-tests` フォルダー

フォルダー構成を維持するか、実行時に `-AppPath` でVM内のEXEの場所を指定してください。VMにVisual Studioや.NET SDKをインストールする必要はありません。

## UI Automationのメニュー項目

メニュー項目はXAMLに設定した安定した `AutomationProperties.AutomationId` で検索します。WPFの階層メニューは展開直後にPopup HWND/UIAツリーが非同期で構築されるため、各階層の展開完了を確認してから子項目を検索します。検索時はRootElementから同一プロセスのWindow/MainMenuを取り直し、古いAutomationElement参照を再利用しません。取得後にMenuItem型を確認します。

スクリプトはWindows PowerShell 5.1で日本語を正しく解析できるよう、UTF-8 BOM付きで保存してください。GitHubからファイルを直接取得した場合は、BOMなしUTF-8をANSIとして誤読する環境があるため、次の方法で保存し直せます。

```powershell
$path = ".\\tools\\windows-ui-tests\\Invoke-MangaMeeyaNextUiSmokeTest.ps1"
$content = Get-Content -LiteralPath $path -Raw -Encoding UTF8
Set-Content -LiteralPath $path -Value $content -Encoding UTF8
```

## ファイル選択ダイアログの検出

Windows標準のファイル選択ダイアログは、アプリと同じプロセスIDを持つ `#32770` ウィンドウとしてUI AutomationのRootElement配下に現れますが、RootElement直下の子ウィンドウ一覧には含まれない場合があります。スモークテストではRootElement配下を検索し、プロセスID・ウィンドウ種別・タイトル（「画像ファイル・書庫を開く」）を組み合わせて検出します。

## 判定と制約

- `[成功]` がすべて表示され、プロセスが正常終了すればスモークテスト成功です。
- タイムアウト、UI要素未検出、エラーダイアログ検出、アプリ終了失敗はテスト失敗です。
- 失敗時はテスト用ZIPを一時フォルダーに残します。必要に応じて `-KeepArtifacts` で成功時も残せます。
- このスクリプトの成功はCI成功やB-28全項目のWindows実機確認を意味しません。結果は手動テストチェックリストへ別途記録します。
- UI Automationは対話型デスクトップが必要です。画面ロック、サインアウト、非対話セッションでは動作しません。


## 書庫エラー画面の自動テスト（K-08 / K-09）

Windows VMのログイン済み・ロックされていないデスクトップで実行します。

powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\windows-ui-tests\Invoke-MangaMeeyaNextErrorUiTests.ps1 -AppPath "C:\MMN-Test\MangaMeeyaNext.exe"

- K-08：不正ZIPを生成し、概要・改行・詳細展開・コピーを検証します。
- K-09：専用ZIPに現在のユーザーの読み取り拒否ACLを設定し、概要のパス秘匿と詳細/コピーの例外情報を検証します。ACLはfinallyで解除します。
- GitHub Actionsの非対話runnerでは実行せず、Windows VMで自動実行します。VM成功と物理PC実機確認は区別します。
