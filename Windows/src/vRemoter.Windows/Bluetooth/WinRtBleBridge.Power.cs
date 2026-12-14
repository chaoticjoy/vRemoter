using vRemoter.Windows.SystemSupport;

namespace vRemoter.Windows.Bluetooth;

public sealed partial class WinRtBleBridge
{
    private volatile bool _isSystemSleeping;
    private CancellationTokenSource? _wakeReconnectCts;

    public void OnSystemSuspending()
    {
        if (!_isStarted || _isSystemSleeping) return;
        _isSystemSleeping = true;
        CancelWakeReconnect();
        LogService.Write($"[{_logTag}] system suspending; pausing BLE watcher & reconnect");

        _watcher.Stop();
        StopKeepAliveTimer();
        CancelCloseTimeout();

        if (_isStreaming)
        {
            try
            {
                byte[] cmd = _protocol.MicCloseCommand(_streamId);
                _ = WriteCommandAsync(cmd);
            }
            catch { }
            FinishAudioStreamLocally(0xFD);
        }

        DisconnectGatt();
    }

    public void OnSystemResumed()
    {
        if (!_isStarted || !_isSystemSleeping) return;
        _isSystemSleeping = false;
        LogService.Write($"[{_logTag}] system resumed (FullWake); scheduling BLE reconnect");

        var cts = new CancellationTokenSource();
        var previous = Interlocked.Exchange(ref _wakeReconnectCts, cts);
        try { previous?.Cancel(); previous?.Dispose(); } catch { }

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(TimeSpan.FromMilliseconds(1500), cts.Token);
                if (!_isStarted || _isSystemSleeping || cts.IsCancellationRequested) return;

                _watcher.Start();
                if (_enableHidsFallback)
                {
                    await EnsureDriverAndReconnectAsync();
                }
                else if (!_isConnected && _watcher.SavedAddress != 0)
                {
                    PokeReconnect();
                }
            }
            catch (OperationCanceledException)
            {
            }
            catch (Exception ex)
            {
                LogService.Write($"[{_logTag}] wake reconnect warning: {ex.Message}");
            }
        });
    }

    private void CancelWakeReconnect()
    {
        var previous = Interlocked.Exchange(ref _wakeReconnectCts, null);
        if (previous is null) return;
        try { previous.Cancel(); } catch { }
        try { previous.Dispose(); } catch { }
    }
}
