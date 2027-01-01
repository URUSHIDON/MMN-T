using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace MangaMeeyaNext;

public enum SusiePluginArchitecture { X86, X64, Arm64, Unsupported }

public sealed class SusiePluginEntry
{
    public string Path { get; set; } = "";
    public string FileName => System.IO.Path.GetFileName(Path);
    public string Extension => System.IO.Path.GetExtension(Path).ToLowerInvariant();
    public SusiePluginArchitecture Architecture { get; set; }
    public bool IsEnabled { get; set; } = true;
    public bool IsAutoDisabled { get; set; }
    public int Priority { get; set; }
    public string SourceDirectory { get; set; } = "";
    public string LastError { get; set; } = "";
    public string DefaultExtension { get; set; } = "";
    public string PluginName { get; set; } = "";
    public string PluginFormatName { get; set; } = "";
    public bool IsPresent { get; set; } = true;
    // 親フォルダーを正常に走査できた場合のみ、ファイルの有無を確定する。
    // 外付けドライブ未接続やアクセス拒否を「ファイルなし」と誤認しない。
    public bool IsPresenceKnown { get; set; } = true;
    public string ArchitectureLabel => Architecture switch
    {
        SusiePluginArchitecture.X86 => "32bit (x86)",
        SusiePluginArchitecture.X64 => "64bit (x64)",
        SusiePluginArchitecture.Arm64 => "64bit (ARM64)",
        _ => "未対応"
    };
    public string StatusLabel => !IsPresenceKnown ? "フォルダー未確認"
        : !IsPresent ? "ファイルなし"
        : IsAutoDisabled ? "一時無効（要確認）"
        : !string.IsNullOrWhiteSpace(LastError) ? "エラー"
        : !IsEnabled ? "無効"
        : !string.IsNullOrWhiteSpace(DefaultExtension) ? "有効（画像IF確認済み）"
        : "有効（未検証）";
}

public sealed class PluginCatalogSettings
{
    public int SchemaVersion { get; set; } = 1;
    public List<string> RegisteredDirectories { get; set; } = new();
    public List<string> IgnoredPluginPaths { get; set; } = new();
    public List<SusiePluginEntry> Plugins { get; set; } = new();

    private static string DirectoryPath => System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "MangaMeeyaNext");
    private static string FilePath => System.IO.Path.Combine(DirectoryPath, "plugins.json");

    public static PluginCatalogSettings Load() => Load(FilePath);

    internal static PluginCatalogSettings Load(string filePath)
    {
        PluginCatalogSettings value = AppSettings.LoadFromFile(
            filePath, () => new PluginCatalogSettings(), settings => settings.Normalize(), out string? warning);
        AppSettings.RegisterLoadWarning(warning);
        return value;
    }

    public void Save() => Save(FilePath);

    internal void Save(string filePath) =>
        AppSettings.SaveToFile(filePath, JsonSerializer.Serialize(this,
            new JsonSerializerOptions { WriteIndented = true }));

    public void Normalize()
    {
        RegisteredDirectories = (RegisteredDirectories ?? new())
            .Where(p => !string.IsNullOrWhiteSpace(p)).Select(NormalizePath)
            .Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        IgnoredPluginPaths = (IgnoredPluginPaths ?? new())
            .Where(p => !string.IsNullOrWhiteSpace(p)).Select(NormalizePath)
            .Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        Plugins ??= new();
        Plugins = Plugins.Where(p => p is not null).ToList();
        foreach (var plugin in Plugins)
        {
            plugin.Path = NormalizePath(plugin.Path);
            plugin.SourceDirectory = NormalizePath(plugin.SourceDirectory);
            plugin.LastError ??= "";
            plugin.DefaultExtension ??= "";
            plugin.PluginName ??= "";
            plugin.PluginFormatName ??= "";
            plugin.Priority = Math.Clamp(plugin.Priority, 0, 100000);
        }
        Plugins = Plugins.Where(p => !string.IsNullOrWhiteSpace(p.Path))
            .GroupBy(p => p.Path, StringComparer.OrdinalIgnoreCase).Select(g => g.First()).ToList();
    }

    internal static string NormalizePath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return "";
        try { return System.IO.Path.GetFullPath(path.Trim()); }
        catch { return path.Trim(); }
    }
}

public sealed class PluginCatalogService
{
    private readonly string _applicationPluginDirectory;
    public PluginCatalogService(string? applicationBaseDirectory = null) =>
        _applicationPluginDirectory = System.IO.Path.Combine(
            applicationBaseDirectory ?? AppContext.BaseDirectory, "Plugins");

    public void Refresh(PluginCatalogSettings settings)
    {
        settings.Normalize();
        var roots = new List<string> { _applicationPluginDirectory };
        roots.AddRange(settings.RegisteredDirectories);
        var found = new Dictionary<string, (SusiePluginArchitecture Architecture, string Root)>(
            StringComparer.OrdinalIgnoreCase);
        var scannedRoots = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (string root in roots.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            if (!System.IO.Directory.Exists(root)) continue;
            try
            {
                foreach (string file in System.IO.Directory.EnumerateFiles(root, "*", SearchOption.TopDirectoryOnly))
                {
                    if (!IsSusiePluginFile(file)) continue;
                    string full = PluginCatalogSettings.NormalizePath(file);
                    if (settings.IgnoredPluginPaths.Contains(full, StringComparer.OrdinalIgnoreCase)) continue;
                    found[full] = (GetArchitecture(full), PluginCatalogSettings.NormalizePath(root));
                }
                // 列挙が最後まで成功したフォルダーだけ、未検出ファイルを「ファイルなし」と判定できる。
                scannedRoots.Add(PluginCatalogSettings.NormalizePath(root));
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        var existing = settings.Plugins.ToDictionary(p => p.Path, StringComparer.OrdinalIgnoreCase);
        // 新規検出プラグインは既存の最大優先順位の末尾へ追加し、既存順序を変えない。
        // 上限到達時だけ既存項目を現在の順序で詰め直してから追加する。
        int nextPriority = settings.Plugins.Count == 0 ? 0 : settings.Plugins.Max(p => p.Priority) + 1;
        if (nextPriority > 100000)
        {
            var orderedExisting = settings.Plugins
                .OrderBy(p => p.Priority)
                .ThenBy(p => p.FileName, StringComparer.OrdinalIgnoreCase).ToList();
            for (int i = 0; i < orderedExisting.Count; i++)
                orderedExisting[i].Priority = i;
            nextPriority = orderedExisting.Count;
        }
        var result = new List<SusiePluginEntry>();
        foreach (var item in found.OrderBy(p => System.IO.Path.GetFileName(p.Key), StringComparer.OrdinalIgnoreCase))
        {
            if (existing.TryGetValue(item.Key, out var plugin))
            {
                plugin.Architecture = item.Value.Architecture;
                plugin.SourceDirectory = item.Value.Root;
                plugin.IsPresent = true;
                plugin.IsPresenceKnown = true;
                result.Add(plugin);
            }
            else
            {
                result.Add(new SusiePluginEntry
                {
                    Path = item.Key, Architecture = item.Value.Architecture,
                    SourceDirectory = item.Value.Root, IsEnabled = true,
                    IsPresent = true, IsPresenceKnown = true,
                    Priority = nextPriority++
                });
            }
        }
        foreach (var missing in settings.Plugins.Where(p => !found.ContainsKey(p.Path)))
        {
            string sourceDirectory = !string.IsNullOrWhiteSpace(missing.SourceDirectory)
                ? PluginCatalogSettings.NormalizePath(missing.SourceDirectory)
                : PluginCatalogSettings.NormalizePath(System.IO.Path.GetDirectoryName(missing.Path));

            if (System.IO.File.Exists(missing.Path))
            {
                missing.IsPresent = true;
                missing.IsPresenceKnown = true;
            }
            else if (scannedRoots.Contains(sourceDirectory))
            {
                missing.IsPresent = false;
                missing.IsPresenceKnown = true;
            }
            else
            {
                // 外付けドライブ未接続・フォルダー消失・アクセス失敗は削除対象にしない。
                missing.IsPresenceKnown = false;
            }
            result.Add(missing);
        }
        settings.Plugins = result.OrderBy(p => p.Priority)
            .ThenBy(p => p.FileName, StringComparer.OrdinalIgnoreCase).ToList();
    }

    public static bool IsSusiePluginFile(string path)
    {
        string ext = System.IO.Path.GetExtension(path);
        return ext.Equals(".spi", StringComparison.OrdinalIgnoreCase)
            || ext.Equals(".sph", StringComparison.OrdinalIgnoreCase)
            || ext.Equals(".spha", StringComparison.OrdinalIgnoreCase);
    }

    public static SusiePluginArchitecture GetArchitecture(string path) =>
        System.IO.Path.GetExtension(path).ToLowerInvariant() switch
        {
            ".spi" => SusiePluginArchitecture.X86,
            ".sph" => SusiePluginArchitecture.X64,
            ".spha" => SusiePluginArchitecture.Arm64,
            _ => SusiePluginArchitecture.Unsupported
        };

    public static void RegisterDirectory(PluginCatalogSettings settings, string directory)
    {
        if (!System.IO.Directory.Exists(directory)) throw new DirectoryNotFoundException(directory);
        string full = PluginCatalogSettings.NormalizePath(directory);
        if (!settings.RegisteredDirectories.Contains(full, StringComparer.OrdinalIgnoreCase))
            settings.RegisteredDirectories.Add(full);
        string prefix = full.TrimEnd(System.IO.Path.DirectorySeparatorChar) + System.IO.Path.DirectorySeparatorChar;
        settings.IgnoredPluginPaths.RemoveAll(p => p.StartsWith(prefix, StringComparison.OrdinalIgnoreCase));
    }

    /// <summary>
    /// 正常に存在確認できた「ファイルなし」項目の登録情報だけを削除する。
    /// ファイル属性の読み取りで直前に復元されたファイルや確認不能なパスを除外し、実ファイルは変更しない。
    /// </summary>
    public static int RemoveMissingPlugins(PluginCatalogSettings settings)
    {
        ArgumentNullException.ThrowIfNull(settings);
        int removed = settings.Plugins.RemoveAll(IsConfirmedMissing);
        if (removed > 0)
        {
            // 削除後も既存の優先順を保ち、残った項目を0始まりの連番へ詰め直す。
            var ordered = settings.Plugins
                .OrderBy(plugin => plugin.Priority)
                .ThenBy(plugin => plugin.FileName, StringComparer.OrdinalIgnoreCase)
                .ToList();
            for (int i = 0; i < ordered.Count; i++)
                ordered[i].Priority = i;
            settings.Plugins = ordered;
        }
        return removed;
    }

    /// <summary>
    /// 登録済みプラグインが1件だけの場合、意味を失った古い優先順位を0へ正規化する。
    /// 複数件ある場合は既存の優先順を保持する。
    /// </summary>
    public static bool NormalizeSinglePluginPriority(PluginCatalogSettings settings)
    {
        ArgumentNullException.ThrowIfNull(settings);
        if (settings.Plugins is null || settings.Plugins.Count != 1)
            return false;

        SusiePluginEntry onlyPlugin = settings.Plugins[0];
        if (onlyPlugin.Priority == 0)
            return false;

        onlyPlugin.Priority = 0;
        return true;
    }

    /// <summary>
    /// 指定プラグインを優先順で1段移動し、必要な場合だけ優先順位を連番へ正規化する。
    /// 境界で移動しない場合でも欠番があれば修復し、変更がなければfalseを返す。
    /// </summary>
    public static bool MovePluginPriority(PluginCatalogSettings settings, SusiePluginEntry plugin, int delta)
    {
        ArgumentNullException.ThrowIfNull(settings);
        ArgumentNullException.ThrowIfNull(plugin);
        if (delta is not (-1 or 1))
            throw new ArgumentOutOfRangeException(nameof(delta));
        if (settings.Plugins is null || settings.Plugins.Count == 0)
            return false;

        var ordered = settings.Plugins
            .OrderBy(p => p.Priority)
            .ThenBy(p => p.FileName, StringComparer.OrdinalIgnoreCase).ToList();
        int index = ordered.IndexOf(plugin);
        if (index < 0)
            return false;

        int target = Math.Clamp(index + delta, 0, ordered.Count - 1);
        bool orderChanged = target != index;
        if (orderChanged)
        {
            ordered.RemoveAt(index);
            ordered.Insert(target, plugin);
        }

        bool prioritiesChanged = false;
        for (int i = 0; i < ordered.Count; i++)
        {
            if (ordered[i].Priority == i)
                continue;
            ordered[i].Priority = i;
            prioritiesChanged = true;
        }

        if (!orderChanged && !prioritiesChanged)
            return false;

        settings.Plugins = ordered;
        return true;
    }

    private static bool IsConfirmedMissing(SusiePluginEntry plugin)
    {
        if (!plugin.IsPresenceKnown || plugin.IsPresent) return false;

        try
        {
            _ = System.IO.File.GetAttributes(plugin.Path);
            return false;
        }
        catch (FileNotFoundException)
        {
            return true;
        }
        catch (DirectoryNotFoundException)
        {
            // 親フォルダーがない場合は、外付けドライブ未接続等の可能性があるため削除しない。
            return false;
        }
        catch (UnauthorizedAccessException) { return false; }
        catch (System.Security.SecurityException) { return false; }
        catch (IOException) { return false; }
        catch (ArgumentException) { return false; }
        catch (NotSupportedException) { return false; }
    }

    public static void UnregisterPlugin(PluginCatalogSettings settings, SusiePluginEntry plugin)
    {
        settings.IgnoredPluginPaths.Add(plugin.Path);
        settings.Plugins.RemoveAll(p => p.Path.Equals(plugin.Path, StringComparison.OrdinalIgnoreCase));
    }
}
