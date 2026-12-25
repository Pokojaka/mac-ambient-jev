# 録音キャプチャと入力音量

入力元は「マイク」と「システム音声」です。録音中は入力元を変更できません。アプリを開いただけではマイク録音を開始せず、利用者の録音開始操作で権限確認とキャプチャを行います。保存と[ライブ認識](live.md)は別状態で、認識の遅れや発熱によるライブ停止だけでは録音を止めません。

## 入力元と権限

### マイク

macOS の既定マイクを使います。権限がなければ開始しません。

> マイクへのアクセスが許可されていません。システム設定の「プライバシーとセキュリティ」→「マイク」で許可してください。

最初の音声バッファを 3 秒以内に受信できなければ開始失敗です。入力デバイス切断、AVCapture の動作エラー・中断、音声形式変更、音声バッファが 3 秒届かない状態では停止します。小さい声や無音のバッファが届くことと、入力バッファ自体が途絶えることは区別します。

### システム音声

Core Audio のグローバルタップで Mac の再生音声を取得し、マイクを使いません。出力デバイスを変更せず、再生音声をミュートしません。再生がない間の無音は正常です。入力音量の自動調整も行いません。

出力デバイスの切り替えではグローバルタップの録音を継続します。デバイスの sample clock が巻き戻る場合は、利用可能な host time の経過時間を使って保存フレーム位置をつなぎ、タイムラインの時刻を巻き戻しません。切り替え中に音声が欠けた時間は gap として無音で補います。タップの音声形式が変わる場合は「システム音声の形式が変わったため、録音を停止しました」と表示して保存・停止します。

権限が未許可なら macOS の確認応答を待ちます。この待機には、最初の音声バッファの 3 秒制限を適用しません。拒否、または権限状態を確認できない場合は開始しません。許可を設定しても開始できない場合はアプリを終了して開き直します。

> システム音声の録音が許可されていません。システム設定の「プライバシーとセキュリティ」→「画面収録とシステムオーディオ録音」で許可してください。許可しても録音を開始できない場合は、アプリを終了して開き直してください。

> システム音声の権限を確認できません。このmacOSではシステム音声を録音できません

## 保存する音声と欠落

システム音声の IO コールバックは Core Audio の IO スレッドから直接呼び出します。通常の dispatch queue へ同期転送せず、音声形式変更の通知だけを専用 queue で受けます。通知は atomic flag で入力を無効化し、コールバックが所有するタイムスタンプや音声バッファには触れません。

キャプチャした全入力チャンネルをフレームごとに平均し、serialized drain で **16,000 Hz・mono・32-bit float PCM** に正規化して保存します。片側チャンネルだけを選ぶ方式ではありません。必要容量はこの実保存形式から計算します。import も全 channel を平均して同じ形式に正規化します。この PCM は録音中とセッション処理が終わるまでの保存形式で、セッション処理の後は 16 kHz・mono・16-bit の FLAC に変換して PCM を削除します（[保存形式](storage.md)）。

コールバックは保存待ちや ASR 待ちをせず、リングへ音声を渡します。リングは 512 フレーム単位の入力を基準に少なくとも 10 秒分を保持する容量を確保します。処理速度不足でリングがあふれた場合、不正な入力バッファ、PTS の欠落、停止時の末尾欠落は gap として記録し、欠落区間を無音で補って時間軸を維持します。補った無音は実際に録音した発話として入力音量調整に使いません。欠落の可能性は保存後にも注意として表示します。

コールバックは device-rate の downmix・channel 別 metering・enqueue だけを行い、SRC は行いません。ring と PTS は device-frame 座標、durable gap・chunk・checkpoint・健全 prefix は canonical-frame 座標です。境界は累積 `round(sourceFrame × 16000 / deviceRate)`（ちょうど半分は 0 から遠い側）で写し、512-frame block ごとには丸めません。重複は source 座標で除き、欠落は source 座標で一度だけ無音補填して同じ converter を通します。filter state は block 間で維持し、通常 priming と一度だけの EOS flush を使います。録音全体の canonical 長は AVAudioConverter が filter phase で決める終端で、正確な長さ `sourceFrames × 16000 / deviceRate` の floor か ceil です。block の分け方には依存しません。この範囲外なら変換失敗として停止し、出力を足したり捨てたりしません。gap は実際に公開した範囲へ切り詰めます。

writer append が途中で失敗しても、消費済み converter input は再投入しません。未受理の canonical output を保持し、writer checkpoint で受理済み prefix を照合して残りだけを再送します。drain・snapshot・finish は writer await を跨いで一つの FIFO lane に直列化します。device-format metering と入力形式変更の検出は正規化前の形式を使います。

有効な音声を得られず開始に失敗した空セッションは削除します。保存音声があるセッションや保存状態が破損しているセッションは保持します。空セッションの削除が失敗した場合は、開始失敗の原因と削除失敗を併記します。

## スリープ防止の範囲

録音中は IOKit の user-idle system sleep 防止 assertion と、`ProcessInfo` の activity（userInitiated、idleSystemSleepDisabled、latencyCritical）を保持します。自動的なシステムスリープと App Nap による録音中断を抑えるためのもので、ディスプレイの消灯は妨げません。

Mac の蓋を閉じる操作や利用者が明示的に選ぶスリープは防げません。録音中は蓋を閉じず、スリープ操作を避けてください。停止時、開始の後片付け時、アプリ終了時には assertion と activity を解放します。IOKit assertion の取得が失敗した場合も activity は保持し、警告を出して録音を続けます。

## 空き容量ポリシー

開始時の必要量は、保存する 16 kHz mono float32 に対する次の式です。入力の sample rate・channel 数には依存しません。

```text
ceil(16000 × 1 × 4 bytes × 90 × 60 seconds) + 256,000,000 = 601,600,000 bytes
```

601,600,000 bytes が必要です。これは 90 分分の PCM と余裕の予約基準であり、90 分で録音を必ず終了する制限ではありません。

- 取得した空き容量が必要量未満なら開始を拒否します。必要量と同じなら開始できます。
- 空き容量取得の例外、またはボリュームが容量を報告しない場合も開始を拒否します。容量不明のまま警告だけで開始しません。
- 録音中は 30 秒ごとに確認し、128,000,000 bytes **未満**なら録音を停止して保存します。
- 録音中の取得失敗は「録音中の空き容量を確認できませんでした」と注意を出し、その時点では録音を継続します。開始前の拒否とは異なります。

実際の開始拒否は「90分の録音に必要な空き容量がありません（必要: … MB）」または「空き容量を確認できないため録音を開始できません: …」です。空き容量不足で停止する表示は、停止の前後とも「空き容量が不足しています。ディスクの空き容量を増やしてください」です。保存が済む前に「保存しました」とは出しません。Windows の engine はこの停止を `disk_space`（recovery `free_disk_space`）の fatal error として一度だけ報告し、続く保存の失敗では fatal error を重ねません。

## マイク入力音量の自動調整

設定の「マイクの入力音量を自動調整する」は初期状態でオンです。録音開始前に決め、録音中には切り替えられません。対象は macOS のシステム入力音量で、同じマイクを使う他のアプリにも反映されます。保存音声へのデジタルゲインではありません。この設定の型が不正でもマイク録音の開始だけが拒否され、システム音声の録音は開始できます。システム音声、ファイル読み込み、保存済みセッションの再処理は入力音量に触れません。

VAD が発話と判定した区間の音量を、小さい声に対する調整の根拠にします。発話判定のない音が小さくても上げません。音割れは入力チャンネルごとのピーク・クリップ率から監視し、発話検出が止まってもこの監視は続けます。

| 根拠 | 調整 |
| --- | --- |
| 小さい声が継続 | 0.05 ずつ上げる。最短 5 秒間隔 |
| 大きい声が継続 | 0.05 ずつ下げる。最短 2 秒間隔 |
| クリップ | 0.10 ずつ下げる。最短 0.5 秒間隔 |

調整後は 1.5 秒の安定待ちを入れます。調整できない機器、自動調整オフ、すでに最大音量でも小さい声・音割れの注意は表示します。目的は入力レベルの調整であり、ASR の精度向上を保証するものではありません。

### 手動変更・デバイス変更・復元

停止時の復元は、アプリが変更し、現在値もアプリの最後の変更値と一致する音量要素だけが対象です。手動で変更された値を上書きしません。変更完了を確認できない要素は復元しません。読み取り・書き込みと他アプリの操作は不可分な一操作ではありません。

録音中に手動の入力設定変更を検知すると、その録音の自動調整を停止します。既定入力デバイスが変わった場合は全音量要素の ownership を放棄し、停止時も旧マイク・新マイクのどちらにも復元の書き込みをしません。次の録音まで自動調整を再開しません。

アプリ終了・強制終了・クラッシュでは、入力音量を元に戻しません。必要ならシステム設定の「サウンド」で確認します。調整失敗・復元失敗の赤いエラーは停止後も次の録音を始めるまで残ります。

## 注意とエラーの表示

発話音量の監視不能、声の小ささ／音割れの注意、自動調整の状態は独立した表示です。監視不能と音量注意を同時に表示できます。30 秒続く無音の注意も別です。

| 状態 | 表示文言 | 扱い |
| --- | --- | --- |
| 入力音量を変更できない機器 | このマイクは入力音量を変更できないため、自動調整を使えません。 | 橙色の非致命な注意。録音継続 |
| 手動設定変更 | 入力設定が変更されたため、この録音では自動調整を止めています。 | 橙色の注意 |
| 既定入力デバイス変更 | 既定の入力デバイスが変わったため、この録音では自動調整を止めています。録音前の入力音量には戻しません。 | 橙色の注意 |
| 小さい声 | 声が小さく録音されています。マイクに近づくか、入力音量を確認してください。 | 橙色の注意 |
| 音割れ | 音が大きすぎて、声がひずんでいます。マイクから少し離れるか、入力音量を下げてください。 | 橙色の注意 |
| VAD 監視不能 | 発話検出が使えないため、声の大きさを確認できません。マイクの位置と入力音量を確認してください。 | 橙色の注意 |
| Mac で VAD のモデルを取得する前に始めた録音 | モデルの準備前に始めた録音のため、声が小さくても注意を出せません。マイクの問題ではありません。 | 灰色の説明。マイクの異常ではないため注意の色にしない |
| マイクの無音 | マイク入力が30秒以上無音です。ミュート設定を確認してください | 橙色の注意 |
| システム音声の無音 | システム音声が30秒以上無音です | 橙色の注意 |

入力音量への書込失敗は「入力音量を自動調整できませんでした（…）。この録音では自動調整を止めています。」、復元失敗は「入力音量を元に戻せませんでした（…）。システム設定の「サウンド」で入力音量を確認してください。」という赤いエラーです。括弧内には「マイクが変更を受け付けませんでした」「変更が完了したか確認できませんでした」など、実際の原因を表示します。

キャプチャ障害の文言は入力元に合わせます。

| 原因 | 表示文言 |
| --- | --- |
| マイクで最初の音声がない | マイクから音声が届きませんでした。入力デバイスとマイク権限を確認してください |
| システム音声で最初の音声がない | システム音声が届きませんでした。再生中の音声とシステムオーディオ録音の権限を確認してください |
| マイクの入力停止 | マイクから音声が届かなくなりました。録音を停止しました |
| システム音声の入力停止 | システム音声が届かなくなりました。録音を停止しました |
| マイク切断 | マイクが切断されました。録音を停止しました |
| マイク動作エラー | マイクの動作エラーが発生しました。録音を停止しました |
| マイク入力中断 | マイク入力が中断されました。録音を停止しました |

Bluetooth マイクの入力が 24 kHz 以下なら「Bluetoothマイクは音質が低下します」と注意を出します。スリープ防止のシステム assertion が取得できない場合は「スリープ防止を設定できませんでした。録音中はスリープを避けてください」と注意を出し、録音を継続します。

## 保存障害と健全範囲のセッション処理

保存エラーは「録音の保存に失敗しました: …」に原因を続けます。原因には「保存済み音声の断片 … が壊れています」「保存済み音声の長さが索引と一致しません」などがあり、破損・長さ不一致の診断を保ちます。空き容量不足は chunk・索引名を出さず「空き容量が不足しています。ディスクの空き容量を増やしてください」と表示します。

writer 障害時は録音を停止し、赤い障害表示を維持しながらライブ ASR を取り消します。最終 flush が成功すればその checkpoint、flush が失敗すれば writer がすでに公開した chunk までを健全な保存範囲として[共通のセッション処理](final.md)に送ります。Mac で空き容量不足により停止し、健全な durable prefix を保存してセッション処理へ enqueue できた場合に限り「それまでに保存できた音声は残っています」と伝え、保存音声がない場合は伝えません。健全範囲に実際に取得した音声がなければ、セッション処理へ進めずエラーになります。欠落を埋めた無音だけは取得音声とは扱いません。

システム音声タップの停止では、各資源の解放をすべて試み、失敗した操作名を付けて「システム音声の取得資源を解放できませんでした（…）。アプリを終了して開き直してください」というエラーを返します。開始失敗に伴う解放失敗は元のエラーと併記します。録音保存が成功し、解放だけが失敗した通常停止では、音声を保持し警告として表示します。writer 障害や入力障害による自動停止では元の障害表示を維持し、停止時に発生した別の解放・停止エラーも赤い表示に併記します。同じ原因が重複して返された場合は一度だけ表示します。

## Windows のキャプチャ

Windows では miniaudio の WASAPI 共有モードでマイク（`ma_device_type_capture`）またはシステム音声（`ma_device_type_loopback`、再生エンドポイント）を取得します。両方に `performanceProfile = ma_performance_profile_conservative`、`periodSizeInMilliseconds = 100`、`periods = 3`、`wasapi.usage = ma_wasapi_usage_pro_audio` を要求し、MMCSS task profile に `Pro Audio` を指定します。入力 ring は10秒以上の音声を保持します。period は backend への要求 / hint で、実際の period や frame 数を保証しません。排他モード・他 backend・形式の代替経路はありません。同時に録音する入力元は一つです。入力デバイスは「既定」または列挙した endpoint ID で選びます。microphone の「既定」は開始時に解決した endpoint ID に pin し、明示した microphone と loopback は同じ ID だけを再 open します。loopback の「既定」だけは新しい default output を追います。endpoint 一覧は `WindowsWASAPICaptureFactory.devices(source:)` が返します（`devices.list` 用）。詳細は [Windows の engine capture 規則](windows.md)を参照してください。

device-loss の再接続は injected clock と device factory を使う明示的な `capturing` → `waiting` → `capturing` / `stopped` state machine が担います。native device loss だけが初回の固定30秒待機を開始します。待機中は native operational open / start error（vendored miniaudio 0.11.23 の `MA_NO_DEVICE`、`MA_UNAVAILABLE`、`MA_FAILED_TO_OPEN_BACKEND_DEVICE = -401` を含む）と、各候補の first buffer 前の worker / active-output stall、suspended、native failure を fence して破棄し、元の deadline まで0.25秒間隔で再試行します。再度の loss や endpoint unavailable で deadline は延長しません。この待機中だけの retry は初回 start と通常の running failure を変えず、それらは fatal です。validation failure、unsafe cleanup、writer error も fatal で、任意の retry や fallback はしません。native worker は callback error で停止し、callback / native thread 内で device の停止・初期化・再接続は行いません。`WindowsCaptureSource` が同じ session / writer を保ったまま新しい segment / converter で再 open します。

30秒 deadline は injected `qpc100ns`（QueryPerformanceCounter）で測り、sleep / hibernate / connected standby 中の経過も含みます（Microsoft の [high-resolution timestamp guidance](https://learn.microsoft.com/en-us/windows/win32/sysinfo/acquiring-high-resolution-time-stamps)）。deadline は `min(observedLossQPC + 30 seconds, lastCapturedEndQPC + 30 seconds)` です。期限を過ぎた最初の control tick は device を enumerate / reopen せず停止へ進み、sleep が長くても数時間の gap は作りません。ただし first-buffer evidence は候補ごとの最初の有効 buffer の arrival time と readiness QPC の一度限りの組で、後続 buffer で置き換えません。arrival time は注入 clock の30秒 reconnect deadline より、readiness QPC は QPC の30秒 reconnect deadline よりそれぞれ厳密に前でなければなりません。どちらかが期限と等しい証拠では復帰できず、期限前に有効な組を受信済みなら control tick が遅れても復帰します。timeout で拒否した候補の PCM / gap は writer に書きません。信頼できる QPC を持つ packet での reconnect は、最後に captured した end から最初の復帰 packet の信頼できる QPC から求めた frame までの正の区間を、native open / start latency も含む単一の `missingCallback` interval として記録します。QPC が使えない場合や末尾以前の場合は補填しません。timeout 時は missing tail を deadline で閉じます。

待機中は capture silence を生成せず、復帰待ち中は状態を `録音デバイスの復帰を待っています` と表示します。loopback reconnect preparation は actual packet または有効な idle-health buffer evidence まで writer への書き込みを保留します。idle candidate は待機が3秒以上でも古い waiting interval を captured silence に変えません。250 ms delivery grace を保ち、reopen 後に settled した idle frame だけを有効な silence として補い、通常の0.5秒 fill cap と3秒 active-output / stall safety を維持します。first valid buffer より前に active output から idle へ移って packet がない区間は、trustworthy idle fill まで単一の missing interval に留め、隣接する `invalidBuffer` gap や precondition failure を起こしません。timeout は `waiting_for_device` から直接 `stopping` へ進み、録音を durable に停止して通常の処理を enqueue した後、`device_lost` warning として `録音デバイスが30秒以内に復帰しなかったため録音を停止しました。録音は保存されています` を通知します。これは `recording` への一時遷移や process fatal error ではなく、engine は command 処理を続けます。

capture device の start 成功後、stream ごとに実際の capture stream 情報を stderr に1行だけ出力します。48 kHz・stereo の形式は `Windows capture stream (sampleRate: 48000, channels: 2, bufferFrames: N, periodFrames: M)` です。sample rate・channel 数、WASAPI buffer frame 数 `N`、period frame 数 `M` は要求した hint ではなく実際の capture 情報を使います。buffer frame 数の query に失敗した場合は開始を失敗させ、推定値で置き換えません。capture worker は IAudioClient_Start の前に MMCSS `Pro Audio` を登録します。登録に失敗した場合は stream を開始せず、error に MMCSS `Pro Audio`、Win32 code、および FormatMessageW で取得した system message text を含めます。format lookup 自体が失敗した場合も、その失敗を明示します。通常優先度への fallback は行わず、初回 capture と再接続候補のどちらでも validation failure として fatal になります。

**パケット hook。** 標準の miniaudio コールバックにはタイムスタンプがなく、WASAPI の GetBuffer はデバイス位置と QPC を捨てます。そこで同梱ヘッダーの `ma_device_read__wasapi` に、`MJA_WASAPI_PACKET_READ` が定義されている場合だけ元の読み取りループを置き換える 4 行の hook を加えています。hook は GetBuffer のパケットを、フレーム数・デバイス位置・QPC（100 ns 単位）・フラグとともに最大 512 フレームに分割して渡し、分割後も元パケットの位置と offset を保持します。成功した各 GetBuffer の直後に同じ100 ns単位の read QPC を取得し、全断片へ同じ値を渡します。read QPC は位置の決定には使いません。診断値として扱い、packet QPC より前でも拒否しません。packet 時刻が使えない packet（flag 4、QPC 0、または正の pre-epoch packet QPC）では、read QPC を first-buffer の期限判定の証拠にだけ使います。`readLagMs` は符号付きで計算し、負値もそのまま報告します。read QPC が最初の断片から変わる場合は `.invalidPacket` で停止します。この経路が取得モードの唯一の入力で、通常の data callback は何も処理しません。native PCM（u8 / s16 / s24 / s32 / f32）は有界な scratch で float32 に変換し、チャンネル数とソースレートは保持します。チャンネル平均は `TimestampedMonoSink`、SRC は `AudioCaptureDrain` で一度だけ行います。

**タイムスタンプ。** Windows の timeline は次の4規則で扱います。

1. PCM、`SILENT`、既知欠落、補填は常に `sink.lastEndFrame` に続けて書きます。全ゼロの PCM も有効な音声です。届いた PCM を切り捨てません。
2. packet の先頭で一度だけ、前に入れる長さを次の優先順で決めます。`host` は packet QPC を epoch から frame に換算した値です。
   - loopback reconnect 準備中は、信頼できる `host` までの `max(0, host - 末尾)` を欠落にします。
   - loopback で idle health を観測済み、または最初の packet 前に readiness が成立済みなら、同じ長さを有効な無音にします。idle 観測は packet 全体の完了まで保持します。
   - 末尾が0の初回 packet は `host` まで無音、既知欠落 packet なら欠落にします。再接続 segment の初回は欠落です。
   - idle を観測していない連続 packet では `deviceGap = devicePosition - 直前の device 終端`、`qpcExcess = host - 直前の host - 直前の packet frame 数`、`period = 直前の packet frame 数` とします。`deviceGap > 0` かつ `abs(deviceGap - qpcExcess) < period` なら `deviceGap`、それ以外で `qpcExcess >= period` なら `qpcExcess` を欠落にし、それ以外は何も入れません。境界の比較は厳密な `<` で、`DISCONTINUITY` は長さを変えません。
   - flag 4（`TIMESTAMP_ERROR`）または QPC 0 は時刻を使えません。連続 packet では正の `deviceGap` だけを欠落にし、直前の host があれば直前の packet 長と補填長だけ進めます。それ以外の優先行では補填しません。epoch より前、換算不能、raw QPC の逆行は補填せず続行します。逆行は frame 丸め後ではなく raw QPC で判定します。復帰が確定する前の候補では、reconnect deadline を超える packet QPC も換算不能として扱い、手動停止時もその QPC から欠落を作りません。換算不能な packet の first-buffer evidence には元の packet QPC を使います。
3. **idle 無音。** loopback の idle health は watermark を直接 frame に換算し、250 ms の delivery grace を引いた位置まで、1回最大0.5秒の有効な無音を末尾へ補います。drift 変換はしません。epoch 前または換算不能の watermark は補填に使いません。有効な watermark を持つ active→idle の最初の通知は、同じ確定位置までを `activeTail` 欠落とし、以後の idle 通知で無音を補います。epoch 前または換算不能の watermark では移行を確定せず、次の有効な watermark を待ちます。loopback reconnect 準備中は、この通知で `activeTail` を書かずに reconnect の起点を進めます。猶予は遅着 packet を防ぐ保証ではなく、先に補った無音より前の時刻の PCM も末尾に残るため時刻がずれます。
4. **停止と診断。** 不正な packet 形式・断片順序・非有限 sample、native error、未知の出力状態、first buffer や worker の3秒途絶、active output の3秒無パケット、health 間隔異常は停止対象です。初回補填が3秒以上なら `workerStall`、idle 復帰の補填または idle 未カバー区間が3秒以上なら `suspended`、連続 packet の欠落が3秒以上なら `activeOutputStall` です。`activeTail` の長さ自体には3秒上限を設けません。frame の加算等が表現できない不正状態も停止します。時計の不一致、device 重複、`DISCONTINUITY`、使えない packet 時刻だけでは停止しません。

**診断。** packet ごとの `qpcRegressions`、`preEpochQPCs`、`unrepresentableQPCs`、`nativeTimestampErrors`、`discontinuities`、`deviceOverlaps` は ingress の counter で取得できます。counted ingress gap の種類は `knownMissing`、`activeTail`、`packetTimeline`、`reconnectIdle` です。producer は固定64件の queue に snapshot を記録し、control lane は poll と停止 fence 後に stderr へ出力します。frame 範囲、sample rate、算出可能な QPC／device delta、packet flags、idle 観測、符号付き `readLagMs`、packet／health の発生元を含み、取得できない値は `unavailable` です。queue が満杯なら診断 drop 数を報告しますが、gap や録音は止めません。これは全 dropout の内訳ではありません。

この規則では、device が連続し1 period 未満の QPC 超過は累積しても active 中は数えず、1 period 以上の QPC の揺れは欠落と数えることがあります。連続再生中の drift は補正されず、再接続の起点と期限も timeline のずれを引き継ぎます。

Windows engine adapter の `didOverflow` は名前にかかわらず保存済みの全欠落を表し、checkpoint に `missingCallback`、`invalidBuffer`、`overflow`、`stopTail` のいずれかがあれば true です。停止後の警告もこの欠落情報に従い、通常の startup padding と idle silence だけなら警告しません。

**環境監視。** 専用スレッドが 100 ms ごとに、エンドポイントの有効性、既定デバイスの変更（default loopback を選んだ場合だけ。microphone の既定は開始時に pin した endpoint ID を使う）、ループバックでは外部再生の有無を観測します。外部出力とは、この poll で session meter peak が 0 より大きい Active セッションのうち、PID が外部 PID 集合に含まれるものです。別アプリのループバック capture client は、再生がなければ peak 0 の Active セッションとして見えるため、外部出力に数えません。純粋なデジタル無音の render stream も idle と扱い、その状態で packet がない時間は内容どおり無音として補います。デバイス列挙子はこのスレッドで一度だけ作って使い回し、COM も同じスレッドで一度だけ初期化します。ループバックの session manager／probe は、endpoint の GetState が `ACTIVE` を返した後、必要になった時点で遅延作成します。非 active 状態または GetState 失敗では probe を破棄し、後続の明示的な poll があれば新しい probe を作ります。監視 worker は error で停止・報告し、自身で再接続・再試行はしません。worker が停止したことと capture source の reconnect 判断は別であり、`waiting_for_device` 中に first buffer 前の候補で native / worker failure が起きれば前項の待機候補 policy で破棄・再試行し、通常の running segment で起きた capture failure は fatal として伝播します。GetSessionEnumerator など未分類の失敗も監視 worker 自身では再試行せず、running segment では fatal として扱います。プロセスツリーはアクティブなセッションの PID 集合が変わったときだけ作り直します（生存中の PID の親子関係は変わりません）。session meter peak はこのキャッシュ対象に含めず、毎 poll 取得します。meter interface の取得失敗、peak の読み取り失敗、非有限値または負値は監視エラーとして停止し、Active 状態だけで判定を続けません。1 を超える有限の peak も有効です。値は SRWLOCK で守り、読み取り側は一貫した 4 つ組（観測開始 QPC、完了 QPC、出力状態、エラー）を得ます。「書き込み中」エラーはありません。生存確認は完了 QPC から 1 秒（10 周期）で、遅くても完了する監視は異常ではありません。外部セッションの PID は次の規則で決めます。

- 先に Active セッションの PID を列挙し、その後でプロセスを snapshot します。セッションの PID が snapshot に無ければ、列挙後に終了したプロセスであり、自プロセスにも子孫にもなり得ないので読み飛ばします。自プロセスが snapshot に無い場合だけ不整合として停止します。プロセスツリーの再構築はこの Active PID 集合が変わったときだけ行い、session meter peak は集合の判定に使いません。
- 複数プロセスにまたがるセッション（`AUDCLNT_S_NO_SINGLE_PROCESS`）は自プロセスだけのものではないため、致命にせず PID 0 として扱います。peak が 0 より大きい Active セッションの PID 集合と外部 PID 集合の共通部分がある場合だけ、出力状態を active とします。PID 0 も通常の PID と同じようにこの共通部分で判定します。自プロセスの音声を外部と誤認しても、ループバックはその音声も取得するためパケットが届き、害はありません。逆に外部再生を見落とすと、packet の到着前に無音補填が進んで時刻がずれる場合があるため、安全側に倒します。

**安全機能。** 共通の capture safety の定数（最初のバッファと stall は 3 秒、無音通知 30 秒、開始予約 601,600,000 bytes、停止下限 128,000,000 bytes、30 秒ごとの確認）をそのまま使います。空き容量は検証済みの録音ディレクトリを GetDiskFreeSpaceExW に渡し、呼び出し元が使える空き bytes を Int64 に変換します（BOOL と GetLastError を確認し、Int64 の上限超過はエラー）。NULL や現在のドライブは使いません。開始前に取得できなければ録音しません。録音中の取得失敗は警告、下限未満は停止です。スリープ防止は専用の native スレッドが SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED) を取得し、解放イベントを無期限に待ち（定期的な起床はしません）、同じスレッドで `ES_CONTINUOUS` を指定して解放します。終了時に解放イベントの SetEvent が失敗した場合は無期限 join を行わず、worker が使う owner とハンドルを保持して cleanup error を返します。信号に成功した場合は worker の無期限 join を行い、join に成功した場合に限ってハンドルと owner を破棄します。取得失敗は開始エラー、解放失敗は報告します。ディスプレイ関連のフラグは使いません。蓋を閉じる操作や利用者が選ぶスリープは防げず、想定外の中断では録音を停止して復旧可能な音声を残します。停止は native producer を join してからリングの末尾を確定し、`drain.finish()`、資源解放の順で行います。writer 障害では健全な checkpoint を[共通のセッション処理](final.md)へ送ります。device 復帰待ち中は stall・無音監視を作動させず、無音警告も抑止しますが、空き容量の30秒ごとの確認は継続し、sleep-prevention power request は保持します。再 open segment は既存 writer の checkpoint 座標から接続し、同じ writer と recording session を保ちます。復帰待ち timeout と通常停止はいずれも durable stop 後の通常処理経路を使います。

Windows には入力音量の自動調整がなく、能力表示は `automatic_input_volume: "none"` です。熱状態の監視もなく、`WindowsNoThermalMonitoring` を注入して `thermal_monitoring: "none"` と表示し、常温を装う値は返しません。

WindowsSupport の ingress unit tests は実際の sink と ring、仮想時計を使い、末尾への書き込み、packet 間の欠落、idle 補填、診断と停止条件を検証します。外部出力の active→idle→active では、packet のない無音、全ゼロ PCM、`SILENT` packet をそれぞれ通し、3 秒を超える idle 中の無欠落と、再開後の active-output watchdog を検証します。source integration fake tests は drain・SRC・writer も通します。fake は本番の protocol と実行ファイルからは使えません。native 側は `app/MacAmbientJev/Tests/CMiniaudioInjected/WindowsCaptureSafetyInjectedTests.c` を Windows clang で `clang <file> -o <一時 exe> -lole32` としてビルドし、SwiftPM tests とは別に実行します。ローカルで差し替えた Win32／COM 呼び出しを通じて同梱実装そのものを検証し、音声ハードウェアは使いません。

snapshot publisher stress test は 1,000,000 回読み取りを行い、teardown は publisher の完了を待ってから native state を解放します。

## 実装の根拠

- [録音開始・停止・障害表示](../app/MacAmbientJev/Sources/MacAmbientJev/AppState+Recording.swift)、[キャプチャ本体](../app/MacAmbientJev/Sources/MacAmbientJevCapture/AudioCaptureEngine.swift)、[macOS provider の空き容量と入力監視](../app/MacAmbientJev/Sources/MacAmbientJevCapture/MacCaptureProviders.swift)、[portable な capture lifecycle / policy](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/CaptureSafety.swift)
- [システム音声権限](../app/MacAmbientJev/Sources/MacAmbientJevCapture/SystemAudioPermission.swift)、[システム音声タップ](../app/MacAmbientJev/Sources/MacAmbientJevCapture/SystemAudioTap.swift)、[mono 化と入力ピーク監視](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/TimestampedMonoSink.swift)、[システム音声の出力デバイス監視](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/SystemAudioOutputMonitor.swift)
- [リング容量](../app/MacAmbientJev/Sources/MacAmbientJevCore/AudioBlockRing.swift)、[保存エラー](../app/MacAmbientJev/Sources/MacAmbientJevCore/DurableAudioWriter.swift)、[取得音声の判定](../app/MacAmbientJev/Sources/MacAmbientJevCore/TimelineAudio.swift)
- [入力音量 policy](../app/MacAmbientJev/Sources/MacAmbientJevCore/MicGainPolicy.swift)、[音量 ownership と復元](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/MicInputVolumeController.swift)、[設定初期値](../app/MacAmbientJev/Sources/MacAmbientJev/AppState.swift)、[設定 UI](../app/MacAmbientJev/Sources/MacAmbientJev/SettingsView.swift)
- [日本語表示文言](../app/MacAmbientJev/Sources/MacAmbientJevCore/UserFacingStatus.swift)、[表示色・状態の分離](../app/MacAmbientJev/Sources/MacAmbientJev/MacAmbientJevApp.swift)、[読み込みのチャンネル構成](../app/MacAmbientJev/Sources/MacAmbientJevAppleSupport/AudioFileTimelineBuilder.swift)
- [Windows のキャプチャ源](../app/MacAmbientJev/Sources/MacAmbientJevWindowsSupport/WindowsCaptureSource.swift)、[パケット ingress](../app/MacAmbientJev/Sources/MacAmbientJevWindowsSupport/WindowsCaptureIngress.swift)、[安全 adapter](../app/MacAmbientJev/Sources/MacAmbientJevWindowsSupport/WindowsCaptureSafety.swift)、[WASAPI factory](../app/MacAmbientJev/Sources/MacAmbientJevWindowsSupport/WindowsWASAPICaptureFactory.swift)、[native wrapper](../app/MacAmbientJev/Sources/CMiniaudio/WindowsCapture.inc)
