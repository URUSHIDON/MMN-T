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

        public KeyConfigSettings? ResultSettings { get; private set; }

        private sealed class ActionOption
        {
            public string Id { get; init; } = "None";
            public string Name { get; init; } = "何もしない";
        }

        private static readonly ActionOption[] ActionOptions =
            new[]
            {
                new ActionOption { Id = "None", Name = "何もしない" }
            }
            .Concat(CommandCatalog.PointerCommands.Select(command => new ActionOption
            {
                Id = command.CommandId,
                Name = command.DisplayName
            }))
            .ToArray();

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
            ConfigureActionCombo(XButton1Combo, settings.XButton1Action);
            ConfigureActionCombo(XButton2Combo, settings.XButton2Action);
            Loaded += (_, _) => ShowExistingConflicts();
        }

        private void ShowExistingConflicts()
        {
            var conflicts = KeyConfigSettings.FindConflicts(_settings.KeyboardBindings);
            if (conflicts.Count == 0) return;

            string details = string.Join(Environment.NewLine, conflicts.Select(conflict =>
                $"・{conflict.Gesture}: {GetCommandDisplayName(conflict.FirstCommandId)} / " +
                $"{GetCommandDisplayName(conflict.ConflictingCommandId)}"));
            MessageBox.Show(
                this,
                "keyconfig.json に重複したキー割り当てがあります。設定値は自動変更していません。\n" +
                "重複を解消してから保存してください。\n\n" + details,
                "既存のキー割り当ての重複",
                MessageBoxButton.OK,
                MessageBoxImage.Warning);
        }

        private void BuildKeyboardBindingRows()
        {
            foreach (var command in CommandCatalog.KeyboardCommands)
            {
                string stored = _settings.KeyboardBindings
                    .FirstOrDefault(x => x.CommandId == command.CommandId)?.Gestures ?? "";
                var values = stored.Split(';', StringSplitOptions.TrimEntries)
                    .Take(3).ToArray();
                var slots = new string[3];
                Array.Copy(values, slots, values.Length);
                _capturedKeys[command.CommandId] = slots;
                _lastFocusedSlot[command.CommandId] = 0;

                var row = new Grid { Margin = new Thickness(0, 3, 0, 3) };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(145) });
                for (int i = 0; i < 3; i++)
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(48) });

                var label = new TextBlock
                {
                    Text = command.DisplayName,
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
                    field.PreviewKeyDown += (sender, e) => CaptureKey(command.CommandId, slot, field, e);
                    field.GotKeyboardFocus += (sender, e) =>
                    {
                        _lastFocusedSlot[command.CommandId] = slot;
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
                    int selected = _lastFocusedSlot[command.CommandId];
                    _capturedKeys[command.CommandId][selected] = "";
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

        private static string GetCommandDisplayName(string commandId) =>
            commandId switch
            {
                "__reserved.ToggleMenuBar" => "メニューバー表示切替（Ctrl+Shift+M・固定操作）",
                "__reserved.ToggleToolBar" => "ツールバー表示切替（Ctrl+Shift+T・固定操作）",
                "__reserved.ToggleFullScreen" => "全画面表示切替（F11・固定操作）",
                "__reserved.ExitFullScreen" => "全画面解除（Esc・固定操作）",
                _ => CommandCatalog.Find(commandId)?.DisplayName ?? commandId
            };

        private void SaveButton_Click(object sender, RoutedEventArgs e)
        {
            var result = new KeyConfigSettings
            {
                KeyboardBindings = CommandCatalog.KeyboardCommands.Select(command => new KeyBindingSetting
                {
                    CommandId = command.CommandId,
                    Gestures = _capturedKeys[command.CommandId].All(string.IsNullOrWhiteSpace)
                        ? ""
                        : string.Join(";", _capturedKeys[command.CommandId])
                }).ToList(),
                WheelUpAction = WheelUpCombo.SelectedValue?.ToString() ?? "PreviousPage",
                WheelDownAction = WheelDownCombo.SelectedValue?.ToString() ?? "NextPage",
                CtrlWheelUpAction = CtrlWheelUpCombo.SelectedValue?.ToString() ?? "ZoomIn",
                CtrlWheelDownAction = CtrlWheelDownCombo.SelectedValue?.ToString() ?? "ZoomOut",
                LeftButtonAction = LeftButtonCombo.SelectedValue?.ToString() ?? "None",
                RightButtonAction = RightButtonCombo.SelectedValue?.ToString() ?? "None",
                MiddleButtonAction = MiddleButtonCombo.SelectedValue?.ToString() ?? "None",
                XButton1Action = XButton1Combo.SelectedValue?.ToString() ?? "None",
                XButton2Action = XButton2Combo.SelectedValue?.ToString() ?? "None"
            };

            result.Normalize();
            var conflicts = KeyConfigSettings.FindConflicts(result.KeyboardBindings);
            if (conflicts.Count > 0)
            {
                string details = string.Join(Environment.NewLine, conflicts.Select(conflict =>
                    $"・{conflict.Gesture}: {GetCommandDisplayName(conflict.FirstCommandId)} / " +
                    $"{GetCommandDisplayName(conflict.ConflictingCommandId)}"));
                MessageBox.Show(
                    this,
                    "同じキー操作が複数のコマンドに割り当てられています。重複を解消してください。\n\n" + details,
                    "キー割り当ての重複",
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
                return;
            }

            ResultSettings = result;
            DialogResult = true;
        }
    }
}
