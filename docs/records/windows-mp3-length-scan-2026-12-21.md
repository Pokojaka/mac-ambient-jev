# Windows の Xing なし MP3 の長さ走査（2026-12-21）

Xing / Info ヘッダーの FRAMES フィールド（flags の bit 0）を使えない MP3（Xing / Info なし、または FRAMES のない Xing / Info）は、decoder 作成時に宣言フレーム数を得るため miniaudio（dr_mp3）が全 MP3 frame を 1 つずつ読み進めて数える。この走査の時間を測り、decode 本体と比べた。

## 環境

Windows 11 ARM64 VM（Swift 6.2、debug build、`aarch64-unknown-windows-msvc`）。CMiniaudio は debug build の C を使う。入力は FFmpeg で作った 1 時間の MP3（44.1 kHz、128 kbit/s CBR、57,600,626 bytes）で、Xing なし（stereo）と Xing あり（mono、57,601,087 bytes）の 2 本。どちらも session へコピーしてから `AudioImportDecoder` で開き、8,192 frame ずつ最後まで読んだ。

## 結果

| 入力 | decoder 作成（長さ取得を含む） | decode（最後まで） | 宣言フレーム数 |
| --- | ---: | ---: | ---: |
| Xing あり | 0.007 s | 40.0 s | 158,760,000 |
| Xing なし（1 回目） | 0.078 s | 52.6 s | 158,761,728 |
| Xing なし（2 回目） | 0.062 s | 52.8 s | 158,761,728 |

Xing なしの decoder 作成は Xing ありより約 0.06 秒長い。これが長さの走査で、decode の 0.2% 未満。走査は PCM を出力しない（`ma_dr_mp3_get_mp3_and_pcm_frame_count` が出力バッファなしで frame を進める）ため、decode 本体に比べて読み込み以外の仕事がほとんどない。Xing なしの decode が長いのは stereo のためで、走査とは関係しない。ファイルは直前にコピーしたため OS cache にある。冷えた cache での測定はしていない。

## 判断

走査は省かない。宣言フレーム数が必要で、測定した範囲では走査を省く利点がない。

Xing なしの宣言フレーム数は、走査が実際に読めた完全な frame の数である。このため、途中で切れたファイルは短い完全なファイルとして読まれ、`unexpectedEOF` にならない。宣言フレーム数をヘッダーから得る、FRAMES フィールドを持つ Xing / Info ありの MP3 だけが、途中切れを `unexpectedEOF` として検出する。FRAMES フィールドを持たない MP3 の途中切れを検出する仕組みは今はない。
