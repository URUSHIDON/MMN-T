namespace MangaMeeyaNext;

/// <summary>
/// One vertical scroll session. A new layout or an external seek starts a new session.
/// Distances are in the caller's display units. No clocks or rendering work on the input path.
/// </summary>
public sealed class VerticalPageScroll
{
    public enum Direction { Up, Down }
    public enum Result { Unchanged, Scrolled, PreviousPage, NextPage }

    private readonly int? _edgeDelayInputs;
    private int _topInputs;
    private int _bottomInputs;
    private Result _pending;

    // 原版の進み197/203ms、戻り187/239msの観測に合わせたNextの暫定値。
    private const uint WheelGuardMs = 200;
    private (Direction Direction, int Timestamp)? _wheelTurn;

    public double Offset { get; private set; }
    public double Maximum { get; private set; }
    // 読み始めを0とし、綴じ方向と物理座標の変換は表示側に任せる。
    public int Column { get; private set; }
    public int LastColumn { get; private set; }
    public bool IsTurning => _pending is Result.PreviousPage or Result.NextPage;

    // null = scroll only. Zero requests a turn on the first input beyond the edge.
    public VerticalPageScroll(double maximum, double offset, int? edgeDelayInputs, int lastColumn = 0)
    {
        ValidateMaximum(maximum);
        if (!double.IsFinite(offset) || offset < 0 || offset > maximum)
            throw new ArgumentOutOfRangeException(nameof(offset));
        if (edgeDelayInputs is < 0)
            throw new ArgumentOutOfRangeException(nameof(edgeDelayInputs));

        ArgumentOutOfRangeException.ThrowIfNegative(lastColumn);
        LastColumn = lastColumn;
        Maximum = maximum;
        Offset = offset;
        _edgeDelayInputs = edgeDelayInputs;
    }

    public Result Step(Direction direction, double distance, bool allowTurn = true, int? wheelTimestamp = null)
    {
        if (direction is not (Direction.Up or Direction.Down))
            throw new ArgumentOutOfRangeException(nameof(direction));
        if (!double.IsFinite(distance) || distance <= 0)
            throw new ArgumentOutOfRangeException(nameof(distance));
        if (IsTurning)
            return Result.Unchanged;

        bool down = direction == Direction.Down;
        // ページを送った入力が起点。読込時間を加算せず、連打でも期限を延ばさない。
        // WPFの符号付きミリ秒時刻が一周する場合も差分で扱う。
        if (allowTurn && Maximum > 0 && _wheelTurn is { } turn &&
            turn.Direction == direction && wheelTimestamp is int now &&
            unchecked((uint)(now - turn.Timestamp)) < WheelGuardMs)
            return Result.Unchanged;
        _wheelTurn = null;

        if (down ? Offset < Maximum : Offset > 0)
        {
            Offset = Math.Clamp(Offset + (down ? distance : -distance), 0, Maximum);
            // Reaching an edge consumes this step. A short excursion preserves the count.
            return Result.Scrolled;
        }

        // 同じ見開き内の折り返しはタメを消費せず、ページ送り時の保護も開始しない。
        if (allowTurn && (down ? Column < LastColumn : Column > 0))
        {
            Column += down ? 1 : -1;
            Offset = down ? 0 : Maximum;
            _topInputs = _bottomInputs = 0;
            return Result.Scrolled;
        }

        if (!allowTurn || _edgeDelayInputs is not int delay)
            return Result.Unchanged;

        ref int inputs = ref (down ? ref _bottomInputs : ref _topInputs);
        if (inputs < delay)
        {
            inputs++;
            return Result.Unchanged;
        }

        _wheelTurn = wheelTimestamp is int timestamp ? (direction, timestamp) : null;
        _pending = down ? Result.NextPage : Result.PreviousPage;
        return _pending;
    }

    // Call only when the requested page and its scroll range are available.
    public void CompleteTurn(double maximum, int lastColumn = 0)
    {
        if (!IsTurning)
            throw new InvalidOperationException("ページ移動要求がありません。");
        ValidateMaximum(maximum);
        ArgumentOutOfRangeException.ThrowIfNegative(lastColumn);
        LastColumn = lastColumn;
        Column = _pending == Result.NextPage ? 0 : lastColumn;
        Maximum = maximum;
        Offset = _pending == Result.NextPage ? 0 : maximum;
        _topInputs = _bottomInputs = 0;
        _pending = Result.Unchanged;
    }

    // No destination or cancelled navigation: keep the current position ready to retry.
    public void CancelTurn()
    {
        _pending = Result.Unchanged;
        _wheelTurn = null;
    }

    private static void ValidateMaximum(double maximum)
    {
        if (!double.IsFinite(maximum) || maximum < 0)
            throw new ArgumentOutOfRangeException(nameof(maximum));
    }
}
