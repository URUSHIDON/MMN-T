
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
        public bool LandscapeAlone { get; set; } = true;

        [JsonConverter(typeof(JsonStringEnumConverter))]
        public SusieLoaderMode SusieLoaderMode { get; set; } = SusieLoaderMode.StandardFirst;

        public bool UseFixedCacheLimit { get; set; } = false;
        public double CacheMemoryPercent { get; set; } = 20.0;
        public int CacheLimitMegabytes { get; set; } = 512;
        public int PrefetchForwardPages { get; set; } = 10;
        public int PrefetchBackwardPages { get; set; } = 5;
        public int FixedMoveSmallPages { get; set; } = 1;
        public int FixedMoveMediumPages { get; set; } = 5;
        public int FixedMoveLargePages { get; set; } = 10;
        public int PageJumpPages { get; set; } = 5;
        public int FixedImagePages { get; set; } = 30;
        public int RatioDivisions { get; set; } = 4;
        public bool DoublePrefetchInSpreadMode { get; set; } = true;
        public bool ErrorDetailsExpanded { get; set; } = false;

        // 通常ウィンドウの復元情報。旧settings.jsonではnullのまま起動時既定配置を使う。
        public double? WindowLeft { get; set; }
        public double? WindowTop { get; set; }
        public double? WindowWidth { get; set; }
        public double? WindowHeight { get; set; }
        public bool WindowMaximized { get; set; }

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

        public static string? LastLoadWarning { get; private set; }
        private static readonly HashSet<string> _preserveBackupUntilNextSuccessfulSave =
            new(StringComparer.OrdinalIgnoreCase);

        public static AppSettings Load()
        {
            BeginConfigurationLoad();
            AppSettings settings = LoadFromFile(
                SettingsFile, () => new AppSettings(), value => value.Normalize(), out string? warning);
            RegisterLoadWarning(warning);
            return settings;
        }

        internal static void BeginConfigurationLoad()
        {
            LastLoadWarning = null;
            _preserveBackupUntilNextSuccessfulSave.Clear();
        }

        internal static void RegisterLoadWarning(string? warning)
        {
            if (string.IsNullOrWhiteSpace(warning)) return;
            LastLoadWarning = string.IsNullOrWhiteSpace(LastLoadWarning)
                ? warning
                : LastLoadWarning + Environment.NewLine + warning;
        }

        internal static T LoadFromFile<T>(
            string path, Func<T> createDefault, Action<T> normalize, out string? warning)
            where T : class
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(path);
            ArgumentNullException.ThrowIfNull(createDefault);
            ArgumentNullException.ThrowIfNull(normalize);
            warning = null;
            string fullPath = Path.GetFullPath(path);
            string backupPath = path + ".bak";
            Exception? loadError = null;

            if (File.Exists(path))
            {
                try
                {
                    T loaded = JsonSerializer.Deserialize<T>(File.ReadAllText(path))
                        ?? throw new JsonException("設定JSONのルート値がnullです。");
                    normalize(loaded);
                    return loaded;
                }
                catch (Exception ex)
                {
                    loadError = ex;
                    PreserveCorruptFile(path);
                }
            }

            if (File.Exists(backupPath))
            {
                T? recovered = null;
                string? backupJson = null;
                try
                {
                    backupJson = File.ReadAllText(backupPath);
                    recovered = JsonSerializer.Deserialize<T>(backupJson)
                        ?? throw new JsonException("バックアップJSONのルート値がnullです。");
                    normalize(recovered);
                }
                catch (Exception ex)
                {
                    loadError ??= ex;
                    PreserveCorruptFile(backupPath);
                }

                if (recovered is not null && backupJson is not null)
                {
                    try
                    {
                        AtomicFile.WriteAllText(path, backupJson);
                        warning = $"{Path.GetFileName(path)}をバックアップから復元しました。";
                    }
                    catch (Exception ex)
                    {
                        // 読み込みに成功したバックアップは、復元先への書き込み失敗で破損扱いしない。
                        warning = $"{Path.GetFileName(path)}はバックアップから読み込みましたが、ファイルへの復元に失敗しました（{ex.GetType().Name}）。";
                        _preserveBackupUntilNextSuccessfulSave.Add(fullPath);
                    }
                    return recovered;
                }
            }

            if (loadError is not null)
            {
                _preserveBackupUntilNextSuccessfulSave.Add(fullPath);
                warning = $"{Path.GetFileName(path)}を読み込めなかったため既定値を使用します。元ファイルは可能な範囲で.corruptとして保管しました。";
            }
            return createDefault();
        }

        internal static void SaveToFile(string path, string json)
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(path);
            ArgumentNullException.ThrowIfNull(json);
            string fullPath = Path.GetFullPath(path);
            string directory = Path.GetDirectoryName(fullPath)
                ?? throw new ArgumentException("保存先ディレクトリを取得できません。", nameof(path));
            Directory.CreateDirectory(directory);
            if (File.Exists(fullPath) && !_preserveBackupUntilNextSuccessfulSave.Contains(fullPath))
                File.Copy(fullPath, fullPath + ".bak", overwrite: true);

            AtomicFile.WriteAllText(fullPath, json);
            _preserveBackupUntilNextSuccessfulSave.Remove(fullPath);
        }

        private static void PreserveCorruptFile(string path)
        {
            if (!File.Exists(path)) return;
            string destination = path + ".corrupt";
            for (int suffix = 1; File.Exists(destination); suffix++)
                destination = path + $".corrupt.{suffix}";
            try { File.Copy(path, destination, overwrite: false); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            catch (System.Security.SecurityException) { }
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
            FixedMoveSmallPages = Math.Clamp(FixedMoveSmallPages, 1, 1000);
            FixedMoveMediumPages = Math.Clamp(FixedMoveMediumPages, 1, 1000);
            FixedMoveLargePages = Math.Clamp(FixedMoveLargePages, 1, 1000);
            PageJumpPages = Math.Clamp(PageJumpPages, 1, 1000);
            FixedImagePages = Math.Clamp(FixedImagePages, 1, 1000);
            RatioDivisions = Math.Clamp(RatioDivisions, 1, 1000);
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

            SaveToFile(SettingsFile, json);
        }
    }
}
