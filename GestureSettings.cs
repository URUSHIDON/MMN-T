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

    public sealed class GestureSettings
    {
        public bool Enabled { get; set; } = true;
        public string TriggerButton { get; set; } = "Right";
        public double MinimumDistance { get; set; } = 35;
        public double Strictness { get; set; } = 65;
        public bool ShowTrail { get; set; } = true;
        public bool ShowRecognizedDirections { get; set; } = true;
        public List<GestureBindingSetting> Bindings { get; set; } = CreateDefaultBindings();

        private static string ConfigDirectory =>
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "MangaMeeyaNext");
        private static string ConfigFile => Path.Combine(ConfigDirectory, "gestures.json");

        public static List<GestureBindingSetting> CreateDefaultBindings() => new()
        {
            new() { CommandId = "NextPage", Gesture = "L" },
            new() { CommandId = "PreviousPage", Gesture = "R" },
            new() { CommandId = "FirstPage", Gesture = "UL" },
            new() { CommandId = "LastPage", Gesture = "UR" },
            new() { CommandId = "ZoomIn", Gesture = "U" },
            new() { CommandId = "ZoomOut", Gesture = "D" },
            new() { CommandId = "FitWindow", Gesture = "DL" },
            new() { CommandId = "OriginalSize", Gesture = "DR" }
        };

        public static readonly string[] AllowedDirections = { "U", "UR", "R", "DR", "D", "DL", "L", "UL" };

        public static bool IsValidGesture(string? value)
        {
            if (string.IsNullOrWhiteSpace(value)) return true;
            string[] tokens = value.Split('>', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
            return tokens.Length > 0 && tokens.All(token => AllowedDirections.Contains(token, StringComparer.OrdinalIgnoreCase));
        }

        public void Normalize()
        {
            if (TriggerButton is not ("Right" or "Middle")) TriggerButton = "Right";
            MinimumDistance = Math.Clamp(MinimumDistance, 15, 120);
            Strictness = Math.Clamp(Strictness, 0, 100);
            Bindings ??= CreateDefaultBindings();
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
                    Gesture = existing?.Gesture ?? d.Gesture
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
            File.WriteAllText(ConfigFile, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
        }
    }
}
