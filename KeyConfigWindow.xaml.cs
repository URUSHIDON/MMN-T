using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace MangaMeeyaNext
{
    public partial class KeyConfigWindow : Window
    {
        private readonly KeyConfigSettings _settings;
        private readonly Dictionary<string, TextBox[]> _keyFields = new();
        private readonly Dictionary<string, string[]> _capturedKeys = new();

        private static readonly (string Id, string Name)[] Commands =
        {
            ("PreviousPage", "前のページ"),
            ("NextPage", "次のページ"),
            ("FirstPage", "最初のページ"),
            ("LastPage", "最後のページ"),
            ("ZoomIn", "拡大"),
            ("ZoomOut", "縮小"),
            ("FitWindow", "ウィンドウに合わせる"),
            ("FitWidth", "幅に合わせる"),
            ("FitHeight", "高さに合わせる"),
            ("OriginalSize", "原寸表示")
        };

        public KeyConfigSettings? ResultSettings { get; private set; }

        public KeyConfigWindow(KeyConfigSettings settings)
        {
            InitializeComponent();
            _settings = settings;
            BuildKeyboardBindingRows();

            string[] actions = { "None", "PreviousPage", "NextPage", "FirstPage", "LastPage", "ZoomIn", "ZoomOut", "FitWindow", "FitWidth", "FitHeight", "OriginalSize" };
            WheelUpCombo.ItemsSource = actions;
            WheelDownCombo.ItemsSource = actions;
            CtrlWheelUpCombo.ItemsSource = actions;
            CtrlWheelDownCombo.ItemsSource = actions;
            WheelUpCombo.SelectedItem = settings.WheelUpAction;
            WheelDownCombo.SelectedItem = settings.WheelDownAction;
            CtrlWheelUpCombo.SelectedItem = settings.CtrlWheelUpAction;
            CtrlWheelDownCombo.SelectedItem = settings.CtrlWheelDownAction;
        }

        private void BuildKeyboardBindingRows()
        {
            foreach (var command in Commands)
            {
                string stored = _settings.KeyboardBindings
                    .FirstOrDefault(x => x.CommandId == command.Id)?.Gestures ?? "";
                var values = stored.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                    .Take(3).ToArray();
                var slots = new string[3];
                Array.Copy(values, slots, values.Length);
                _capturedKeys[command.Id] = slots;

                var row = new Grid { Margin = new Thickness(0, 3, 0, 3) };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(145) });
                for (int i = 0; i < 3; i++)
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(48) });

                var label = new TextBlock
                {
                    Text = command.Name,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 8, 0)
                };
                row.Children.Add(label);

                var fields = new TextBox[3];
                for (int i = 0; i < 3; i++)
                {
                    int slot = i;
                    var field = new TextBox
                    {
                        IsReadOnly = true,
                        Focusable = true,
                        Height = 30,
                        Margin = new Thickness(3, 0, 3, 0),
                        Padding = new Thickness(5, 4, 5, 4),
                        VerticalContentAlignment = VerticalAlignment.Center,
                        Text = FormatForDisplay(slots[i]),
                        ToolTip = "クリックしてから割り当てたいキーを押してください"
                    };
                    Grid.SetColumn(field, i + 1);
                    field.PreviewKeyDown += (sender, e) => CaptureKey(command.Id, slot, field, e);
                    field.GotKeyboardFocus += (sender, e) =>
                    {
                        field.BorderBrush = SystemColors.HighlightBrush;
                        field.BorderThickness = new Thickness(2);
                    };
                    field.LostKeyboardFocus += (sender, e) =>
                    {
                        field.ClearValue(Border.BorderBrushProperty);
                        field.ClearValue(Border.BorderThicknessProperty);
                    };
                    row.Children.Add(field);
                    fields[i] = field;
                }

                var clearButton = new Button
                {
                    Content = "消去",
                    Padding = new Thickness(3, 2, 3, 2),
                    Margin = new Thickness(2, 0, 0, 0),
                    ToolTip = "この欄の割り当てを解除"
                };
                Grid.SetColumn(clearButton, 4);
                clearButton.Click += (sender, e) =>
                {
                    _capturedKeys[command.Id][Array.IndexOf(fields, fields.FirstOrDefault(f => f.IsKeyboardFocusWithin) ?? fields[0])] = "";
                    // フォーカス中の欄がなければ、直前にフォーカスした欄を消去する。
                    int focused = Array.FindIndex(fields, f => f.IsKeyboardFocusWithin);
                    if (focused >= 0)
                    {
                        _capturedKeys[command.Id][focused] = "";
                        fields[focused].Text = "未設定";
                    }
                    else
                    {
                        _capturedKeys[command.Id][0] = "";
                        fields[0].Text = "未設定";
                    }
                };
                row.Children.Add(clearButton);

                _keyFields[command.Id] = fields;
                KeyboardBindingsPanel.Children.Add(row);
            }
        }

        private void CaptureKey(string commandId, int slot, TextBox field, KeyEventArgs e)
        {
            e.Handled = true;
            Key key = e.Key == Key.System ? e.SystemKey : e.Key;

            if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftShift or Key.RightShift
                or Key.LeftAlt or Key.RightAlt or Key.LWin or Key.RWin)
            {
                field.Text = "キーを押してください…";
                return;
            }

            ModifierKeys modifiers = Keyboard.Modifiers;
            string modifierText = "";
            if ((modifiers & ModifierKeys.Control) != 0) modifierText += "Ctrl+";
            if ((modifiers & ModifierKeys.Shift) != 0) modifierText += "Shift+";
            if ((modifiers & ModifierKeys.Alt) != 0) modifierText += "Alt+";
            if ((modifiers & ModifierKeys.Windows) != 0) modifierText += "Win+";

            string canonical = modifierText + key;
            if (!KeyConfigSettings.TryParseGesture(canonical, out _))
            {
                field.Text = "このキーは未対応";
                return;
            }

            _capturedKeys[commandId][slot] = canonical;
            field.Text = FormatForDisplay(canonical);
            Keyboard.Focus(field);
        }

        private static string FormatForDisplay(string? gestureText)
        {
            if (string.IsNullOrWhiteSpace(gestureText)) return "未設定";
            if (!KeyConfigSettings.TryParseGesture(gestureText, out var gesture) || gesture == null)
                return gestureText;

            string key = gesture.Key switch
            {
                >= Key.D0 and <= Key.D9 => ((int)gesture.Key - (int)Key.D0).ToString(),
                >= Key.NumPad0 and <= Key.NumPad9 => "テンキー " + ((int)gesture.Key - (int)Key.NumPad0),
                Key.Add => "テンキー ＋",
                Key.Subtract => "テンキー －",
                Key.OemPlus => "＋",
                Key.OemMinus => "－",
                Key.PageUp => "PageUp",
                Key.PageDown => "PageDown",
                _ => gesture.Key.ToString()
            };

            string prefix = "";
            if ((gesture.Modifiers & ModifierKeys.Control) != 0) prefix += "Ctrl+";
            if ((gesture.Modifiers & ModifierKeys.Shift) != 0) prefix += "Shift+";
            if ((gesture.Modifiers & ModifierKeys.Alt) != 0) prefix += "Alt+";
            if ((gesture.Modifiers & ModifierKeys.Windows) != 0) prefix += "Win+";
            return prefix + key;
        }

        private void SaveButton_Click(object sender, RoutedEventArgs e)
        {
            var result = new KeyConfigSettings
            {
                KeyboardBindings = Commands.Select(command => new KeyBindingSetting
                {
                    CommandId = command.Id,
                    Gestures = string.Join(";", _capturedKeys[command.Id].Where(x => !string.IsNullOrWhiteSpace(x)))
                }).ToList(),
                WheelUpAction = WheelUpCombo.SelectedItem?.ToString() ?? "PreviousPage",
                WheelDownAction = WheelDownCombo.SelectedItem?.ToString() ?? "NextPage",
                CtrlWheelUpAction = CtrlWheelUpCombo.SelectedItem?.ToString() ?? "ZoomIn",
                CtrlWheelDownAction = CtrlWheelDownCombo.SelectedItem?.ToString() ?? "ZoomOut"
            };

            result.Normalize();
            ResultSettings = result;
            DialogResult = true;
        }
    }
}
