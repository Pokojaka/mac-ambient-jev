namespace MacAmbientJev.Presentation;

public abstract record ToastRegistration
{
    private ToastRegistration() { }

    public abstract bool ShowDeviceLostToast { get; }
    public abstract string? RegistrationNotice { get; }

    public sealed record Registered : ToastRegistration
    {
        public override bool ShowDeviceLostToast => true;
        public override string? RegistrationNotice => null;
    }

    public sealed record Unavailable(Exception Reason) : ToastRegistration
    {
        public override bool ShowDeviceLostToast => false;
        public override string RegistrationNotice => "通知を登録できませんでした。録音デバイスの切断は、このウィンドウのダイアログで知らせます。";
    }
}
