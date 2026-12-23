using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;

namespace MangaMeeyaNext;

/// <summary>
/// マウス軌跡を4方向または8方向のジェスチャー列へ変換する。
/// </summary>
public static class GesturePathRecognizer
{
    public static string Recognize(
        IReadOnlyList<Point> points,
        GestureSettings settings)
    {
        ArgumentNullException.ThrowIfNull(points);
        ArgumentNullException.ThrowIfNull(settings);
        if (points.Count < 2)
            return string.Empty;

        double minimumDistance = double.IsFinite(settings.MinimumDistance)
            ? Math.Clamp(settings.MinimumDistance, 15, 120)
            : 35;
        double strictness = double.IsFinite(settings.Strictness)
            ? Math.Clamp(settings.Strictness, 0, 100)
            : 65;

        // 最小有効セグメント（minimumDistanceの25%）より十分小さい値に
        // 単純化誤差を制限し、意味のあるL字の折れ曲がりを斜め1本へ潰さない。
        double epsilon = Math.Min(
            18.0 - (strictness / 100.0 * 16.0),
            minimumDistance * 0.15);
        List<Point> simplified = SimplifyPath(points, epsilon);
        var directions = new List<string>();
        for (int i = 1; i < simplified.Count; i++)
        {
            Vector delta = simplified[i] - simplified[i - 1];
            if (delta.Length < minimumDistance * 0.25)
                continue;

            string direction = DirectionFromVector(delta, settings.AllowDiagonal);
            if (directions.Count == 0 || directions[^1] != direction)
                directions.Add(direction);
        }

        return string.Join(">", directions);
    }

    private static List<Point> SimplifyPath(IReadOnlyList<Point> points, double epsilon)
    {
        if (points.Count <= 2)
            return points.ToList();

        var keep = new bool[points.Count];
        keep[0] = keep[^1] = true;
        SimplifySegment(points, 0, points.Count - 1, epsilon, keep);
        return points.Where((_, index) => keep[index]).ToList();
    }

    private static void SimplifySegment(
        IReadOnlyList<Point> points,
        int first,
        int last,
        double epsilon,
        bool[] keep)
    {
        if (last <= first + 1)
            return;

        Vector line = points[last] - points[first];
        double lengthSquared = line.LengthSquared;
        double maxDistance = -1;
        int selected = -1;
        for (int i = first + 1; i < last; i++)
        {
            double distance;
            if (lengthSquared <= double.Epsilon)
            {
                distance = (points[i] - points[first]).Length;
            }
            else
            {
                Vector offset = points[i] - points[first];
                double t = Math.Clamp(
                    (offset.X * line.X + offset.Y * line.Y) / lengthSquared,
                    0,
                    1);
                distance = (points[i] - (points[first] + t * line)).Length;
            }

            if (distance > maxDistance)
            {
                maxDistance = distance;
                selected = i;
            }
        }

        if (maxDistance > epsilon && selected > first)
        {
            keep[selected] = true;
            SimplifySegment(points, first, selected, epsilon, keep);
            SimplifySegment(points, selected, last, epsilon, keep);
        }
    }

    private static string DirectionFromVector(Vector delta, bool allowDiagonal)
    {
        double degrees = Math.Atan2(delta.Y, delta.X) * 180.0 / Math.PI;
        int sector = (int)Math.Round(degrees / (allowDiagonal ? 45.0 : 90.0)) *
            (allowDiagonal ? 1 : 2);
        return (((sector % 8) + 8) % 8) switch
        {
            0 => "R",
            1 => "DR",
            2 => "D",
            3 => "DL",
            4 => "L",
            5 => "UL",
            6 => "U",
            _ => "UR"
        };
    }
}
