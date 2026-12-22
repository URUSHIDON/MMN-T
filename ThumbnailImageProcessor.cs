using System;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext;

/// <summary>
/// 元画像の縦横比を維持し、指定枠内に収まる縮小画像を生成する。
/// 元画像より大きく拡大せず、返却画像は別のピクセルバッファへ描画してFreezeする。
/// </summary>
public static class ThumbnailImageProcessor
{
    public static BitmapSource CreateThumbnail(
        BitmapSource source,
        int maximumWidth,
        int maximumHeight)
    {
        ArgumentNullException.ThrowIfNull(source);
        if (maximumWidth <= 0)
            throw new ArgumentOutOfRangeException(nameof(maximumWidth));
        if (maximumHeight <= 0)
            throw new ArgumentOutOfRangeException(nameof(maximumHeight));
        if (source.PixelWidth <= 0 || source.PixelHeight <= 0)
            throw new ArgumentException("画像の寸法が不正です。", nameof(source));

        double scale = Math.Min(
            1.0,
            Math.Min(
                (double)maximumWidth / source.PixelWidth,
                (double)maximumHeight / source.PixelHeight));

        int width = Math.Max(1, (int)Math.Round(source.PixelWidth * scale));
        int height = Math.Max(1, (int)Math.Round(source.PixelHeight * scale));

        var visual = new DrawingVisual();
        RenderOptions.SetBitmapScalingMode(visual, BitmapScalingMode.HighQuality);
        using (DrawingContext context = visual.RenderOpen())
        {
            context.DrawRectangle(Brushes.Transparent, null, new Rect(0, 0, width, height));
            context.DrawImage(source, new Rect(0, 0, width, height));
        }

        var thumbnail = new RenderTargetBitmap(
            width, height, 96, 96, PixelFormats.Pbgra32);
        thumbnail.Render(visual);
        if (thumbnail.CanFreeze)
            thumbnail.Freeze();

        if (!thumbnail.IsFrozen)
            throw new InvalidOperationException("サムネイル画像を安全に共有できません。");

        return thumbnail;
    }
}
