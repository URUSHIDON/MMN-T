using System;
using System.Collections.Generic;
using System.Linq;

namespace MangaMeeyaNext
{
    public sealed record CommandDefinition(
        string CommandId,
        string DisplayName,
        string Category,
        string Icon,
        string DefaultKeyGestures,
        bool CanAssignToKeyboard,
        bool CanAssignToPointer,
        bool CanShowInToolbar,
        bool IsImplemented);

    /// <summary>
    /// アプリ全体で共有するコマンド定義。
    /// キー設定・マウス設定・ジェスチャー・ツールバーは、この一覧を参照する。
    /// </summary>
    public static class CommandCatalog
    {
        private static readonly IReadOnlyList<CommandDefinition> Definitions =
            Array.AsReadOnly(new[]
            {
                new CommandDefinition("OpenFile", "ファイルを開く", "ファイル", "📂", "Ctrl+O", true, true, true, true),
                new CommandDefinition("OpenFolder", "フォルダを開く", "ファイル", "📁", "Ctrl+Shift+O", true, true, true, true),
                new CommandDefinition("PreviousPage", "前のページ", "ページ移動", "◀", "PageUp;Left", true, true, true, true),
                new CommandDefinition("NextPage", "次のページ", "ページ移動", "▶", "PageDown;Right", true, true, true, true),
                new CommandDefinition("ScrollUp", "上にスクロール", "スクロール", "↑", "", true, true, false, true),
                new CommandDefinition("ScrollDown", "下にスクロール", "スクロール", "↓", "", true, true, false, true),
                new CommandDefinition("ScrollPrevious", "上にスクロール／前のページ（タメ2）", "スクロール", "↑", "", true, true, false, true),
                new CommandDefinition("ScrollNext", "下にスクロール／次のページ（タメ2）", "スクロール", "↓", "", true, true, false, true),
                new CommandDefinition("FirstPage", "最初のページ", "ページ移動", "|◀", "Home", true, true, true, true),
                new CommandDefinition("LastPage", "最後のページ", "ページ移動", "▶|", "End", true, true, true, true),
                new CommandDefinition("ShiftImageForward", "1枚ずらす（進む）", "ページ移動", "1▶", "", true, true, true, true),
                new CommandDefinition("ShiftImageBackward", "1枚ずらす（戻る）", "ページ移動", "◀1", "", true, true, true, true),
                new CommandDefinition("PageJumpForward", "ページ単位移動（進む）", "ページ移動", "P▶", "", true, true, true, true),
                new CommandDefinition("PageJumpBackward", "ページ単位移動（戻る）", "ページ移動", "◀P", "", true, true, true, true),
                new CommandDefinition("FixedImageForward", "固定枚数移動（進む）", "ページ移動", "枚▶", "", true, true, true, true),
                new CommandDefinition("FixedImageBackward", "固定枚数移動（戻る）", "ページ移動", "◀枚", "", true, true, true, true),
                new CommandDefinition("RatioImageForward", "割合移動（進む）", "ページ移動", "%▶", "", true, true, true, true),
                new CommandDefinition("RatioImageBackward", "割合移動（戻る）", "ページ移動", "◀%", "", true, true, true, true),
                new CommandDefinition("FixedMoveSmallBackward", "固定移動・小（戻る）", "ページ移動", "◀1", "", true, true, true, true),
                new CommandDefinition("FixedMoveSmallForward", "固定移動・小（進む）", "ページ移動", "1▶", "", true, true, true, true),
                new CommandDefinition("FixedMoveMediumBackward", "固定移動・中（戻る）", "ページ移動", "◀5", "", true, true, true, true),
                new CommandDefinition("FixedMoveMediumForward", "固定移動・中（進む）", "ページ移動", "5▶", "", true, true, true, true),
                new CommandDefinition("FixedMoveLargeBackward", "固定移動・大（戻る）", "ページ移動", "◀10", "", true, true, true, true),
                new CommandDefinition("FixedMoveLargeForward", "固定移動・大（進む）", "ページ移動", "10▶", "", true, true, true, true),
                new CommandDefinition("GoToPage", "ページ番号を指定", "ページ移動", "#", "", true, true, true, true),
                new CommandDefinition("ShowThumbnails", "サムネイル一覧", "ページ移動", "▦", "", true, true, true, true),
                new CommandDefinition("ZoomIn", "拡大", "表示倍率", "＋", "Add;OemPlus;Shift+OemPlus", true, true, true, true),
                new CommandDefinition("ZoomOut", "縮小", "表示倍率", "－", "Subtract;OemMinus", true, true, true, true),
                new CommandDefinition("FitWindow", "ウィンドウに合わせる", "表示倍率", "□", "D0;NumPad0", true, true, true, true),
                new CommandDefinition("FitWidth", "幅に合わせる", "表示倍率", "↔", "", true, true, true, true),
                new CommandDefinition("FitHeight", "高さに合わせる", "表示倍率", "↕", "", true, true, true, true),
                new CommandDefinition("OriginalSize", "原寸表示", "表示倍率", "1:1", "", true, true, true, true),
                new CommandDefinition("FitImageToWindow", "画像サイズに合わせる", "表示倍率", "▣", "", true, true, true, true),
                new CommandDefinition("ToggleMenuBar", "メニューバー表示切替", "ウィンドウ", "☰", "", true, true, true, true),
                new CommandDefinition("ToggleToolBar", "ツールバー表示切替", "ウィンドウ", "▤", "", true, true, true, true),
                new CommandDefinition("ToggleFullScreen", "全画面表示切替", "ウィンドウ", "⛶", "", true, true, true, true),
                new CommandDefinition("MinimizeWindow", "ウィンドウを最小化", "ウィンドウ", "－", "", true, true, true, true),
                new CommandDefinition("MaximizeWindow", "ウィンドウを最大化", "ウィンドウ", "□", "", true, true, true, true),
                new CommandDefinition("ToggleSpreadMode", "単ページ・見開き切替", "ページ表示", "▥", "", true, true, true, true),
                new CommandDefinition("ToggleReadingDirection", "綴じ方向切替", "ページ表示", "⇄", "", true, true, true, true),
                new CommandDefinition("ToggleCoverAlone", "表紙単独表示切替", "ページ表示", "▣", "", true, true, true, true)
            });

        public static IReadOnlyList<CommandDefinition> All => Definitions;

        public static IReadOnlyList<CommandDefinition> KeyboardCommands =>
            Definitions.Where(x => x.CanAssignToKeyboard && x.IsImplemented).ToArray();

        public static IReadOnlyList<CommandDefinition> PointerCommands =>
            Definitions.Where(x => x.CanAssignToPointer && x.IsImplemented).ToArray();

        public static IReadOnlyList<CommandDefinition> ToolbarCommands =>
            Definitions.Where(x => x.CanShowInToolbar && x.IsImplemented).ToArray();

        public static CommandDefinition? Find(string? commandId) =>
            Definitions.FirstOrDefault(x =>
                string.Equals(x.CommandId, commandId, StringComparison.Ordinal));

        public static bool IsImplemented(string? commandId) =>
            Find(commandId)?.IsImplemented == true;
    }
}
