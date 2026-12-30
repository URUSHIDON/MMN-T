# MangaMeeya v7.4b サムネイル設定とNext実装の照合

- 対象: ユーザー提供 `MangaMeeya v7.4b.zip` 内の標準 `MangaMeeya.ini`
- Next側の基準: 2026-12-30時点のmain
- 目的: 原版のサムネイル設定プリセットと、Nextのサムネイル一覧の実装範囲・検証範囲を区別する。
- 注意: INIキー名や値から設定の意味・UI上の挙動を推測で確定しない。

## 1. 原版標準INIの5プリセット

原版には `ThumbNail1`～`ThumbNail5` の5セクションがある。以下は標準INIの値をそのまま整理したもの。各キーの意味や列数0の特別動作、Filter/Load/Origin/Save/Nameの列挙値は、原版実機・説明資料で確認できていないため未確定。

| キー | ThumbNail1 | ThumbNail2 | ThumbNail3 | ThumbNail4 | ThumbNail5 |
|---|---:|---:|---:|---:|---:|
| Filter | 0 | 0 | 0 | 0 | 0 |
| Load | 1 | 0 | 1 | 0 | 0 |
| Origin | 0 | 0 | 0 | 0 | 0 |
| Column | 8 | 16 | 0 | 0 | 20 |
| Width | 48 | 64 | 64 | 128 | 42 |
| Height | 48 | 96 | 64 | 128 | 250 |
| RowSpace | 0 | 0 | 0 | 0 | 35 |
| ColumnSpace | 0 | 0 | 0 | 0 | 0 |
| Save | 0 | 0 | 0 | 0 | 0 |
| Name | 0 | 0 | 1 | 2 | 0 |
| SaveFolder | 空 | 空 | 空 | 空 | 空 |

この表は原文値のインベントリであり、「Load=1なら自動読込」などの意味付けは行わない。特にColumn=0のプリセット3/4が自動列数を意味するかは未確認。

## 2. Nextの現行実装

### 表示・ページ構成

- `ThumbnailWindow` は独立ウィンドウとして表示される。
- 1ページあたり12件、4列×3行で固定。
- 前/次の一覧ボタンで12件単位に切り替える。
- 各画像の表示枠は190×150ピクセル。画像自体は `ThumbnailImageProcessor` により最大180×140ピクセルへ縦横比を維持して縮小し、元画像より拡大しない。
- 表示中の一覧12件だけを読み込み、同時読み込み数は `SemaphoreSlim(2)` で2件に制限する。
- 個別画像の読み込み失敗はその枠に「読み込み失敗」と表示し、他の画像の読み込みを継続する。

### アプリへの統合経路

- `MainWindow.ShowThumbnailsAsync` が現在の画像一覧・表示名・現在位置を `ThumbnailWindow` に渡す。
- 画像取得は既存の `GetImageAsync` を使用するため、通常画像・書庫画像・Susie経由画像の既存読み込み経路を利用する。
- 一覧で画像を選択すると、選択インデックスを既存の表示単位正規化処理へ渡し、単ページ/見開きルールに従って表示位置を決める。
- 選択後の正規化中に別のページ操作・ソース切替・終了が発生した場合は、要求世代とキャンセル状態を確認し、古い選択結果を適用しない。

### 未実装・原版との差

- 原版の5プリセットをNextへ取り込む機能はない。
- Nextは4列×3行・固定表示枠であり、原版INIのColumn/Width/Height/RowSpace/ColumnSpace等を設定UIから再現できない。
- 表紙サムネイル、プレイリスト/お気に入り/履歴の表紙一覧、原版の保存/表示プリセットは未実装。
- 原版のFilter/Load/Origin/Save/Name等の意味が未確定のため、現時点で対応関係を推定しない。

## 3. 自動テストと手動確認の境界

### 現行自動テスト

`MangaMeeyaNext.Tests/Program.cs` で確認できるサムネイル関連テストは以下。

- 指定枠への縮小で縦横比を維持し、生成画像がFreezeされる。
- 元画像より小さく拡大しない。
- 不正な表示枠サイズを拒否する。

共通コマンドの有効状態や、サムネイル一覧コマンドがコマンドカタログに含まれることもテストされている。

単体テストに加え、`MangaMeeyaNext.IntegrationTests/Program.cs` にWPF Dispatcher専用STAスレッド上で実際の `ThumbnailWindow` を表示する決定的な統合テストを追加した。制御可能な読み込みデリゲートを使い、次ページ切替時に旧ページの進行中要求へキャンセルが届くこと、新しいページ範囲の画像だけが反映されること、ウィンドウ終了時に進行中要求へキャンセルが届くことを確認する。テストは固定SleepではなくTaskCompletionSourceとCancellationTokenで同期する。

この統合テストは `ThumbnailWindow` のUI・キャンセル契約を検証するが、`MainWindow.GetImageAsync` と実フォルダー/書庫を通したアプリ全体のE2Eや、同時読み込み数の最大値そのものは直接検証しない。これらを確認済みと扱わない。

### チェックリストとの対応

- H-01～H-07: ユーザー報告によるWindows実機確認済み（2026-12-22）。
- H-08: 個別画像の読み込み失敗についてユーザー報告あり。ただし詳細条件は継続確認。
- H-09: WPF ThumbnailWindowのページ切替・終了キャンセルは決定的な自動統合テストを追加。MainWindow/GetImageAsyncと実フォルダー・書庫を通すE2Eは未確認。
- H-10: 共通コマンド割り当てからの起動は未確認。
- H-11/H-12: 列・行数およびサムネイルサイズ設定は未実装。

ページ切替・ウィンドウ終了時のThumbnailWindow内部のキャンセル動作は決定的なWindows統合テストで確認する。実アプリのMainWindow/GetImageAsync・実フォルダー/書庫を通すE2Eは引き続き確認対象とし、UI AutomationまたはWindows VM上で安定して自動化できるかを検討する。

## 4. 照合したソース

- 原版: `MangaMeeya v7.4b/MangaMeeya.ini`
- Next: `ThumbnailWindow.xaml`
- Next: `ThumbnailWindow.xaml.cs`
- Next: `ThumbnailImageProcessor.cs`
- Next: `MainWindow.xaml.cs`（`ShowThumbnailsAsync` とコマンド実行経路）
- Next: `MangaMeeyaNext.Tests/Program.cs`（サムネイル縮小テスト）
- Next: `MangaMeeyaNext.IntegrationTests/Program.cs`

この監査はソースと標準INIの照合であり、原版実機で5プリセットの動作を確認したものではない。
