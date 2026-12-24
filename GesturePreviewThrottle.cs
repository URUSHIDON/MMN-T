namespace MangaMeeyaNext;

/// <summary>
/// 長いジェスチャー軌跡の方向プレビュー再計算を一定間隔にまとめる。
/// 最終認識は別途、全軌跡点を使って実行する。
/// </summary>
public static class GesturePreviewThrottle
{
    public const int MinimumNewPoints = 4;

    public static bool ShouldRefresh(int lastPreviewPointCount, int currentPointCount) =>
        currentPointCount > 0 &&
        (lastPreviewPointCount <= 0 || currentPointCount - lastPreviewPointCount >= MinimumNewPoints);
}
