using System;
using System.Windows;

namespace MangaMeeyaNext
{
    /// <summary>
    /// ウィンドウ状態コマンドの遷移先を決定する。
    /// 全画面表示中の最大化要求は、全画面状態と退避済み通常状態を変更しない。
    /// </summary>
    public static class WindowStateCommandPolicy
    {
        public static bool TryGetTargetState(
            string? commandId,
            bool isFullScreen,
            out WindowState targetState)
        {
            if (string.Equals(commandId, "MinimizeWindow", StringComparison.Ordinal))
            {
                targetState = WindowState.Minimized;
                return true;
            }

            if (!isFullScreen &&
                string.Equals(commandId, "MaximizeWindow", StringComparison.Ordinal))
            {
                targetState = WindowState.Maximized;
                return true;
            }

            targetState = WindowState.Normal;
            return false;
        }
    }
}
