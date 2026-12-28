
using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace MangaMeeyaNext
{
    public enum SusieLoaderMode
    {
        StandardOnly,
        StandardFirst,
        SusieFirst,
        SusieOnly
    }

    public class AppSettings
    {
        public bool MenuBarVisible { get; set; } = true;

        public bool ToolBarVisible { get; set; } = true;

        public ToolbarSettings Toolbar { get; set; } = new ToolbarSettings();
        public bool SpreadMode { get; set; } = false;
        public bool RightToLeft { get; set; } = true;
        public bool CoverAlone { get; set; } = true;

        [JsonConverter(typeof(JsonStringEnumConverter))]
        public SusieLoaderMode SusieLoaderMode { get; set; } = SusieLoaderMode.StandardFirst;

        public bool UseFixedCacheLimit { get; set; } = false;
        public double CacheMemoryPercent { get; set; } = 20.0;
        public int CacheLimitMegabytes { get; set; } = 512;
        public int PrefetchForwardPages { get; set; } = 10;
        public int PrefetchBackwardPages { get; set; } = 5;
        public bool DoublePrefetchInSpreadMode { get; set; } = true;
        public bool ErrorDetailsExpanded { get; set; } = false;

        // 非Seek可能な書庫画像ストリームを退避する一時フォルダー。空欄はOSのTEMP。
        public string DecodeTemporaryDirectory { get; set; } = "";

        // 画像候補として扱う前に除外する拡張子。settings.jsonに保存する。
        public List<string> SkipImageExtensions { get; set; } = ImageExtensionPolicy.CreateDefaultSkippedExtensions();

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
                settings.Normalize();
                return settings;
            }
            catch
            {
                // 設定ファイルの異常時は標準設定で起動
                return new AppSettings();
            }
        }

        public void Normalize()
        {
            Toolbar ??= new ToolbarSettings();
            Toolbar.Normalize();
            SkipImageExtensions = ImageExtensionPolicy.NormalizeSkippedExtensions(SkipImageExtensions);
            DecodeTemporaryDirectory = NormalizeDecodeTemporaryDirectory(DecodeTemporaryDirectory);
            if (!Enum.IsDefined(typeof(SusieLoaderMode), SusieLoaderMode))
                SusieLoaderMode = SusieLoaderMode.StandardFirst;
            CacheMemoryPercent = double.IsFinite(CacheMemoryPercent)
                ? Math.Clamp(CacheMemoryPercent, 1.0, 80.0) : 20.0;
            CacheLimitMegabytes = Math.Clamp(CacheLimitMegabytes, 128, 65536);
            PrefetchForwardPages = Math.Clamp(PrefetchForwardPages, 0, 100);
            PrefetchBackwardPages = Math.Clamp(PrefetchBackwardPages, 0, 100);
        }

        private static string NormalizeDecodeTemporaryDirectory(string? directory)
        {
            if (string.IsNullOrWhiteSpace(directory))
                return "";

            try
            {
                return Path.GetFullPath(Environment.ExpandEnvironmentVariables(directory.Trim()));
            }
            catch
            {
                // 手動編集された不正パスは既定のOS TEMPへ戻す。UI経由では保存前に検証する。
                return "";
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

            AtomicFile.WriteAllText(SettingsFile, json);
        }
    }
}
