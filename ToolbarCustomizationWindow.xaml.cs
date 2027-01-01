using System.Collections.ObjectModel;
using System.Linq;
using System.Windows;

namespace MangaMeeyaNext
{
    public partial class ToolbarCustomizationWindow : Window
    {
        private readonly ObservableCollection<ToolbarButtonOption> _options;

        public ToolbarSettings? ResultSettings { get; private set; }

        public ToolbarCustomizationWindow(ToolbarSettings settings)
        {
            InitializeComponent();

            var normalized = new ToolbarSettings
            {
                DisplayMode = settings.DisplayMode,
                Buttons = settings.Buttons
                    .Select(button => new ToolbarButtonSetting
                    {
                        CommandId = button.CommandId,
                        IsVisible = button.IsVisible,
                        Order = button.Order
                    })
                    .ToList()
            };
            normalized.Normalize();

            _options = new ObservableCollection<ToolbarButtonOption>(
                normalized.Buttons
                    .OrderBy(button => button.Order)
                    .Select(button =>
                    {
                        var definition = ToolbarCommandCatalog.Find(button.CommandId);
                        return new ToolbarButtonOption
                        {
                            CommandId = button.CommandId,
                            DisplayName = definition?.DisplayName ?? button.CommandId,
                            IsVisible = button.IsVisible
                        };
                    }));

            ButtonListBox.ItemsSource = _options;
            DisplayModeComboBox.SelectedIndex = (int)normalized.DisplayMode;
        }

        private void MoveUpButton_Click(object sender, RoutedEventArgs e)
        {
            int index = ButtonListBox.SelectedIndex;
            if (index > 0)
            {
                _options.Move(index, index - 1);
                ButtonListBox.SelectedIndex = index - 1;
            }
        }

        private void MoveDownButton_Click(object sender, RoutedEventArgs e)
        {
            int index = ButtonListBox.SelectedIndex;
            if (index >= 0 && index < _options.Count - 1)
            {
                _options.Move(index, index + 1);
                ButtonListBox.SelectedIndex = index + 1;
            }
        }

        private void OkButton_Click(object sender, RoutedEventArgs e)
        {
            ResultSettings = new ToolbarSettings
            {
                DisplayMode = DisplayModeComboBox.SelectedIndex switch
                {
                    1 => ToolbarDisplayMode.TextOnly,
                    2 => ToolbarDisplayMode.IconAndText,
                    _ => ToolbarDisplayMode.IconOnly
                },
                Buttons = _options
                    .Select((option, index) => new ToolbarButtonSetting
                    {
                        CommandId = option.CommandId,
                        IsVisible = option.IsVisible,
                        Order = index
                    })
                    .ToList()
            };

            DialogResult = true;
        }
    }

    public sealed class ToolbarButtonOption
    {
        public string CommandId { get; set; } = string.Empty;
        public string AutomationId => $"ToolbarCommand_{CommandId}";
        public string DisplayName { get; set; } = string.Empty;
        public bool IsVisible { get; set; }
    }
}
