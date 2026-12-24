using System;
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

    public static class ToolbarCommandCatalog
    {
        public static IReadOnlyList<CommandDefinition> All => CommandCatalog.ToolbarCommands;

        public static CommandDefinition? Find(string commandId) =>
            CommandCatalog.Find(commandId) is { CanShowInToolbar: true, IsImplemented: true } command
                ? command
                : null;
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
            if (!Enum.IsDefined(typeof(ToolbarDisplayMode), DisplayMode))
                DisplayMode = ToolbarDisplayMode.IconOnly;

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
