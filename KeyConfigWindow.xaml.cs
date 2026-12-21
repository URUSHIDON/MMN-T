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
        private readonly Dictionary<string, string[]> _capturedKeys = new();
        private readonly Dictionary<string, int> _lastFocusedSlot = new();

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

        private sealed class ActionOption
        {
            public string Id { get; init; } = "None";
            public string Name { get; init; } = "何もしない";
        }

        private static readonly ActionOption[] ActionOptions =
        {
            new() { Id = "None", Name = "何もしない" },
            new() { Id = "PreviousPage", Name = "前のページ" },
            new() { Id = "NextPage", Name = "次のページ" },
            new() { Id = "FirstPage", Name = "最初のページ" },
            new() { Id = "LastPage", Name = "最後のページ" },
            new() { Id = "ZoomIn", Name = "拡大" },
            new() { Id = "ZoomOut", Name = "縮小" },
            new() { Id = "FitWindow", Name = "ウィンドウに合わせる" },
            new() { Id = "FitWidth", Name = "幅に合わせる" },
            new() { Id = "FitHeight", Name = "高さに合わせる" },
            new() { Id = "OriginalSize", Name = "原寸表示" }
        };

        private static void ConfigureActionCombo(ComboBox combo, string selectedId)
        {
            combo.ItemsSource = ActionOptions;
            combo.DisplayMemberPath = nameof(ActionOption.Name);
            combo.SelectedValuePath = nameof(ActionOption.Id);
            combo.SelectedValue = selectedId;
        }

        public KeyConfigWindow(KeyConfigSettings settings)
        {
            InitializeComponent();
            _settings = settings;
            BuildKeyboardBindingRows();

            ConfigureActionCombo(WheelUpCombo, settings.WheelUpAction);
            ConfigureActionCombo(WheelDownCombo, settings.WheelDownAction);
            ConfigureActionCombo(CtrlWheelUpCombo, settings.CtrlWheelUpAction);
            ConfigureActionCombo(CtrlWheelDownCombo, settings.CtrlWheelDownAction);
            ConfigureActionCombo(LeftButtonCombo, settings.LeftButtonAction);
            ConfigureActionCombo(RightButtonCombo, settings.RightButtonAction);
            ConfigureActionCombo(MiddleButtonCombo, settings.MiddleButtonAction);
        }

        private void BuildKeyboardBindingRows()
        {
            foreach (var command in Commands)
            {
                string stored = _settings.KeyboardBindings
                    .FirstOrDefault(x => x.CommandId == command.Id)?.Gestures ?? "";
                var values = stored.Split(';', StringSplitOptions.TrimEntries)
                    .Take(3).ToArray();
                var slots = new string[3];
                Array.Copy(values, slots, values.Length);
                _capturedKeys[command.Id] = slots;
                _lastFocusedSlot[command.Id] = 0;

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
                        _lastFocusedSlot[command.Id] = slot;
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
                    // ボタンを押すと欄からフォーカスが外れるため、最後に選択した欄を消去する。
                    int selected = _lastFocusedSlot[command.Id];
                    _capturedKeys[command.Id][selected] = "";
                    fields[selected].Text = "未設定";
                };
                row.Children.Add(clearButton);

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
        }

        private static string FormatForDisplay(string? gestureText)
        {
            if (string.IsNullOrWhiteSpace(gestureText)) return "未設定";
            if (!KeyConfigSettings.TryParseGesture(gestureText, out var gesture) || gesture == null)
                return gestureText;

            int keyCode = (int)gesture.Key;
            string key;
            if (keyCode >= (int)Key.D0 && keyCode <= (int)Key.D9)
                key = (keyCode - (int)Key.D0).ToString();
            else if (keyCode >= (int)Key.NumPad0 && keyCode <= (int)Key.NumPad9)
                key = "テンキー " + (keyCode - (int)Key.NumPad0);
            else
                key = gesture.Key switch
                {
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
                    Gestures = _capturedKeys[command.Id].All(string.IsNullOrWhiteSpace)
                        ? ""
                        : string.Join(";", _capturedKeys[command.Id])
                }).ToList(),
                WheelUpAction = WheelUpCombo.SelectedValue?.ToString() ?? "PreviousPage",
                WheelDownAction = WheelDownCombo.SelectedValue?.ToString() ?? "NextPage",
                CtrlWheelUpAction = CtrlWheelUpCombo.SelectedValue?.ToString() ?? "ZoomIn",
                CtrlWheelDownAction = CtrlWheelDownCombo.SelectedValue?.ToString() ?? "ZoomOut",
                LeftButtonAction = LeftButtonCombo.SelectedValue?.ToString() ?? "None",
                RightButtonAction = RightButtonCombo.SelectedValue?.ToString() ?? "None",
                MiddleButtonAction = MiddleButtonCombo.SelectedValue?.ToString() ?? "None"
            };

            result.Normalize();
            ResultSettings = result;
            DialogResult = true;
        }
    }
}
