using MacAmbientJev.Presentation;
using Xunit;

namespace MacAmbientJev.Presentation.Tests;

public sealed class ToastRegistrationTests
{
    [Fact]
    public void RegistrationDeterminesNoticeAndDeviceLostToast()
    {
        ToastRegistration unavailable = new ToastRegistration.Unavailable(new Exception("raw failure"));
        Assert.False(unavailable.ShowDeviceLostToast);
        Assert.Equal("通知を登録できませんでした。録音デバイスの切断は、このウィンドウのダイアログで知らせます。", unavailable.RegistrationNotice);

        ToastRegistration registered = new ToastRegistration.Registered();
        Assert.True(registered.ShowDeviceLostToast);
        Assert.Null(registered.RegistrationNotice);
    }
}
