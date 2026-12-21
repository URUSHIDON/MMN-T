
using System;
using System.IO;
using System.Text.Json;

namespace MangaMeeyaNext
{
    public class AppSettings
    {
        public bool MenuBarVisible { get; set; } = true;

        public bool ToolBarVisible { get; set; } = true;

        public ToolbarSettings Toolbar { get; set; } = new ToolbarSettings();
        public bool SpreadMode { get; set; } = false;
        public bool RightToLeft { get; set; } = true;
        public bool CoverAlone { get; set; } = true;

        private static string SettingsDirectory =>
            Path.Combine(
                Environment.GetFolderPath(
                    Environment.SpecialFolder.ApplicationData),
                "MangaMeeyaNext");

        private static string SettingsFile =>
            Path.Combine(SettingsDirectory, "settings.json");

        public static AppSettings Load()
        {
            try
            {
                if (!File.Exists(SettingsFile))
                {
                    return new AppSettings();
                }

                string json = File.ReadAllText(SettingsFile);

                AppSettings settings =
                    JsonSerializer.Deserialize<AppSettings>(json)
                    ?? new AppSettings();

                // 古い設定ファイルや不正な項目があっても既定値で補完する
                settings.Toolbar ??= new ToolbarSettings();
                settings.Toolbar.Normalize();

                return settings;
            }
            catch
            {
                // 設定ファイルの異常時は標準設定で起動
                return new AppSettings();
            }
        }

        public void Save()
        {
            Directory.CreateDirectory(SettingsDirectory);

            string json = JsonSerializer.Serialize(
                this,
                new JsonSerializerOptions
                {
                    WriteIndented = true
                });

            File.WriteAllText(SettingsFile, json);
        }
    }
}
