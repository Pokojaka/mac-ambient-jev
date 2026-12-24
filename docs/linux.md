# Linux 音声評価

portable 評価 CLI は `Package.swift` にある `MacAmbientJevEvaluateSession` と `MacAmbientJevEvaluateASR` の2本です。`MacAmbientJevProcessRecording` は音声を session に import し、VAD→ASR→任意の clause decisions を行って transcript を出力します。`MacAmbientJevTranscribeFile` は `FileTranscriptionPipeline` で単一ファイルを処理し、評価用 artifact を出力します。Swift の共通部分と通常検証は [testing.md](testing.md) を参照してください。

`MacAmbientJevEvaluateSession` は `<manifest.json> <segments.json>`、`MacAmbientJevEvaluateASR` は `<reference.txt> <asr-artifact.json> [--output asr-evaluation.json]` を受け取ります。

## 環境と実行範囲

- Python 3.12 以上。Linux 音声評価の Python unit test は pytest を使い、実モデル ASR は portable Swift の Haas-ja ONNX engine を使う。
- Python unit test には pytest が必要。音声変換には ffmpeg、Swift 評価器には Swift 6 系が必要。
- 実モデル CLI と `--full` は CPU 専用です。device 選択 option や CUDA fallback はありません。

以下はリポジトリルートから実行する。音声・参照文・出力先は、自分の実在するファイルや保存先を指す環境変数に設定する。

```bash
export PYTHONPATH="$PWD/tools/linux-audio${PYTHONPATH:+:$PYTHONPATH}"
bash scripts/verify_linux_audio.sh --smoke
```

corpus の取得（`urlopen`）と VOICEVOX CLI の curl 呼び出しには明示的な timeout があり（corpus 取得は接続・読み取りごとに60秒、VOICEVOX は接続5秒、version / speakers 15秒、`audio_query` 60秒、`synthesis` 300秒）、timeout は再試行せず明確なタイムアウトエラーにします。

`tools/linux-audio/run_suite.py` の smoke は portable package 検証、Python unit test、ffmpeg と Swift の有無を確認し、モデル推論を実行しません。full は[評価セット](#評価セットの全件評価)の全件を実モデルで処理し、CER・処理時間・メモリを出します。

| 全体状態 | 終了コード | 意味 |
| --- | --- | --- |
| `PASS` | 0 | 実行対象の check がすべて成功 |
| `FAIL` | 1 | 少なくとも一つの check が失敗 |
| `SKIPPED_MISSING_DEPENDENCY` | 2 | 失敗はないが、実行ファイルまたは採用済み baseline が欠けている |

FAIL は SKIP より優先する。標準出力は `overall`、`exit_code`、`checks` の JSON で、full が全件を測定した場合は `evaluation` に合計と各件の値が加わる。各 check は `name`、`status`、必要に応じて `item`、`model`、`revision`、`detail` を持つ。引数の誤りは argparse の usage error（終了コード 2）で、JSON を出さない。`--json` で同じ summary の保存先を指定できる。SKIP は推論や精度の合格を意味しない。

## 評価セットの全件評価

ASR や区切り方を替えるときは、次の 1 コマンドで評価セットの全件を測定し、採用済み baseline と比べます。Linux 専用で、必要なのは ffmpeg、Swift 6.2 系、Python 3.12 以上です。モデルと ONNX Runtime は固定した版を `.build` に取得し、取得済みでも毎回 hash を検証します。

```bash
bash scripts/verify_linux_audio.sh --full \
  --evaluation-set tools/corpora/evaluation-public-v1.json \
  --work-root "$WORK_ROOT" \
  --threads 2 \
  --json "$SUMMARY_JSON"
```

`--evaluation-set`、`--work-root`、`--threads` は必須で、`--json` は省略できます。`--threads` は ASR と VAD のすべての ONNX session の intra-op thread 数で、正の整数です。

Docker でも同じコマンドを使います。Mac と Windows ではこの方法で実行します。SwiftPM の cache は絶対 path に依存するので、リポジトリを host と同じ path に mount します。work root はリポジトリの外なら別に mount します。

```bash
docker run --rm -v "$PWD:$PWD" -w "$PWD" swift:6.2-noble bash -c '
  apt-get update && apt-get install -y python3 ffmpeg &&
  bash scripts/verify_linux_audio.sh --full \
    --evaluation-set tools/corpora/evaluation-public-v1.json \
    --work-root .build/asr-evaluation --threads 2'
```

処理は次の順に進みます。

1. 評価セットの全件の音声と参照文を用意する。1 件でも用意できなければ、用意できなかった全件の理由を出し、推論せずに失敗する。
2. ONNX Runtime、Silero VAD、Haas-ja を取得し、release の CLI を build する。
3. 1 件ごとに別の process で `MacAmbientJevTranscribeFile` を実行し、`MacAmbientJevEvaluateASR` で採点する。
4. 全件が終わったら `results` を置き換え、採用済み baseline と比べる。

`work-root` には次のものができます。

| path | 内容 |
| --- | --- |
| `cache/<item id>/` | download した素材。hash が一致すれば次の実行で使う |
| `results` 内の `record.json` | 評価 record。全件を測定できたときだけ作り、baseline より悪化した場合も残す |
| `results/<item id>/` | `haas-segments.json`、`haas-asr.json`、`asr-evaluation.json`、`reference.txt` |
| `failure.json` | 測定を完了できなかった実行の記録。次の実行の開始時に消す |

測定を完了できなかった実行は、以前の `results` を変更しません。`failure.json` の top-level は `schema_version: 1`、`evaluation_set`、`failures` で、`failures` の各要素は `stage`、`item`、`model`、`revision`、`reason` を持ちます。`stage` は `platform`、`ffmpeg`、`swift`、`material`、`onnxruntime`、`silero-vad`、`haas-asr`、`build`、`transcribe`、`evaluate` のどれかで、該当しない key は `null` です。

### 評価セットの manifest

公開素材のセットは [`evaluation-public-v1.json`](../tools/corpora/evaluation-public-v1.json) です。CSJ 公式ページの[公開サンプル](https://clrd.ninjal.ac.jp/csj/sample.html) 5 件（学会講演、再朗読、模擬講演、インタビュー、課題指向対話）と、VOICEVOX の台本 1 件を含みます。CSJ のデータは二次配布が禁止されているため、commit も CI の artifact への upload もしません。

自分の講義録音は、同じ形式の manifest を録音と同じ[ローカル評価用の directory](../test-data/recordings/README.md)（Git 管理外）に置いて評価します。相対 path は manifest の directory から解決します。

```json
{
  "schema_version": 1,
  "id": "lectures-v1",
  "items": [
    {
      "id": "lecture-001",
      "source": "recording",
      "audio": {"path": "lecture-001/audio.m4a", "sha256": "<64桁>"},
      "reference": {"path": "lecture-001/reference.txt", "sha256": "<64桁>"},
      "reference_method": "人手で確認。フィラーの印は 2 モデルの和集合を裁定"
    }
  ]
}
```

| `source` | 必須 key | 参照文 |
| --- | --- | --- |
| `recording` | `audio`、`reference`、`reference_method` | 指定したファイル。`reference_method` に作り方を書く |
| `voicevox` | `audio`、`script` | 台本の全発話を連結した文 |
| `csj` | `audio`、`transcript`（各 `url`、`filename`、`sha256`） | 転記テキストから作る |

どの `source` も `id` が必要です。`id` と `filename` は単一の path 要素、`sha256` は小文字 64 桁の 16 進で、定義にない key、重複した `id`、hash の不一致は失敗です。音声は ffmpeg が読める形式ならよく、実行時に mono PCM16 / 16 kHz へ変換します。

### CER の計算

`MacAmbientJevEvaluateASR` は参照文を先に parse し、mark の構文を本文に含めず、必須片と任意片それぞれに normalizer version 1（NFKC、空白・句読点除去）を適用します。ASCII 括弧は `(F x)` / `(D x)` 以外、未知 tag、閉じていない・入れ子の mark を拒否し、エラー位置は1始まりの Swift 文字位置で示します。hypothesis には同じ normalizer だけを適用し、注釈 parse や任意文字の除去はしません。

編集距離は任意文字の削除を0、必須文字の削除を1、置換と挿入を各1とし、CER rate は必須参照文字数を分母にします。必須参照が空なら距離0の rate は0、それ以外は1。報告は top-level `cer` object と `normalizer_version` を持ち、`cer` は `rate`、`substitutions`、`deletions`（必須文字のみ）、`insertions`、`required_reference_characters`、`optional_reference_characters`、`hypothesis_characters` を持ちます。文字数・編集操作数は Swift の文字単位（Character）。

## セッション全体のファイル処理 CLI

`MacAmbientJevProcessRecording` は音声を session に import し、共通の [`NativeSessionProcessor`](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/NativeSessionProcessor.swift) で VAD→ASR を行い、`--with-decisions` 指定時は clause decisions も実行する portable CLI です。`--resume-session` は最新 generation の不足作業を再開し、保存済みの成功結果を保持します。`--inspect-session` は read-only です。decision retry は新しい immutable run を追記し、既存 run を書き換えません。

```text
MacAmbientJevProcessRecording --sessions-root ROOT [--keep-session] [--low-heat] [--with-decisions] --threads N AUDIO [OUTPUT]
MacAmbientJevProcessRecording --inspect-session UUID --sessions-root ROOT
MacAmbientJevProcessRecording --resume-session UUID --sessions-root ROOT [--low-heat] [--with-decisions] --threads N OUTPUT
```

`--sessions-root` は必須です。symlink ではなく、application support / cache の保護領域と重ならない安全な保存先を明示してください。import では必要に応じて session root を作成します。Portable の import / resume は `--threads N` が必須で、`N` は `1...min(4, 論理 CPU 数)` の整数です。ASR と decisions 用 tagger の ONNX session は `N`、VAD は常に1 thread で動作します。model 不要の `--inspect-session` は `--threads` を受け付けず、macOS の CLI では `--threads` 自体を指定できません。Portable の resume は export-only の場合も `--threads` が必要です。

Import の `AUDIO` に続く `OUTPUT` は省略でき、省略時は音声ファイルの親 directory に `segments.json` を作成します。import 時は stdout に `session_id: UUID` を出力します。`--keep-session` を指定しない import session は成功時・失敗時とも処理後に削除されます。失敗した session を調査または再開するために残す場合は、import に `--keep-session` を指定してください。`--inspect-session` と `--resume-session` の UUID にはこの `session_id` を使います。session root 直下の manifest を検索し、該当 manifest の `session_id` で folder を特定します。`--resume-session` は必須の `OUTPUT` へ export し、その path は symlink 解決後も対象 session folder の外でなければなりません。

`--inspect-session` は recovery action と storage maintenance の状態だけを返し、`--low-heat`、`--with-decisions`、`--threads`、`--keep-session`、measurement options や位置引数は指定できません。JSON の object は `{ "session_id": "...", "action": "...", "maintenance": null }` の3 key のみで、maintenance がない場合は `null` です。`--run-id`、`--metrics-output`、`--thermal-output`、`--memory-output` は Mac 専用の measurement options で、Linux / Windows はこれらを filesystem/session side effect より前に拒否します。

`--low-heat` は Portable では ASR の認識済み segment 間に約2秒の pacing wait を入れるだけです。Linux / Windows では thermal monitoring、thermal start gate、thermal state による pause は行いません。

Decisions は既定で無効です。`--with-decisions` のとき、認識テキストがある export は clause-boundary と content-priority の両 run が公開済みで、pending decision target がない場合に限り成功します。decision request が失敗した場合は session 内の公開済み local transcript は保持されますが、成功 export は作らず CLI は非0で終了します。その失敗 session が必要なら import に `--keep-session` を指定してください。認識テキストがない場合は空の `[]` を正常に export し、decision run は不要です。完了済み decisions の session を `--with-decisions` 付きで resume する場合は、recognized segment 配列を export し、model resources を作らず inference event も追加しません。decisions だけを retry する resume は ASR 推論を行いませんが、portable の基本 engine bundle は構築します。

成功時の import / resume output は、pretty-printed・sorted JSON の `MaterializedTranscriptSegment` 配列です。各要素は `segment_id`、`source`、`start_ms`、`end_ms`、`text`、`display_text`、`clause_state`、`clause_slices` を持ちます。

### Portable inference environment

`PortableProcessingConfiguration.resolve` は import と inference が必要な resume のときだけ portable model environment を読みます。inspect と export-only resume は model environment を読みません。decision-only retry は ASR 推論を行わない場合も base engine bundle を作るため、次の基本 model 設定を必要とします。

| 環境変数 | 必要な値 |
| --- | --- |
| `MAC_AMBIENT_JEV_SILERO_MODEL` | 絶対 path の既存 Silero ONNX model file |
| `HAAS_ASR_ONNX_MODEL_DIRECTORY` | 絶対 path の既存 Haas-ja ONNX model directory |
| `MAC_AMBIENT_JEV_CLAUSE_TAGGER_MODEL_DIRECTORY` | `--with-decisions` の場合のみ必要な、絶対 path の既存 clause-tagger model directory |

値に default はありません。model path を指定する CLI option、暗黙 download、path / model の fallback もありません。configuration は path/type を確認します。import または inference が必要な resume（decision-only retry を含み bundle を構築する場合）は、ProcessRecording が bundle 構築前に既存 manifest の全 pinned Haas ASR file（NOTICE を含む）を regular file・byte 数・streaming SHA-256 で検証します。この確認は read-only で download / deletion を行わず、エラー時は path を示して非0で終了し、import bootstrap / resume storage maintenance より前に失敗します。他の model を含む全 model の preflight ではありません。asset の取得方法は [Haas ASR](windows.md#haas-asr)、[Silero VAD](windows.md#silero-vad-フレーム推論)、[clause tagger](windows.md#発話文タガー-onnx-モデルの取得) を参照してください。CLI はそれらを自動実行しません.


Linux import は既存の CMiniaudio decoder を使い、WAV / FLAC / MP3 のみを受け付け、入力は既に 16 kHz mono である必要があります。channel mixing や sample-rate conversion はしません。`--threads` や model environment は下記の `MacAmbientJevTranscribeFile` の設定とは別です。

Linux での実行例です。path と `N` は実在する環境に合わせて明示してください。model assets と ONNX Runtime SDK の準備は上記リンク先と [ONNX Runtime](windows.md#onnx-runtime) の既存手順を参照してください。

```bash
export MAC_AMBIENT_JEV_SILERO_MODEL="/absolute/path/to/silero_vad_16k_op15.onnx"
export HAAS_ASR_ONNX_MODEL_DIRECTORY="/absolute/path/to/models/haas-ja-onnx-int8dyn"
export MAC_AMBIENT_JEV_CLAUSE_TAGGER_MODEL_DIRECTORY="/absolute/path/to/models/clause-tagger"
swift run --package-path app/MacAmbientJev MacAmbientJevProcessRecording \
  --sessions-root "/absolute/path/to/sessions" \
  --keep-session --with-decisions --threads 1 \
  "/absolute/path/to/recording-16k-mono.wav" \
  "/absolute/path/to/output/segments.json"
```

実装と関連 test は [`ProcessRecordingArguments.swift`](../app/MacAmbientJev/Sources/MacAmbientJevProcessRecording/ProcessRecordingArguments.swift)、[`main.swift`](../app/MacAmbientJev/Sources/MacAmbientJevProcessRecording/main.swift)、[`ProcessRecordingArgumentsTests.swift`](../app/MacAmbientJev/Tests/MacAmbientJevProcessRecordingTests/ProcessRecordingArgumentsTests.swift)、[`ProcessRecordingSafetyTests.swift`](../app/MacAmbientJev/Tests/MacAmbientJevProcessRecordingTests/ProcessRecordingSafetyTests.swift)、[`SessionFileProcessingServiceTests.swift`](../app/MacAmbientJev/Tests/MacAmbientJevPipelineTests/SessionFileProcessingServiceTests.swift)、[`SessionProcessingTests.swift`](../app/MacAmbientJev/Tests/MacAmbientJevPipelineTests/SessionProcessingTests.swift)、[`PortableProcessingConfiguration.swift`](../app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime/PortableProcessingConfiguration.swift)、[`PortableProcessingConfigurationTests.swift`](../app/MacAmbientJev/Tests/MacAmbientJevPortableRuntimeTests/PortableProcessingConfigurationTests.swift) を参照してください。

## ファイル文字起こし CLI

`MacAmbientJevTranscribeFile` は [`FileTranscriptionPipeline`](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/FileTranscriptionPipeline.swift) を使い、Silero VAD→ASR で区間別 transcript、primary JSON、評価用 artifact を出力します。この CLI に thermal 制御や pacing wait はありません。

セッション処理の区間規則は [Silero VAD の区間検出](windows.md#silero-vad-の区間検出) と同じです。4,096 sample / 256 ms chunk、開始閾値 0.50・終了閾値 0.35、pre-roll 0.10 秒、最大 speech range 14 秒、外側 segment span 30 秒、無音 0.75 秒、分割探索 2.0 秒、energy frame 0.02 秒、独立 speech range の最短 0.5 秒を使います。

```text
MacAmbientJevTranscribeFile <audio-file> --silero-model <path> --asr-model-directory <dir> --threads <n> --output <file.json> --artifact-output <artifact.json>
```

`--help` だけを渡した場合は usage を表示して終了コード 0 で終了します。音声ファイルは必須の先頭位置引数です。5 個の option はそれぞれ必須で一度だけ指定し、option/value の組は任意の順に並べられます。

| option | 内容 |
| --- | --- |
| `--silero-model <path>` | Silero VAD ONNX model file |
| `--asr-model-directory <dir>` | Haas-ja ONNX model の既存 directory |
| `--threads <n>` | 正の Int32 範囲内の整数。ASR と VAD のすべての ONNX session の intra-op thread 数に使う |
| `--output <file.json>` | 区間時刻と区間別 transcript を保存する primary JSON |
| `--artifact-output <artifact.json>` | `MacAmbientJevEvaluateASR` 用 artifact v2 |

認識言語は日本語 (`ja`) 固定で、detected-language field は出力しません。5 個の option に default や環境変数 override はありません。不明・重複・欠落 option、余分な引数、不正な値は非 0 で失敗します。入力、Silero model、ASR model directory は読み取り可能な既存の通常ファイル / directory でなければなりません。出力先の親 directory は事前に存在する必要があります。`--output` と `--artifact-output` は既存 path を指定すると、処理開始前に非 0 で拒否されます。入力、primary 出力、artifact 出力は、path 標準化と symlink 解決後に互いに異なる必要があります。

音声 import と VAD の前に、CLI は Silero model の pinned SHA-256 と、`HaasASRModel.manifest()` に列挙された Haas-ja model の7ファイルを検証します。`ModelVerifier.verify` は通常ファイルと directory path、正確な byte 数、SHA-256 を確認します。この preflight は VAD 区間が空の場合も実行され、測定時間に含まれません。VAD が空の区間一覧を返した場合も処理は成功し、primary の `segments` は空、artifact の hypothesis は空文字です。この場合 ASR model の load / inference は行いません。

`MacAmbientJevTranscribeFile` は PortableRuntime の [`PortableAudioFileImporter.open(inputURL:sessionURL:)`](../app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime/PortableAudioFileImporter.swift) を呼びます。Core の [`AudioImporter`](../app/MacAmbientJev/Sources/MacAmbientJevCore/AudioImporter.swift) が入力を一度だけ `sessionURL/audio/original.*` にコピーし、[`PortableImportedAudioTimelineBuilder`](../app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime/PortableImportedAudioTimelineBuilder.swift) は保存済み original を再コピーせず、[`SessionLayout.processingDirectory`](../app/MacAmbientJev/Sources/MacAmbientJevCore/SessionLayout.swift)（audio directory 内の processing subdirectory）に processing timeline を作ります。共通 Core の [`ImportedAudioTimelineBuilding`](../app/MacAmbientJev/Sources/MacAmbientJevCore/ImportedAudioTimelineBuilding.swift) contract を使い、読み込み buffer は最大 8,192 frame、processing timeline は5秒単位の durable chunk に保存します。Linux は [`CMiniaudio`](../app/MacAmbientJev/Sources/CMiniaudio/README.md) 0.11.23 で WAV / FLAC / MP3 を読み、入力がすでに16 kHz mono であることを要求します。Linux では channel mixing と sample-rate conversion をせず、非対応形式・非 canonical 入力・decoder error は既存の明示エラーとして返し、別 decoder へ fallback しません。Windows は既存の WindowsSupport [`AudioFileTimelineBuilder`](../app/MacAmbientJev/Sources/MacAmbientJevWindowsSupport/AudioFileTimelineBuilder.swift) に decode と SRC を委譲し、WAV / FLAC / MP3 / M4A / AAC を扱います。AAC encoder priming と canonical frame boundary の規則は [音声 import API](windows.md#音声-import-api) を参照してください。

`MacAmbientJevProcessRecording` は [`SessionProcessingAudio`](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/SessionProcessingAudio.swift) に builder を必須注入し、保存済み録音を [`SessionAudioReaders`](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/SessionAudioReaders.swift) で開きます。成功した録音の処理は [`RecordingAudioCompactor`](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/RecordingAudioCompactor.swift) で audio directory 内の `recording.flac` に compact して PCM processing timeline を削除します。import 元は audio directory の original file に保持し、processing timeline は一回の処理用に作成・削除します。

Linux で必要なら、既存の ffmpeg を使って事前に mono PCM16 / 16 kHz WAV を作れます。これは利用者が明示的に行う前処理であり、CLI の fallback ではありません。

```bash
ffmpeg -nostdin -i "$SOURCE_AUDIO" -map_metadata -1 -vn -ac 1 -ar 16000 -c:a pcm_s16le "$NORMALIZED_WAV"
```

invalid input や処理失敗では出力 JSON を作りません。CLI は import した original、processing timeline、event files を一時 scratch directory に置き、処理後に削除します。処理と scratch 削除の両方が失敗した場合は両方の error を報告し、削除だけが失敗した場合も filesystem error として返します（[`TranscribeFileCommand`](../app/MacAmbientJev/Sources/MacAmbientJevTranscribeFile/TranscribeFileCommand.swift)）。ユーザーの永続 session は作成しません。primary JSON と artifact JSON はそれぞれ atomic file write しますが、2 ファイルの pair 全体は transactional ではありません。

primary JSON の top-level keys は `schema_version`（常に `1`）、`asr`、`vad`、`segments`、`runtime` です。`asr` と `vad` はそれぞれ `RunProvenance` の `engine`、`model`、`version`、`configuration` を持ちます。`segments` は時系列の `start_ms`、`end_ms`、`text` 要素の配列で、frame 境界を最も近い整数 millisecond に ties-to-even で丸めます。`runtime` は `audio_seconds`、`model_load_seconds`、`inference_seconds`、`rtf` を持ちます。

primary の区間別時刻が発話境界を表し、評価 artifact の区間は全音声を包む CER 用 envelope です。

`model_load_seconds` は `PipelineCoordinator` が計測する `ASR.prepare()` のみです。`inference_seconds` は `segmentationSeconds + asrWallSeconds - model_load_seconds` で、lazy VAD model load / inference と event persistence を含みます。audio import、モデル identity preflight、ONNX environment の生成、model unload / scratch cleanup、JSON 出力は含みません。`rtf = inference_seconds / audio_seconds` です。負値または非有限の計測値・算出指標はエラーになり、0 へ clamp しません。この RTF は ASR-only warm RTF ではありません。

### Linux release build と実行

Python 3.12 以上、Swift 6.2 系、ONNX Runtime SDK、Silero model が必要です。Linux では入力音声を 16 kHz mono に用意してください。以下の `/absolute/path/...` は置換する例であり、既定 path ではありません。入力と出力親 directory は事前に存在させ、Haas-ja model directory は次の fetch command で取得します。

`scripts/fetch_onnxruntime.py` は公式 [Microsoft.ML.OnnxRuntime 1.31.0 NuGet package](https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime/1.31.0) から version `1.31.0` に固定した SDK を `.build/onnxruntime/1.31.0/{linux-x64|linux-arm64}` に展開し、`include` と `lib` を使います。Linux SDK には `libonnxruntime.so`、SONAME symlink `libonnxruntime.so.1 -> libonnxruntime.so`、`libonnxruntime_providers_shared.so` が含まれます。package size と SHA-256 の pin は [ONNX Runtime](windows.md#onnx-runtime) を参照してください。

```bash
set -eu
python3.12 scripts/fetch_onnxruntime.py
SILERO_MODEL="$(python3.12 scripts/fetch_silero_vad.py)"
HAAS_MODEL="$(python3.12 scripts/fetch_haas_asr_model.py --destination /absolute/path/to/models/haas-ja-onnx-int8dyn)"
swift build --package-path app/MacAmbientJev -c release --product MacAmbientJevTranscribeFile
BIN_DIR="$(swift build --package-path app/MacAmbientJev -c release --show-bin-path)"
"$BIN_DIR/MacAmbientJevTranscribeFile" \
  "/absolute/path/to/audio-16k-mono.wav" \
  --silero-model "$SILERO_MODEL" \
  --asr-model-directory "$HAAS_MODEL" \
  --threads 2 \
  --output "/absolute/path/to/output/segments.json" \
  --artifact-output "/absolute/path/to/output/asr-artifact.json"
```

ASR model directory は `scripts/fetch_haas_asr_model.py` が pinned manifest の repository / revision から取得した Haas-ja model directory です。Silero fetcher と Haas ASR fetcher は Python 3.12 以上を要求します。

ONNX 発話文タガー（ClauseTagger.onnx、tokenizer.json、export.json、LICENSE.txt、LICENSE.md）は、Hugging Face の [Pokojaka/modernbert-ja-30m-utterance-tagger](https://huggingface.co/Pokojaka/modernbert-ja-30m-utterance-tagger/tree/5c0213592cf8d59fc0b665183ab7536ddde05d1f) の commit `5c0213592cf8d59fc0b665183ab7536ddde05d1f` から `CLAUSE_TAGGER="$(python3.12 scripts/fetch_clause_tagger.py --format onnx)"` で取得します。model ID は Pokojaka/modernbert-ja-30m-utterance-tagger、model revision は `90501ea32d56d71f34287039512346537e0aaa4c8fd830e0c3b5746d8fb544c9` です。検証済み directory は `.build/clause-tagger-onnx/5c0213592cf8d59fc0b665183ab7536ddde05d1f/clause-tagger-onnx/` で、stdout の絶対 path を Swift の `ClauseTaggerAssets` に渡します。実モデルを使う test はこの directory を必須の環境変数 `MAC_AMBIENT_JEV_CLAUSE_TAGGER_MODEL_DIRECTORY` に設定して実行し、未設定や存在しない directory では skip せず失敗します。5ファイルの pin と検証、共有 manifest、取得処理の詳細は [windows.md](windows.md#発話文タガー-onnx-モデルの取得) を参照してください。Linux でも同じ manifest と fetcher を使います。

### artifact v2 の検証と CER 評価

`--artifact-output` は既存の schema v2 ASR artifact です。Python validator と portable evaluator は次のように実行します。

```bash
PYTHONPATH=tools/linux-audio python3 -c 'import json,sys; from common.artifact import validate_asr_artifact; validate_asr_artifact(json.load(open(sys.argv[1], encoding="utf-8")))' \
  "/absolute/path/to/output/asr-artifact.json"
swift run --package-path app/MacAmbientJev MacAmbientJevEvaluateASR \
  "/absolute/path/to/output/reference.txt" \
  "/absolute/path/to/output/asr-artifact.json" \
  --output "/absolute/path/to/output/asr-evaluation.json"
```

### 実モデル CLI の opt-in test

[`test_transcribe_file_cli_model.py`](../tools/linux-audio/tests/test_transcribe_file_cli_model.py) は release CLI と evaluator を build し、primary JSON、artifact validator、実音声 fixture に対する CER `<= 0.15` を検査します。既定では skip です。`RUN_MODEL_TESTS=1` のときは `HAAS_ASR_ONNX_MODEL_DIRECTORY`（絶対 path の既存 readable directory）と `MAC_AMBIENT_JEV_SILERO_MODEL`（readable model file）が必須で、設定欠落時は test failure です。repository root から実行します。

```bash
set -eu
cd tools/linux-audio
export RUN_MODEL_TESTS=1
export HAAS_ASR_ONNX_MODEL_DIRECTORY="/absolute/path/to/models/haas-ja-onnx-int8dyn"
SILERO_MODEL="$(python3.12 ../../scripts/fetch_silero_vad.py)"
export MAC_AMBIENT_JEV_SILERO_MODEL="$SILERO_MODEL"
uv run --python 3.12 --with pytest python -m pytest -q tests/test_transcribe_file_cli_model.py
```

CLI の unit tests は引数・path・import decode に加え、モデル不要で primary JSON / artifact の完全な payload schema、VAD segment text の順序と改行 join、provenance、RTF、計測値・configuration・path の error を検査します（[`TranscribeFileTests.swift`](../app/MacAmbientJev/Tests/MacAmbientJevTranscribeFileTests/TranscribeFileTests.swift)）。PortableRuntime の [`PortableAudioImportTests.swift`](../app/MacAmbientJev/Tests/MacAmbientJevPortableRuntimeTests/PortableAudioImportTests.swift) はモデル不要で stored-original builder が再コピーしないことと、Linux の非 canonical / 非対応入力の拒否を検査します。実モデルを使う Python integration test は opt-in で、release CLI の出力と CER を検査します。pipeline helper tests は [`FileTranscriptionPipelineTests.swift`](../app/MacAmbientJev/Tests/MacAmbientJevPipelineTests/FileTranscriptionPipelineTests.swift) にあります。

## 評価 artifact のスキーマ v2

厳密な Python validator は `tools/linux-audio/common/artifact.py` にあり、固定キー以外を拒否します。artifact は pinned Haas-ja CPU engine（`name: onnxruntime-haas-tdt`、model ID [Sanami/haas-ja-onnx/int8dyn](https://huggingface.co/Sanami/haas-ja-onnx/tree/354baedfd9612b00e74cc1ae87dff7f2c558db6f/int8dyn)、`backend: onnxruntime`、`device: cpu`、ONNX Runtime 1.31.0）だけを受け付けます。`engine.revision` は `haas-ja-v1.0@<commit>+onnxruntime@1.31.0` の形式で、`<commit>` は [haas_asr_model.json](../app/MacAmbientJev/Sources/MacAmbientJevHaasASR/Resources/haas_asr_model.json) の `commit` と一致しなければなりません。

`engine.inference_config` は `language: ja`、20 ms 以上・30 秒以下の入力、`tdt-greedy` decoding、frame ごとの最大10 symbol、正の `intra_op_threads`、`silero-final-transcript` segmentation を記録します。`runtime` は `audio_seconds`、`model_load_seconds`、`inference_seconds`、`rtf` のみです。有限の非負値で、audio length は正、`rtf` は `inference_seconds / audio_seconds` と一致します。CUDA / VRAM の値や Transformers backend はありません。

### ASR の artifact

トップレベルは `schema_version: 2`、`engine`、`segments`、`runtime` のみです。`segments` は全音声を包む一つの CER 用 envelope で、発話時刻の精度を表すものではありません。segment は `start_ms: 0`、`end_ms: round(audio_seconds * 1000)`、認識 `text`、`language: ja` の四 key を持ちます。primary JSON にある VAD segment の開始・終了時刻が実際の区間境界です。Python validator は固定キー、engine identity、configuration、segment、runtime の型と整合条件を検証します。

## baseline との比較

`tools/linux-audio/common/baseline.py` の評価 record は `schema_version: 3`、`evaluation_set`、`platform`、`engine`、`normalizer_version`、`items` の 6 key です。`items` の各要素は `corpus`（元の音声と、生成した参照文の SHA-256）と `metrics` を持ちます。`metrics` は `edits`、`required_characters`、`audio_seconds`、`model_load_seconds`、`inference_seconds`、`peak_memory_bytes` です。CER と RTF はこの値から計算します。合計の CER は全件の編集数の和を必須文字数の和で割った値、合計のメモリは各件の最大値です。`peak_memory_bytes` は `MacAmbientJevTranscribeFile` の process の最大常駐メモリです。

採用済み baseline は `baselines/<evaluation_set>/<platform>.json` に置きます。`platform` は `linux-x86_64` のように OS と CPU の種類を表し、platform ごとに baseline を分けます。`evaluation_set`、`platform`、`engine`、`normalizer_version`、各件の `corpus` のどれかが baseline と違う場合は、比較を拒否して `FAIL` にします。`engine` は model revision、ONNX Runtime の版、`--threads` を含みます。baseline がない場合は `SKIPPED_MISSING_DEPENDENCY` です。

次のどれかに当てはまると悪化として `FAIL` にします。

| 値 | 許容する増加 |
| --- | --- |
| 合計の CER | 0.005（0.5 ポイント） |
| 1 件ごとの CER | 0.02（2 ポイント） |
| 合計のメモリ | 10% |

公開素材では、開発機、手元の Docker、GitHub の runner（すべて x86_64）で全件の編集数が一致し、メモリの差は 1% 未満でした。1 件の必須文字数は 200〜400 字で、2 ポイントは 4〜8 文字にあたります。RTF は同じ条件でも 0.074〜0.108 と変わるため、値と所要時間を表示するだけで、合否には使いません。

baseline の採用は、結果を確認した人が明示的に行います。suite は `baselines` に書き込みません。

```bash
python3 tools/linux-audio/promote_baseline.py "$WORK_ROOT/results/record.json"
```

record には音声・参照文・認識結果の本文が入らないので、講義録音の baseline も commit できます。

## VOICEVOX の評価 corpus

固定台本は `tools/corpora/voicevox-ja-core-v1.json` にある。`tools/linux-audio/common/voicevox_cli.py` は VOICEVOX の `/audio_query` が返す JSON を synthesis に渡し、WAV と query を保存します。合成が失敗しても、出力先に既にある WAV は削除せず残します。API endpoint はリポジトリ内のパスではありません。

```bash
python3 -m common.voicevox_cli \
  --base-url http://127.0.0.1:50021 \
  --text '今日は音声認識の動作を確認します。' \
  --style-id 3 \
  --output "$VOICEVOX_WAV" \
  --query-output "$VOICEVOX_QUERY"
```

評価セットは、台本の全発話を 1 秒の無音でつないだ `tools/corpora/voicevox-ja-core-v1.wav` を使うので、評価の実行に VOICEVOX ENGINE は要りません。台本を変えたときは次のコマンドで WAV を作り直し、表示された SHA-256 を manifest に書きます。生成条件とクレジットは [`voicevox-ja-core-v1.LICENSE.txt`](../tools/corpora/voicevox-ja-core-v1.LICENSE.txt) にあります。

```bash
PYTHONPATH=tools/linux-audio python3 tools/linux-audio/synthesize_script.py \
  tools/corpora/voicevox-ja-core-v1.json \
  --base-url http://127.0.0.1:50021 \
  --style-id 3 \
  --output tools/corpora/voicevox-ja-core-v1.wav
```

## CSJ の評価素材と外部音声

音声正規化 `normalize_to_wav` は source と destination に異なるファイルを要求する。同一ファイルへ解決されるパス（シンボリックリンクを含む）は、出力先を変更する前に ValueError で拒否する。成功時は mono PCM16 / 16 kHz WAV を出力する。

`tools/linux-audio/common/csj.py` の parser は番号・秒単位 start-end・英字ラベルを持つ header と、surface と katakana を `&` で区切る本文を読み、空行と `%` コメントを無視します。CSJ の入れ子 F/D/? 注釈では外側 F/D を任意 mark として保ち、その内側の注釈を外側の本文へ平坦化します。`(? x)` は必須の `x`、`(?)` は空になり、任意 mark の外側にある `?` wrapper 内の F/D mark は保ちます。header の `<笑>`・`<雑音>` 等は非言語区間で、本文や参照文を持ちません。未知の書式、本文のない speech、非言語区間の本文、不正時刻は明示エラーです。

既存 cache の SHA-256 不一致は直ちに失敗し、暗黙の再取得で上書きしない。新規 download も hash を検証してから公開する。cache のファイルは通常ファイルでなければならず、シンボリックリンクは拒否する。

## CI の実推論

[portable-core.yml](../.github/workflows/portable-core.yml) の `linux-model-e2e` は通常の Linux build / test job と並ぶ実モデル検証 job です。`swift:6.2-noble` 上で45分以内に `tools/linux-audio` の Python unit test を行い、続けて `bash scripts/verify_portable.sh --full-model` を実行します。Silero VAD、Haas ASR、clause tagger の数値 suite と ProcessRecording / fake-capture engine acceptance を実行します。

job は `.build/haas-asr-model`、`.build/silero-vad`、`.build/clause-tagger-onnx` を OS・architecture と pinned manifest / fetcher / `pinned_download.py` の hash を含む key で cache します。cache hit でも verification を行い、ONNX Runtime は毎回取得します。明示 cache save は main への push で restore miss の場合だけです。

同じ workflow の `asr-evaluation` job は、main への push と、`run_linux` を有効にした手動実行で、公開素材の評価セットに[同じコマンド](#評価セットの全件評価)を実行します。pull request では実行しません。upload するのは数値だけの `record.json`、`failure.json`、summary で、CSJ の音声・転記・認識結果は upload しません。
