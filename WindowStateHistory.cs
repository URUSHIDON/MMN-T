using System.Windows;

namespace MangaMeeyaNext
{
    /// <summary>
    /// 最小化中も、最後の通常/最大化状態を保持する。
    /// </summary>
    public sealed class WindowStateHistory
    {
        public WindowState LastNonMinimizedState { get; private set; } = WindowState.Normal;

        public void Observe(WindowState state)
        {
            if (state != WindowState.Minimized)
                LastNonMinimizedState = state;
        }

        public void SetLastNonMinimizedState(WindowState state)
        {
            if (state != WindowState.Minimized)
                LastNonMinimizedState = state;
        }

        public bool ShouldPersistAsMaximized(WindowState currentState) =>
            currentState == WindowState.Maximized ||
            (currentState == WindowState.Minimized &&
             LastNonMinimizedState == WindowState.Maximized);
    }
}
