using System;

namespace MangaMeeyaNext
{
    /// <summary>
    /// 画像未読込時を含むポインター入力から実行できるコマンドを判定する。
    /// </summary>
    public static class PointerCommandAvailability
    {
        public static bool CanDispatch(string? commandId, int imageCount)
        {
            if (imageCount < 0 || string.IsNullOrWhiteSpace(commandId) ||
                string.Equals(commandId, "None", StringComparison.Ordinal))
                return false;

            if (!CommandCatalog.IsImplemented(commandId))
                return false;

            if (imageCount > 0)
                return true;

            return commandId is
                "OpenFile" or "OpenFolder" or
                "ZoomIn" or "ZoomOut" or "FitWindow" or "FitWidth" or
                "FitHeight" or "OriginalSize" or "FitImageToWindow" or
                "ToggleMenuBar" or "ToggleToolBar" or "ToggleFullScreen" or
                "ToggleSpreadMode" or "ToggleReadingDirection" or "ToggleCoverAlone" or
                "MinimizeWindow" or "MaximizeWindow";
        }
    }
}
