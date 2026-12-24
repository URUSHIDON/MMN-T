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

        // 最小有効セグメント（minimumDistanceの25%）の折れ曲がりを保持できるよう、
        // 最大誤差を17%未満に制限しつつ、厳しさ設定で連続的に調整する。
        double epsilon = minimumDistance * 0.17 *
            (1.0 - strictness / 100.0 * 0.65);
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

        // 長い軌跡でも再帰の深さが入力点数に比例しないよう、区間を明示的なスタックで処理する。
        var keep = new bool[points.Count];
        keep[0] = keep[^1] = true;
        var pending = new Stack<(int First, int Last)>();
        pending.Push((0, points.Count - 1));

        while (pending.Count > 0)
        {
            (int first, int last) = pending.Pop();
            if (last <= first + 1)
                continue;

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
                pending.Push((selected, last));
                pending.Push((first, selected));
            }
        }

        var simplified = new List<Point>();
        for (int i = 0; i < points.Count; i++)
            if (keep[i]) simplified.Add(points[i]);
        return simplified;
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
