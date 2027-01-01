# MangaMeeya v7.4b 標準ツールバー設定の監査

- 対象: ユーザー提供 `MangaMeeya v7.4b.zip` 内の標準 `MangaMeeya.ini` の `[ToolBar]`
- 原版コマンド名の根拠: 同梱 `コマンド番号.txt`
- Next基準: 2026-12-30時点の `main`
- 目的: 原版の標準ツールバー配置を数値とコマンド定義から復元し、Nextの現在のツールバー設定と比較する。

## 1. 原版INIの標準値

```ini
[ToolBar]
TrackBar=1
ButtonType=0
LeftButtonNum=12
RightButtonNum=10
Button1=73
Button2=0
Button3=75
Button4=4
Button5=110
Button6=3
Button7=74
Button8=0
Button9=64
Button10=0
Button11=0
Button12=12
Button13=11
Button14=109
Button15=0
Button16=0
Button17=29
Button18=35
Button19=0
Button20=78
Button21=0
Button22=23
```

確認できる事実:

- `Button1`～`Button22` の22スロットが定義されている。
- `LeftButtonNum=12`、`RightButtonNum=10`。
- 22スロット中、非0値は14個、0値は8個。
- `TrackBar=1`、`ButtonType=0`。これらの値の意味・列挙値は、今回確認した資料だけでは確定しない。
- `LeftButtonNum` / `RightButtonNum` がUI上でどの位置を区切るか、0値が区切り線・空白・非表示のどれに相当するかは、原版実機または画面資料で確認する。

## 2. 非0スロットのコマンド対応

`コマンド番号.txt` に記載されたコマンド番号と名称を、INIの値にそのまま対応させた一覧。ここでは番号の意味を推測していない。

| INIスロット | 値 | 原版コマンド番号の名称 |
|---:|---:|---|
| Button1 | 73 | フォルダツリー表示 |
| Button3 | 75 | 前のフォルダへ移動 |
| Button4 | 4 | 1つ戻る |
| Button5 | 110 | 再生 |
| Button6 | 3 | 1つ進む |
| Button7 | 74 | 次のフォルダへ移動 |
| Button9 | 64 | ファイルを開く |
| Button12 | 12 | 先頭ページへ |
| Button13 | 11 | 最終ページへ |
| Button14 | 109 | リピート状態へ（非リピート状態） |
| Button17 | 29 | ルーペ切り替え |
| Button18 | 35 | サムネイル表示（8列） |
| Button20 | 78 | ブックリスト表示切り替え |
| Button22 | 23 | フルスクリーン切り替え |

`Button2`、`Button8`、`Button10`、`Button11`、`Button15`、`Button16`、`Button19`、`Button21` は値0。0のUI上の意味は未確定。

## 3. Nextの現在実装との比較

### 3.1 現行Nextの標準設定

`ToolbarSettings.CreateDefaultButtons()` が作る標準ボタンは6個。

1. `PreviousPage`（前のページ）
2. `NextPage`（次のページ）
3. `ZoomIn`（拡大）
4. `ZoomOut`（縮小）
5. `FitWidth`（幅に合わせる）
6. `FitWindow`（ウィンドウに合わせる）

表示形式の既定値は `IconOnly`。カスタマイズ画面では表示形式をアイコンのみ／文字のみ／アイコン＋文字から選択でき、ボタンの表示・非表示と順序を変更できる。

### 3.2 現行Nextのツールバー候補

`CommandCatalog.ToolbarCommands` は、`CanShowInToolbar` と `IsImplemented` がともにtrueのコマンドを返す。現行カタログは29コマンドすべてが実装済み・ツールバー表示可能として定義されている。

原版の標準配置に含まれるコマンドとNextの候補の対応を、機能の近さで整理する。

| 原版標準ボタン | 原版コマンド | Next側の候補 | 判定・差異 |
|---|---|---|---|
| Button4 | 1つ戻る | PreviousPage | 近似候補。原版の「1つ戻る」とNextのページ単位の境界動作は未照合 |
| Button6 | 1つ進む | NextPage | 近似候補。原版の「1つ進む」とNextのページ単位の境界動作は未照合 |
| Button9 | ファイルを開く | OpenFile | 同一目的の候補 |
| Button12 | 先頭ページへ | FirstPage | 同一目的の候補 |
| Button13 | 最終ページへ | LastPage | 同一目的の候補 |
| Button22 | フルスクリーン切り替え | ToggleFullScreen | 同一目的の候補 |
| Button1 | フォルダツリー表示 | — | 現行カタログに直接候補なし |
| Button3 / 7 | 前／次のフォルダへ移動 | — | 現行カタログに直接候補なし |
| Button5 | 再生 | — | 現行カタログに直接候補なし |
| Button14 | リピート状態へ | — | 現行カタログに直接候補なし |
| Button17 | ルーペ切り替え | — | 現行カタログに直接候補なし |
| Button18 | サムネイル表示（8列） | ShowThumbnails | 部分対応。8列固定の指定は現行カタログにない |
| Button20 | ブックリスト表示切り替え | — | 現行カタログに直接候補なし |

「候補なし」は、今回確認した現行 `CommandCatalog` に専用コマンドがないという意味。将来実装しないと決めたわけではない。

### 3.3 実装の確認範囲

Nextソースで確認したこと:

- `ToolbarSettings` の標準設定は6ボタン、アイコンのみ。
- `ToolbarCustomizationWindow` はボタンの表示／非表示と順序変更、表示形式の変更を扱う。
- `ToolbarCommandCatalog` は共通 `CommandCatalog` のうち、ツールバー表示可能かつ実装済みのコマンドを使う。
- `ToolbarCommandAvailability` は、画像の有無や現在ページ位置に応じてボタンの有効状態を判定する。

この確認はソース上の実装確認であり、Windows実機での表示・操作確認を意味しない。

## 4. 原版との再現ギャップ

原版の標準ツールバーは、ページ移動だけでなく、フォルダ移動、再生、リピート、ルーペ、サムネイル、ブックリストなどを初期配置に含む。一方、Nextの標準配置はページ移動と倍率操作を中心とした6ボタン構成である。

現行Nextではツールバー候補に29コマンドがあるものの、原版標準配置にある以下の機能は現行コマンドカタログに直接の候補がない。

- フォルダツリー／フォルダ間移動
- 再生・逆再生・停止・リピート
- ルーペとその倍率・半径操作
- ブックリスト
- 8列固定などのサムネイル表示プリセット

原版v7.4bの標準操作体系を完成形の基準にする場合、これらは機能再現ギャップとして残る。ただし、各機能のUI設計・優先順位は別途仕様化する。

## 5. 未確認事項と次の調査

1. `LeftButtonNum` / `RightButtonNum` がツールバーの左右どの領域を表すか。
2. 値0のスロットが区切り線、空白、非表示のいずれか。
3. `ButtonType` の値域と表示形式への影響。
4. `TrackBar` の意味と、ページトラックバーの表示・操作仕様。
5. 原版実機での標準ツールバーの実際の並び、区切り、アイコン、クリック時の動作。
6. `コマンド番号.txt` の番号とINIの `ButtonN` の関係が、標準設定以外のカスタムINIでも同じか。

これらは値やキー名だけから確定せず、原版UI・実機で確認する。

## 6. 根拠ファイルとソース

原版:

- `MangaMeeya.ini` の `[ToolBar]`
- `コマンド番号.txt`

Next:

- `ToolbarSettings.cs`
- `ToolbarCustomizationWindow.xaml`
- `ToolbarCustomizationWindow.xaml.cs`
- `CommandCatalog.cs`
- `ToolbarCommandAvailability.cs`


## 7. ツールバー設定画面のUI Automation識別

Windows UI Automationから表示形式・コマンド一覧・並べ替え・確定/キャンセルを安定して操作できるよう、`ToolbarCustomizationWindow.xaml` に固定AutomationIdを付与する。各コマンドのチェックボックスは `ToolbarCommand_{CommandId}` の形式で識別し、表示名をAutomation Nameとして公開する。CIの `Test-UiAutomationContract.ps1` は固定IDの存在・重複なしと、動的ID/Nameのバインディングを検証する。

この契約追加はUI Automationの識別性を保証するものであり、設定変更・保存・再起動後の復元や、Windows実機での操作結果を検証したものではない。これらの動作確認は別のUI統合テストで扱う。

## 8. ツールバー設定のWindows UI Automationスモーク

`Invoke-MangaMeeyaNextUiSmokeTest.ps1` は、ツールバー設定画面をメニューから開き、表示形式を「文字のみ」、`ShowThumbnails` を表示へ変更して確定する。再表示で値を確認した後、別の値へ変更してキャンセルし、再表示して確定済みの値が維持されることを確認する。アプリ終了後は `settings.json` の保存値も照合する。

このスモークはUI Automationからの操作・画面再表示・キャンセル・JSON保存を対象とする。ボタンの実際の見た目やアイコン描画、Windows実機の表示品質は目視確認の対象として残す。
