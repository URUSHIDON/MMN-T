using System;
using System.Windows;

namespace MangaMeeyaNext;

public readonly record struct WindowImageSizingPlan(
    WindowPlacement Placement,
    ImageScaleMode ScaleMode);

public static class WindowImageSizingCalculator
{
    public static bool TryCalculate(
        Rect currentWindowBounds,
        double currentViewportWidth,
        double currentViewportHeight,
        double imageWidth,
        double imageHeight,
        Rect availableScreenBounds,
        out WindowImageSizingPlan plan)
    {
        plan = default;
        if (!IsValidRect(currentWindowBounds) ||
            !IsValidRect(availableScreenBounds) ||
            !double.IsFinite(currentViewportWidth) || currentViewportWidth <= 0 ||
            !double.IsFinite(currentViewportHeight) || currentViewportHeight <= 0 ||
            !double.IsFinite(imageWidth) || imageWidth <= 0 ||
            !double.IsFinite(imageHeight) || imageHeight <= 0)
            return false;

        double nonImageWidth = currentWindowBounds.Width - currentViewportWidth;
        double nonImageHeight = currentWindowBounds.Height - currentViewportHeight;
        if (!double.IsFinite(nonImageWidth) || nonImageWidth < 0 ||
            !double.IsFinite(nonImageHeight) || nonImageHeight < 0)
            return false;

        double requestedWidth = imageWidth + nonImageWidth;
        double requestedHeight = imageHeight + nonImageHeight;
        if (!double.IsFinite(requestedWidth) || !double.IsFinite(requestedHeight))
            return false;

        bool imageFits = requestedWidth <= availableScreenBounds.Width &&
                         requestedHeight <= availableScreenBounds.Height;
        double targetWidth = Math.Min(requestedWidth, availableScreenBounds.Width);
        double targetHeight = Math.Min(requestedHeight, availableScreenBounds.Height);
        double centerX = currentWindowBounds.Left + currentWindowBounds.Width / 2;
        double centerY = currentWindowBounds.Top + currentWindowBounds.Height / 2;
        double targetLeft = Math.Clamp(
            centerX - targetWidth / 2,
            availableScreenBounds.Left,
            availableScreenBounds.Right - targetWidth);
        double targetTop = Math.Clamp(
            centerY - targetHeight / 2,
            availableScreenBounds.Top,
            availableScreenBounds.Bottom - targetHeight);

        if (!WindowPlacementNormalizer.TryNormalize(
                targetLeft, targetTop, targetWidth, targetHeight, false,
                availableScreenBounds, out WindowPlacement placement))
            return false;

        plan = new WindowImageSizingPlan(
            placement,
            imageFits ? ImageScaleMode.OriginalSize : ImageScaleMode.FitWindow);
        return true;
    }

    private static bool IsValidRect(Rect value) =>
        !value.IsEmpty &&
        double.IsFinite(value.Left) &&
        double.IsFinite(value.Top) &&
        double.IsFinite(value.Width) &&
        double.IsFinite(value.Height) &&
        value.Width > 0 &&
        value.Height > 0;
}
