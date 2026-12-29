# 実RAR統合テストデータ

CIの書庫互換性テストでは、次の外部リポジトリから小さなRARテストデータを取得する。

- Repository: https://github.com/ssokolow/rar-test-files
- Pinned commit: `16b785c2b1b504e99fc307676e5369a26d3ce060`
- License: CC0 1.0 Universal（作者が保有するアーカイブ内容の権利を放棄）
- Upstream license notice: `LICENSE.md` / `LICENSE.cc0`
- CIで取得するファイル:
  - `build/testfile.rar3.cbr`（RAR3、通常）
  - `build/testfile.rar3.solid.cbr`（RAR3、solid）
  - `build/testfile.rar5.cbr`（RAR5、通常）
  - `build/testfile.rar5.solid.cbr`（RAR5、solid）

これらは登録済みRAR/WinRARで作成された実書庫で、画像ファイルは配布元が新規作成したもの。CIでは拡張子を一時的に `.rar` として配置し、ArchiveImageCollectionの実読み込み経路を検証する。アプリ本体の実行時依存には含めない。

RAR4、分割、暗号化、回復レコードのサンプルはこのセットに含めず、検証済みとは扱わない。
