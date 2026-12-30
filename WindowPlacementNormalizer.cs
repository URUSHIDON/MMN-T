using System;
using System.Windows;

namespace MangaMeeyaNext;

/// <summary>
/// 保存された通常ウィンドウ矩形を、現在の仮想画面内で復元可能な範囲へ正規化する。
/// </summary>
public readonly record struct WindowPlacement(
    double Left,
    double Top,
    double Width,
    double Height,
    bool IsMaximized);

public static class WindowPlacementNormalizer
{
    private const double MinimumVisibleExtent = 64.0;

    public static bool TryNormalize(
        double left,
        double top,
        double width,
        double height,
        bool isMaximized,
        Rect virtualScreenBounds,
        out WindowPlacement placement)
    {
        placement = default;
        if (!double.IsFinite(left) ||
            !double.IsFinite(top) ||
            !double.IsFinite(width) ||
            !double.IsFinite(height) ||
            width <= 0 ||
            height <= 0 ||
            virtualScreenBounds.IsEmpty ||
            !double.IsFinite(virtualScreenBounds.Left) ||
            !double.IsFinite(virtualScreenBounds.Top) ||
            !double.IsFinite(virtualScreenBounds.Width) ||
            !double.IsFinite(virtualScreenBounds.Height) ||
            virtualScreenBounds.Width <= 0 ||
            virtualScreenBounds.Height <= 0)
            return false;

        double normalizedWidth = Math.Min(width, virtualScreenBounds.Width);
        double normalizedHeight = Math.Min(height, virtualScreenBounds.Height);
        double visibleWidth = Math.Min(MinimumVisibleExtent, virtualScreenBounds.Width);
        double visibleHeight = Math.Min(MinimumVisibleExtent, virtualScreenBounds.Height);

        double minLeft = virtualScreenBounds.Left - normalizedWidth + visibleWidth;
        double maxLeft = virtualScreenBounds.Right - visibleWidth;
        double minTop = virtualScreenBounds.Top - normalizedHeight + visibleHeight;
        double maxTop = virtualScreenBounds.Bottom - visibleHeight;

        double normalizedLeft = Math.Clamp(left, minLeft, maxLeft);
        double normalizedTop = Math.Clamp(top, minTop, maxTop);
        if (!double.IsFinite(normalizedLeft) || !double.IsFinite(normalizedTop))
            return false;

        placement = new WindowPlacement(
            normalizedLeft,
            normalizedTop,
            normalizedWidth,
            normalizedHeight,
            isMaximized);
        return true;
    }
}
