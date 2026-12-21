# 日本語音声での VAD 比較（2026-12-21）

issue [#49](https://github.com/Pokojaka/mac-ambient-jev/issues/49) の計測記録。製品コードは変更していない。

## 環境と確認範囲

- JST 2026-12-21、commit `060f315e008076d2c1108fae4e220c9abafa3551`、branch `eval/vad-49`。FireRed 計測 worktree は HEAD `07aaeeced171834bf207b282778c762f27334c80`、branch `eval/vad-49-firered`。
- arm64 Apple M4、16 GiB、10 logical CPUs、macOS 27.0.1 (26A434)、[Swift 6.4](https://www.swift.org/blog/swift-6.4-released/)。
- 既存 parity input の読み込みは [AVAudioFile](https://developer.apple.com/documentation/AVFAudio/AVAudioFile)。音声、session、export、reference、artifact の一時物は workspace 外の `/tmp` に置く。CLI stdout/stderr の診断 log だけ `.build/vad-49/logs/` に保存し、音声を worktree へコピーしない。
- parity は `voicevox_long.wav` 1ファイルだけ PASS。これは app VAD と script comparator の fixture parity であり、候補モデル全体や講義セットの比較結果ではない。
- 既存 SwiftPM debug build と cached Swift objects を再利用（FireRed 用 scratch build も同様）し、scratch CLI のみ `-j 4` でリンク。`swift test --skip-build --filter VADParityFixtureTests` だけを実行し、fixture writer は skip、test は PASS。

## 1ファイルの parity

既存の ProcessRecording CLI と scratch Swift driver を同じコードで実行した。driver は Silero model validation、`SileroVADSegmentationEngine` / `SileroChunkScorer`、`VADTimelineProcessor`、`VADProbabilitySegmenter` / `VADSegmentationState` を使用。比較対象は丸めた export でなく、保存された正確な `segment.created.payload.speech_ranges`。

| 入力 | process-recording | scratch driver | 判定 |
| --- | --- | --- | --- |
| VOICEVOX `voicevox_long.wav`、18.464 s、SHA-256 `d50f7f2a1fe9665279689e53297772aeb52c43d9068c82ab21b21fa62cac78b2`、295424 frames | `[[[0,195360],[195360,295424]]]` | `[[[0,195360],[195360,295424]]]` | 完全一致、PASS |

従来の ProcessRecording CLI 全体は9.82 s（import、VAD、Haas 等を含む）、driver 全 process は初回1.08 s、controller 再実行0.20 sだった。これらは VAD RTF ではない。controller による再確認でも同じ exact ranges となり、2つの `asr.completed` event log の raw ordered Haas text も比較して一致した。controller 側の `VAD49_TIMING 295424 0.091718...` と wall 10.37 s はこの1ファイル確認だけの値であり、全体計測値として扱わない。従来の driver source/output は `/tmp/jev-vad49-parity.yuDW4HRF/` のみ。

## 入力と model provenance

- VOICEVOX core10 は既存 cache `$HOME/ml/haas-eval/audio/core10/<id>.wav`。10件を repo の [`voicevox-ja-core-v1.json`](../../tools/corpora/voicevox-ja-core-v1.json) manifest 順で照合し、local `audio/meta.json` の各 SHA-256 pin と一致することを確認。VOICEVOX 0.25.2、合計47.8401875 s。
- Reference speech label は元 PCM16 mono 16 kHz を160 sample（10 ms）ずつ評価し、末尾の partial frame も含める。mean square が `32768² × 10^(-55/10)` 以上の frame を active とし、連続 frame を merge。合計98 intervals、665046 sample frames（41.565375 s）。これは合成音声の energy label で、ASR transcript の時刻ではない。
- `lecture_c` は `$HOME/ml/mac-ambient-jev/asr-compare-1110/full/c0..c7.wav` と各 `.ref.txt`、合計2190.085 s。`lecture_w` は比較 directory top-level の `w0_03m02s`, `w1_10m10s`, `w2_21m09s`, `w3_30m04s` と各 paired `.ref.txt`、合計265.700 s。両セットは時間が重なる独立 subset とし、pool しない。Gemini Argon reference は人手検証済みでなく、相対比較用で絶対 accuracy の根拠ではない。CSJ audio は利用できない。
- `win90/lecture89.wav` は評価しない。89分全体の reference はなく、`asr-compare-1110/full/argon-transcript.md` は36:30 comparison audio に対応する generated text で89分全体の reference ではない。

Comparator assets は `.build/vad-49` に限って取得した。URL、revision、SHA-256 と、`.build/vad-49/fire-env-freeze.txt` に記録した FireRed venv の依存 version は以下のとおり。

| asset | revision / size | SHA-256 | 取得元 |
| --- | --- | --- | --- |
| Silero v6.3 `silero-v6.3.onnx` | [`v6.3 release`](https://github.com/snakers4/silero-vad/releases/tag/v6.3)、revision `63d4a2a7bfce8cd9bb39ed8fa0afcb5236d73e01`、1250932 bytes | `59892301a48e373121ff29ef512598b4e5ff7ebba1a461e05d490fb3c21b354b` | [revision-pinned raw ONNX](https://raw.githubusercontent.com/snakers4/silero-vad/63d4a2a7bfce8cd9bb39ed8fa0afcb5236d73e01/src/silero_vad/data/silero_vad_16k_op15.onnx) |
| TEN native `ten_vad` | release [v1.0-ONNX](https://github.com/TEN-framework/ten-vad/releases/tag/v1.0-ONNX)、revision `8e96899ba05a8e8c0e883ec7417e7a144bd9dec0`、744600 bytes。binary `get_version` = `2.1.0` | `81b2de13710670bb94fef315ab50fedc903a21c04c4290c6c2ac28d8b42e715a` | [macOS framework binary](https://raw.githubusercontent.com/TEN-framework/ten-vad/8e96899ba05a8e8c0e883ec7417e7a144bd9dec0/lib/macOS/ten_vad.framework/Versions/A/ten_vad)、API [ten_vad.h](https://raw.githubusercontent.com/TEN-framework/ten-vad/8e96899ba05a8e8c0e883ec7417e7a144bd9dec0/include/ten_vad.h) |
| FireRed `cmvn.ark` | `7990aaccc6b7aec1e527743bd30201f2c4a03b8c`, 1311 bytes | `c87f6f13edf0f0ec7535ddfc9cc3387d9268cb234b70182d566c5e2edf3ca473` | [HF pinned file](https://huggingface.co/FireRedTeam/FireRedVAD/resolve/7990aaccc6b7aec1e527743bd30201f2c4a03b8c/Stream-VAD/cmvn.ark) |
| FireRed `model.pth.tar` | `7990aaccc6b7aec1e527743bd30201f2c4a03b8c`, 2283513 bytes | `ec88a8ae8ac5f004cdbd20c1eac4a9e9d12067c3d51ac5b141afa1f921fb59c9` | [HF pinned file](https://huggingface.co/FireRedTeam/FireRedVAD/resolve/7990aaccc6b7aec1e527743bd30201f2c4a03b8c/Stream-VAD/model.pth.tar) |
| FireRed `fireredvad-0.0.2-py3-none-any.whl` | [PyPI package metadata 0.0.2](https://pypi.org/project/fireredvad/0.0.2/)、29624 bytes | `7aca392e5d6ab22add80f5920561928bf2cd4adc7474b6d20952257941a11cf5` | [取得した exact wheel](https://files.pythonhosted.org/packages/fc/94/e7764e16d00ef6ac775f5431b623ba8cb6d650aa7ea033ac09d6c346236e/fireredvad-0.0.2-py3-none-any.whl)、[source/API](https://pypi.org/project/fireredvad/0.0.2/) |
| Python 3.13.3 | — | SHA-256 なし | 実行環境 |
| `torch` 2.16.0 (CPU) | — | — | [PyPI 2.16.0](https://pypi.org/project/torch/2.16.0/) |
| `soundfile` 0.14.0 | — | — | [PyPI 0.14.0](https://pypi.org/project/soundfile/0.14.0/) |
| `kaldiio` 2.18.1 | — | — | [PyPI 2.18.1](https://pypi.org/project/kaldiio/2.18.1/) |
| `kaldi-native-fbank` 1.24.0 | — | — | [PyPI 1.24.0](https://pypi.org/project/kaldi-native-fbank/1.24.0/) |
| `textgrid` 1.6.1 | — | — | [PyPI 1.6.1](https://pypi.org/project/textgrid/1.6.1/) |
| `numpy` 2.5.5 | — | — | [PyPI 2.5.5](https://pypi.org/project/numpy/2.5.5/) |
| 間接依存: `cffi` 2.1.1, `filelock` 4.7.0, `fsspec` 2026.9.0, `jinja2` 3.1.6, `markupsafe` 3.0.4, `mpmath` 1.3.0, `networkx` 3.7, `pycparser` 3.12, `setuptools` 84.2.1, `sympy` 1.14.0, `typing-extensions` 4.16.0 | — | — | [PyPI](https://pypi.org/) |

portable/script comparator の baseline は cache 済みの公式 Silero v6.2.3 ONNX（revision `5cd7945676eb32225748052e2e6a0580e4686a08`、SHA-256 `7ed98ddbad84ccac4cd0aeb3099049280713df825c610a8ed34543318f1b2c49`、[pinned model URL](https://raw.githubusercontent.com/snakers4/silero-vad/5cd7945676eb32225748052e2e6a0580e4686a08/src/silero_vad/data/silero_vad_16k_op15.onnx)）であり、この比較では再取得していない。アプリ VAD は別モデルで、FluidAudio `0.15.8` の Core ML `silero-vad-unified-256ms-v6.2.1.mlmodelc`。package revision は `87a39dfe4068fef0f1c69bfe704b2b3ef4fbc5bc`、model snapshot は `b419383c55c110e2c9271fa6ee0ea83d03c70d96`（[model manifest](../../app/MacAmbientJev/Sources/MacAmbientJevRuntime/Resources/fluid_vad_model.json)）。これらの model file と source revision は交換可能ではない。Core ML の `.cpuAndNeuralEngine` 設定だけから、実際の compute unit は断定できない。

FireRed は既存のローカル CPU venv `.build/vad-49/fire-env` で実行し、この計測中に依存 package を追加取得しない。`fireredvad` は PyPI metadata 0.0.2 に従い、上表の pinned wheel SHA-256 で固定。

## 実装条件と評価方法

- `.build/vad-49` はローカル scratch harness のみ。`build-cli.sh` による scratch CLI は production ASR を使い、VAD binding だけを comparator に差し替える。アプリや tracked source は変更しない。各 file の CLI session、export、reference、artifact は `/tmp` の一時 directory に置き、数値 scoring 後に削除する。FireRed の一時 sidecar は worktree 外の `/tmp` に置き、処理完了後に削除する。
- 共通の [`VADTimelineProcessor`](../../app/MacAmbientJev/Sources/MacAmbientJevPipeline/VADTimelineProcessor.swift) / [`VADProbabilitySegmenter`](../../app/MacAmbientJev/Sources/MacAmbientJevPipeline/VADProbabilitySegmenter.swift) / [`VADSegmentationState`](../../app/MacAmbientJev/Sources/MacAmbientJevPipeline/VADSegmentation.swift) と entry probability `0.50`、hysteresis exit `<0.35`、16 kHz で4,096 samples、pre-roll 0.10 s、minimum silence 0.75 s、range cap 14 s（末尾2 s内を20 ms energy frame で探索して split）、group span 30 s、独立 speech range minimum 0.50 s の確率 postprocessor は baseline、Silero v6.3、TEN のみで共通。FireRed には適用しない。
- Silero は native 512-sample inference frame を8個使う。TEN は256-sample PCM16 frame を使い、隣接 probability pair を `1 - sqrt((1-p0)(1-p1))` に変換して8 frame にそろえる。native hop 数の違いだけで noisy-or が大きくなるのを避けて揃えるためで、model calibration ではない。その後、両者とも同じ noisy-or aggregation を使う。TEN の returned speech flag は無視する。EOF padding は VAD scoring 用だけで、segmenter へは実サンプル数を渡す。
- FireRed は CPU Torch intra-op / inter-op を各1に設定し、実際の `FireRedStreamVadConfig()` defaults（threshold 0.50、5-frame smoothing/pad、8-frame min speech、20-frame min silence、10 ms frame 基準の2000-frame max speech）を使用。追加の min speech/silence filter、padding、14 s split は適用しない。
- FireRed の `detect_chunk` 推論は1 s / 100-hop batch 間で状態を維持し、25 ms window と240-sample（15 ms）right context を使う。人工的な EOF padding はせず、complete frontend frames のみを処理する。
- FireRed native timestamps は time × 16000 を丸めて変更せず half-open sample ranges に変換し、Swift `SegmentGrouper` が上限30 s の group にまとめる（comparator 固有の settled heuristics なし）。
- ASR は [Sanami/haas-ja-onnx int8dyn](https://huggingface.co/Sanami/haas-ja-onnx/tree/354baedfd9612b00e74cc1ae87dff7f2c558db6f)、model `haas-ja-v1.0`、revision `354baedfd9612b00e74cc1ae87dff7f2c558db6f`、ONNX Runtime 1.31.0。Mac CPU intra-op 4 / inter-op 1、TDT greedy、decision stage なし（[Haas manifest](../../app/MacAmbientJev/Sources/MacAmbientJevHaasASR/Resources/haas_asr_model.json)、[ORT CPU thread guide](https://onnxruntime.ai/docs/performance/tune-performance/threading.html)）。
- baseline、Silero v6.3、TEN の VAD stage timer は `VADTimelineProcessor.segmentAll` を囲み、model load、audio import、ASR を除くが canonical Swift timeline の読み込みを含む。RTF は stage seconds / source seconds で、CLI wall time とは別。
- FireRed VAD timer は Python PCM16 WAV read + frontend + inference + native postprocessing/conversion と、Swift range read/validation/grouping を含み、model load、sidecar write、native audio import、ASR は除く。I/O 範囲が他の timer と異なるため inference-only RTF ではない。
- build command は `bash .build/vad-49/build-cli.sh`、baseline / Silero v6.3 / TEN serial run は `python3 -B .build/vad-49/run.py`。FireRed は同じ Haas 設定と `run.py` scorer を使い、`.build/vad-49/fire-env/bin/python -B .build/vad-49/run-firered.py` で実行する。`python3 -B .build/vad-49/run.py --check-inputs` は inventory/pin checks のみ。scoring は controller parity marker を必須とし、`VAD49_MODEL` / absolute `VAD49_ASSET` で baseline、Silero v6.3、TEN を順番に切り替える。
- CER は既存 [issue #98 evaluator](https://github.com/Pokojaka/mac-ambient-jev/issues/98) の `MacAmbientJevEvaluateASR` のみで算出する。NFKC 後に whitespace / punctuation を除き、required reference characters を分母にする。`(F …)` / `(D …)` は optional reference text として扱うため、lecture reference の ASCII parentheses だけ fullwidth に変えて渡す。VOICEVOX reference は変更しない。
- `miss = 参照 speech range の未被覆時間 / 参照発話時間`、`false alarm = 参照 range 外の VAD 時間 / VAD 時間`。いずれも speech ranges の実区間 overlap から計算し、segment 外側 span は使わない。hallucination は参照との overlap がない group に対し、ASR が recognized かつ非空の場合に数える。lecture は timed speech labels がないため CER / VAD timing のみで、speech miss / false alarm / hallucination は出さない。

## 結果

22 files × 3 models の66組を逐次実行した。開始 / 終了は JST 09:40:31–10:32:09、`/usr/bin/time -p` の `real` は3098.05 s（約51分38秒）。この wall time は parity / setup を含まない。表の順は baseline、Silero v6.3、TEN、FireRed。

FireRed は22組を逐次実行し、別 pass の wall は1785.67 s（29m45.67s）。88組の wall 合計は4883.72 s（1h21m23.72s）で、これらは別 pass の合算であり、parity / setup / build / smoke を含まない。差を VAD stage だけに帰属させない。FireRed の Swift CLI per-file time 合計は1758.80 s、従来 comparator は各1012.16–1047.74 s。従来の CLI 値は VAD 推論を含むが、FireRed の CLI 値は Python での VAD pre-pass を含まない。

### VOICEVOX core10

| model | CER（I/D/S; N） | VAD RTF | miss | false alarm | hallucination |
| --- | ---: | ---: | ---: | ---: | ---: |
| baseline | 7.60%（0/1/18; 250） | 0.005132 | 0.00% | 13.12% | 0/10 groups |
| Silero v6.3 | 7.60%（0/1/18; 250） | 0.004922 | 0.00% | 13.12% | 0/10 groups |
| TEN | 7.60%（0/1/18; 250） | 0.010176 | 0.00% | 13.12% | 0/10 groups |
| FireRed | 8.40%（1/1/19; 250） | 0.006068 | 0.42% | 10.00% | 0/10 groups |

baseline、Silero v6.3、TEN は従来どおり各765443 sample framesを保持し、参照 speech は665046 frames、参照外の保持は100397 frames、miss は0。FireRed は735840 framesを保持し、missed frames は2806、false-alarm frames は73600。hallucination は「参照 speech range と0 overlap、かつ recognized / 非空」のgroupだけを数える定義で、4モデルとも0/10。speech overlap 内の余分な認識は評価しておらず、この10件ではモデル間の hallucination 差を示さない。

### lecture_c

| model | CER（I/D/S; N） | VAD RTF | miss / false alarm / hallucination |
| --- | ---: | ---: | --- |
| baseline | 24.66679%（150/1921/668; 11104） | 0.004893 | timed labels なし |
| Silero v6.3 | 24.45965%（151/1906/659; 11104） | 0.004709 | timed labels なし |
| TEN | 24.01837%（143/1838/686; 11104） | 0.009782 | timed labels なし |
| FireRed | 26.73811%（134/2128/707; 11104） | 0.005546 | timed labels なし |

### lecture_w

| model | CER（I/D/S; N） | VAD RTF | miss / false alarm / hallucination |
| --- | ---: | ---: | --- |
| baseline | 28.34373%（16/290/103; 1443） | 0.004912 | timed labels なし |
| Silero v6.3 | 28.06653%（15/286/104; 1443） | 0.004708 | timed labels なし |
| TEN | 28.20513%（16/286/105; 1443） | 0.009600 | timed labels なし |
| FireRed | 30.28413%（12/332/93; 1443） | 0.005575 | timed labels なし |

CER は clip ごとの evaluator 出力にある I/D/S と必須参照文字数を合算した micro-average。clip 間で text を連結せず、lecture_c と lecture_w は独立に集計した。RTF は各 clip の VAD stage 秒数合計 / 同じ set の音声秒数合計。各 model は1 pass。Debug build の計測で、engine/model load は stage timer 外、dedicated warmup はなく最初の inference は含む。`.build/vad-49/results.jsonl`（元の66組）と `.build/vad-49/results-firered.jsonl`（FireRedの22組）は別々に保存し、ID と数値だけを含め、transcript は含めない。

## 検証と判断

lecture_c では TEN が baseline より CER 0.65 percentage points 低い一方、RTF は約2倍。lecture_w では Silero v6.3 が baseline より0.28 points低い。clip 単位の lecture_c CER は v6.3 が4改善 / 3悪化 / 1同値、TEN が4改善 / 2悪化 / 2同値。FireRed は baseline 比で CER が VOICEVOX +0.80、lecture_c +2.07、lecture_w +1.94 percentage points。clip 単位では lecture_c 1改善 / 7悪化、lecture_w 1改善 / 3悪化。FireRed の RTF は3セット全てで baseline と Silero v6.3 より高く、TEN より低い。Gemini Argon reference は人手確認されていないため、ここから絶対 accuracy を主張しない。

現行 app VAD を維持する。baseline、Silero v6.3、TEN の VOICEVOX miss / false alarm / hallucination は従来どおり同じで、hallucination 改善は示されない。FireRed の false alarm はこの合成 set で10.00%と低い一方、miss は0.42%、CER は8.40%（baseline 7.60%）と高く、検出された hallucination 優位もない。両 lecture set で FireRed の CER は baseline より高く、timed labels がないため miss についても判断できない。未検証 reference から一般化せず、この結果を変更根拠としない。

従来の `python3 -B scripts/check_pins.py`、`python3 -B scripts/check_test_time_limits.py`、`python3 -B scripts/check_portable_core.py`、`python3 scripts/check_doc_references.py` は PASS。FireRed 追加分では `python3 scripts/check_doc_references.py`、`python3 -B scripts/check_pins.py`、scratch link/smoke のみを実行し、この run で Swift test は実行していない。
