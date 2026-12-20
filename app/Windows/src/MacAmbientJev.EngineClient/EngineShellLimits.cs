namespace MacAmbientJev.EngineClient;

/// <summary>Values the shell shares with the engine. The Swift engine states the same values in
/// <c>EngineApplicationConfiguration.productionShutdownPauseTimeout</c> and <c>AppPaths.dataFolderName</c>;
/// both sides are tested against <c>engine-limits.json</c>.</summary>
public static class EngineShellLimits
{
    /// <summary>How long the shell waits for the engine to close before it offers a forced exit. It must exceed
    /// the engine's own shutdown pause.</summary>
    public static readonly TimeSpan CloseWait = TimeSpan.FromSeconds(60);

    /// <summary>The folder under LocalAppData that holds the engine's data and the shell's logs.</summary>
    public const string DataFolderName = "mac-ambient-jev";
}
