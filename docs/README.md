# ドキュメント一覧

- [windows.md](windows.md): Windows の共通コア、評価 CLI、保存先とファイルアクセス境界。

- [architecture.md](architecture.md): ターゲット、モジュール、データフロー、portable Core の規則。
- [storage.md](storage.md): セッション配置、JSON、イベント、音声 timeline、run の来歴。
- [live.md](live.md): ライブ認識、表示、熱制御、遅延指標。
- [final.md](final.md): セッション処理、復旧、再処理、一時停止、失敗。
- [capture.md](capture.md): マイクとシステム音声、入力音量、注意・エラー、容量判定。
- [decision-engine.md](decision-engine.md): 発話文の境界・優先度判定、同梱モデル、エラー、利用量。
- [export.md](export.md): テキストと音声の書き出し、保存先、自動書き出し、保存済み一覧。
- [linux.md](linux.md): Linux 評価 CLI、artifact と baseline、VOICEVOX / CSJ corpus、[現行の portable CI](../.github/workflows/portable-core.yml)。
- [testing.md](testing.md): 検証コマンド、モデルテスト、CLI、評価・計測。
- [decisions.md](decisions.md): 現在の製品ルール。

[records/](records/) は日付付きの測定スナップショットであり、現行仕様と一致しない場合がある。

- [v1-acceptance-results-2026-09-23.md](records/v1-acceptance-results-2026-09-23.md): ファイル入力の測定記録。
- [v1-live-latency-results-2026-09-25.md](records/v1-live-latency-results-2026-09-25.md): ライブ遅延の測定記録。
- [continuous-speech-live-latency-2026-10-10.md](records/continuous-speech-live-latency-2026-10-10.md): 連続発話でのライブ遅延と投入ペースの測定記録。
- [long-recording-live-2026-11-28.md](records/long-recording-live-2026-11-28.md): 89 分録音のライブ遅延、停止から完了までの時間、メモリの測定記録。
- [windows-long-recording-2026-12-09.md](records/windows-long-recording-2026-12-09.md): Windows での 89 分録音の停止から完了までの時間とメモリ、録音中の engine の強制終了からの復旧、モデル取得前の録音の確認記録。
- [haas-dialogue-2026-11-29.md](records/haas-dialogue-2026-11-29.md): 会話向け追加学習版 Haas-ja を講義録音で元のモデルと比べた記録。
- [aozora-audio-fixtures-2026-09-25.md](records/aozora-audio-fixtures-2026-09-25.md): 朗読素材の取得元とハッシュ。
- [nemotron3-diarization-test-2026-09-27.md](records/nemotron3-diarization-test-2026-09-27.md): 話者交代検出の測定記録。
- [windows-mp3-length-scan-2026-12-21.md](records/windows-mp3-length-scan-2026-12-21.md): Windows で Xing のない MP3 の長さ走査にかかる時間の測定記録。
- [vad-comparison-2026-12-21.md](records/vad-comparison-2026-12-21.md): Silero v6.2.3 / v6.3 / TEN VAD / FireRedVAD を VOICEVOX と講義の区間で比べた記録。
- [haas-v1.5-2026-12-25.md](records/haas-v1.5-2026-12-25.md): Haas-ja v1.0 と v1.5 の精度、速さ、メモリを同じ音声で比べた記録。
- [haas-blank-advance-2026-12-26.md](records/haas-blank-advance-2026-12-26.md): 復号で空白を1フレームずつ進めたときの、精度と処理時間の前後比較。
