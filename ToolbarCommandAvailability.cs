using System;

namespace MangaMeeyaNext
{
    /// <summary>
    /// ツールバーコマンドの有効状態をUIから分離して判定する。
    /// </summary>
    public static class ToolbarCommandAvailability
    {
        public static bool IsEnabled(string? commandId, int currentIndex, int imageCount)
        {
            bool hasImages = imageCount > 0;
            return commandId switch
            {
                "OpenFile" or "OpenFolder" => true,
                "ZoomIn" or "ZoomOut" or "FitWindow" or "FitWidth" or
                    "FitHeight" or "OriginalSize" or "FitImageToWindow" => true,
                "ToggleMenuBar" or "ToggleToolBar" or "ToggleFullScreen" or
                    "ToggleSpreadMode" or "ToggleReadingDirection" or "ToggleCoverAlone" or
                    "MinimizeWindow" or "MaximizeWindow" => true,
                "PreviousPage" or "ShiftImageBackward" or "PageJumpBackward" or
                "FixedImageBackward" or "RatioImageBackward" => hasImages && currentIndex > 0,
                "NextPage" or "ShiftImageForward" or "PageJumpForward" or
                "FixedImageForward" or "RatioImageForward" => currentIndex >= 0 && currentIndex < imageCount - 1,
                "FirstPage" => hasImages && currentIndex > 0,
                "LastPage" => hasImages && currentIndex < imageCount - 1,
                "GoToPage" or "ShowThumbnails" => hasImages,
                _ => false
            };
        }
    }
}
