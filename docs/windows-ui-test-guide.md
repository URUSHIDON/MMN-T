# Windows UI自動スモークテスト

このスクリプトは、Hyper-V等の**ログイン済み・ロックされていないWindowsデスクトップ**上で、WPFアプリをUI Automation経由で操作するための補助ツールです。GitHub Actionsでは実行せず、Windows実機/VMで手動起動します。

## 対象範囲

`tools/windows-ui-tests/Invoke-MangaMeeyaNextUiSmokeTest.ps1` は次を自動実行します。

1. 2x3ピクセルのBMP画像を指定枚数生成し、ZIP書庫を一時作成する。
2. MangaMeeya Nextを起動し、ファイル選択ダイアログから書庫を開く。
3. 見開き表示へ切り替える。
4. ページシークスライダーへ複数の離れた位置を連続指定する。
5. 最終ページ位置が更新され、ページ移動エラーダイアログが出ていないことを確認する。
6. アプリの終了要求を送り、20秒以内に終了することを確認する。

これはB-28の一部操作を繰り返す**スモークテスト**です。内部のキャンセル状態、共有待機者、ストリーム解放を直接検証するものではありません。B-28の正式なWindows実機確認は、チェックリストに従った操作と結果確認を別途行ってください。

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

WPFのメニュー項目は、`AutomationProperties.AutomationId` をXAMLに指定していてもWindows PowerShell 5.1のUI Automationツリー上でAutomationIdが空になる場合があります。このスクリプトではメニュー項目を `ControlType.MenuItem` と表示名の組み合わせで取得します。メニューを展開してから子項目を検索するため、表示名はアプリの日本語UIに合わせています。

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
