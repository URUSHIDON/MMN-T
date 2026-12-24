using System;
using System.Windows;
using System.Windows.Media;

namespace MangaMeeyaNext;

/// <summary>
/// エラー表示内の入力を、画像表示領域に設定されたマウスコマンドから保護する。
/// </summary>
public static class ErrorInteractionInputGuard
{
    public static bool IsWithinErrorUi(DependencyObject? source, params FrameworkElement[] errorRoots)
    {
        if (source == null || errorRoots == null || errorRoots.Length == 0)
            return false;

        for (DependencyObject? current = source; current != null; current = GetParent(current))
        {
            foreach (FrameworkElement root in errorRoots)
            {
                if (ReferenceEquals(current, root))
                    return true;
            }
        }

        return false;
    }

    private static DependencyObject? GetParent(DependencyObject element)
    {
        try
        {
            DependencyObject? parent = VisualTreeHelper.GetParent(element);
            if (parent != null)
                return parent;
        }
        catch (ArgumentException)
        {
            // VisualTreeに属さない要素は論理ツリーへフォールバックする。
        }
        catch (InvalidOperationException)
        {
            // VisualTreeに属さない要素は論理ツリーへフォールバックする。
        }

        return LogicalTreeHelper.GetParent(element);
    }
}
