# ローカルPull・Releaseビルド手順

MangaMeeya NextをWindows上で更新・ビルド・起動するときの標準手順です。
このリポジトリにはソリューションファイルではなく、ルートの `MangaMeeyaNext.csproj` を使います。

## 1. 作業開始前の確認

PowerShellでリポジトリのフォルダーへ移動します。

```powershell
git status --short
```

変更が表示された場合は、必要な変更をコミットするか、安全な退避方法を確認してから進めます。内容を確認せずに `reset` や `clean` で消さないでください。

## 2. 最新mainを取得

```powershell
git switch main
git pull --ff-only origin main
git status --short
```

最後の `git status --short` が空であることを確認します。Pullで競合・エラーが出た場合は、無理に続行せず原因を確認します。

## 3. Releaseビルド

.NET 10 SDKが必要です。初回や依存関係更新後はRestoreを行い、その後Release構成でビルドします。

```powershell
dotnet --version
dotnet restore MangaMeeyaNext.csproj
dotnet build MangaMeeyaNext.csproj --configuration Release --no-restore
```

ビルド成功時のアプリ出力先：

```text
bin\Release\net10.0-windows\MangaMeeyaNext.exe
```

プロジェクトのビルド後処理でSusieBridgeのx86/x64実行ファイルも同じ出力先へ生成されます。

- `bin\Release\net10.0-windows\SusieBridge\x86\SusieBridge.exe`
- `bin\Release\net10.0-windows\SusieBridge\x64\SusieBridge.exe`

## 4. 起動

```powershell
& ".\bin\Release\net10.0-windows\MangaMeeyaNext.exe"
```

このプロジェクトの通常のReleaseビルドは、インストーラー作成や完全な自己完結型配布Publishではなく、ローカル実行用のビルドです。WPFアプリの実行には対応する .NET 10 Desktop Runtime が必要です。

## 5. 自動テスト（必要なとき）

アプリのビルドと自動テストは別です。通常の自動テストをローカルで実行する場合：

```powershell
dotnet run --project MangaMeeyaNext.Tests/MangaMeeyaNext.Tests.csproj --configuration Release
```

SusieBridgeのネイティブ結合テストには、CIと同様にx86/x64 Bridge・テスト用ネイティブDLLのビルドと環境変数設定が別途必要です。単に上記のテストコマンドを実行しただけで、CIのSusie結合テスト一式まで実施したとは扱いません。

## 6. メモリ切替診断を行う場合のみ

通常起動では設定不要です。Issue #75の書庫切替メモリ診断を行う場合だけ、起動前に環境変数を設定します。

```powershell
$env:MMN_MEMORY_TRACE = "1"
& ".\bin\Release\net10.0-windows\MangaMeeyaNext.exe"
```

診断ログは通常、`%TEMP%\MangaMeeyaNext-memory-{PID}.tsv` に出力されます。診断終了後はPowerShellで次を実行して環境変数を解除できます。

```powershell
Remove-Item Env:MMN_MEMORY_TRACE -ErrorAction SilentlyContinue
```

## 7. 迷ったときの最短手順

PRのMergeがすべて完了し、Windowsでまとめて確認するタイミングなら、基本的には次の順番です。

1. `git status --short` で作業ツリーを確認
2. `git switch main`
3. `git pull --ff-only origin main`
4. `dotnet restore MangaMeeyaNext.csproj`
5. `dotnet build MangaMeeyaNext.csproj --configuration Release --no-restore`
6. 生成された `MangaMeeyaNext.exe` を起動
7. その回に指定された手動テストチェックリストを実施

CI成功は自動検証の成功であり、Windows実機確認の代わりにはなりません。実機テスト結果は `docs/manual-test-checklist.md` の該当項目へ反映します。
