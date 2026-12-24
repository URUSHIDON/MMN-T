using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace MangaMeeyaNext
{
    public sealed class KeyBindingSetting
    {
        public string CommandId { get; set; } = string.Empty;
        public string Gestures { get; set; } = string.Empty;
    }

    public sealed record KeyBindingConflict(
        string Gesture,
        string FirstCommandId,
        string ConflictingCommandId);

    public sealed class KeyConfigSettings
    {
        public List<KeyBindingSetting> KeyboardBindings { get; set; } = CreateDefaultBindings();
        public string WheelUpAction { get; set; } = "PreviousPage";
        public string WheelDownAction { get; set; } = "NextPage";
        public string CtrlWheelUpAction { get; set; } = "ZoomIn";
        public string CtrlWheelDownAction { get; set; } = "ZoomOut";
        public string LeftButtonAction { get; set; } = "None";
        public string RightButtonAction { get; set; } = "None";
        public string MiddleButtonAction { get; set; } = "None";
        public string XButton1Action { get; set; } = "None";
        public string XButton2Action { get; set; } = "None";

        private static string ConfigDirectory =>
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "MangaMeeyaNext");
        private static string ConfigFile => Path.Combine(ConfigDirectory, "keyconfig.json");

        public static List<KeyBindingSetting> CreateDefaultBindings() =>
            CommandCatalog.KeyboardCommands
                .Select(command => new KeyBindingSetting
                {
                    CommandId = command.CommandId,
                    Gestures = command.DefaultKeyGestures
                })
                .ToList();

        public static IReadOnlyList<KeyBindingConflict> FindConflicts(
            IEnumerable<KeyBindingSetting>? bindings)
        {
            if (bindings == null) return Array.Empty<KeyBindingConflict>();

            var assigned = new Dictionary<(
                System.Windows.Input.Key Key,
                System.Windows.Input.ModifierKeys Modifiers),
                (string CommandId, string Gesture)>();
            var conflicts = new List<KeyBindingConflict>();

            // MainWindowでユーザー割り当てより先に処理される固定ショートカットを予約する。
            assigned.Add(
                (System.Windows.Input.Key.M,
                 System.Windows.Input.ModifierKeys.Control | System.Windows.Input.ModifierKeys.Shift),
                ("__reserved.ToggleMenuBar", "Ctrl+Shift+M"));
            assigned.Add(
                (System.Windows.Input.Key.T,
                 System.Windows.Input.ModifierKeys.Control | System.Windows.Input.ModifierKeys.Shift),
                ("__reserved.ToggleToolBar", "Ctrl+Shift+T"));
            assigned.Add(
                (System.Windows.Input.Key.F11, System.Windows.Input.ModifierKeys.None),
                ("__reserved.ToggleFullScreen", "F11"));
            assigned.Add(
                (System.Windows.Input.Key.Escape, System.Windows.Input.ModifierKeys.None),
                ("__reserved.ExitFullScreen", "Escape"));

            foreach (KeyBindingSetting? binding in bindings)
            {
                if (binding == null || string.IsNullOrWhiteSpace(binding.CommandId) ||
                    string.IsNullOrWhiteSpace(binding.Gestures))
                    continue;

                foreach (string text in binding.Gestures.Split(
                    ';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                {
                    if (!TryParseGesture(text, out var gesture) || gesture == null)
                        continue;

                    var key = (gesture.Key, gesture.Modifiers);
                    if (assigned.TryGetValue(key, out var existing))
                    {
                        if (!string.Equals(existing.CommandId, binding.CommandId, StringComparison.Ordinal))
                        {
                            conflicts.Add(new KeyBindingConflict(
                                existing.Gesture, existing.CommandId, binding.CommandId));
                        }
                    }
                    else
                    {
                        assigned.Add(key, (binding.CommandId, gesture.ToString()));
                    }
                }
            }

            return conflicts;
        }

        public static bool TryParseGesture(string text, out System.Windows.Input.KeyGesture? gesture)
        {
            gesture = null;
            if (string.IsNullOrWhiteSpace(text)) return false;

            try
            {
                string[] parts = text.Trim().Split('+', StringSplitOptions.TrimEntries);
                if (parts.Length == 0) return false;

                string keyName = parts[^1];
                if (keyName == "0") keyName = "D0";
                if (!Enum.TryParse<System.Windows.Input.Key>(keyName, true, out var key) ||
                    key == System.Windows.Input.Key.None)
                    return false;

                var modifiers = System.Windows.Input.ModifierKeys.None;
                foreach (string modifier in parts.Take(parts.Length - 1))
                {
                    switch (modifier.ToLowerInvariant())
                    {
                        case "ctrl":
                        case "control":
                            modifiers |= System.Windows.Input.ModifierKeys.Control;
                            break;
                        case "shift":
                            modifiers |= System.Windows.Input.ModifierKeys.Shift;
                            break;
                        case "alt":
                            modifiers |= System.Windows.Input.ModifierKeys.Alt;
                            break;
                        case "win":
                        case "windows":
                            modifiers |= System.Windows.Input.ModifierKeys.Windows;
                            break;
                        default:
                            return false;
                    }
                }

                gesture = new System.Windows.Input.KeyGesture(key, modifiers);
                return true;
            }
            catch
            {
                return false;
            }
        }

        public static KeyConfigSettings Load()
        {
            try
            {
                if (!File.Exists(ConfigFile)) return new KeyConfigSettings();
                var loaded = JsonSerializer.Deserialize<KeyConfigSettings>(File.ReadAllText(ConfigFile))
                    ?? new KeyConfigSettings();
                loaded.Normalize();
                return loaded;
            }
            catch
            {
                return new KeyConfigSettings();
            }
        }

        public void Normalize()
        {
            KeyboardBindings = (KeyboardBindings ?? CreateDefaultBindings())
                .Where(binding => binding is not null)
                .ToList();
            var defaults = CreateDefaultBindings();
            foreach (var item in defaults)
            {
                if (!KeyboardBindings.Any(x => x.CommandId == item.CommandId))
                    KeyboardBindings.Add(item);
            }
            KeyboardBindings = defaults.Select(d =>
            {
                var existing = KeyboardBindings.FirstOrDefault(x => x.CommandId == d.CommandId);
                return new KeyBindingSetting { CommandId = d.CommandId, Gestures = existing?.Gestures ?? d.Gestures };
            }).ToList();

            var allowed = new HashSet<string>(
                CommandCatalog.PointerCommands.Select(command => command.CommandId)
                    .Append("None"),
                StringComparer.Ordinal);

            if (!allowed.Contains(WheelUpAction)) WheelUpAction = "PreviousPage";
            if (!allowed.Contains(WheelDownAction)) WheelDownAction = "NextPage";
            if (!allowed.Contains(CtrlWheelUpAction)) CtrlWheelUpAction = "ZoomIn";
            if (!allowed.Contains(CtrlWheelDownAction)) CtrlWheelDownAction = "ZoomOut";
            if (!allowed.Contains(LeftButtonAction)) LeftButtonAction = "None";
            if (!allowed.Contains(RightButtonAction)) RightButtonAction = "None";
            if (!allowed.Contains(MiddleButtonAction)) MiddleButtonAction = "None";
            if (!allowed.Contains(XButton1Action)) XButton1Action = "None";
            if (!allowed.Contains(XButton2Action)) XButton2Action = "None";
        }

        public void Save()
        {
            Directory.CreateDirectory(ConfigDirectory);
            AtomicFile.WriteAllText(ConfigFile, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
        }
    }
}
