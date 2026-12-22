using System;

namespace MangaMeeyaNext;

/// <summary>
/// ページ一覧を単ページ／見開きの表示単位へ分割する純粋ロジック。
/// UIや画像デコーダーに依存させず、境界条件を自動テストできるようにする。
/// </summary>
public static class DisplayLayoutPlanner
{
    public static int GetDisplayEndIndex(
        int pageCount,
        int startIndex,
        bool spreadMode,
        bool coverAlone,
        Func<int, bool> isLandscape)
    {
        ArgumentNullException.ThrowIfNull(isLandscape);

        if (startIndex < 0 || startIndex >= pageCount)
            return startIndex;

        if (!spreadMode)
            return startIndex;

        if (coverAlone && startIndex == 0)
            return startIndex;

        // 結合済み見開き画像は単独ページとして扱う。
        if (isLandscape(startIndex))
            return startIndex;

        int nextIndex = startIndex + 1;
        if (nextIndex >= pageCount || isLandscape(nextIndex))
            return startIndex;

        // 次の次が結合見開き画像なら、その直前ページも単独にする。
        // そのページを前の見開きへ巻き込まないよう、ここで組み合わせを切る。
        if (nextIndex + 1 < pageCount && isLandscape(nextIndex + 1))
            return startIndex;

        return nextIndex;
    }

    public static bool IsSinglePageDisplay(
        int pageCount,
        int startIndex,
        bool spreadMode,
        bool coverAlone,
        Func<int, bool> isLandscape)
    {
        ArgumentNullException.ThrowIfNull(isLandscape);
        if (startIndex < 0 || startIndex >= pageCount)
            return true;

        if (!spreadMode || (coverAlone && startIndex == 0))
            return true;

        if (isLandscape(startIndex))
            return true;

        int nextIndex = startIndex + 1;
        return nextIndex < pageCount && isLandscape(nextIndex);
    }

    public static int NormalizeStartIndex(
        int pageCount,
        int pageIndex,
        bool spreadMode,
        bool coverAlone,
        Func<int, bool> isLandscape)
    {
        ArgumentNullException.ThrowIfNull(isLandscape);
        if (pageCount <= 0)
            return -1;

        int target = Math.Clamp(pageIndex, 0, pageCount - 1);
        if (!spreadMode)
            return target;

        int index = 0;
        while (index < target)
        {
            int end = GetDisplayEndIndex(pageCount, index, true, coverAlone, isLandscape);
            int next = Math.Max(index + 1, end + 1);
            if (target < next)
                return index;

            index = next;
        }

        return index;
    }

    public static int FindNextStartIndex(
        int pageCount,
        int currentStartIndex,
        bool spreadMode,
        bool coverAlone,
        Func<int, bool> isLandscape)
    {
        if (pageCount <= 0 || currentStartIndex < 0 || currentStartIndex >= pageCount)
            return -1;

        int next = GetDisplayEndIndex(
            pageCount, currentStartIndex, spreadMode, coverAlone, isLandscape) + 1;
        return next < pageCount ? next : -1;
    }

    public static int FindPreviousStartIndex(
        int pageCount,
        int currentStartIndex,
        bool spreadMode,
        bool coverAlone,
        Func<int, bool> isLandscape)
    {
        if (pageCount <= 0 || currentStartIndex <= 0 || currentStartIndex >= pageCount)
            return -1;

        if (!spreadMode)
            return currentStartIndex - 1;

        int previousStart = -1;
        int index = 0;
        while (index < currentStartIndex)
        {
            previousStart = index;
            int end = GetDisplayEndIndex(pageCount, index, true, coverAlone, isLandscape);
            index = Math.Max(index + 1, end + 1);
        }

        return previousStart;
    }

    public static int FindLastStartIndex(
        int pageCount,
        bool spreadMode,
        bool coverAlone,
        Func<int, bool> isLandscape)
    {
        if (pageCount <= 0)
            return -1;

        if (!spreadMode)
            return pageCount - 1;

        int lastStart = 0;
        int index = 0;
        while (index < pageCount)
        {
            lastStart = index;
            int end = GetDisplayEndIndex(pageCount, index, true, coverAlone, isLandscape);
            index = Math.Max(index + 1, end + 1);
        }

        return lastStart;
    }
}
