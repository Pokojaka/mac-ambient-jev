# 開発ルール

- 挙動、保存形式、CLI フラグ、ファイル配置を変更するコミットでは、対応する docs 内の文書を同じコミットで更新する。現行仕様を本文へ直接反映し、日付付きの追記はしない。
- 製品ルールは [docs/decisions.md](docs/decisions.md) に置く。
- 日付付きの測定記録は [docs/records/](docs/records/) に置く。
- 提案と未実装の作業は GitHub issues に置き、docs には書かない。

## 絶対ルール

- 後方互換、互換性、エイリアスが明示的に必要とされていない限り、後方互換のための実装は絶対に行わない。明示的に求められない限りは必ず、実装をよりシンプルでクリーンにするための後方互換を残さない破壊的変更を行う。破壊的変更を行う際は、歴史的経緯を思わせるような痕跡すら完全に抹消する。初めからそうであったかのようにコードベースを変更する。
- 明示的な要求がない限り、互換レイヤ・silent fallback・場当たり的な代替経路を追加しないこと。
- fallback は原則的に禁止。failing fast を心がけること。安全に継続できない場合は、明確なエラーを raise すること。`os.getenv()`などにデフォルト引数を入れてフォールバックするのも厳禁。

## 検証

以下は macOS の検証コマンドで、リポジトリのルートから実行する。ONNX Runtime SDK は公式 [Microsoft.ML.OnnxRuntime 1.31.0 NuGet package](https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime/1.31.0) を使い、package は159626085 bytes、SHA-256 `7e35fdb4f5adb62f01e60798e2e5ed05108f5fbbe1cca03fbcc37903cf7c5e3b` に固定する。取得 URL と展開 layout は [docs/windows.md#onnx-runtime](docs/windows.md#onnx-runtime) を参照する。

```bash
python3 -B scripts/check_portable_core.py
python3 scripts/check_doc_references.py
python3 -B scripts/check_pins.py
dotnet restore app/Windows/MacAmbientJev.Portable.slnx --locked-mode
dotnet test app/Windows/MacAmbientJev.Portable.slnx -c Release --no-restore
python3 -B scripts/fetch_onnxruntime.py
swift build --package-path app/MacAmbientJev
export MAC_AMBIENT_JEV_SILERO_MODEL="$(python3 -B scripts/fetch_silero_vad.py)"
swift test --package-path app/MacAmbientJev
bash scripts/verify_v1.sh
```

C# の portable libraries / tests は WinUI や Swift の build を必要とせず、macOS / Linux / Windows で実行できます（詳細は [docs/testing.md](docs/testing.md) と [docs/windows.md](docs/windows.md) を参照）。

Windows 専用 WinUI shell の build / publish は Windows PowerShell 5.1（`powershell`）で実行します。`C:\builds` は事前に存在し、各 destination は未作成である必要があります。詳細と起動確認は [docs/testing.md](docs/testing.md) を参照してください。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/build-windows-shell.ps1 -Version 0.0.0-dev -Architecture x64 -Destination C:\builds\windows-shell-x64
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/build-windows-shell.ps1 -Version 0.0.0-dev -Architecture ARM64 -Destination C:\builds\windows-shell-arm64
```

Windows CI は Windows PowerShell 5.1（`powershell`）を使い、`pwsh` は使いません。[`scripts/test-windows.ps1`](scripts/test-windows.ps1) は Swift build / tests と Engine.Tests（実 engine smoke test と C#→Swift harness）を実行します。portable solution tests は別の CI job です（[詳細](docs/testing.md#windows-c-process-client-tests)）。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-windows.ps1
```

Linux 評価ツールのテストは作業ディレクトリを tools 内の linux-audio にして実行する。

```bash
uv run --python 3.12 --with pytest python -m pytest -q tests
```

モデルテスト、CLI、計測の詳細は [docs/testing.md](docs/testing.md) を参照。マイク・システム音声の権限や GUI の操作確認は、ビルドと単体テストだけでは検証できない。

Windows / Linux では共通コアと評価 CLI の build・test を行い、macOS 専用の `verify_v1.sh` は Mac の CI で実行する。Windows の環境と保存規則は [docs/windows.md](docs/windows.md) を参照。Core の OS 固有 import と禁止 framework は `python3 -B scripts/check_portable_core.py` で検査する。
