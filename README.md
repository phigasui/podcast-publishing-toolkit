# podcast-publishing-toolkit

Google Meet の録画を Podcast として配信するためのパイプラインを構成する Ruby スクリプト集です。録画動画の MP3 変換、Podcast 公開向けのマスタリング、Antigravity CLI (`agy`) によるエピソードメタデータ生成、Cloudflare R2 にホスティングした RSS フィード経由での Spotify for Creators 等への配信までを一通りカバーします。

## 構成図

```mermaid
flowchart TD
    drive[("Google Drive<br/>Meet 録画 (mp4)")]
    drive -->|ダウンロード| videos[/"./videos"/]

    videos --> convert["convert_meet_recordings.rb<br/>(ffmpeg)"]
    convert --> mp3s[/"./mp3s (MP3)"/]

    mp3s --> master["master_for_podcast.rb<br/>(ffmpeg: silencedetect+concat / acompressor / loudnorm)"]
    master --> mastered[/"./mastered (マスタリング済み MP3)"/]

    mastered --> generate["generate_episode_metadata.rb<br/>(agy CLI)"]
    generate --> meta[/"&lt;name&gt;.meta.json<br/>タイトル・説明・カット依頼"/]

    mastered --> publish["publish_to_spotify.rb<br/>(aws / curl / ffprobe)"]
    meta -.->|タイトル・説明を参照| publish
    publish -->|MP3 アップロード| r2[("Cloudflare R2")]
    publish -->|feed.xml ステージ| feedrepo[("フィード管理リポジトリ<br/>(GitHub PR & Actions)")]
    feedrepo -->|マージで自動配信| r2
    r2 -->|RSS フィード| spotify(["Spotify for Creators 等<br/>Podcast プラットフォーム"])
```

## スクリプト

### `convert_meet_recordings.rb`

ディレクトリ内の動画ファイルを `ffmpeg` で MP3 に一括変換します。

- ファイル名に `Chat` を含むもの（Meet のチャットログ）はスキップします。
- 変換先に既に同名の MP3 が存在する場合はスキップします。

```sh
ruby convert_meet_recordings.rb <SOURCE_DIR> <DEST_DIR>
```

`ffmpeg` が `PATH` に通っている必要があります。

### `master_for_podcast.rb`

Audacity で行っていた Podcast 公開向けのマスタリング処理を `ffmpeg` のフィルタで再現し、ディレクトリ内の音声ファイルを一括処理します。

適用する処理は次の 3 つで、Audacity の現設定値に合わせています。

- Truncate Silence: しきい値 `-35dB`、1.5 秒以上の無音を `1.0` 秒に短縮 (`silencedetect` + `atrim`/`afade`/`concat`)
  - `silenceremove` は境界にフェードを入れずクリックノイズが出やすいため不採用。`silencedetect` で無音区間を検出し、`atrim` + `afade` + `concat` で切り貼りすることで、Audacity 同様にカット境界へ短いフェード（5ms）を入れています。
  - Audacity と実装差があり、同じ `-25dB` だと子音や息継ぎが誤判定されやすかったため、ffmpeg 側では少し低い `-35dB` にしています。
- Compressor: threshold `-10dB`, ratio `10`, knee `5dB`, attack `30ms`, release `150ms`, makeup `0dB` (`acompressor`)
  - Audacity の Lookahead `1ms` は `acompressor` に対応するパラメータがないため省略しています。
- Loudness Normalization: `-23 LUFS` (EBU R128) を **2-pass** で精密適用 (`loudnorm`)

入力ファイルは `.mp3` `.wav` `.m4a` `.flac` `.aac` を対象とし、出力は 192kbps の MP3 として出力先ディレクトリに同名で保存します。出力先に同名ファイルが既に存在する場合はスキップします。

```sh
ruby master_for_podcast.rb <SOURCE_DIR> <DEST_DIR>
```

`ffmpeg` が `PATH` に通っている必要があります。

### `generate_episode_metadata.rb`

ディレクトリ内の MP3 ごとに、[Antigravity CLI](https://antigravity.google/) (`agy -p`) に音声を直接聞かせて、Podcast 公開用のエピソードタイトル・エピソード説明と、録音内の「ここはカットしてほしい」などの削除依頼発言（おおよそのタイムスタンプ付き）を生成します。結果は MP3 の隣に `<MP3 のベース名>.meta.json` として保存し、標準出力にも表示します。

```sh
ruby generate_episode_metadata.rb [--force] [--model MODEL] <MP3_DIRECTORY>
```

- 読める `.meta.json` が既にある MP3 はスキップします（壊れている・タイトルや説明が空のものは作り直します）。`--force` で全件作り直します。
- 拡張子は大文字小文字を区別しません（`EP01.MP3` も対象）。
- 1 件でも失敗すると終了コード 1 で終わります。
- マスタリング済みの MP3（45 分で約 64MB）をそのまま渡すと agy が空応答になるため、一時ディレクトリに `ffmpeg` でモノラル 16kHz・32kbps のコピー（72 分で約 17MB）を作って聞かせます。元の MP3 は変更しません。
- モデルの既定は `gemini-3.8-flash-low`。`agy models` で一覧を確認できます。
- 出力は `--json-schema` で構造化しているため、NotebookLM のような思考要約の混入や引用記号の除去は不要です。
- 音声に無い内容が説明に書き足されることがあります。公開前に `publish_to_spotify.rb --no-publish` でステージし、確認してから公開してください。

`agy` と `ffmpeg` が `PATH` に通っており、`agy` はログイン済みである必要があります。

### `create_notebooklm_notebooks.rb`（旧方式）

`generate_episode_metadata.rb` 導入前の NotebookLM 版です。`.meta.json` が無い MP3 については、`publish_to_spotify.rb` が引き続き NotebookLM のノートを読みます。`.meta.json` があるのに読めない場合は NotebookLM には戻らず、その MP3 は失敗として飛ばします。

ディレクトリ内の MP3 ごとに NotebookLM のノートブックを作成し、その MP3 をソースとして登録します。[`nlm`](https://github.com/tmc/nlm) CLI を利用します。

- ノートブックのタイトルは MP3 のベース名です。
- いずれかのノートブックに同じファイル名のオーディオソースが既に存在する MP3 はスキップします。
- 過去の失敗で残った空のノートブックがある場合は再利用し、ソースの追加のみリトライします。
- ソース追加に成功すると、Podcast 公開用のエピソードタイトルとエピソード説明を NotebookLM に生成させ、ノートブック内に「Podcast 公開用メタデータ」というノートとして保存します（標準出力にも表示します）。
- 続けて、録音内に「ここはカットしてほしい」など特定箇所の削除を依頼している発言がないかを NotebookLM にチェックさせ、結果を「カット希望箇所チェック」というノートとして保存します（標準出力にも表示します）。該当が無ければその旨が記録されます。

```sh
ruby create_notebooklm_notebooks.rb <MP3_DIRECTORY>
```

`nlm` が `PATH` に通っており、`nlm login` で認証済みである必要があります。

#### Backfill モード

`--backfill` を付けると、ノートブックの新規作成やソース追加は行わず、既に取り込み済みの MP3 を対象に「Podcast 公開用メタデータ」ノートと「カット希望箇所チェック」ノートのうち未作成のものだけを生成・保存します。古いノートブックへの後追い生成に利用します。

```sh
ruby create_notebooklm_notebooks.rb --backfill <MP3_DIRECTORY>
```

- MP3 ディレクトリは対象フィルタとして使用され、ソースが見つからない MP3 はスキップされます。
- 既にノートが存在するノートブックはスキップします（重複生成しません）。

### `publish_to_spotify.rb`

マスタリング済み MP3 とエピソードメタデータ（`<name>.meta.json`。無ければ NotebookLM の「Podcast 公開用メタデータ」ノート）をもとに、Cloudflare R2 にホスティングした RSS フィード（`feed.xml`）へエピソードを追加します。Spotify for Creators をはじめ RSS をインポートする Podcast プラットフォームに配信できます。

#### 前提

- `aws` CLI、`curl`、`ffprobe` が `PATH` に通っていること（`.meta.json` が無い MP3 を NotebookLM から読む場合のみ `nlm` も必要。`nlm login` で認証済み）
- `podcast.yml.example` を `podcast.yml` にコピーし、R2 アカウント情報・公開 URL・既存 RSS URL を記入
- `.env.example` を `.env` にコピーし、R2 のアクセスキー（`R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY`）を設定
- どちらのファイルも `.gitignore` 済み

#### 初回ブートストラップ（既存 RSS の取り込み）

```sh
ruby publish_to_spotify.rb --bootstrap
```

`podcast.yml` の `existing_rss_url` から RSS を取得し、そのまま `feed.xml` として R2 にアップロードします。完了時に表示される URL を Spotify for Creators の RSS フィード差し替え機能に登録してください（一度切りの手動作業）。過去エピソードの enclosure URL は旧ホスティングのまま残るため、再アップロードは不要です。

#### エピソード追加（通常運用）

```sh
ruby publish_to_spotify.rb ./mastered
```

挙動:

- R2 から最新の `feed.xml` をダウンロードし、既存 GUID（MP3 ファイル名）を読み取り
- ディレクトリ内の各 MP3 について、既に feed に含まれているものはスキップ
- NotebookLM の「Podcast 公開用メタデータ」ノートからタイトルと説明をパース（NotebookLM の引用記号 `[1]`, `[1-3]` 等は自動的に除去）
- MP3 を R2 にアップロード
- `feed.xml` に `<item>` を追加（最新エピソードが先頭になるよう既存 `<item>` の前に挿入）
- 全件処理後に `feed.xml` を R2 に再アップロード

予約公開（pubDate を未来日時にすると Spotify はその時刻まで配信を保留）の日時は、既定では各話の収録日から決めます。

- 収録日は音声ファイル名の `YYYY MM DD HH:MM JST`（例: `カタルシス - 2025 06 07 21:30 JST～Recording.mp3`）から取ります
- ルール: 収録日 + 7 日の、その日より後の最初の火曜日の 07:00 +0900（例: 2025-06-07(土) → 06-17、2025-04-20(日) → 04-29。+7 日がちょうど火曜なら翌週の火曜）
- 日数・曜日・時刻は `podcast.yml` の `schedule.publish_rule`（`offset_days` / `weekday` / `time`）か、`--offset-days` / `--weekday` / `--publish-time` で変えられます
- 既存 feed の最新 pubDate 以前になる場合は警告を出すだけで、日付は変えません
- ファイル名から収録日を取れない MP3 は、`podcast.yml` の `schedule.start_date` + `interval_days` × 連番にフォールバックします（警告つき）。`start_date` も無ければその MP3 は skip（failed）です。連番は追加した全エピソードで数えます（収録日ありの回も含む）

```sh
ruby publish_to_spotify.rb ./mastered --offset-days 7 --weekday tue --publish-time 07:00
```

従来方式（最初の日時 + 一定間隔）にしたいときは `--start-date` を明示します。収録日ルールより優先され、最初のエピソードが `--start-date`、以降は `--interval-days` 日ずつずれます。既存 feed の最新 pubDate 以前なら繰り上げます。

```sh
ruby publish_to_spotify.rb ./mastered \
  --start-date 2026-05-15T07:00:00+09:00 \
  --interval-days 7
```

`--dry-run` を付けるとアップロードや `feed.xml` 更新を行わず、追加予定のタイトル・公開日時・MP3 URL のみ表示します。

#### 公開前レビュー（外部フィード管理リポジトリ連携フロー）

共同制作メンバーとタイトル・説明文を GitHub PR でレビュー・Approve してから公開したい場合、`feed.xml` の管理・配信を担う外部のフィード管理リポジトリと連携できます。

1. `podcast.yml` に外部フィード管理リポジトリ内の `feed.xml` パスを設定（例: `feed_path: "../<your-feed-repo>/feed.xml"`）
2. `--no-publish` でステージ（MP3 を R2 にアップロードし、指定した `feed.xml` に `<item>` を追加）
   ```sh
   ruby publish_to_spotify.rb ./mastered --no-publish
   ```
3. フィード管理リポジトリ側でトピックブランチを作成して PR を作成
   ```sh
   cd ../<your-feed-repo>
   git switch -c episode/epXX
   git commit -am "feat: add episode XX"
   git push -u origin episode/epXX
   gh pr create --fill
   ```
4. GitHub PR 上で差分（タイトル・説明文など）をレビュー・Approve して `main` へマージすると、フィード管理リポジトリ側の GitHub Actions 等により Cloudflare R2 へ自動配信する運用が可能です。

※ 従来通り本リポジトリ単体で完結させたい場合は、`feed.xml` を直接編集したあと `ruby publish_to_spotify.rb --publish-feed` を実行して R2 に直接アップロードすることも可能です。

注意点:

- `--no-publish` のステージ時点で MP3 は R2 にアップロードされます（公開 URL は `feed.xml` が公開されるまで参照されないため実害はありませんが、エピソードを取りやめた場合は R2 上に未参照の MP3 が残ります）。
- 公開・ステージのたびに R2 の `feed.xml` を `aws s3 cp` で直接取得し（CDN キャッシュを経由しない）、手元の `feed.xml` と突き合わせます。
  - 手元が R2 のエピソードをすべて含むなら手元を使います（ステージ済みの回や手直しは消えません）
  - 手元が R2 より遅れているだけなら R2 の内容で置き換えます
  - 双方に相手に無い回があるときは上書きせずエラーで止まります。差分を手で揃えてから再実行してください

## 典型的なワークフロー

1. Google Drive から Meet の録画（mp4）をダウンロード
2. `ruby convert_meet_recordings.rb ./videos ./mp3s`
3. `ruby master_for_podcast.rb ./mp3s ./mastered`
4. `ruby generate_episode_metadata.rb ./mastered`（カット依頼があれば編集し直す）
5. （初回のみ）`ruby publish_to_spotify.rb --bootstrap` → Spotify for Creators で RSS URL を差し替え
6. `ruby publish_to_spotify.rb ./mastered --start-date <YYYY-MM-DDTHH:MM:SS+09:00> --no-publish`（ステージ）
7. 外部のフィード管理リポジトリ側でブランチ作成・PR 作成（本リポジトリ単体で完結させる場合はローカルの `feed.xml` を確認・修正して `ruby publish_to_spotify.rb --publish-feed`）
8. メンバーによる PR レビュー・Approve
9. `main` ブランチへマージ（フィード管理リポジトリ側の GitHub Actions 等により R2 へ自動配信）
