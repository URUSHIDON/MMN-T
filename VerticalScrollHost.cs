using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace MangaMeeyaNext;

/// <summary>Arrange the page surface at its full height. Only the viewport clips it.</summary>
public sealed class VerticalScrollHost : Decorator
{
    private readonly TranslateTransform _translation = new();
    private double _extraHeight;
    private double _extraWidth;
    private double _columnWidth;
    private bool _rightToLeft;
    private double _step;
    public VerticalPageScroll? Session { get; private set; }

    public static bool IsScrollCommand(string? id) =>
        id is "ScrollUp" or "ScrollDown" or "ScrollPrevious" or "ScrollNext";

    public static bool IsAssigned(KeyConfigSettings keys, GestureSettings gestures, bool turnsOnly = false)
    {
        bool Matches(string? id) => turnsOnly ? id is "ScrollPrevious" or "ScrollNext" : IsScrollCommand(id);
        return Matches(keys.WheelUpAction) || Matches(keys.WheelDownAction) ||
            Matches(keys.CtrlWheelUpAction) || Matches(keys.CtrlWheelDownAction) ||
            Matches(keys.LeftButtonAction) || Matches(keys.MiddleButtonAction) ||
            Matches(keys.RightButtonAction) || Matches(keys.XButton1Action) ||
            Matches(keys.XButton2Action) ||
            keys.KeyboardBindings.Any(x => Matches(x.CommandId) && !string.IsNullOrWhiteSpace(x.Gestures)) ||
            (gestures.Enabled && gestures.Bindings.Any(x => Matches(x.CommandId) && !string.IsNullOrWhiteSpace(x.Gesture)));
    }

    public void SetPage(double height, double viewport, bool enabled, VerticalPageScroll? turn = null,
        double spreadWidth = 0, double viewportWidth = 0, bool rightToLeft = true)
    {
        if (!double.IsFinite(height) || height < 0 || !double.IsFinite(viewport) || viewport <= 0)
            throw new ArgumentOutOfRangeException(nameof(height));

        if (!double.IsFinite(spreadWidth) || spreadWidth < 0 ||
            !double.IsFinite(viewportWidth) || viewportWidth < 0 || (spreadWidth > 0 && viewportWidth == 0))
            throw new ArgumentOutOfRangeException(nameof(viewportWidth));

        // 幅合わせの浮動小数点誤差で余分な折り返しが発生しないようにする。
        double extraWidth = enabled && spreadWidth - viewportWidth > 0.01 ? spreadWidth - viewportWidth : 0;
        int lastColumn = extraWidth > 0 ? checked((int)Math.Ceiling(extraWidth / viewportWidth)) : 0;
        _columnWidth = viewportWidth;
        _rightToLeft = rightToLeft;
        double maximum = enabled ? Math.Max(0, height - viewport) : 0;
        if (!enabled)
            Session = null;
        else if (turn is { IsTurning: true } && ReferenceEquals(turn, Session))
            turn.CompleteTurn(maximum, lastColumn);
        else
            Session = new VerticalPageScroll(maximum, 0, 2, lastColumn);

        _step = viewport / 4;
        if (_extraHeight != maximum || _extraWidth != extraWidth)
        {
            _extraHeight = maximum;
            _extraWidth = extraWidth;
            InvalidateMeasure();
        }
        ApplyOffset();
        Child.RenderTransform = enabled ? _translation : Transform.Identity;
    }

    private void ApplyOffset()
    {
        double distance = Math.Min(_extraWidth, (Session?.Column ?? 0) * _columnWidth);
        _translation.X = _rightToLeft ? distance - _extraWidth : -distance;
        _translation.Y = -(Session?.Offset ?? 0);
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
            ApplyOffset();
        return result;
    }

    protected override Size MeasureOverride(Size constraint)
    {
        if (_extraHeight == 0 && _extraWidth == 0)
            return base.MeasureOverride(constraint);
        Child.Measure(new Size(constraint.Width + _extraWidth, constraint.Height + _extraHeight));
        return new Size(Math.Min(constraint.Width, Child.DesiredSize.Width), Math.Min(constraint.Height, Child.DesiredSize.Height));
    }

    protected override Size ArrangeOverride(Size size)
    {
        Child.Arrange(new Rect(0, 0, size.Width + _extraWidth, size.Height + _extraHeight));
        return size;
    }
}
