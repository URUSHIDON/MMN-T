using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Input;

namespace MangaMeeyaNext
{
    public partial class KeyConfigWindow : Window
    {
        private readonly KeyConfigSettings _settings;
        public KeyConfigSettings? ResultSettings { get; private set; }

        public KeyConfigWindow(KeyConfigSettings settings)
        {
            InitializeComponent();
            _settings = settings;
            SetGestureText(PreviousPageText, "PreviousPage");
            SetGestureText(NextPageText, "NextPage");
            SetGestureText(FirstPageText, "FirstPage");
            SetGestureText(LastPageText, "LastPage");
            SetGestureText(ZoomInText, "ZoomIn");
            SetGestureText(ZoomOutText, "ZoomOut");
            SetGestureText(FitWindowText, "FitWindow");
            SetGestureText(FitWidthText, "FitWidth");
            SetGestureText(FitHeightText, "FitHeight");
            SetGestureText(OriginalSizeText, "OriginalSize");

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

        private void SetGestureText(System.Windows.Controls.TextBox box, string commandId)
        {
            box.Text = _settings.KeyboardBindings.FirstOrDefault(x => x.CommandId == commandId)?.Gestures ?? "";
        }

        private static bool IsValidGestureList(string text)
        {
            foreach (string item in text.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                try
                {
                    if (new KeyGestureConverter().ConvertFromString(item) is not KeyGesture) return false;
                }
                catch { return false; }
            }
            return true;
        }

        private void SaveButton_Click(object sender, RoutedEventArgs e)
        {
            var entries = new[]
            {
                (Id: "PreviousPage", Text: PreviousPageText.Text),
                (Id: "NextPage", Text: NextPageText.Text),
                (Id: "FirstPage", Text: FirstPageText.Text),
                (Id: "LastPage", Text: LastPageText.Text),
                (Id: "ZoomIn", Text: ZoomInText.Text),
                (Id: "ZoomOut", Text: ZoomOutText.Text),
                (Id: "FitWindow", Text: FitWindowText.Text),
                (Id: "FitWidth", Text: FitWidthText.Text),
                (Id: "FitHeight", Text: FitHeightText.Text),
                (Id: "OriginalSize", Text: OriginalSizeText.Text)
            };
            var invalid = entries.FirstOrDefault(x => !IsValidGestureList(x.Text));
            if (invalid.Id != null)
            {
                MessageBox.Show($"「{invalid.Id}」のキー指定を確認してください。例：PageUp;Left、Ctrl+O", "入力エラー", MessageBoxButton.OK, MessageBoxImage.Warning);
                return;
            }

            var result = new KeyConfigSettings
            {
                KeyboardBindings = entries.Select(x => new KeyBindingSetting { CommandId = x.Id, Gestures = x.Text.Trim() }).ToList(),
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
