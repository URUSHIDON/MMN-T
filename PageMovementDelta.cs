using System;

namespace MangaMeeyaNext;

/// <summary>
/// 連続ページ移動要求の枚数を保持するための計算。
/// </summary>
public static class PageMovementDelta
{
    public static int Accumulate(int pendingDelta, int requestedDelta) =>
        Math.Clamp(pendingDelta + requestedDelta, -1000, 1000);
}
