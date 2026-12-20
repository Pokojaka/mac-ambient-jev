# 書き出しと保存済み録音

## 文字起こしの行集合

画面、コピー、アクセシビリティ、`transcript.txt`、キャプチャ CLI の `transcriptText`、CLI `segments.json` の `display_text` は、同じ `MaterializedTranscriptSegment.displayText` を使う。画面と `transcript.txt` は表示本文が空、または空白・改行だけの発話だけを除き、非空白の認識済み発話をすべて含める。

表示本文は保存済みフィラー・相槌範囲と LOW slice の除去後、表示専用で有効な漢数字 run を ASCII 算用数字に保守的に整形する。run の隣接文字に漢字（`々` を含む）、ASCII／全角数字、`.`／`．` があれば変換せず、`run点run` は小数として変換し（`二十八点四` → `28.4`）、`run分のrun` は分数として両方の漢数字を保持する。除去した範囲の両側の漢数字はつなげず、どちらも変換しない。固定語句は全文一致した句中の数字だけを保持し、部分一致では除外しない。ASR 原文・イベント、`textProjection`、raw UTF-16 範囲、モデル入力・発話文判定への入力は変更しない。詳細は[発話文判定](decision-engine.md#優先度の採用と表示)を参照。

フィラー・相槌除去には、active event log の保存済み `clause_boundaries.assessed.filler_ranges` だけを使う。保存フィールド `filler_ranges` は `{start,end}` object の配列で、フィラー（F）と相槌（B）を表示本文から除く raw UTF-16 範囲を表す。範囲は同じ ASR 原文に対する境界判定の source-only window の span head から作る。各 token の `span_probs` は `O=0, F=1, D=2, B=3` の argmax で label を決め、同点なら添字の小さい label を選ぶ。token span が重なる scalar は後の token の label で上書きし、どの token span にも含まれない scalar は O とする。原文の各 Character は構成するすべての scalar が F または B（F/B 混在も可）の場合だけ除去し、ひとつでも O または D の scalar があれば Character 全体を保持する。隣接して除去する Character は raw UTF-16 範囲に結合する。F・B除去範囲の直後に連続して接する句読点だけを併せて除き、空白は変更・正規化しない。対象 source の境界 assessment が未保存、pending、または失敗している場合は、フィラー・相槌除去範囲を適用しない。未判定・保留・失敗の priority slice も除去しないが、表示専用の漢数字から算用数字への整形は適用する。materialization 時にモデル推論は行わない。保存イベントに記録された LOW priority slice は、F・B除去範囲を適用した後に別途表示本文から除く。

「聞き取れませんでした」などの文字列だけで発話を除外しない。認識不能は ASR の構造化状態 `outcome: empty` で扱う。イベントには空本文を含む区間が残る。

`SavedTranscriptLoader` は最新 generation の選択 run のイベントと原文から本文・行内 slice を materialize し、保存された境界評価の `filler_ranges`（F・B除去範囲）を使う。別の辞書から範囲を取得したり、読取時に判定を再実行したりしない。読み込み・書き出しは ASR イベントと原文を変更しない。CLI の `segments.json` は原文が非空の行を保持し、`text` は原文、`display_text` は上記と同じ表示本文、`source` は ASR 参照、`clause_state` と `clause_slices` は節の状態と行内範囲を表す。フィラー・相槌除去後に空になる発話・全 LOW の発話（空の `display_text`）も JSON に含むため、画面・txt と JSON の行集合は異なる。跨ぎ節の全文を各行へ複製せず、全 parts はイベントの `clauses.closed` から追跡する。GUI は JSON を書き出さず、`transcript.txt` と音声だけを書き出す。[保存形式](storage.md)を参照。

処理 CLI とキャプチャ CLI はイベントログ最新の `pipeline.started` 世代から選択 run を得て、音声書き出し・transcript 出力では seal 済み入力、checkpoint frame 数、segmentation / ASR の成功完了と正確な count を検証してから materialize します。必須 run の欠損、不正なログ・不完全な末尾・参照不一致は明示エラーで、読取時に発話文判定を再実行しません。判定 pending は選択済み event log から読み、metadata からは選びません。キャプチャ CLI の `transcriptText` は `displayText` を行ごとに改行で連結し、原文を trim して代用しません。処理 CLI の `ContentPriorityAccess.disabled` は decision run を作らず、フィラー・相槌や LOW の除去は行いませんが、表示専用の漢数字から算用数字への整形は適用します。

イベントログと `processing_metadata.json` は `schema_version: 4` を必須とする。metadata は `generation_id`、`state`、optional `failure_reason` の状態記録だけで、最新 `pipeline.started` と世代 ID が一致しない status は reset 後の stale status として無視します。欠損・未対応 version は読取エラーとして拒否し、移行しません。

## transcript.txt

`TranscriptTextRenderer`（Pipeline、Foundation のみ）が開始時刻を付け、UTF-8 で `[mm:ss] <本文>\n` の形式で 1 行 1 発話を書き出す。

```text
[00:07] 本文
[12:34] 本文
[65:00] 本文
```

時刻は開始ミリ秒を秒へ切り捨て、その秒数を 60 で割った商を総分数、余りを秒数とする。1 時間を超えても分数を使う。本文内の CRLF、LF、CR、U+2028、U+2029 は空白へ置換する。

## 音声とフォルダー名

録音は保存済みの `recording.flac`（16 kHz・mono・16-bit FLAC）を全フレーム復号し、CRC-8・CRC-16 と MD5 を検証してから `audio.flac` に無変換でコピーする。コピー後の FLAC の長さは `committedFrames` と正確に一致する。文字起こしの完了や storage maintenance の有無にかかわらず PCM 録音は書き出し対象にならず、保存済み録音の詳細には理由として `録音の FLAC 化が終わっていないため書き出せません` を表示する。非 FLAC 録音の明示的な書き出し要求も拒否し、その場で符号化しない。起動時の保存整理中に PCM 録音の明示的な書き出し要求がアプリや engine に届いた場合は、「保存済み録音の音声を整理しています。整理が終わってから書き出してください」と表示して拒否する。読み込み音声は保存済み original を再圧縮せず複製し、ファイル名は `audio` と元の拡張子を結合する。音声の選択はセッションの種類で決まり、派生 timeline の有無では切り替えない。書き出しはセッション内の音声を読むだけで、`recording.flac`、original、`storage.json` のいずれも削除・変更しない。保存状態は書き出しの開始時に `storage.json` から決める。書き出しは最新 generation を保存済み音声の timeline に対して完了検証（seal 済み入力、segmentation / ASR の成功完了と count）してから作業用フォルダーを作る。再処理の失敗などで未完了なら明示エラーで失敗し、何も書かず、既存の書き出しも変更しない。画面表示は未完了の部分行も読む。

書き出しフォルダー名は保存済みセッションの実フォルダー名をそのまま使う。作成時に固定したタイムゾーンで決めた名前を再計算しないため、現在のタイムゾーンや書き出し時刻で変化しない。

作成時の形式は次のとおり。

```text
YYYY-MM-DD_HH-mm-ss_<stem>_<8 lowercase hex>
```

録音例: `2023-11-14_22-13-20_録音_0123abcd`。読み込み例: `2023-11-14_22-13-20_定例会議_0123abcd`。時刻はセッション作成時に指定したタイムゾーンで一度だけ決まり、読み込みでは読み込み時刻、録音では録音開始時刻を使う。stem の sanitization、切り詰め、検証は[保存形式](storage.md)を参照。

macOS の設定の「保存先」で書き出し先を選ぶ。macOS の書き出しは Application Support 内のセッションを移動しない。同じセッションの再書き出しは同名のフォルダーを置き換える。書き出しの内容は UTF-8 の `transcript.txt` と、録音なら検証済みで無変換の `audio.flac`、読み込み音声なら元の拡張子・バイト列のままの `audio.<拡張子>` で、macOS と Windows で同じ。`SessionExporter`（Pipeline）は書き出し先を実体に解決した上で、すべてのファイル操作を `SessionFileAccess` 経由で書き出し先に固定して行う。

公開の手順は次のとおり。まず非表示の作業用フォルダー `.export-<セッション ID>.partial` にテキストと音声を揃える。同名の書き出しが既にあれば `.export-<セッション ID>.previous` へ移し、作業用フォルダーを同名へ移して公開し、成功したら置き換え前のフォルダーを削除する。ディレクトリの移動は `SessionFileAccess.renameDirectory` が行い、移動先が既に存在すれば失敗する（Windows でも POSIX 意味論の rename を使う）。公開に失敗したら置き換え前のフォルダーを元の名前へ戻し、戻せなければそのパスを示したエラーで失敗する。置き換え前のフォルダーを削除する手段がなく置き換えを実現できない場合も、既存の書き出しを削除したり、その場へコピーしたりせず失敗する。

Windows では、公開用の 2 つのディレクトリ移動が `ERROR_ACCESS_DENIED`（Win32 code 5）で失敗した場合、それぞれの移動元フォルダーと移動先を示す。作業用 `.partial` から書き出し先への移動では、セキュリティソフトのフォルダー保護（ランサムウェア保護など）がこのアプリをブロックしている可能性を伝え、別の書き出し先フォルダーを選ぶかセキュリティソフトでこのアプリを許可するよう案内する。既存の書き出し先から `.previous` への移動では、既存の書き出しを移動できなかったと伝え、まず書き出し内のファイルが別のアプリで開かれていないか確認し、次にセキュリティソフトのフォルダー保護がこのアプリをブロックしていないか確認するよう案内する。どちらのメッセージも元のエラーで終わる。その他の Win32 code と、復旧など別工程で発生した code 5 はこの案内に変換せず、元のエラーを工程固有の通常の処理で報告する。再試行やコピーへの切り替えはしない。

書き出し先の空き容量が不足して失敗した場合（書き出し先フォルダーの作成、中断された置き換えの復旧、作業用フォルダーの作成、書き込み、公開のどの段階でも同じ。ENOSPC、NSFileWriteOutOfSpaceError、Win32 code 39・112。録音保存と同じ判定）は、書き出しエラーを「書き出し先の空き容量が不足しています。ディスクの空き容量を増やすか、別の書き出し先を選んでください」にする。Windows の engine はこれを `disk_space`（recovery `free_disk_space`）で報告し、OS の元のエラーは `details` に残す。

失敗時は作業用フォルダーを削除し、削除にも失敗した場合は元の書き出しエラーと削除エラーを併記する。公開後に置き換え前のフォルダーを削除できなかった場合は、macOS も Windows も書き出し成功として扱い、残ったパスを示す警告を併記する。macOS は「書き出し先を Finder で表示」、Windows は「書き出し先をエクスプローラーで表示」を引き続き利用できる。置き換え中にアプリが終了して `.previous` だけが残った場合、次の書き出しの開始時に同名の書き出しが無ければ元の名前へ戻し、あれば削除する。書き出し中にアプリが終了して作業用フォルダーが残った場合は、同じ書き出し先への次の書き出しの開始時に、どのセッションのものでも `.export-<小文字の UUID>.partial` と完全に一致する名前だけを削除する（他の名前は触らない）。削除できなかった場合は書き出し自体は続け、残ったパスを示す警告を併記する。他セッションの `.previous` は、元の書き出しの唯一の残りかもしれないため自動では削除しない。起動時の書き出し先の走査はしない。Windows の engine も同じ `SessionExporter` を使うため、同じ掃除が働く。

## 自動書き出しと保存先

macOS では「処理完了後に自動で書き出す」の初期値はオン。保存先が設定され、公開済み文字起こしがあり、処理状態が完了または発話文の判定の再試行待ちなら自動書き出しする。未処理・処理中・一時停止・失敗・破損の状態では自動書き出ししない。録音は処理が完了し、保存整理（FLAC 化・一時ファイルの削除）まで成功した後に書き出す（保存整理に失敗した実行は書き出さない）。起動時の保存整理が録音の FLAC 化を実際に完了したセッションは、同じ設定・同じ書き出し先で、整理の完了後に自動書き出しする。整理が不要だったセッションと、整理が失敗・中断したセッションは書き出さない。自動書き出しは処理 queue の外で 1 件ずつ完了順に実行し、次のセッションの処理を待たせない。起動時の保存整理の後の自動書き出しも、完了を待たずに maintenance gate を開ける。書き出し中のセッションは「書き出し中」と表示し、そのセッションの再処理は「このセッションは書き出し中のため再処理できません」で拒否する（書き出しは取り消さず、queue にも積まない）。終了処理では、開始前の自動書き出しを破棄し、実行中の書き出しの完了を待つ。中断された書き出しが残すのは作業用フォルダーだけで、次の書き出しが片付ける。同じ書き出し先フォルダーは置き換えるため、繰り返しても安全だが、外部への副作用が一度だけとは保証しない。

macOS の保存先は security-scoped bookmark とパスを `UserDefaults` に保存する。参照できない保存先は選び直しを求め、別フォルダーへ切り替えない。自動書き出し設定の型が不正なら「自動書き出しの設定を読めないため、自動では書き出しません。設定の「保存先」で切り替え直してください」と通知して書き出しを止める。設定で自動書き出しを切り替えると、この通知は消える（別の書き出し先エラーは消さない）。

macOS では書き出し中に進捗を表示し、同じセッションの重複書き出しを防ぐ。選び直したときの書き出し状態は、対象フォルダーに `transcript.txt` とそのセッションの音声ファイルが両方とも通常ファイルとして存在し（symlink とディレクトリは存在と見なさず、どちらかでもあれば書き出しなしとする）、かつ `transcript.txt` が現在の文字起こしから作る内容とバイト単位で一致する場合だけ「書き出し済み」とする。ファイルは揃っていても一致を確認できない場合（再処理後の旧版など、現在の文字起こしを作れない場合を含む）は「以前の書き出しあり（現在の内容と一致を確認できません）」を表示し、旧ファイルは削除しない。書き出し先を確認できなかったとき（フォルダーが見つからない、アクセスできないなど）は「書き出し先を確認できません: …」をその回だけ表示し、書き出し状態としては記憶しないため、選び直すたびに調べ直す。どちらの状態でも「書き出し先を Finder で表示」は使え、「書き出す」で置き換えられる。Windows の engine は、既存の書き出しの `transcript.txt` が現在の文字起こしと一致する場合だけ `export_path` を返す。一致を確認できない旧版は「以前の書き出し」を表すプロトコル項目が無いため、書き出し済みとして扱わず（`export_path` は null）、ファイルは削除しない。書き出し済みのセッションには「書き出し先を Finder で表示」が出て、書き出したフォルダーを開ける。Windows の engine は、自動書き出しが待機中または実行中のセッションについて、`reprocess_disabled_reason` に「このセッションは書き出し中のため再処理できません」、`export_disabled_reason` に「このセッションは書き出し中です」を返す。再処理を受け付けると、そのセッションの書き出し状態（書き出し済み・失敗）を破棄する。再処理中のセッションは書き出し先を調べ直さず、再処理が終わってから選び直したときに調べる。書き出しできるのは処理が完了したセッション（完了・判定再試行待ち）だけで、model-held を除く未処理・実行中・一時停止・失敗の録音には「処理が完了していないため書き出せません」を表示して書き出しボタンを無効にする。model-held 中は一覧行・詳細 status と無効な再処理・書き出しのヘルプすべてに「モデルの取得後に文字起こしします」を表示し、モデル準備失敗時は失敗理由と「設定の「モデルを取得」で再試行できます」を同じ箇所に表示する。音声なし・読取失敗の行・詳細理由、および録音・読み込み受付中や storage maintenance などの全体 blocker はモデル状態より優先する。保存済み録音が 1 件もないときは、一覧と詳細に「保存済みの録音はありません」を表示する。保存済み録音の詳細には、書き出しの有無にかかわらず読める録音と読めない録音の両方で「録音データを Finder で表示」が出て、アプリ内に保存しているそのセッションのフォルダー（カタログが持つ実際の URL）を選択して Finder で開く。設定の「保存先」にある「録音データ」の「Finderで表示」は、全セッションを入れた sessions フォルダーを開く。フォルダーが存在しなければ作らず、ボタンの下にエラーを表示する（書き出し先のエラー表示とは別）。

Windows では自動書き出しの既定値も `UserDefaults` の保存先もなく、**AutomaticExport** と **ExportDestinationPath** を WinUI の設定で明示選択・保存します。Windows の engine も、処理完了後の保存整理（FLAC 化・一時ファイルの削除）が成功した後と、起動時の保存整理が録音の FLAC 化を実際に完了した後に、この設定の書き出し先へ自動書き出しします。書き出しにモデルは要らないため、セットアップが未完了で処理が保留中でも起動時の保存整理の後に書き出し、engine の終了処理中だけ書き出しません。「設定 › 一般」の「フォルダを選択…」で選んだ path は draft に入り、「保存」で `settings.replace` して確定します。保存済み録音の「書き出す…」から未設定の保存先を選ぶ場合は「書き出し先フォルダを選択」picker の選択を `settings.replace` で先に保存します。picker の設定保存が成功すると、設定 dialog の未編集の destination draft は新しい confirmed destination に更新され、dialog で編集済みなら編集値が保持されます。後続の settings save は最新 confirmed revision を使います。成功 reply は選択中 session の inspection refresh を background に queue し、選択 folder が一致し、recording がなく、recording start / stop・reprocess・decision retry・export が pending でない場合に `session.export` を送ります。pending の `session.inspect` は blocker ではなく、refresh と coalesce し、export は refresh completion を待ちません。refresh failure は inspection 自身の engine error として独立に表示し、export は止めません。条件に合わない場合は明示的な書き出し拒否を表示して export を送らず、queued refresh は継続します。picker をキャンセルした場合や設定保存が失敗した場合、export は行いません。設定済み path なら「書き出す」でその destination を使います。成功後は実際の **ExportPath** を表示し、「書き出し先をエクスプローラーで表示」で書き出し bundle を開きます。保存済み session の原 folder は「録音データをエクスプローラーで表示」で開きます（[Windows shell の picker / export](windows.md#winui-shell)）。

保存先を変更すると、保存済みセッションの書き出し表示状態をクリアし、変更前の試行の完了・失敗は変更後の表示には反映しません。開始済みのファイル公開は取り消さず、書き込み済みファイルは元の保存先に残ります。

## アプリのウィンドウ

Dock と Finder のアプリアイコンは、暗い角丸タイルに白い紙のしおりと橙色の波形・文字の行を組み合わせたデザイン。元画像は `app/MacAmbientJev/Assets/AppIcon.png`。16・32・128・256・512 pt の標準解像度と Retina 用の画像を収めた AppIcon.icns を app bundle の Contents 内の Resources フォルダーに置き、`scripts/app_info_plist.sh` が生成する Info.plist の CFBundleIconFile で指定する。

メインウィンドウ「MacAmbientJev」は単一インスタンスとし、同時に複数は開かない。File メニューの New Window とそのショートカット Command-N は提供しない。

メインウィンドウは起動時に開く。SwiftUI の主シーンに `Window` を使うため、メインウィンドウを閉じるとアプリは終了し、Dock アイコンをクリックすると再起動してメインウィンドウを開く。録音・読み込み・文字起こし処理のいずれかが動いている間に、メインウィンドウを閉じるか Command-Q で終了しようとすると、`applicationShouldTerminate` が進行中の作業を示す確認を出し、「終了」「キャンセル」を選ばせる。「キャンセル」では何も変えず、アプリも終了しない。「終了」では、録音を停止ボタンと同じ経路で停止して保存し、読み込み中なら完了を待ち、処理中の文字起こしを中断して次回の起動時の復旧が再開できる状態にしてから終了する。この停止に失敗したときは失敗を表示し、もう一度「終了」を選んだ場合だけ終了する。何も動いていなければ確認なしで終了する。ログアウトやシステム終了など確認を経ない終了では、従来どおり `willTerminate` が録音の取得資源を解放する。`defaultLaunchBehavior(.presented)` により、復元するウィンドウがない起動時と、実行中のアプリに可視ウィンドウがない状態での Dock クリック時にもメインウィンドウを表示する。

ボタン・切替・入力欄などの操作要素には、マウスオーバーで説明（`help(_:)`）を出す。文面は Apple HIG（日本語版「ヘルプの提供」）に従い、要素が行う操作を体言止めで 60 字以内にまとめ、要素名を繰り返さず、文末の句点を付けない。無効な状態では操作できない理由を出す。一行に切り詰めたパス・状態・読み込みエラーは、全文をマウスオーバーで出す。

## 保存済み録音の一覧

保存済み録音はメイン画面のボタンで開く独立したウィンドウ「保存済み録音」に表示する。通常のウィンドウなので閉じるボタンと Command-W で閉じられ、開いたままでもアプリを終了できる。

Mac では音声の読み込み受け付け、録音停止、再処理の受け付け、処理完了の各時点で一覧を更新する。音声ファイルのコピーはメインスレッド外で行い、読み込み中の表示を止めない。

一覧は作成日時の新しい順。セッション情報を読めない項目は読める項目の後ろに置き、理由を表示する。入力元は「マイク」「システム音声」「読み込み音声」で区別する。右側の詳細は縦にスクロールし、長い読み込みエラーでも左の一覧の高さを変えない。

| 状態 | 表示 |
| --- | --- |
| 未確定・公開済み結果なし | 未処理 |
| セッション処理の実行中 | 処理中 |
| 熱による一時停止 | 一時停止中（発熱） |
| 完了・公開済み文字起こしあり（画面と transcript.txt に出る表示本文のある行が 1 行以上） | 文字起こしあり |
| 完了・公開済み文字起こしなし（表示できる行が 0 行。無音で区間が 0 件の場合を含む） | 処理完了 |
| 完了・判定の保留あり | 文字起こしあり・判定を再試行 |
| セッション処理の失敗 | 再処理が必要: 理由 |
| processing_metadata.json の読み取り失敗 | 文字起こしデータが破損しています（音声から再処理できます） |

音声がない場合は「保存済み音声がありません」、音声を読めない場合は「音声を読めません: 理由」を処理状態より優先して表示する。セッション情報の欠損・破損、フォルダー名と manifest の不整合、完全セッション ID の重複は項目全体を読み込みエラーとする。行の identity と選択は実フォルダー URL を使い、UUID を読めないフォルダーも個別に選べる。

再処理には読めるセッション情報と利用できる原音声が必要。派生 metadata の一般的な破損だけなら原音声から再処理できるが、schema version の欠損・未対応は再処理でも拒否する。破損状態の書き出しは許可しない。書き出しにはさらに公開済み文字起こしと利用できる書き出し音声（録音は FLAC、読み込み音声は保存済み original）が必要。録音中は保存済み録音の選択を無効にし、再処理要求も明示的な busy error で拒否する。同 session の pending / held / model-held / current processing、live worker、recovery claim がある場合や storage maintenance 中も再処理は busy で拒否し、既存処理を取消・待機・置換しない。Mac では起動時の保存データの整理中は再処理を無効にし、別の disabled 理由「起動時の保存データの整理中は再処理できません」を表示する。admission と enqueue は coordinator 上で同期して行う。

一覧は最新 `pipeline.started` 世代の選択 ASR run と transcript payload を読み取り専用で検証する。open な段階の保存済み部分行も表示し、新しい generation marker で reset した場合は前世代の行を再選択せず空から始める。ログが欠損・不正、または不完全な末尾を含む場合は破損状態となり、文字起こしを公開せず書き出しを無効にする。再処理は利用可能な原音声から行える。

Windows では保存済み録音を選ぶと、文字起こしを録音名とともにメイン画面に表示する。録音中・録音の開始または停止中は一覧選択を無効にする。文字起こしが未生成・利用不能、または録音を読めない場合は、以前の録音の行を消去して理由を表示する。音声 import が受け付けられて session ID が返ると、その session を選択し、処理で生成・公開される行を完成前から順次表示する。新しい録音を開始すると、保存済み録音の表示は新しい live transcript に置き換わる。開いている一覧は import の受け付け、録音停止、処理完了に伴う engine state の変化から自動更新する（[Windows の保存済み録音](windows.md#winui-shell)）。

## 実装

- [SessionExporter.swift](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/SessionExporter.swift): 音声書き出し、作業用フォルダー、公開と置き換え。
- [TranscriptTextRenderer.swift](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/TranscriptTextRenderer.swift): 行の描画。
- [SavedTranscriptLoader.swift](../app/MacAmbientJev/Sources/MacAmbientJevPipeline/SavedTranscriptLoader.swift): 保存済み run からの文字起こしの読み込み。
- [SavedSessionCatalog.swift](../app/MacAmbientJev/Sources/MacAmbientJevCore/SavedSessionCatalog.swift): 音声・派生結果の状態と再処理可否。
- [AppState+SavedSessions.swift](../app/MacAmbientJev/Sources/MacAmbientJev/AppState+SavedSessions.swift): 保存先、書き出し、一覧操作。
- [ExportDestination.swift](../app/MacAmbientJev/Sources/MacAmbientJev/ExportDestination.swift): 保存先参照と設定検証。
