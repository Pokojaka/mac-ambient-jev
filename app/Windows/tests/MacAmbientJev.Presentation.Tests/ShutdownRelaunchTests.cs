using MacAmbientJev.Presentation;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed class ShutdownRelaunchTests
{
    [Fact]
    public void RedirectDuringClosingRelaunchesOnceOnlyAfterNormalShutdown()
    {
        var redirect = new ShutdownRelaunch();
        Assert.False(redirect.TryDeferRedirect());
        redirect.BeginClose();
        redirect.CompleteClose(true);
        Assert.False(redirect.TakeRelaunchRequest());

        redirect = new ShutdownRelaunch();
        redirect.BeginClose();
        Assert.True(redirect.TryDeferRedirect());
        redirect.CompleteClose(false);
        Assert.False(redirect.TakeRelaunchRequest());

        redirect.CancelClose();
        redirect.BeginClose();
        Assert.True(redirect.TryDeferRedirect());
        redirect.CancelClose();
        redirect.BeginClose();
        redirect.CompleteClose(true);
        Assert.False(redirect.TakeRelaunchRequest());

        redirect = new ShutdownRelaunch();
        redirect.BeginClose();
        Assert.True(redirect.TryDeferRedirect());
        Assert.True(redirect.TryDeferRedirect());
        Assert.False(redirect.TakeRelaunchRequest());
        redirect.CompleteClose(true);
        Assert.True(redirect.TakeRelaunchRequest());
        Assert.False(redirect.TakeRelaunchRequest());
    }
}
