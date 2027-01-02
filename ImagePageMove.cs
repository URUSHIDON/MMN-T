namespace MangaMeeyaNext;

/// <summary>表示単位を順にたどらず、現在の先頭画像を基準に直接移動する。</summary>
internal static class ImagePageMove
{
    public static int? Target(string? command, int current, int count, bool spread, AppSettings settings,
        bool fromSoloCover = false)
    {
        if (current < 0 || current >= count) return null;
        long offset = command switch
        {
            "ShiftImageForward" => 1,
            "ShiftImageBackward" => -1,
            "PageJumpForward" => settings.PageJumpPages * (spread ? 2L : 1L),
            "PageJumpBackward" => settings.PageJumpPages * (spread ? -2L : -1L),
            "FixedImageForward" => settings.FixedImagePages,
            "FixedImageBackward" => -(long)settings.FixedImagePages,
            "RatioImageForward" => RatioStep(count, settings.RatioDivisions),
            "RatioImageBackward" => -RatioStep(count, settings.RatioDivisions),
            _ => 0
        };
        if (offset == 0) return null;
        // 先頭の空白を1枠として消費する。開始番号が同じでも見開きの組は変わる。
        if (spread && fromSoloCover && current == 0 && command is ("ShiftImageForward" or "RatioImageForward"))
            offset--;
        return (int)System.Math.Clamp(current + offset, 0L, count - 1L);
    }

    // 原版観察08・09。総枚数が分割数を下回る場合は移動しない。
    private static int RatioStep(int count, int divisions) =>
        count / System.Math.Max(1, divisions);
}
