# ジェスチャー設定画面のUI Automation契約

`GestureConfigWindow` は、共通設定（有効化、開始ボタン、感度、判定の厳しさ、斜め認識、軌跡・方向表示）と、コマンドごとの割り当て行を持つ。静的コントロールには固定AutomationIdを付与し、各割り当て行のテキスト欄・登録ボタン・消去ボタンにはCommandId由来の動的AutomationIdを付与する。

CIの `Test-GestureAutomationContract.ps1` は固定IDの存在・重複なしと、動的ID/Nameの生成契約を検証する。これはUI Automationから安定して識別できることの検証であり、実際のジェスチャー描画・認識・設定保存・再起動後の復元は別のUIスモーク/実機確認の対象とする。
