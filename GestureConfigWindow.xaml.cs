using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Automation;

namespace MangaMeeyaNext
{
    public partial class GestureConfigWindow : Window
    {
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
            AllowDiagonalCheckBox.IsChecked = settings.AllowDiagonal;

            foreach (var command in CommandCatalog.PointerCommands)
            {
                var row = new Grid { Margin = new Thickness(0, 4, 0, 4) };
                AutomationProperties.SetAutomationId(row, $"GestureBinding_{command.CommandId}_Row");
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(170) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var label = new TextBlock { Text = command.DisplayName, VerticalAlignment = VerticalAlignment.Center };
                var field = new TextBox
                {
                    Text = GestureSettings.FormatGesture(settings.Bindings.FirstOrDefault(x => x.CommandId == command.CommandId)?.Gesture),
                    Height = 30,
                    Padding = new Thickness(6, 4, 6, 4),
                    VerticalContentAlignment = VerticalAlignment.Center,
                    IsReadOnly = true,
                    Focusable = false,
                    Margin = new Thickness(0, 0, 6, 0),
                    ToolTip = "実際に動かして登録します"
                };
                AutomationProperties.SetAutomationId(field, $"GestureBinding_{command.CommandId}_TextBox");
                AutomationProperties.SetName(field, command.DisplayName);
                var registerButton = new Button
                {
                    Content = "動きを登録",
                    MinWidth = 88,
                    Padding = new Thickness(6, 3, 6, 3),
                    Margin = new Thickness(0, 0, 4, 0)
                };
                AutomationProperties.SetAutomationId(registerButton, $"GestureBinding_{command.CommandId}_RegisterButton");
                AutomationProperties.SetName(registerButton, $"{command.DisplayName}の動きを登録");
                registerButton.Click += (sender, e) => RegisterGesture(command.CommandId, field);
                var clearButton = new Button
                {
                    Content = "消去",
                    MinWidth = 48,
                    Padding = new Thickness(5, 3, 5, 3)
                };
                AutomationProperties.SetAutomationId(clearButton, $"GestureBinding_{command.CommandId}_ClearButton");
                AutomationProperties.SetName(clearButton, $"{command.DisplayName}の割り当てを消去");
                clearButton.Click += (sender, e) => field.Text = "";
                Grid.SetColumn(field, 1);
                Grid.SetColumn(registerButton, 2);
                Grid.SetColumn(clearButton, 3);
                row.Children.Add(label);
                row.Children.Add(field);
                row.Children.Add(registerButton);
                row.Children.Add(clearButton);
                BindingsPanel.Children.Add(row);
                _fields[command.CommandId] = field;
            }

            Loaded += (_, _) => ShowExistingConflicts();
        }

        private void ShowExistingConflicts()
        {
            var conflicts = GestureSettings.FindConflicts(_settings.Bindings);
            if (conflicts.Count == 0) return;

            string details = string.Join(Environment.NewLine, conflicts.Select(conflict =>
                $"・{GestureSettings.FormatGesture(conflict.Gesture)}: " +
                $"{CommandCatalog.Find(conflict.FirstCommandId)?.DisplayName ?? conflict.FirstCommandId} / " +
                $"{CommandCatalog.Find(conflict.ConflictingCommandId)?.DisplayName ?? conflict.ConflictingCommandId}"));
            MessageBox.Show(
                this,
                "gestures.json に重複したジェスチャー割り当てがあります。設定値は自動変更していません。\n" +
                "重複を解消してから保存してください。\n\n" + details,
                "既存のジェスチャー割り当ての重複",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
        }

        private void RegisterGesture(string commandId, TextBox field)
        {
            var dialog = new GestureCaptureWindow(SensitivitySlider.Value, StrictnessSlider.Value, AllowDiagonalCheckBox.IsChecked == true, TriggerButtonCombo.SelectedValue?.ToString() ?? "Right")
            {
                Owner = this,
                Title = $"ジェスチャー登録：{CommandCatalog.Find(commandId)?.DisplayName ?? commandId}"
            };
            if (dialog.ShowDialog() == true && !string.IsNullOrWhiteSpace(dialog.CapturedGesture))
                field.Text = dialog.CapturedGesture;
        }

        private void SaveButton_Click(object sender, RoutedEventArgs e)
        {
            var assigned = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var item in _fields)
            {
                string gesture = GestureSettings.ParseGesture(item.Value.Text);
                if (!GestureSettings.IsValidGesture(gesture))
                {
                    MessageBox.Show("ジェスチャーの認識結果が正しくありません。登録し直してください。",
                        "入力エラー", MessageBoxButton.OK, MessageBoxImage.Warning);
                    return;
                }
                if (gesture.Length > 0 && assigned.TryGetValue(gesture, out string? otherCommand))
                {
                    MessageBox.Show(
                        $"同じ動き「{gesture}」が「{CommandCatalog.Find(otherCommand)?.DisplayName ?? otherCommand}」にも割り当てられています。\n別の動きを登録するか、片方を消去してください。",
                        "重複した割り当て", MessageBoxButton.OK, MessageBoxImage.Warning);
                    return;
                }
                if (gesture.Length > 0) assigned[gesture] = item.Key;
            }

            var result = new GestureSettings
            {
                Enabled = EnabledCheckBox.IsChecked == true,
                TriggerButton = TriggerButtonCombo.SelectedValue?.ToString() ?? "Right",
                MinimumDistance = SensitivitySlider.Value,
                Strictness = StrictnessSlider.Value,
                ShowTrail = ShowTrailCheckBox.IsChecked == true,
                ShowRecognizedDirections = ShowDirectionsCheckBox.IsChecked == true,
                AllowDiagonal = AllowDiagonalCheckBox.IsChecked == true,
                Bindings = CommandCatalog.PointerCommands.Select(command => new GestureBindingSetting
                {
                    CommandId = command.CommandId,
                    Gesture = GestureSettings.ParseGesture(_fields[command.CommandId].Text)
                }).ToList()
            };
            result.Normalize();
            ResultSettings = result;
            DialogResult = true;
        }
    }
}
