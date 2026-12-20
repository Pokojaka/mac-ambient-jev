namespace MacAmbientJev.Presentation;

public sealed class ShutdownRelaunch
{
    private readonly object _gate = new();
    private bool _closing, _requested, _completedNormally;

    public bool IsClosing { get { lock (_gate) return _closing; } }
    public void BeginClose() { lock (_gate) _closing = true; }
    public void CancelClose()
    {
        lock (_gate)
        {
            _closing = false;
            _requested = false;
            _completedNormally = false;
        }
    }
    public bool TryDeferRedirect()
    {
        lock (_gate)
        {
            if (!_closing) return false;
            _requested = true;
            return true;
        }
    }
    public void CompleteClose(bool completedNormally) { lock (_gate) _completedNormally = completedNormally; }
    public bool TakeRelaunchRequest()
    {
        lock (_gate)
        {
            if (!_completedNormally || !_requested) return false;
            _closing = false;
            _requested = false;
            _completedNormally = false;
            return true;
        }
    }
}
