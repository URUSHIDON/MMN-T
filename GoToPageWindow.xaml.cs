using System.Windows;

namespace MangaMeeyaNext
{
    public partial class GoToPageWindow : Window
    {
        public int SelectedPage { get; private set; }

        public GoToPageWindow(int currentPage, int pageCount)
        {
            InitializeComponent();
            PageRangeText.Text = $"移動先のページ番号（1～{pageCount}）";
            PageNumberTextBox.Text = currentPage.ToString();
            PageNumberTextBox.SelectAll();
            SelectedPage = currentPage;
        }

        private void GoButton_Click(object sender, RoutedEventArgs e)
        {
            if (!int.TryParse(PageNumberTextBox.Text, out int page) ||
                page < 1 || page > int.Parse(PageRangeText.Text.Split('～')[1].TrimEnd('）')))
            {
                MessageBox.Show(this, "ページ番号を正しく入力してください。", "入力エラー",
                    MessageBoxButton.OK, MessageBoxImage.Information);
                PageNumberTextBox.Focus();
                PageNumberTextBox.SelectAll();
                return;
            }

            SelectedPage = page;
            DialogResult = true;
        }
    }
}