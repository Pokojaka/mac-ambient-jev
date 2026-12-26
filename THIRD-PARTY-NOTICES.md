# Third-Party Notices

This project depends on or studies the following upstream projects.

## FluidAudio

Repository: `FluidInference/FluidAudio`

Used for local voice activity detection only. Preserve the upstream license and notices for the exact pinned version.

`app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime` と `MacAmbientJevPipeline` の `VADStreamingStateMachine` は、FluidAudio 0.15.8 の `Sources/FluidAudio/VAD/VadManager+Streaming.swift`（`streamingStateMachine`、Apache-2.0）の発話開始・終了判定をポートしたものです。アプリが使う経路（開始閾値 0.50、終了閾値 = 開始閾値 − 0.15、最短無音 0.75 秒、speech padding 0）だけを残し、FluidAudio の型と Core ML には依存しません。`VADChunkScoring` の chunk 集約（8 frame の noisy-OR と部分 chunk の最後の sample 反復）は、FluidAudio の Core ML model `silero-vad-unified-256ms-v6.2.1` と `VadManager.swift` の `processChunk` の動作に合わせています。

FluidAudio 0.15.8 は Apache License, Version 2.0 です（<https://www.apache.org/licenses/LICENSE-2.0>）。ライセンス全文は <https://github.com/FluidInference/FluidAudio/blob/v0.15.8/LICENSE> にあります。上流の LICENSE は著作権者名を記載していません。

## Haas-ja-v1.5 ONNX model

[Haas-ja-v1.5](https://huggingface.co/third-intelligence/Haas-ja-v1.5) by Third Intelligence is licensed under the Apache License, Version 2.0 (<https://www.apache.org/licenses/LICENSE-2.0>). The app uses Third Intelligence's own ONNX build, [third-intelligence/Haas-ja-v1.5-ONNX](https://huggingface.co/third-intelligence/Haas-ja-v1.5-ONNX/tree/c456bae7792f550169e40c6141ce311f112795c7), at commit `c456bae7792f550169e40c6141ce311f112795c7`, under the same license. That repository contains no LICENSE or NOTICE file.

The app downloads five files from that pinned snapshot: `encoder.onnx`, `encoder_weights.bin`, `decoder_step.onnx`, `decoder_joint.onnx`, and `tokenizer.json` in `Haas-ja-v1.5-int8`. It runs them unmodified with the CPU Execution Provider in ONNX Runtime 1.31.0.

## Haas-ja-v1.5 Core ML encoder

When the user turns on GPU speech recognition, the macOS app also downloads the three files of `Haas-ja-v1.5-int8/encoder.mlpackage` from Third Intelligence's own Core ML build, [third-intelligence/Haas-ja-v1.5-CoreML](https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML/tree/d94a9ea278fe0b23d2e4fcc3c4d5e11d547ee061), at commit `d94a9ea278fe0b23d2e4fcc3c4d5e11d547ee061`, under the Apache License, Version 2.0. It runs the encoder unmodified in Core ML.

The test resources contain a copy of `tokenizer.json` as [`haas_tokenizer.json`](app/MacAmbientJev/Tests/MacAmbientJevHaasASRTests/Resources/haas_tokenizer.json), with the license text from the [Haas-ASR](https://github.com/third-intelligence/Haas-ASR) repository as [`haas_tokenizer.LICENSE.txt`](app/MacAmbientJev/Tests/MacAmbientJevHaasASRTests/Resources/haas_tokenizer.LICENSE.txt). The speech recognition fixtures in the same directory were generated with that repository's ONNX runner.

## meeting-transcriber

Repository: `pasrom/meeting-transcriber`

Used as a reference for macOS microphone capture, permissions, session flow, and audio plumbing. If source code is copied or adapted, record the source file and preserve the applicable upstream copyright and license notice here.

## miniaudio

リポジトリ: `mackron/miniaudio`

固定リリース: [0.11.23](https://github.com/mackron/miniaudio/releases/tag/0.11.23)

ソース: https://raw.githubusercontent.com/mackron/miniaudio/0.11.23/miniaudio.h

SHA-256: `7e4f3f13c8fe66df2080ac3dd12a89193e3c2463cb7f067c798abd7331cd8ee6`

C ラッパーから WAV / FLAC / MP3 のデコードとサンプルレート変換に使用します。upstream の Unlicense / MIT No Attribution の選択肢から、本プロジェクトでは MIT No Attribution (MIT-0) を選択します。

```text
Copyright 2025 David Reid

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
of the Software, and to permit persons to whom the Software is furnished to do
so.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## ONNX Runtime

公式 NuGet パッケージ: [Microsoft.ML.OnnxRuntime 1.31.0](https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime/1.31.0)

取得 URL: <https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/1.31.0/microsoft.ml.onnxruntime.1.31.0.nupkg>
サイズ: `159626085` bytes; SHA-256: `7e35fdb4f5adb62f01e60798e2e5ed05108f5fbbe1cca03fbcc37903cf7c5e3b`
展開先 root の `LICENSE` と `ThirdPartyNotices.txt` は保持します。固定情報と取得手順は [docs/windows.md#onnx-runtime](docs/windows.md#onnx-runtime) を参照してください。

macOS app と Linux / Windows portable engine の Haas-ja-v1.5 int8 ASR（macOS で GPU を選んだときの encoder を除く）、Silero VAD、clause tagger は ONNX Runtime C API の CPU Execution Provider を使います。

macOS app は Microsoft ONNX Runtime 1.31.0 の `Contents/Frameworks/libonnxruntime.1.dylib` を同梱します。SDK root の `LICENSE` と `ThirdPartyNotices.txt` は `Contents/Resources/onnxruntime/` に変更せずコピーし、SDK original は変更しません。app 内の dylib copy は app signing 前に local identity で再署名します。ONNX Runtime の attribution と license はこれらの同梱 notices を参照してください。

```text
MIT License

Copyright (c) Microsoft Corporation

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Silero VAD

Windows / Linux のフレーム推論は、固定版 [`snakers4/silero-vad`](https://github.com/snakers4/silero-vad/tree/5cd7945676eb32225748052e2e6a0580e4686a08) v6.2.3（commit `5cd7945676eb32225748052e2e6a0580e4686a08`）の `OnnxWrapper` にある per-frame probability と recurrent state / context の契約を mirror します。使用する ONNX model は `src/silero_vad/data/silero_vad_16k_op15.onnx` で、SHA-256 は `7ed98ddbad84ccac4cd0aeb3099049280713df825c610a8ed34543318f1b2c49` です。1 frame は16 kHz mono の512 samples で、前 frame の末尾64 samples を context として連結します。初期 context と recurrent state はゼロで、推論の sample rate は16000です。成功した推論の state と context を次 frame に引き継ぎます。実装が参照する固定版 upstream の [utils_vad.py `OnnxWrapper`](https://github.com/snakers4/silero-vad/blob/5cd7945676eb32225748052e2e6a0580e4686a08/src/silero_vad/utils_vad.py#L103-L144) と [LICENSE](https://github.com/snakers4/silero-vad/blob/5cd7945676eb32225748052e2e6a0580e4686a08/LICENSE) を参照してください。

```text
MIT License

Copyright (c) 2020-present Silero Team

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## swift-transformers Unigram tokenizer

`app/MacAmbientJev/Sources/MacAmbientJevCore/ClauseTaggerUnigram.swift` adapts the Unigram implementation, token lattice, and trie from [swift-transformers 1.3.4](https://github.com/huggingface/swift-transformers/releases/tag/1.3.4): [`UnigramTokenizer.swift`](https://raw.githubusercontent.com/huggingface/swift-transformers/1.3.4/Sources/Tokenizers/UnigramTokenizer.swift), [`TokenLattice.swift`](https://raw.githubusercontent.com/huggingface/swift-transformers/1.3.4/Sources/Tokenizers/TokenLattice.swift), and [`Trie.swift`](https://raw.githubusercontent.com/huggingface/swift-transformers/1.3.4/Sources/Tokenizers/Trie.swift). The upstream `TokenLattice.swift` identifies the original lattice algorithm sources as [Rust tokenizers](https://github.com/huggingface/tokenizers/blob/b58227c7f1ccf8b73ee2268354336da56d91e492/tokenizers/src/models/unigram/lattice.rs#L137) and [transformers.js](https://github.com/xenova/transformers.js/blob/b07336d8f7ff57453cc164cc68aead2a79cbd57e/src/utils/data-structures.js#L269C28-L269C28).

The adapted files are by Pedro Cuenca. Copyright © 2024 Hugging Face. All rights reserved. Licensed under the Apache License, Version 2.0 (<https://www.apache.org/licenses/LICENSE-2.0>); upstream license: <https://github.com/huggingface/swift-transformers/blob/1.3.4/LICENSE>.

## Trained ClauseTagger model

The bundled trained ClauseTagger was trained on 名大会話コーパス and is licensed under [CC BY-NC-ND 4.0](https://creativecommons.org/licenses/by-nc-nd/4.0/). Its source is [Pokojaka/modernbert-ja-30m-utterance-tagger](https://huggingface.co/Pokojaka/modernbert-ja-30m-utterance-tagger/tree/5c0213592cf8d59fc0b665183ab7536ddde05d1f), pinned to commit `5c0213592cf8d59fc0b665183ab7536ddde05d1f`; see the upstream [`LICENSE.md`](https://huggingface.co/Pokojaka/modernbert-ja-30m-utterance-tagger/resolve/5c0213592cf8d59fc0b665183ab7536ddde05d1f/LICENSE.md). The `LICENSE.md` file is shipped alongside both the Core ML and ONNX models. This license applies to the trained model, not the app source code, which is MIT-licensed under the root [LICENSE](LICENSE). The model is a fine-tune of [SB Intuitions' modernbert-ja-30m](https://huggingface.co/sbintuitions/modernbert-ja-30m) (MIT); the MIT notice for the base model and the bundled `tokenizer.json` is included in the shipped `LICENSE.md` and in `onnx/LICENSE.txt`.

## ClauseTagger tokenizer fixture

`app/MacAmbientJev/Tests/MacAmbientJevClauseTaggerFixtures/Resources/ClauseTaggerTokenizer.json` contains tokenizer data associated with [SB Intuitions' modernbert-ja-30m model](https://huggingface.co/sbintuitions/modernbert-ja-30m). It is test-only tokenizer data, not model weights. The file is a byte-for-byte copy of the supplied `release-bc2` tokenizer; SHA-256: `0a94ac9a0a02c067bdef25b72ae9f4ee33f48f552e55988d444f6d25eeb1d062`. It was not downloaded from the license revision linked below. The MIT license text is from the upstream [LICENSE at revision `6a0406481a741f0f74f23c03a8b958acfd276b7c`](https://huggingface.co/sbintuitions/modernbert-ja-30m/resolve/6a0406481a741f0f74f23c03a8b958acfd276b7c/LICENSE).

```text
MIT License

Copyright (c) 2025 SB Intuitions

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
