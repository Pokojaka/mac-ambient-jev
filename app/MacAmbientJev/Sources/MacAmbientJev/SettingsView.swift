import AVFoundation
import SwiftUI
import MacAmbientJevCore
import MacAmbientJevPipeline

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState

    @AppStorage var usesGPUForASR: Bool
    @AppStorage var automaticMicInputVolume: Bool
    @AppStorage var isAutoExportEnabled: Bool
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var isCheckingModel = false
    @State private var checkedModelIdentity: ClauseTaggerModelIdentity?
    @State private var isRevealingExportDirectory = false
    @State private var isRetryingDeferred = false
    @State private var microphoneAccess = AVCaptureDevice.authorizationStatus(for: .audio)

    init(userDefaults: UserDefaults) {
        _usesGPUForASR = AppStorage(
            wrappedValue: ASRComputePreference.initialValue, ASRComputePreference.key, store: userDefaults
        )
        _automaticMicInputVolume = AppStorage(
            wrappedValue: MicInputVolumePreference.initialValue, MicInputVolumePreference.key, store: userDefaults
        )
        _isAutoExportEnabled = AppStorage(
            wrappedValue: ExportDestinationStore.autoExportInitialValue, ExportDestinationStore.autoExportKey, store: userDefaults
        )
    }

    /// The download size of the models this run of the app uses.
    private var modelSizeText: String {
        appState.modelPreparation.requiredModels.contains(.asrGPUEncoder) ? "約1.33 GB" : "約690 MB"
    }

    private func modelStateColor(_ state: MacModelState) -> Color {
        if case .failed = state { return .orange }
        return .secondary
    }

    var body: some View {
        Form {
            Section("アプリ情報") {
                LabeledContent("バージョン", value: Self.bundleString("CFBundleShortVersionString"))
                LabeledContent("ビルド", value: Self.bundleString("CFBundleVersion"))
            }

            Section("モデル") {
                ForEach(appState.modelPreparation.requiredModels, id: \.self) { model in
                    LabeledContent(model.displayName) {
                        Text(appState.modelPreparation.state(model).text)
                            .foregroundStyle(modelStateColor(appState.modelPreparation.state(model)))
                            .multilineTextAlignment(.trailing)
                    }
                }

                if appState.modelPreparation.phase == .downloading {
                    ProgressView(value: appState.modelPreparation.fractionDone)
                        .accessibilityLabel("モデルのダウンロード")
                    Text(appState.modelPreparation.percentText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if appState.modelPreparation.phase != .ready {
                    Button("モデルを取得") {
                        appState.retryModelPreparation()
                    }
                    .disabled(appState.isStoppingForQuit
                        || appState.modelPreparation.phase == .downloading
                        || appState.modelPreparation.phase == .loading)
                    .help(appState.isStoppingForQuit
                        ? AppState.quitStoppingMessage("モデルの取得を開始")
                        : "音声認識・発話区間検出のモデル（合計\(modelSizeText)）をダウンロードして確認する。失敗したときの再試行にも使う")
                }

                Text("モデルは合計\(modelSizeText)で、アプリ内にダウンロードします。モデルがなくても録音は保存され、そろった時点で文字起こしが自動で始まります。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("音声認識に GPU を使う", isOn: $usesGPUForASR)
                    .help("音声認識の計算の大部分を GPU で行う。切ると CPU だけで行う")
                Text("切り替えは、アプリを開き直すと反映されます。使うには約640 MBのモデルを追加でダウンロードします。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("保存先") {
                LabeledContent("録音データ") {
                    Text(appState.paths.sessionsRoot.path)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(appState.paths.sessionsRoot.path)
                }

                Button("Finderで表示") {
                    appState.revealSessionsRoot()
                }
                .help("全録音を保存している sessions フォルダを開く")

                if let message = appState.sessionsRootMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                LabeledContent("書き出し先") {
                    Text(appState.exportDirectoryPath ?? "未設定")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(appState.exportDirectoryPath ?? "書き出し先は未設定")
                }

                HStack {
                    Button("フォルダを選択…") {
                        appState.chooseExportDirectory()
                    }
                    .help("文字起こしと音声の書き出し先を選択")
                    Button("Finderで表示") {
                        isRevealingExportDirectory = true
                        Task {
                            await appState.revealExportDirectory()
                            isRevealingExportDirectory = false
                        }
                    }
                    .disabled(appState.exportDirectoryPath == nil || isRevealingExportDirectory)
                    .help(appState.exportDirectoryPath == nil ? "書き出し先を選ぶと表示可能" : "書き出し先フォルダを開く")
                    if isRevealingExportDirectory {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Finderで表示しています")
                    }
                }

                Toggle("処理完了後に自動で書き出す", isOn: $isAutoExportEnabled)
                    .onChange(of: isAutoExportEnabled) {
                        appState.autoExportSettingDidChange()
                    }
                    .disabled(appState.exportDirectoryPath == nil)
                    .help(appState.exportDirectoryPath == nil ? "書き出し先を選ぶと設定可能" : "処理が終わった録音を書き出し先へ自動で保存")

                Text("録音ごとにフォルダを作り、文字起こし（transcript.txt）と音声を保存します。録音した音声は可逆圧縮の FLAC、読み込んだ音声は元のファイルのままです。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let message = appState.exportDestinationMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("発話文の判定") {
                Text(
                    "録音、発話区間検出、音声認識、発話文の判定はすべてこの Mac 上で動作し、判定テキストをネットワークに送信しません。BTSJ の発話文では、「けど」「が」「し」に続くフィラーや倒置・後付けだけでは新しい単位に分割しません。判定モデルを読み込めない間も文字起こしは継続します。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                Button("モデルを確認") {
                    Task { await checkModel() }
                }
                .disabled(decisionControlsDisabled)
                .help(appState.isStoppingForQuit
                    ? AppState.quitStoppingMessage("モデルの確認を開始")
                    : decisionControlsDisabled ? "録音中・処理中は確認不可" : "発話文判定モデルを読み込めるか確認")

                if let checkedModelIdentity {
                    Text("モデル ID: \(checkedModelIdentity.modelID)")
                        .font(.caption)
                        .textSelection(.enabled)
                    Text("revision: \(checkedModelIdentity.revision)")
                        .font(.caption)
                        .textSelection(.enabled)
                }

                HStack {
                    Button("保留中の判定を再試行") {
                        isRetryingDeferred = true
                        Task {
                            await appState.retryDeferredDecisions()
                            isRetryingDeferred = false
                        }
                    }
                    .disabled(decisionControlsDisabled)
                    .help(appState.isStoppingForQuit
                        ? AppState.quitStoppingMessage("判定の再試行を開始")
                        : decisionControlsDisabled ? "録音中・処理中は再試行不可" : "判定できなかった発話文をもう一度判定")
                    if isRetryingDeferred {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("保留中の判定を再試行しています")
                    }
                }

                if let statusMessage {
                    Label(
                        statusMessage,
                        systemImage: statusIsError
                            ? "exclamationmark.triangle.fill"
                            : "checkmark.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(statusIsError ? .red : .secondary)
                    .accessibilityElement(children: .combine)
                }
                if isCheckingModel {
                    ProgressView("モデルを確認しています")
                        .controlSize(.small)
                }
            }

            Section("マイク録音テスト") {
                Toggle("マイクの入力音量を自動調整する", isOn: $automaticMicInputVolume)
                    .disabled(appState.recordingPhase != .idle)
                    .help(appState.recordingPhase == .idle ? "マイク録音中だけシステムの入力音量を自動で変更" : "録音中は切り替え不可")

                Text("マイク録音中にシステムの入力音量を変更します。録音を停止すると元に戻します。手動で変更した場合は、その音量を保ちます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledContent("マイク権限", value: microphonePermissionText)

                Button("マイク権限を確認") {
                    Task {
                        _ = await AVCaptureDevice.requestAccess(for: .audio)
                        microphoneAccess = AVCaptureDevice.authorizationStatus(for: .audio)
                    }
                }
                .disabled(microphoneAccess != .notDetermined)
                .help(microphoneAccess == .notDetermined ? "マイクの使用許可をシステムに要求" : "許可の変更はシステム設定から")

                Text("メイン画面で「録音を開始」を押し、声を入れてから「録音を停止」を押してください。保存状態と文字起こしを確認できます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if microphoneAccess == .denied || microphoneAccess == .restricted {
                    Text("マイクを使用する場合は、システム設定の「プライバシーとセキュリティ」→「マイク」で許可してください。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 520, minHeight: 460)
        .task {
            microphoneAccess = AVCaptureDevice.authorizationStatus(for: .audio)
        }
    }

    private static func bundleString(_ key: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
            preconditionFailure("Info.plist に \(key) がありません")
        }
        return value
    }

    private var decisionControlsDisabled: Bool {
        appState.recordingPhase != .idle
            || appState.isStoppingForQuit
            || appState.isProcessing
            || isCheckingModel
            || isRetryingDeferred
    }

    private var microphonePermissionText: String {
        switch microphoneAccess {
        case .authorized: "許可済み"
        case .notDetermined: "未確認"
        case .denied: "拒否"
        case .restricted: "利用できません"
        @unknown default: "確認できません"
        }
    }

    private func checkModel() async {
        guard !decisionControlsDisabled else { return }
        isCheckingModel = true
        statusMessage = nil
        statusIsError = false
        checkedModelIdentity = nil
        defer { isCheckingModel = false }
        let factory = appState.decisionProviderFactory
        do {
            let identity = try await Task.detached(priority: .userInitiated) {
                try factory.localModelIdentity()
            }.value
            checkedModelIdentity = identity
            statusIsError = false
            statusMessage = "モデルのメタデータを確認しました"
        } catch {
            statusIsError = true
            statusMessage = "モデルを確認できませんでした: \(error.localizedDescription)"
        }
    }
}
