using System;
using System.Windows.Controls;
using System.Windows.Media.Imaging;

namespace MangaMeeyaNext;

/// <summary>現在の表示方式で使わないImageコントロールから古いBitmapSource参照を外す。</summary>
public static class DisplayImageSourcePresenter
{
    public static void ShowSinglePage(Image currentPage, Image leftPage, Image rightPage, BitmapSource? image)
    {
        ArgumentNullException.ThrowIfNull(currentPage);
        ArgumentNullException.ThrowIfNull(leftPage);
        ArgumentNullException.ThrowIfNull(rightPage);
        leftPage.Source = null;
        rightPage.Source = null;
        currentPage.Source = image;
    }

    public static void ShowSpread(Image currentPage, Image leftPage, Image rightPage, BitmapSource? leftImage, BitmapSource? rightImage)
    {
        ArgumentNullException.ThrowIfNull(currentPage);
        ArgumentNullException.ThrowIfNull(leftPage);
        ArgumentNullException.ThrowIfNull(rightPage);
        currentPage.Source = null;
        leftPage.Source = leftImage;
        rightPage.Source = rightImage;
    }
}
