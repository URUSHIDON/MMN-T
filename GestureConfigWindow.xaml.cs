using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;

namespace MangaMeeyaNext
{
    public partial class GestureConfigWindow : Window
    {
        private static readonly (string Id, string Name)[] Commands =
        {
            ("NextPage", "次のページ"),
            ("PreviousPage", "前のページ"),
            ("FirstPage", "最初のページ"),
            ("LastPage", "最後のページ"),
            ("ZoomIn", "拡大"),
            ("ZoomOut", "縮小"),
            ("FitWindow", "ウィンドウに合わせる"),
            ("OriginalSize", "原寸表示")
        };

        private readonly Dictionary<string, TextBox> _fields = new();
        private readonly GestureSettings _settings;
        public GestureSettings? ResultSettings { get; private set; }

        public GestureConfigWindow(GestureSettings settings)
        {
            InitializeComponent();
            _settings = settings;
            EnabledCheckBox.IsChecked = settings.Enabled;
            TriggerButtonCombo.ItemsSource = new[]
            {
                new { Id = "Right", Name = "右ボタン" },
                new { Id = "Middle", Name = "中ボタン（ホイール押下）" }
            };
            TriggerButtonCombo.DisplayMemberPath = "Name";
            TriggerButtonCombo.SelectedValuePath = "Id";
            TriggerButtonCombo.SelectedValue = settings.TriggerButton;
            SensitivitySlider.Value = settings.MinimumDistance;
            StrictnessSlider.Value = settings.Strictness;
            ShowTrailCheckBox.IsChecked = settings.ShowTrail;
            ShowDirectionsCheckBox.IsChecked = settings.ShowRecognizedDirections;

            foreach (var command in Commands)
            {
                var row = new Grid { Margin = new Thickness(0, 3, 0, 3) };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(170) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                var label = new TextBlock { Text = command.Name, VerticalAlignment = VerticalAlignment.Center };
                var field = new TextBox
                {
                    Text = settings.Bindings.FirstOrDefault(x => x.CommandId == command.Id)?.Gesture ?? "",
                    Height = 30,
                    Padding = new Thickness(6, 4, 6, 4),
                    VerticalContentAlignment = VerticalAlignment.Center,
                    ToolTip = "例：L、UR、L>D"
                };
                Grid.SetColumn(field, 1);
                row.Children.Add(label);
                row.Children.Add(field);
                BindingsPanel.Children.Add(row);
                _fields[command.Id] = field;
            }
        }

        private void SaveButton_Click(object sender, RoutedEventArgs e)
        {
            foreach (var item in _fields)
            {
                if (!GestureSettings.IsValidGesture(item.Value.Text))
                {
                    MessageBox.Show(
                        $"「{Commands.First(x => x.Id == item.Key).Name}」の方向指定を確認してください。例：L、UR、L>D",
                        "入力エラー", MessageBoxButton.OK, MessageBoxImage.Warning);
                    item.Value.Focus();
                    return;
                }
            }

            var result = new GestureSettings
            {
                Enabled = EnabledCheckBox.IsChecked == true,
                TriggerButton = TriggerButtonCombo.SelectedValue?.ToString() ?? "Right",
                MinimumDistance = SensitivitySlider.Value,
                Strictness = StrictnessSlider.Value,
                ShowTrail = ShowTrailCheckBox.IsChecked == true,
                ShowRecognizedDirections = ShowDirectionsCheckBox.IsChecked == true,
                Bindings = Commands.Select(command => new GestureBindingSetting
                {
                    CommandId = command.Id,
                    Gesture = _fields[command.Id].Text.Trim().ToUpperInvariant()
                }).ToList()
            };
            result.Normalize();
            ResultSettings = result;
            DialogResult = true;
        }
    }
}
