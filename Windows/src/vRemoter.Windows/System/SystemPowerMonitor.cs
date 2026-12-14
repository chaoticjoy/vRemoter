using System.Windows.Interop;

namespace vRemoter.Windows.SystemSupport;

/// <summary>
/// Listens for top-level WM_POWERBROADCAST notifications to pause BLE work
/// on suspend and resume only on full user wake (ignoring PBT_APMRESUMEAUTOMATIC).
/// </summary>
public sealed class SystemPowerMonitor : IDisposable
{
    private const int WmPowerBroadcast = 0x0218;
    private const int PbtApmSuspend = 0x0004;
    private const int PbtApmResumeSuspend = 0x0007;
    private const int PbtApmResumeAutomatic = 0x0012;
    private const int WsExToolWindow = 0x00000080;

    private HwndSource? _hwndSource;
    private bool _started;

    public event Action? Suspending;
    public event Action? Resumed;

    public void Start()
    {
        if (_started) return;
        _started = true;

        var parameters = new HwndSourceParameters("vRemoterPowerSink")
        {
            ParentWindow = IntPtr.Zero,
            Width = 0,
            Height = 0,
            WindowStyle = 0,
            ExtendedWindowStyle = WsExToolWindow
        };
        _hwndSource = new HwndSource(parameters);
        _hwndSource.AddHook(WndProc);
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WmPowerBroadcast)
        {
            int powerEvent = unchecked((int)wParam.ToInt64());
            switch (powerEvent)
            {
                case PbtApmSuspend:
                    Suspending?.Invoke();
                    break;
                case PbtApmResumeSuspend:
                    Resumed?.Invoke();
                    break;
                case PbtApmResumeAutomatic:
                    LogService.Write("[POWER] automatic wake ignored (waiting for full resume)");
                    break;
            }
        }
        return IntPtr.Zero;
    }

    public void Dispose()
    {
        if (!_started) return;
        _started = false;
        if (_hwndSource is not null)
        {
            _hwndSource.RemoveHook(WndProc);
            _hwndSource.Dispose();
            _hwndSource = null;
        }
    }
}
