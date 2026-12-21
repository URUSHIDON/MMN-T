using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;

namespace MangaMeeyaNext
{
    public partial class GestureCaptureWindow : Window
    {
        private readonly double _minimumDistance;
        private readonly double _strictness;
        private readonly bool _allowDiagonal;
        private readonly MouseButton _triggerButton;
        private readonly List<Point> _points = new();
        private bool _capturing;
        public string? CapturedGesture { get; private set; }

        public GestureCaptureWindow(double minimumDistance, double strictness, bool allowDiagonal, string triggerButton)
        {
            InitializeComponent();
            _minimumDistance = minimumDistance;
            _strictness = strictness;
            _allowDiagonal = allowDiagonal;
            _triggerButton = triggerButton == "Middle" ? MouseButton.Middle : MouseButton.Right;
        }

        private void CaptureArea_MouseDown(object sender, MouseButtonEventArgs e)
        {
            if (e.ChangedButton != _triggerButton) return;
            _points.Clear();
            CaptureTrail.Points.Clear();
            CapturedGesture = null;
            AcceptButton.IsEnabled = false;
            ResultText.Text = "認識結果：動きを記録中…";
            HintText.Visibility = Visibility.Collapsed;
            _capturing = true;
            _points.Add(e.GetPosition(CaptureArea));
            CaptureArea.CaptureMouse();
            e.Handled = true;
        }

        private void CaptureArea_MouseMove(object sender, MouseEventArgs e)
        {
            if (!_capturing) return;
            Point point = e.GetPosition(CaptureArea);
            if (_points.Count == 0 || (point - _points[^1]).Length >= 2.5)
                _points.Add(point);
            CaptureTrail.Points = new PointCollection(_points);
            string current = Recognize(_points);
            ResultText.Text = string.IsNullOrEmpty(current)
                ? "認識結果：動きを記録中…"
                : $"認識結果：{GestureSettings.FormatGesture(current)}";
            e.Handled = true;
        }

        private void CaptureArea_MouseUp(object sender, MouseButtonEventArgs e)
        {
            if (!_capturing || e.ChangedButton != _triggerButton) return;
            Point point = e.GetPosition(CaptureArea);
            if (_points.Count == 0 || (point - _points[^1]).Length >= 1)
                _points.Add(point);
            _capturing = false;
            if (CaptureArea.IsMouseCaptured) CaptureArea.ReleaseMouseCapture();

            string gesture = GetPathLength(_points) >= _minimumDistance
                ? Recognize(_points) : string.Empty;
            CapturedGesture = string.IsNullOrEmpty(gesture) ? null : gesture;
            AcceptButton.IsEnabled = CapturedGesture != null;
            ResultText.Text = CapturedGesture == null
                ? "認識結果：動きが短すぎるか、認識できません。もう一度試してください。"
                : $"認識結果：{GestureSettings.FormatGesture(CapturedGesture)}";
            e.Handled = true;
        }

        private void RetryButton_Click(object sender, RoutedEventArgs e)
        {
            _capturing = false;
            if (CaptureArea.IsMouseCaptured) CaptureArea.ReleaseMouseCapture();
            _points.Clear();
            CaptureTrail.Points.Clear();
            CapturedGesture = null;
            AcceptButton.IsEnabled = false;
            ResultText.Text = "認識結果：未登録";
            HintText.Visibility = Visibility.Visible;
        }

        private void AcceptButton_Click(object sender, RoutedEventArgs e)
        {
            if (CapturedGesture == null) return;
            DialogResult = true;
        }

        private string Recognize(IReadOnlyList<Point> points)
        {
            if (points.Count < 2) return string.Empty;
            double epsilon = 18.0 - (_strictness / 100.0 * 16.0);
            List<Point> simplified = Simplify(points, epsilon);
            var directions = new List<string>();
            for (int i = 1; i < simplified.Count; i++)
            {
                Vector delta = simplified[i] - simplified[i - 1];
                if (delta.Length < _minimumDistance * 0.25) continue;
                string direction = DirectionFromVector(delta, _allowDiagonal);
                if (directions.Count == 0 || directions[^1] != direction)
                    directions.Add(direction);
            }
            return string.Join(">", directions);
        }

        private static double GetPathLength(IReadOnlyList<Point> points)
        {
            double length = 0;
            for (int i = 1; i < points.Count; i++)
                length += (points[i] - points[i - 1]).Length;
            return length;
        }

        private static List<Point> Simplify(IReadOnlyList<Point> points, double epsilon)
        {
            if (points.Count <= 2) return points.ToList();
            var keep = new bool[points.Count];
            keep[0] = keep[^1] = true;
            SimplifySegment(points, 0, points.Count - 1, epsilon, keep);
            return points.Where((point, index) => keep[index]).ToList();
        }

        private static void SimplifySegment(IReadOnlyList<Point> points, int first, int last, double epsilon, bool[] keep)
        {
            if (last <= first + 1) return;
            Vector line = points[last] - points[first];
            double lengthSquared = line.LengthSquared;
            double maxDistance = -1;
            int selected = -1;
            for (int i = first + 1; i < last; i++)
            {
                double distance;
                if (lengthSquared <= double.Epsilon)
                    distance = (points[i] - points[first]).Length;
                else
                {
                    Vector offset = points[i] - points[first];
                    double t = Math.Clamp((offset.X * line.X + offset.Y * line.Y) / lengthSquared, 0, 1);
                    distance = (points[i] - (points[first] + t * line)).Length;
                }
                if (distance > maxDistance) { maxDistance = distance; selected = i; }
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
            int sector = (int)Math.Round(degrees / (allowDiagonal ? 45.0 : 90.0)) * (allowDiagonal ? 1 : 2);
            return (((sector % 8) + 8) % 8) switch
            {
                0 => "R", 1 => "DR", 2 => "D", 3 => "DL",
                4 => "L", 5 => "UL", 6 => "U", _ => "UR"
            };
        }
    }
}
