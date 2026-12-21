using System.Collections.Generic;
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
        }
    }
}
