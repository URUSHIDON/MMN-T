namespace MangaMeeyaNext;

internal enum ImageScaleMode
{
    FitWindow,
    FitWidth,
    FitHeight,
    OriginalSize,
    Custom
}

internal static class ImageScaleCalculator
{
    public static bool TryCalculate(
        double viewportWidth,
        double viewportHeight,
        double imageWidth,
        double imageHeight,
        ImageScaleMode mode,
        double customScale,
        out double scale)
    {
        scale = 1;
        if (!double.IsFinite(viewportWidth) || viewportWidth <= 0 ||
            !double.IsFinite(viewportHeight) || viewportHeight <= 0 ||
            !double.IsFinite(imageWidth) || imageWidth <= 0 ||
            !double.IsFinite(imageHeight) || imageHeight <= 0)
            return false;

        double widthScale = viewportWidth / imageWidth;
        double heightScale = viewportHeight / imageHeight;
        scale = mode switch
        {
            ImageScaleMode.FitWindow => Math.Min(widthScale, heightScale),
            ImageScaleMode.FitWidth => widthScale,
            ImageScaleMode.FitHeight => heightScale,
            ImageScaleMode.OriginalSize => 1,
            ImageScaleMode.Custom when double.IsFinite(customScale) && customScale > 0 => customScale,
            ImageScaleMode.Custom => double.NaN,
            _ => 1
        };
        return double.IsFinite(scale) && scale > 0;
    }
}
