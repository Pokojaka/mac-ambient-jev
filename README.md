# Mac Ambient Jev

macOS で講義や会話を録音し、音声ファイルも読み込める文字起こしアプリです。録音中は保存済みの発話区間・ASR 成功行を表示し、停止後の確定処理も同じ generation を続けます。暫定表示と公開済み表示を別の snapshot として切り替える仕組みはありません。ローカル必須処理は発話区間検出（VAD）・音声認識（ASR）の2段階です。ASR は全 OS で Haas-ja-v1.5（ONNX int8）を ONNX Runtime の CPU で実行し、macOS では設定で GPU も選べます。macOS の VAD は FluidAudio、Windows アプリと Linux の処理 CLI の VAD は Silero です。音声処理はローカルで実行します。

判定の単位は BTSJ 発話文です。境界判定は ASR 原文と次区間の先頭最大60文字、優先度判定は最大40件の発話文を入力にし、app bundle に同梱した Core ML モデルがネットワーク接続なしでこの Mac 上で判定します。

表示本文は ASR 原文を基礎に表示専用の数字変換を適用します。初期表示と境界判定が未保存・保留・失敗の区間では F/B 除去を行わず、保存済み判定では F/B を除いて D/O は残します。保存済み LOW の発話文 slice は画面と txt から除きますが、音声書き出しは保存済み音声をそのままコピーします。ASR 原文とイベントは変更せず、JSON の `display_text` に表示用本文を分けて保持します。詳しくは[発話文判定](docs/decision-engine.md)を参照してください。

## 発話文判定モデル

発話文判定モデル（ClauseTagger.mlpackage と tokenizer.json）は、公開 Hugging Face リポジトリ [Pokojaka/modernbert-ja-30m-utterance-tagger](https://huggingface.co/Pokojaka/modernbert-ja-30m-utterance-tagger/tree/5c0213592cf8d59fc0b665183ab7536ddde05d1f) の commit `5c0213592cf8d59fc0b665183ab7536ddde05d1f` から取得します。Core ML と ONNX の全ファイルの byte count と SHA-256 は、単一の共有 [resource manifest](app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime/Resources/clause_tagger_model.json) に固定されています。`scripts/build_app.sh` は `python3 scripts/fetch_clause_tagger.py --format coreml` を実行し、ClauseTagger.mlpackage、tokenizer.json、LICENSE.md を app bundle の Contents/Resources/clause-tagger に同梱します。

取得物は `.build/clause-tagger/5c0213592cf8d59fc0b665183ab7536ddde05d1f/clause-tagger` にキャッシュし、毎回のビルドで全ファイルの構成・byte count・SHA-256 を検証します。取得失敗や不一致はビルドを停止し、再試行やフォールバックはしません。公開リポジトリからのダウンロードに認証トークンは不要です。アプリは bundle 内のモデルだけを読みます。音声認識・発話区間検出などの音声処理モデルは、初回利用時に取得してローカルにロードします。

仕様とモデルの更新手順は [発話文判定](docs/decision-engine.md)、実モデル parity テストは [検証と計測](docs/testing.md) を参照してください。

## 配布版を使う

ビルドせずに使う場合は、[Releases](https://github.com/Pokojaka/mac-ambient-jev/releases) からビルド済みの app を入手する。macOS 15 以降、Apple Silicon の Mac が必要。

1. 最新リリースの `MacAmbientJev-<version>.zip` をダウンロードして展開する。
2. 展開した MacAmbientJev.app を「アプリケーション」フォルダへ移す。
3. app は Apple の公証を受けていない自己署名なので、初回はそのまま開くと macOS にブロックされる。一度ダブルクリックしてブロックの表示を閉じ、「システム設定」→「プライバシーとセキュリティ」の下部に出る「このまま開く」を押して開く。ターミナルを使う場合は次のコマンドで隔離属性を外してから開いてもよい。

   ```bash
   xattr -dr com.apple.quarantine /Applications/MacAmbientJev.app
   ```

4. 録音を始めるとマイクの許可を、システム音声モードではシステム音声録音の許可を求められるので許可する。
5. 音声認識（Haas-ja-v1.5、ONNX int8）・発話区間検出（VAD）のモデル（合計約690 MB）は app に同梱されていない。録音を始めたとき、保存済みの録音の確定処理が始まるとき、設定の「モデルを取得」を押したときにダウンロードする（最初の一回はインターネット接続が必要）。取得するのは固定した版で、ファイルごとに byte 数と SHA-256 を照合する。モデルがなくても録音は保存でき、「モデルの取得後に文字起こしします」と表示してライブ文字起こしだけ止める。モデルがそろうと確定処理が自動で始まる。発話文判定モデルは app に同梱されている。
6. 音声認識の計算を GPU で行うには、設定の「音声認識に GPU を使う」を選んでアプリを開き直す。GPU 用のモデル（約640 MB）を追加でダウンロードする。GPU で動かせないときは理由を表示し、CPU へは自動で切り替えない。録音は保存されているので、設定を切ってアプリを開き直すと CPU で文字起こしできる。

## Windows 版（配布版）を使う

[Releases](https://github.com/Pokojaka/mac-ambient-jev/releases) からビルド済みの Windows 版を入手する。Windows 11 24H2 以降（x64 または ARM64）が必要。CPU で動作し、GPU は使わない。

1. `MacAmbientJev-Windows-<x64|ARM64>-<version>.zip` をダウンロードする。同じ場所の `.sha256` と照合するには、PowerShell で `Get-FileHash -Algorithm SHA256 <zip>` を実行して値を比べる。
2. zip を展開し、フォルダごと好きな場所に置いて `MacAmbientJev.exe` を開く。zip は shell・engine・実行に必要な DLL と同梱モデルを含み、デバッグ用の `.pdb` は含まない。起動中にもう一度開くと、既存のウィンドウが前面に戻る。
3. 署名していないので、SmartScreen の「Windows によって PC が保護されました」が出る。「詳細情報」→「実行」を押す。
4. .NET 10 Desktop Runtime が必要。入っていなければ起動時に Windows が案内する。[Microsoft の公式ダウンロードページ](https://dotnet.microsoft.com/download/dotnet/10.0)の「.NET Desktop Runtime」から、PC のアーキテクチャに合うものを入れる。
5. 最初に設定を保存すると、固定版の Haas-ja-v1.5 int8 音声認識モデル（約0.69 GB）を自動でダウンロードする。中断したファイルは次回の取得で続きから再開する。ダウンロード中も録音でき、「モデルの取得後に文字起こしします」と表示し、取得後に確定処理が自動で始まる。Silero 発話区間検出モデルと発話文判定 ONNX モデルは zip に同梱されている。
6. マイクを使うには、Windows の［設定］→［プライバシーとセキュリティ］→［マイク］で「マイク アクセス」と「デスクトップ アプリにマイクへのアクセスを許可する」をオンにする。アプリの設定画面の「マイクのプライバシー設定を開く」からもこの画面を開ける。
7. 録音とダウンロードしたモデルは `%LOCALAPPDATA%\mac-ambient-jev` に保存される。アプリのログは `%LOCALAPPDATA%\mac-ambient-jev\logs` に起動ごとに書かれ、新しい20個まで残る。設定の「診断」の「ログフォルダーを開く」から開ける。

詳細は [docs/windows.md](docs/windows.md) を参照。

## ビルドと起動

macOS 15 以降、Apple Silicon、Swift 6 系が必要。依存パッケージの取得にはインターネット接続が必要。

発話文判定モデルの取得には Python 3.12 以上が必要です。`scripts/build_app.sh` は `python3 scripts/fetch_clause_tagger.py --format coreml` を呼び出します。公開 Hugging Face リポジトリからのダウンロードに認証トークンは不要です。

app bundle は「MacAmbientJev Local Signing」という名前の自己署名証明書で署名する。署名が毎回同じなので、マイクとシステム音声の許可が再ビルド後も引き継がれる。証明書がないと `scripts/build_app.sh` はエラーで止まる。証明書は最初に一度だけ作る。

1. 「キーチェーンアクセス」を開き、メニューの「キーチェーンアクセス」→「証明書アシスタント」→「証明書を作成…」を選ぶ。
2. 名前を `MacAmbientJev Local Signing`、固有名のタイプを「自己署名ルート」、証明書のタイプを「コード署名」にして作成する。

リポジトリのルートで実行する。

```bash
bash scripts/build_app.sh
open .build/MacAmbientJev.app
```

ビルドと起動をまとめて行う場合:

```bash
bash scripts/run_app.sh
```

アプリアイコンの元画像は `app/MacAmbientJev/Assets/AppIcon.png`（1024 × 1024 px）。`scripts/build_app.sh` が標準解像度と Retina 用の各サイズから AppIcon.icns を生成し、app bundle に組み込む。元画像が欠けている場合はビルドを停止する。

保存先フォルダーと自動書き出しは設定画面で指定する。

## ライセンス

アプリのコードはルートの [LICENSE](LICENSE) に記載の MIT License です。同梱する学習済み ClauseTagger は別ライセンスの CC BY-NC-ND 4.0 で、名大会話コーパスで学習されています。モデルとライセンスの詳細は [Hugging Face の固定 revision](https://huggingface.co/Pokojaka/modernbert-ja-30m-utterance-tagger/tree/5c0213592cf8d59fc0b665183ab7536ddde05d1f) と [同梱 LICENSE.md](https://huggingface.co/Pokojaka/modernbert-ja-30m-utterance-tagger/resolve/5c0213592cf8d59fc0b665183ab7536ddde05d1f/LICENSE.md) を参照してください。MIT License はアプリのコードに適用され、学習済みモデルには適用されません。リポジトリに含まれる第三者のコードとデータのライセンスは [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) を参照してください。

## 検証

```bash
python3 scripts/check_doc_references.py
python3 -B scripts/check_pins.py
bash scripts/verify_v1.sh
```

通常の検証では実 ASR モデルを使うテストを実行しない。モデルテストの環境変数、ファイル入力 CLI、Linux 評価の手順は [検証と計測](docs/testing.md)を参照。

## ドキュメント

- [一覧](docs/README.md): 現行仕様の入口。
- [製品ルール](docs/decisions.md): 表示、保存、処理、評価の規則。
- [構成](docs/architecture.md)・[保存形式](docs/storage.md): モジュールとデータ契約。
- [ライブ](docs/live.md)・[確定処理](docs/final.md): 認識と復旧。
- [音声入力](docs/capture.md)・[発話文判定](docs/decision-engine.md)・[書き出し](docs/export.md): 利用時の動作。
- [Linux 評価](docs/linux.md)・[検証と計測](docs/testing.md): 開発用の実行手順。
- [開発ルール](AGENTS.md): 変更時の文書更新と検証。

個人録音や実講義は Git に含めない。[ローカル評価データ](test-data/recordings/README.md)を参照。
