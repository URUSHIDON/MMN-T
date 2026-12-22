using MangaMeeyaNext;

namespace MangaMeeyaNext.Tests;

internal static class Program
{
    private static int _passed;
    private static int _failed;

    private static void Main()
    {
        Run("単ページ表示は常に1枚", () =>
            Equal(3, End(6, 3, false, false)));

        Run("表紙単独の次から通常見開き", () =>
        {
            Equal(0, End(5, 0, true, true));
            Equal(2, End(5, 1, true, true));
            Equal(4, End(5, 3, true, true));
        });

        Run("表紙単独を無効にすると先頭から見開き", () =>
            Equal(1, End(4, 0, true, false)));

        Run("横長の結合見開き画像は単独", () =>
            Equal(2, End(5, 2, true, false, 2)));

        Run("横長画像の直前ページを前の見開きへ巻き込まない", () =>
        {
            Equal(0, End(5, 0, true, false, 2));
            Equal(1, End(5, 1, true, false, 2));
            Equal(2, End(5, 2, true, false, 2));
        });

        Run("横長画像の後ろは次の表示単位", () =>
            Equal(3, DisplayLayoutPlanner.FindNextStartIndex(5, 2, true, false, IsLandscape(2))));

        Run("奇数枚の末尾は単独表示単位", () =>
            Equal(4, End(5, 4, true, false)));

        Run("見開き中のページ指定は表示単位先頭へ正規化", () =>
        {
            Equal(0, Normalize(5, 1, true, false));
            Equal(2, Normalize(5, 3, true, false));
            Equal(4, Normalize(5, 4, true, false));
        });

        Run("横長ページを含むページ指定の正規化", () =>
        {
            Equal(1, Normalize(5, 1, true, false, 2));
            Equal(2, Normalize(5, 2, true, false, 2));
            Equal(3, Normalize(5, 4, true, false, 2));
        });

        Run("前後移動は表示単位を飛ばさない", () =>
        {
            Equal(2, DisplayLayoutPlanner.FindNextStartIndex(6, 0, true, false, _ => false));
            Equal(0, DisplayLayoutPlanner.FindPreviousStartIndex(6, 2, true, false, _ => false));
        });

        Run("最後の表示単位を検索", () =>
            Equal(4, DisplayLayoutPlanner.FindLastStartIndex(5, true, false, _ => false)));

        Run("空一覧・範囲外を安全に処理", () =>
        {
            Equal(-1, DisplayLayoutPlanner.FindLastStartIndex(0, true, false, _ => false));
            Equal(-1, Normalize(0, 0, true, false));
            Equal(0, Normalize(3, -10, false, false));
            Equal(2, Normalize(3, 99, false, false));
        });

        Console.WriteLine($"結果: 成功 {_passed} / 失敗 {_failed}");
        if (_failed > 0)
            Environment.ExitCode = 1;
    }

    private static int End(int count, int start, bool spread, bool cover, int landscapeIndex = -1) =>
        DisplayLayoutPlanner.GetDisplayEndIndex(count, start, spread, cover, IsLandscape(landscapeIndex));

    private static int Normalize(int count, int index, bool spread, bool cover, int landscapeIndex = -1) =>
        DisplayLayoutPlanner.NormalizeStartIndex(count, index, spread, cover, IsLandscape(landscapeIndex));

    private static Func<int, bool> IsLandscape(int index) => page => page == index;

    private static void Run(string name, Action test)
    {
        try
        {
            test();
            _passed++;
            Console.WriteLine($"[成功] {name}");
        }
        catch (Exception ex)
        {
            _failed++;
            Console.WriteLine($"[失敗] {name}: {ex.Message}");
        }
    }

    private static void Equal<T>(T expected, T actual)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
            throw new InvalidOperationException($"期待値={expected} / 実際={actual}");
    }
}
