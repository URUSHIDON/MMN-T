# MangaMeeya v7.4b [Config] 意味・Next対応監査（第1段階）

- 対象: ユーザー提供 `MangaMeeya v7.4b.zip` 内の `MangaMeeya v7.4b/MangaMeeya.ini` の `[Config]` 109キー
- 原版の補助資料: 同梱 `マンガミーヤの仕様について.txt`（文書自身は **ver6.5** と明記）
- Nextの照合基準: `main`（2026-12-30時点）
- この文書は第1段階の監査記録。109キーすべての意味を確定した辞書ではない。

## 1. 監査ルール

設定名や標準値だけから意味を断定しない。根拠を次のように区別する。

| 区分 | 根拠 |
|---|---|
| 原版資料で明記 | v7.4b同梱のINI以外の説明資料に、キー名または挙動が明記されている |
| 原版INI値のみ | キーの存在と標準値だけ確認。意味・単位・列挙値は未確定 |
| Nextソース確認 | 現在のNextの設定・UI・呼び出し経路まで確認 |
| 意味対応のみ | 目的は近いが、単位・動作・内部方式が異なり互換設定とは言えない |
| 未照合 | 原版・Next双方の意味または実装をまだ確認できていない |

重要な制約:

- `マンガミーヤの仕様について.txt` はver6.5の説明であり、v7.4bの標準動作を直接保証しない。v7.4b INIと一致する設定名の補助根拠としてのみ使う。
- INIの値 `0` や `1` を、説明資料がないままOFF/ONと読み替えない。
- Nextに似た設定が存在しても、意味・単位・境界条件が一致するとは限らない。
- 原版の実機操作が必要な事項は、推測で確定せず「原版実機確認待ち」とする。

## 2. 説明資料で意味を確認できた項目

| 原版キー | v7.4b標準値 | 説明資料から確認できる意味 | 確度・注意 |
|---|---:|---|---|
| `StartUpLeft` | -2147483648 | 起動時ウィンドウ左上のX座標 | ver6.5説明資料に明記。特殊値の意味は未確認 |
| `StartUpTop` | -2147483648 | 起動時ウィンドウ左上のY座標 | 同上 |
| `StartUpWidth` | 640 | 起動時ウィンドウのクライアント領域幅 | ver6.5説明資料に明記 |
| `StartUpHeight` | 480 | 起動時ウィンドウのクライアント領域高さ | ver6.5説明資料に明記 |
| `PrepageForwardNum` | 1 | 次方向の先読み数 | ver6.5説明資料に記載。2ページ表示では「1」で2画像分と説明 |
| `PrepageBackwardNum` | 1 | 前方向の先読み数 | 同上 |
| `PrepageFileCacheRate` | 75 | ファイルキャッシュ容量のうち、次方向先読み用に割り当てる割合 | ver6.5説明資料に明記。単位は割合（%）と読めるが、v7.4b実機未確認 |
| `GCLimitSize` | 0 | 展開キャッシュおよびAvisynthフィルタ用キャッシュのGC制限容量。0ではメモリ抑制機能を働かせない | ver6.5説明資料に明記。単位・上限値の詳細はINIだけでは未確定 |
| `CacheNum` | 6 | 展開済み画像をメモリに保持するキャッシュ枚数。現在表示中の画像も枚数に含む | ver6.5説明資料に明記 |
| `FileCacheSize` | 0 | 画像ファイルの元データを先読み補助としてメモリに保持するファイルキャッシュ容量 | ver6.5説明資料に明記。単位の内部表現は未確認 |
| `PrepageThreadPriority` | 2 | 先読みスレッド優先度に関係するキーと推測できる名前だが、説明資料内に値の意味・対応表なし | **未確定**。2を特定の優先度名に読み替えない |

### 2.1 原版キャッシュ仕様として明記されていること

ver6.5説明資料は、以下を説明している。

- 展開キャッシュ数は画像枚数単位で、表示中画像も含む。
- 先読み数は表示単位。2ページ表示では先読み数1が画像2枚分になる。
- 先読み順序は最後に移動した方向を優先する。
- GC制限容量は展開キャッシュとAvisynthフィルタ用キャッシュを対象にする。
- 表示中画像と先読み分はGC対象外なので、指定容量以内に収まる保証はない。
- ファイルキャッシュ先読み割合は、ファイルキャッシュ容量のうち次方向用に割り当てる割合。

これらは原版の設計意図を理解する根拠になるが、v7.4bの実装が全て同じかは未確認。特に、説明資料に記載された先読み順序の例は、v7.4b実機で再現確認する必要がある。

## 3. Next側の実装照合

### 3.1 先読み

Nextでは以下を確認した。

- `AppSettings.PrefetchForwardPages` の既定値は10、`PrefetchBackwardPages` は5。
- 設定UIは「次方向」「前方向」の枚数をそれぞれ0～100で受け付ける。
- `MainWindow.SchedulePrefetch()` は、見開き表示かつ `DoublePrefetchInSpreadMode` が有効な場合、両方向の値を2倍する。
- 先読み順は `_lastNavigationDirection` に応じて、直近の移動方向を先に列挙する。
- 実際の読み込みは `PrefetchImagesAsync` から `GetImageAsync` を呼ぶ。

したがって、原版の「表示単位」とNextの「画像枚数＋見開き時2倍」は、目的上は対応する。ただし、Nextの設定値は画像エントリ数として扱われ、原版の表示単位と数値の意味が同一ではない。設定値の直接移植はしない。

### 3.2 画像キャッシュ

Nextでは以下を確認した。

- `AppSettings` に `UseFixedCacheLimit`、`CacheMemoryPercent`、`CacheLimitMegabytes` がある。
- 設定UIは物理メモリ割合（1～80%）または固定容量（128～65536MB）を選択できる。
- `MainWindow` 起動時に `CacheBudgetCalculator.ResolveBytes(_settings)` で容量を決め、`ImageCacheService` を生成する。
- 設定変更時は保存後に `_imageCache.SetBudget(...)` を呼び、既存キャッシュの容量を更新する。
- `ImageCacheService` は重み付きLRUキャッシュで、画像ごとのメモリ重みを管理する。

原版の `CacheNum` は画像枚数上限、Nextはバイト容量上限であり、**同じ設定ではない**。原版の `GCLimitSize` もAvisynthキャッシュを含む説明だが、Nextの `ImageCacheService` は別方式の画像キャッシュであり、同一機能とみなさない。

### 3.3 ファイルキャッシュ

原版の `FileCacheSize` / `PrepageFileCacheRate` は、画像ファイルの元データをメモリに保持し、次方向と戻り方向に容量を配分する仕組みとして説明されている。

今回確認したNextの `ImageCacheService` はデコード済み `BitmapSource` を重み付きキャッシュする。原版の元ファイルデータ用ファイルキャッシュと同じものではない。現時点ではNextに直接対応する設定は確認できず、**未実装または設計差**として扱う。単に画像キャッシュがあることを理由に実装済みとはしない。

## 4. Nextとの対応一覧（第1段階）

| 原版キー | Next側 | 判定 |
|---|---|---|
| `StartUpLeft` / `StartUpTop` | `AppSettings` に対応プロパティなし | 設定モデル上の直接対応は未確認。ウィンドウ位置の保存・復元経路は別途全体監査する |
| `StartUpWidth` / `StartUpHeight` | `AppSettings` に対応プロパティなし | 設定モデル上の直接対応は未確認。ウィンドウサイズの保存・復元経路は別途全体監査する |
| `PrepageForwardNum` / `PrepageBackwardNum` | `PrefetchForwardPages` / `PrefetchBackwardPages` | 目的は対応。数値単位・既定値は異なる |
| `PrepageFileCacheRate` | 直接対応する設定なし | 未対応または設計差 |
| `GCLimitSize` | バイト容量上限を持つ `ImageCacheService` | 目的は一部対応。対象メモリ・保護対象・単位が異なる |
| `CacheNum` | 重み付きLRUのバイト容量上限 | 目的は一部対応。枚数指定ではない |
| `FileCacheSize` | 直接対応する元ファイルデータキャッシュ設定なし | 未対応または設計差 |
| `PrepageThreadPriority` | 対応関係未確認 | 未照合 |

## 5. 未照合項目と次の調査

今回の監査で、上記以外の[Config]キーは意味・列挙値・単位・Next対応を確定していない。特に次の領域を分けて調べる。

1. ウィンドウ・全画面・表示モード: `SaveWindowPosSize`、`SaveWindowRect*`、`SaveWindowMaximize`、`FullScreen`、`Exclusive`、`PageMode`、`ScaleMode*` など。
2. 画像表示・読み込み: `AutoRead`、`PreFilter`、`BundleLoad`、`ScaleFilter`、`Overlay`、`PageEffect` など。
3. ページ移動・スクロール: `Distance1`～`Distance4`、`ScrollUnit`、各速度・加速度、`Origin`、`DoorPage`、`FirstHalfInsert` など。
4. ファイル操作・保存: `NoFileOp`、`EditFileDelete`、`Save*` など。
5. UI・通知・その他: `CaptionText`、`DispTextInfo`、`DispSeek`、`Popup*`、`MouseHook` など。

次段階では、各キーについて原版の設定ダイアログ項目・操作結果・同梱説明書・設定サンプルを照合し、Nextの実装はUI、設定保存、実行時呼び出し、自動テストの4点を確認する。原版実機でしか確認できないものは、具体的な操作手順と期待結果を別途記録する。

## 6. 確認したNextソース

- `AppSettings.cs`: Nextの永続設定、既定値、正規化範囲。
- `PerformanceSettingsWindow.xaml` / `.xaml.cs`: キャッシュ上限・先読み枚数のUIと入力範囲。
- `MainWindow.xaml.cs`: 設定画面からの保存、キャッシュ予算更新、先読みの実行経路。
- `ImageCacheService.cs`: デコード済み画像を重み付きLRUで保持するキャッシュ実装。

この文書のNext側記述は、上記ソースの存在と呼び出し経路を確認した範囲に限定する。Windows実機確認済みを意味しない。
