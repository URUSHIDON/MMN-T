using System.Collections.Generic;
using System.Linq;
using System.Text.Json.Serialization;

namespace MangaMeeyaNext
{
    [JsonConverter(typeof(JsonStringEnumConverter))]
    public enum ToolbarDisplayMode
    {
        IconOnly,
        TextOnly,
        IconAndText
    }

    public sealed record ToolbarCommandDefinition(
        string CommandId,
        string DisplayName,
        string Icon);

    public static class ToolbarCommandCatalog
    {
        public static IReadOnlyList<ToolbarCommandDefinition> All { get; } =
            new List<ToolbarCommandDefinition>
            {
                new("PreviousPage", "前のページ", "◀"),
                new("NextPage", "次のページ", "▶"),
                new("ZoomIn", "拡大", "＋"),
                new("ZoomOut", "縮小", "－"),
                new("FitWidth", "幅に合わせる", "↔"),
                new("FitWindow", "ウィンドウに合わせる", "□")
            };

        public static ToolbarCommandDefinition? Find(string commandId) =>
            All.FirstOrDefault(command => command.CommandId == commandId);
    }

    public class ToolbarButtonSetting
    {
        public string CommandId { get; set; } = string.Empty;
        public bool IsVisible { get; set; } = true;
        public int Order { get; set; }
    }

    public class ToolbarSettings
    {
        public ToolbarDisplayMode DisplayMode { get; set; } =
            ToolbarDisplayMode.IconOnly;

        public List<ToolbarButtonSetting> Buttons { get; set; } =
            CreateDefaultButtons();

        public static List<ToolbarButtonSetting> CreateDefaultButtons()
        {
            return new List<ToolbarButtonSetting>
            {
                new() { CommandId = "PreviousPage", Order = 0 },
                new() { CommandId = "NextPage", Order = 1 },
                new() { CommandId = "ZoomIn", Order = 2 },
                new() { CommandId = "ZoomOut", Order = 3 },
                new() { CommandId = "FitWidth", Order = 4 },
                new() { CommandId = "FitWindow", Order = 5 }
            };
        }

        public void Normalize()
        {
            if (Buttons == null || Buttons.Count == 0)
            {
                Buttons = CreateDefaultButtons();
            }

            Buttons = Buttons
                .Where(button => button != null && !string.IsNullOrWhiteSpace(button.CommandId))
                .GroupBy(button => button.CommandId)
                .Select(group => group.OrderBy(button => button.Order).First())
                .OrderBy(button => button.Order)
                .ToList();

            foreach (var command in ToolbarCommandCatalog.All)
            {
                if (Buttons.All(button => button.CommandId != command.CommandId))
                {
                    Buttons.Add(new ToolbarButtonSetting
                    {
                        CommandId = command.CommandId,
                        IsVisible = false,
                        Order = Buttons.Count
                    });
                }
            }

            for (int i = 0; i < Buttons.Count; i++)
            {
                Buttons[i].Order = i;
            }
        }
    }
}
