using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace MangaMeeyaNext;

/// <summary>Arrange the page surface at its full height. Only the viewport clips it.</summary>
public sealed class VerticalScrollHost : Decorator
{
    private readonly TranslateTransform _translation = new();
    private double _extraHeight;
    private double _step;
    public VerticalPageScroll? Session { get; private set; }

    public static bool IsScrollCommand(string? id) =>
        id is "ScrollUp" or "ScrollDown" or "ScrollPrevious" or "ScrollNext";

    public static bool IsAssigned(KeyConfigSettings keys, GestureSettings gestures) =>
        IsScrollCommand(keys.WheelUpAction) || IsScrollCommand(keys.WheelDownAction) ||
        IsScrollCommand(keys.CtrlWheelUpAction) || IsScrollCommand(keys.CtrlWheelDownAction) ||
        IsScrollCommand(keys.LeftButtonAction) || IsScrollCommand(keys.MiddleButtonAction) ||
        IsScrollCommand(keys.RightButtonAction) || IsScrollCommand(keys.XButton1Action) ||
        IsScrollCommand(keys.XButton2Action) ||
        keys.KeyboardBindings.Any(x => IsScrollCommand(x.CommandId) && !string.IsNullOrWhiteSpace(x.Gestures)) ||
        (gestures.Enabled && gestures.Bindings.Any(x => IsScrollCommand(x.CommandId) && !string.IsNullOrWhiteSpace(x.Gesture)));

    public void SetPage(double height, double viewport, bool enabled, VerticalPageScroll? turn = null)
    {
        if (!double.IsFinite(height) || height < 0 || !double.IsFinite(viewport) || viewport <= 0)
            throw new ArgumentOutOfRangeException(nameof(height));

        double maximum = enabled ? Math.Max(0, height - viewport) : 0;
        if (!enabled)
            Session = null;
        else if (turn is { IsTurning: true } && ReferenceEquals(turn, Session))
            turn.CompleteTurn(maximum);
        else
            Session = new VerticalPageScroll(maximum, 0, 2);

        _step = viewport / 4;
        _translation.Y = -(Session?.Offset ?? 0);
        Child.RenderTransform = enabled ? _translation : Transform.Identity;
        if (_extraHeight != maximum)
        {
            _extraHeight = maximum;
            InvalidateMeasure();
        }
    }

    public VerticalPageScroll.Result Execute(string command, int? wheelTimestamp = null)
    {
        if (Session is null || !IsScrollCommand(command))
            return VerticalPageScroll.Result.Unchanged;

        var direction = command is "ScrollDown" or "ScrollNext"
            ? VerticalPageScroll.Direction.Down : VerticalPageScroll.Direction.Up;
        var result = Session.Step(direction, _step,
            allowTurn: command is "ScrollPrevious" or "ScrollNext", wheelTimestamp: wheelTimestamp);
        if (result == VerticalPageScroll.Result.Scrolled)
            _translation.Y = -Session.Offset;
        return result;
    }

    protected override Size MeasureOverride(Size constraint)
    {
        if (_extraHeight == 0)
            return base.MeasureOverride(constraint);
        Child.Measure(new Size(constraint.Width, constraint.Height + _extraHeight));
        return new Size(Child.DesiredSize.Width, Math.Min(constraint.Height, Child.DesiredSize.Height));
    }

    protected override Size ArrangeOverride(Size size)
    {
        Child.Arrange(new Rect(0, 0, size.Width, size.Height + _extraHeight));
        return size;
    }
}
