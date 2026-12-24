using System.Windows;

namespace MangaMeeyaNext;

/// <summary>
/// ジェスチャー軌跡の移動距離を新しい点の区間距離だけで累積する。
/// </summary>
public sealed class GesturePathLengthTracker
{
    private Point? _lastPoint;

    public double Length { get; private set; }

    public double Add(Point point)
    {
        if (_lastPoint is { } previous)
            Length += (point - previous).Length;

        _lastPoint = point;
        return Length;
    }

    public void Reset()
    {
        _lastPoint = null;
        Length = 0;
    }
}
