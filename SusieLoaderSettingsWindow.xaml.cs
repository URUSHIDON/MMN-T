using System.Windows;

namespace MangaMeeyaNext
{
    public partial class SusieLoaderSettingsWindow : Window
    {
        public SusieLoaderMode? ResultMode { get; private set; }

        public SusieLoaderSettingsWindow(SusieLoaderMode currentMode)
        {
            InitializeComponent();

            switch (currentMode)
            {
                case SusieLoaderMode.StandardOnly:
                    StandardOnlyRadio.IsChecked = true;
                    break;
                case SusieLoaderMode.SusieFirst:
                    SusieFirstRadio.IsChecked = true;
                    break;
                case SusieLoaderMode.SusieOnly:
                    SusieOnlyRadio.IsChecked = true;
                    break;
                default:
                    StandardFirstRadio.IsChecked = true;
                    break;
            }
        }

        private void SaveButton_Click(object sender, RoutedEventArgs e)
        {
            ResultMode = StandardOnlyRadio.IsChecked == true ? SusieLoaderMode.StandardOnly
                : SusieFirstRadio.IsChecked == true ? SusieLoaderMode.SusieFirst
                : SusieOnlyRadio.IsChecked == true ? SusieLoaderMode.SusieOnly
                : SusieLoaderMode.StandardFirst;
            DialogResult = true;
        }
    }
}
