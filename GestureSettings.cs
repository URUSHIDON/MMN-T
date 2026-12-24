using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace MangaMeeyaNext
{
    public sealed class GestureBindingSetting
    {
        public string CommandId { get; set; } = string.Empty;
        public string Gesture { get; set; } = string.Empty;
    }

    public sealed record GestureBindingConflict(
        string Gesture,
        string FirstCommandId,
        string ConflictingCommandId);

    public sealed class GestureSettings
    {
        public bool Enabled { get; set; } = false;
        public string TriggerButton { get; set; } = "Right";
        public double MinimumDistance { get; set; } = 35;
        public double Strictness { get; set; } = 65;
        public bool ShowTrail { get; set; } = true;
        public bool ShowRecognizedDirections { get; set; } = true;
        public bool AllowDiagonal { get; set; } = false;
        public List<GestureBindingSetting> Bindings { get; set; } = CreateDefaultBindings();

        private static string ConfigDirectory =>
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "MangaMeeyaNext");
        private static string ConfigFile => Path.Combine(ConfigDirectory, "gestures.json");

        public static List<GestureBindingSetting> CreateDefaultBindings() =>
            CommandCatalog.PointerCommands
                .Select(command => new GestureBindingSetting
                {
                    CommandId = command.CommandId,
                    Gesture = string.Empty
                })
                .ToList();

        private static readonly Dictionary<string, string> DirectionArrows = new(StringComparer.OrdinalIgnoreCase)
        {
            ["U"] = "↑", ["UR"] = "↗", ["R"] = "→", ["DR"] = "↘",
            ["D"] = "↓", ["DL"] = "↙", ["L"] = "←", ["UL"] = "↖"
        };

        public static string FormatGesture(string? gesture)
        {
            if (string.IsNullOrWhiteSpace(gesture)) return string.Empty;
            return string.Join(" ", gesture.Split('>', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
                .Select(direction => DirectionArrows.TryGetValue(direction, out string? arrow) ? arrow : direction));
        }

        public static string ParseGesture(string? displayText)
        {
            if (string.IsNullOrWhiteSpace(displayText)) return string.Empty;
            var reverse = DirectionArrows.ToDictionary(x => x.Value, x => x.Key, StringComparer.Ordinal);
            return string.Join(">", displayText.Split((char[]?)null, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
                .Select(token => reverse.TryGetValue(token, out string? direction) ? direction : token.ToUpperInvariant()));
        }

        public static readonly string[] AllowedDirections = { "U", "UR", "R", "DR", "D", "DL", "L", "UL" };

        public static bool IsValidGesture(string? value)
        {
            if (string.IsNullOrWhiteSpace(value)) return true;
            string[] tokens = value.Split('>', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
            return tokens.Length > 0 && tokens.All(token => AllowedDirections.Contains(token, StringComparer.OrdinalIgnoreCase));
        }

        public static IReadOnlyList<GestureBindingConflict> FindConflicts(
            IEnumerable<GestureBindingSetting>? bindings)
        {
            if (bindings == null) return Array.Empty<GestureBindingConflict>();

            var assigned = new Dictionary<string, (string CommandId, string Gesture)>(StringComparer.OrdinalIgnoreCase);
            var conflicts = new List<GestureBindingConflict>();
            foreach (GestureBindingSetting? binding in bindings)
            {
                if (binding == null || string.IsNullOrWhiteSpace(binding.CommandId) ||
                    string.IsNullOrWhiteSpace(binding.Gesture))
                    continue;

                string[] directions = binding.Gesture.Split(
                    '>', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
                if (directions.Length == 0 ||
                    !directions.All(direction => AllowedDirections.Contains(direction, StringComparer.OrdinalIgnoreCase)))
                    continue;

                string normalized = string.Join(">", directions.Select(direction => direction.ToUpperInvariant()));
                if (assigned.TryGetValue(normalized, out var existing))
                {
                    if (!string.Equals(existing.CommandId, binding.CommandId, StringComparison.Ordinal))
                        conflicts.Add(new GestureBindingConflict(
                            existing.Gesture, existing.CommandId, binding.CommandId));
                }
                else
                {
                    assigned.Add(normalized, (binding.CommandId, normalized));
                }
            }

            return conflicts;
        }

        public void Normalize()
        {
            if (TriggerButton is not ("Right" or "Middle")) TriggerButton = "Right";
            MinimumDistance = double.IsFinite(MinimumDistance)
                ? Math.Clamp(MinimumDistance, 15, 120) : 35;
            Strictness = double.IsFinite(Strictness)
                ? Math.Clamp(Strictness, 0, 100) : 65;
            var oldDefaults = new Dictionary<string, string>
            {
                ["NextPage"] = "L", ["PreviousPage"] = "R", ["FirstPage"] = "UL",
                ["LastPage"] = "UR", ["ZoomIn"] = "U", ["ZoomOut"] = "D",
                ["FitWindow"] = "DL", ["OriginalSize"] = "DR"
            };
            // null要素を除去する前の配列全体が旧既定値と完全一致する場合だけ移行する。
            // nullを先に除去すると、旧既定値＋nullの配列まで旧形式と誤判定する。
            bool isLegacyDefaultConfiguration =
                Bindings is { Count: var count } &&
                count == oldDefaults.Count &&
                Bindings.All(x => x is not null &&
                    !string.IsNullOrWhiteSpace(x.CommandId) &&
                    oldDefaults.TryGetValue(x.CommandId, out var value) &&
                    string.Equals(x.Gesture, value, StringComparison.OrdinalIgnoreCase));

            Bindings = (Bindings ?? CreateDefaultBindings())
                .Where(binding => binding is not null)
                .ToList();
            if (Enabled && isLegacyDefaultConfiguration)
            {
                Enabled = false;
                Bindings = CreateDefaultBindings();
            }
            var defaults = CreateDefaultBindings();
            foreach (var item in defaults)
            {
                if (!Bindings.Any(x => x.CommandId == item.CommandId))
                    Bindings.Add(item);
            }
            Bindings = defaults.Select(d =>
            {
                var existing = Bindings.FirstOrDefault(x => x.CommandId == d.CommandId);
                return new GestureBindingSetting
                {
                    CommandId = d.CommandId,
                    Gesture = existing?.Gesture ?? string.Empty
                };
            }).ToList();
            foreach (var binding in Bindings)
                if (!IsValidGesture(binding.Gesture)) binding.Gesture = string.Empty;
        }

        public static GestureSettings Load()
        {
            try
            {
                if (!File.Exists(ConfigFile)) return new GestureSettings();
                var loaded = JsonSerializer.Deserialize<GestureSettings>(File.ReadAllText(ConfigFile))
                    ?? new GestureSettings();
                loaded.Normalize();
                return loaded;
            }
            catch
            {
                return new GestureSettings();
            }
        }

        public void Save()
        {
            Normalize();
            Directory.CreateDirectory(ConfigDirectory);
            AtomicFile.WriteAllText(ConfigFile, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
        }
    }
}
