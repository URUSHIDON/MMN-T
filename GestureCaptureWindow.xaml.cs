using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;

namespace MangaMeeyaNext
{
    public partial class GestureCaptureWindow : Window
    {
        private readonly double _minimumDistance;
        private readonly GestureSettings _recognitionSettings;
        private readonly MouseButton _triggerButton;
        private readonly List<Point> _points = new();
        private readonly PointCollection _captureTrailPoints = new();
        private int _lastPreviewPointCount;
        private bool _capturing;
        public string? CapturedGesture { get; private set; }

        public GestureCaptureWindow(double minimumDistance, double strictness, bool allowDiagonal, string triggerButton)
        {
            InitializeComponent();
            CaptureTrail.Points = _captureTrailPoints;
            _minimumDistance = minimumDistance;
            _recognitionSettings = new GestureSettings
            {
                MinimumDistance = minimumDistance,
                Strictness = strictness,
                AllowDiagonal = allowDiagonal
            };
            _triggerButton = triggerButton == "Middle" ? MouseButton.Middle : MouseButton.Right;
        }

        private void CaptureArea_MouseDown(object sender, MouseButtonEventArgs e)
        {
            if (e.ChangedButton != _triggerButton) return;
            _points.Clear();
            _captureTrailPoints.Clear();
            _lastPreviewPointCount = 0;
            CapturedGesture = null;
            AcceptButton.IsEnabled = false;
            ResultText.Text = "認識結果：動きを記録中…";
            HintText.Visibility = Visibility.Collapsed;
            _capturing = true;
            Point start = e.GetPosition(CaptureArea);
            _points.Add(start);
            _captureTrailPoints.Add(start);
            CaptureArea.CaptureMouse();
            e.Handled = true;
        }

        private void CaptureArea_MouseMove(object sender, MouseEventArgs e)
        {
            if (!_capturing) return;
            Point point = e.GetPosition(CaptureArea);
            if (_points.Count == 0 || (point - _points[^1]).Length >= 2.5)
            {
                _points.Add(point);
                _captureTrailPoints.Add(point);
            }
            if (GesturePreviewThrottle.ShouldRefresh(_lastPreviewPointCount, _points.Count))
            {
                string current = Recognize(_points);
                ResultText.Text = string.IsNullOrEmpty(current)
                    ? "認識結果：動きを記録中…"
                    : $"認識結果：{GestureSettings.FormatGesture(current)}";
                _lastPreviewPointCount = _points.Count;
            }
            e.Handled = true;
        }

        private void CaptureArea_MouseUp(object sender, MouseButtonEventArgs e)
        {
            if (!_capturing || e.ChangedButton != _triggerButton) return;
            Point point = e.GetPosition(CaptureArea);
            if (_points.Count == 0 || (point - _points[^1]).Length >= 1)
            {
                _points.Add(point);
                _captureTrailPoints.Add(point);
            }
            _capturing = false;
            _lastPreviewPointCount = 0;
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
            _captureTrailPoints.Clear();
            _lastPreviewPointCount = 0;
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

        private string Recognize(IReadOnlyList<Point> points) =>
            GesturePathRecognizer.Recognize(points, _recognitionSettings);

        private static double GetPathLength(IReadOnlyList<Point> points)
        {
            double length = 0;
            for (int i = 1; i < points.Count; i++)
                length += (points[i] - points[i - 1]).Length;
            return length;
        }

    }
}
