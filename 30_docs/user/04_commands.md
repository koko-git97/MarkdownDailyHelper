# MDH コマンド仕様書

## mddoctor / diagnose.ps1

`mddoctor [-Raw]` は環境・Config・保存先・DBの読み取り専用診断です。未導入時は `pwsh -NoProfile -File .\diagnose.ps1 [-Raw]` を使います。状態は正常・未設定・利用不可・異常、`$LASTEXITCODE` は全項目正常で0、要確認で1です。RawはCheck・State・Detailの配列です。作成・修復・Sync・Rebuild・pip導入を行いません。保存先は存在確認のみ、Configは共通設定のみを検証します。詳細は[導入ガイド](01_getting-started.md#読み取り専用の環境診断)を参照してください。

## 1. 対象

この文書は、`40_scripts/pwsh_scripts` が定義する利用者向け関数を記録する。`mdh.ps1` をドットソースして PowerShell セッションに読み込む。使用前の設定・テンプレート準備は[取扱説明書](01_getting-started.md)を参照。

## CLI表示と配色

状態ラベルは `[OK]`（成功）、`[WARN]`（警告）、`[ERROR]`（失敗）、`[SKIP]`（省略）、`[INFO]`（補足）です。変更なしと該当0件は正常な結果です。ラベルは画面表示用で、PowerShellのストリームや終了コードは各コマンドの契約に従います。

既定の配色は `dark` です。明るい背景で利用する場合は、PowerShellで次のように切り替えます。

```powershell
$env:MDH_CLI_THEME = 'light'
# 暗い背景用に戻す
$env:MDH_CLI_THEME = 'dark'
# 配色を無効にする
$env:NO_COLOR = '1'
# 無効化を解除する
Remove-Item Env:NO_COLOR
```

`NO_COLOR` はテーマ設定より優先します。非VT端末、外部プロセスへの標準出力リダイレクト、`$PSStyle.OutputRendering = 'PlainText'`、配色定義の読み込み失敗時も色なしで表示します。製品付属の `50_settings/CliPalette.json` は起動やConfigの設定項目を増やしません。Raw応答とMarkdownプレビューは従来の形式です。

## 2. コマンド一覧

MDHを読み込んだセッションではPowerShell標準のヘルプを利用できます。

```powershell
Get-Help daily -Detailed
Get-Help mdstart -Examples
Get-Help md-db -Full
```

通常の結果表示は情報ストリームに出力します。対応するコマンドでは `-Verbose` を付けると、保存先の確認やDB診断コードなどを追加表示します。

| コマンド | 実装状況 | 概要 |
|---|---|---|
| `daily` | 実装済み | 今日または指定日の日報を新規作成・更新して開く |
| `mdtoday` | 実装済み（互換入口） | 日報処理を呼ぶ。`-Open` の有無によらず日報を開く |
| `todo` | 実装済み | todoを更新し、完了タスクを最新日報へ記録して開く |
| `quicklinks` | 実装済み | todoのQuick Links管理領域だけを更新して開く |
| `mdopen` | 実装済み | 手入力のQuickLinksを一覧表示し、Alias指定で起動する |
| `mdcopy` | 実装済み | コピー済みのMarkdownを貼付用の書式付きデータへ変換する |
| `mdstart` | 実装済み | 当日日報・TODO・DB索引を準備し、設定した対象を開く |
| `mdrun` | 実装済み | Conceptの集約・登録、月次・週次レポート |
| `mdversion` | 実装済み | 読み込まれているMDHの製品バージョンを確認 |
| `mdlist` | 実装済み | 有効設定、Concept、Typeを読み取り専用で確認 |
| `mdhelp` | 実装済み | MDH公開コマンドの一覧と標準ヘルプを表示 |
| `md-db` | 実装済み | 検索用DBの状態確認・同期・再構築 |
| `mddoctor` | 実装済み | 環境・設定・保存先・DBの読み取り専用診断 |
| `mdsearch` | 実装済み | Dailyの索引とQuickNotesのMarkdownを読み取り専用で検索 |

ここで「実装済み」は現行の読み込みスクリプトに関数が定義されていることを示す。PowerShell セッション内に別ソースから同名コマンドが存在する可能性までは扱わない。

## 3. `daily`

### 概要

対象日の日報を作成または更新し、ファイルを開く。既存ファイルの場合、設定が有効ならナビゲーションと予定の管理領域を更新する。旧形式では安全に範囲を特定できる領域のみ更新する。

### 使用方法

```powershell
daily
daily '2026-10-31'
daily -DateText '2026-10-31'
daily -Date '2026-10-31'
daily -Prev
daily -DateText '2026-10-31' -Prev
```

### 引数・オプション

| 引数 | 型 | 位置 | 既定 | 意味 |
|---|---|---:|---|---|
| `DateText` | string | 0 | 実行日 `yyyy-MM-dd` | 対象日、または `-Prev` 使用時の基準日 |
| `Date` | alias | — | — | `DateText` の別名 |
| `Prev` | switch | 名前付き | false | 基準日より前に存在する最も新しい日報を対象にする |

日付は `yyyy-MM-dd` 形式で、実在する日付でなければならない。`-Prev` の検索対象は基準日を含まず、前の日報がなければ警告して終了する。

### 実行結果・副作用

- 日報がなければテンプレートから作成する。
- 日報があれば設定に応じて本文の一部を更新する。
- 本文に変更があった場合だけ保存する。
- 対象日報の保存後、実在する直近の前後日報のナビゲーションも更新する。`daily.update_links=false` なら既存日報のリンク更新を省略する。隣接日報の読み書きに失敗した場合は日付を報告して停止し、保存済みの日報は保持する。
- 新規日報のナビゲーションはMarkdownリンク一行で生成し、前後日報がなければ行を省略する。既存日報の正常な旧マーカーは、安全に特定できた範囲だけを移行する。
- 対象日・ファイルと、そのファイルの新規作成・更新・変更なしを表示し、VS Code が利用可能なら VS Code、そうでなければ OS の既定アプリで開く。
- `daily.outlook_enabled` を有効にすると、Classic Outlook の既定カレンダーから対象日に重なる予定を取得する。既存日報の予定更新は `daily.update_schedule` に従い、自動管理マーカーの内側だけを更新する。取得できない場合もDaily処理は続行する。

## 4. `mdtoday`

### 概要

旧入口との互換用として日報処理を呼ぶ。内部では `Start-MdhDaily` を呼び、対象日の処理後に日報を開く。

### 使用方法

```powershell
mdtoday
mdtoday '2026-10-31'
mdtoday -DateText '2026-10-31'
mdtoday -Date '2026-10-31'
mdtoday -DateText '2026-10-31' -Open
```

### 引数・オプション

| 引数 | 型 | 位置 | 既定 | 意味 |
|---|---|---:|---|---|
| `DateText` | string | 0 | 実行日 `yyyy-MM-dd` | 対象日 |
| `Date` | alias | — | — | `DateText` の別名 |
| `Open` | switch | 名前付き | false | 受け付けるが、現在の実装では値を参照しない。指定の有無で挙動は変わらない |

`daily` と異なり `-Prev` は宣言されていない。日付形式、作成・更新、保存、オープン時のエラーと副作用は `daily` と同じ。

## 5. `todo`

### 概要

Markdownのタスクリストを更新して開く。ルーティン元ファイルからタスク名だけを読み、todo内の全見出しで同名項目がなければH2の `## ルーティン` に未完了として追加する。全見出しの完了チェックを、今日以前の最新の日報の `# 🤖 自動入力` 配下にある一意な `## done` に記録してから整理する。既存の任意見出し・未完了タスク・手入力は保持する。

階層TODOは親とすべての子孫が完了したときに、子孫・補足ごと1件として転記します。記述例は[日常操作ガイド](03_daily-workflow.md)を参照してください。

### 使用方法

```powershell
todo
```

todoの初期ファイルは `todo.file`（既定 `{quicknotes}\00_TODO.md`）に作成する。ルーティンは `todo.routine_file`（既定 `50_settings\templates\TodoRoutine.md`）から読み込み、Routine側のチェック状態は無視して定義として扱う。最新日報がない、旧形式である、転記先が欠落・重複している、または旧履歴との照合が曖昧な場合、完了チェックはtodoに保持する。処理結果にはTODOのパス、追加したルーティンと日報に新しく転記した件数、または転記を保留した件数を表示する。日報への記録形式、保存競合、ルーティン同期の詳細はtodo・Quick Links仕様を参照。

## 6. `quicklinks`

### 概要

todoファイルのQuick Links管理領域を更新して開く。今日・前日の日報、存在するアーカイブ、`tasks` 設定に対応する実在インデックスへのリンクを生成する。実在するConcept一覧と当月・前月・当週・前週のレポートも掲載する。別ドライブの集約関連リンクは警告して省略する。手入力を含む管理マーカー外の本文は変更しない。

### 使用方法

```powershell
quicklinks
quicklinks -DateText '2026-10-31'
```

| 引数 | 型 | 既定 | 意味 |
|---|---|---|---|
| `DateText` | string | 実行日 `yyyy-MM-dd` | 今日のリンクとして扱う日付 |

日付は `daily` と同じ厳密な `yyyy-MM-dd` 形式で検証する。Quick Linksの見出しや管理マーカーが重複・不整合の場合は警告し、更新しない。

## 7. 内部関数について

`Start-MdhDaily`、`Get-MdhDailyPath`、`Update-MdhDailyFile` 等も PowerShell 関数として読み込まれるが、主に日報処理を構成する内部関数である。詳細は日報処理の技術資料を参照する。

## 8. 現在利用できないコマンド

README や設定テンプレートに関連記述があっても、以下のコマンドは現行スクリプトに定義されていない。

予定の外部取得とdotfiles保存・復元は将来用。

## `mdrun`

| コマンド | 動作 |
|---|---|
| `mdrun` | 全登録Conceptを集約し、全件成功時に `Concept/index.md` を更新 |
| `mdrun -Monthly [yyyy-MM]` | 月次レポートを `Monthly/yyyy-MM.md` に保存 |
| `mdrun -Weekly [yyyy-MM-dd]` | 指定日を含む週のレポートを月曜の日付で `Weekly/yyyy-MM-dd.md` に保存 |
| `mdrun -Monthly -Previous` / `mdrun -Weekly -Previous` | 前の暦月／暦週を保存 |
| `mdrun Python` または `mdrun -Concept Python` | 個別集約。未登録の場合は指定名で照合 |
| `mdrun -Category 学習` | 既存Category内のConceptを集約。空Categoryは0件で正常終了 |
| `mdrun -Register Python` | 新規Conceptを `未分類` に登録して集約 |
| `mdrun -Register Python -Category 学習` | 既存Categoryを指定して登録・集約 |
| `mdrun Python -Type Meeting` | 指定TypeのMarkdownを出力ストリームに返す |
| `mdrun Python -OutputPath './Python.md'` | 作業ディレクトリ基準の指定先にexport |
| `mdrun Python -Type Meeting -OutputPath './Python.md'` | 指定Typeに絞ってexport |
| `mdrun -Help` | 詳細ヘルプを表示 |

v3.0.0では `mdreverse` を廃止します。`mdreverse Python` は `mdrun Python` に、`mdreverse Python -Register` は `mdrun -Register Python` に変更してください。`-Type` と `-OutputPath` は個別集約に引き継げます。

複数Conceptの結果はCategory別に表示し、更新・変更なし・該当なしを区別します。`-Type` と `-OutputPath` は個別集約専用です。`-Help` は単独で指定してください。引数なしの全登録Concept集約だけがindexを更新します。`Concept`、`Register`、`Category` は登録済みの正式名称を補完します。

月次・週次は `-Period` で名前指定もできます。期間省略時は当月／当週です。未来期間も有効です。`-Period` と有効な `-Previous` は排他的です。月次・週次は終了コード0、2、3、4を使い、対象期間・3指標・保存状態・絶対パスを表示します。

登録時、登録済みConceptは所属を維持し、異なるCategoryの指定はエラーになります。Categoryの作成・削除とConceptの移動は設定ファイルで行います。名前の指定はNFKC＋casefoldで照合し、登録済みの名称を使って表示・出力します。通常の出力先は `10_Aggregate/Concept/Category/Concept.md` です。未登録のConceptは `未分類` に出力されます。

`-Register` は `-Type`・`-OutputPath` と併用不可。Topicが0件の場合は既存の集約・exportを保持する。終了コードは `0` が成功、`1` が一部失敗、`2` が引数・設定エラー、`3` がPython環境エラー、`4` が集約全体の失敗。[操作例](03_daily-workflow.md#concept別の日報を集約する)

### Windowsのjunctionを使った集約

Windowsでは、仮想・マップ済みドライブを通常のドライブ文字付きパスで指定できます。集約ルートやその祖先には、Volume GUIDのボリューム直下を指すものを含め、対応するjunctionを使えます。集約ルート内部のjunctionは拒否されます。`mdrun` のindexは解決後の集約ルート直下に書き出されます。

`mdrun <Concept> -OutputPath` では、明示したexportファイルの祖先にjunctionを使えます。Daily、QuickNotes、設定されたTODOファイル、設定ファイル、設定テンプレート、集約領域へのexportは別名パス経由でも拒否されます。`-Register` の設定保存ではjunctionを含むリパースポイントを拒否します。

保存には出力ドライブがファイルの作成と置換に対応している必要があります。失敗時は、実行直後の `$LASTEXITCODE` とPowerShellのエラーメッセージで対象パスと理由を確認してください。`mdrun` が一部失敗した場合、成功したConceptの出力は更新されることがあります。indexは保持されます。複数プロセスによる同時集約や複数PCからの同時編集は保証範囲外です。

生成Markdownのリンクは、解決後の出力先を基準に作られます。リンク先が異なるWindowsドライブにある場合は `file:` URIになり、開けるかどうかはMarkdownビューアに依存します。

## `mdstart`

起動時の日付を固定し、Daily → TODO（Quick Linksを含む）→ DB Status → RebuildまたはSync → ファイル表示 → サマリーの順で実行する。前日以前にチェックした未整理タスクも、当日日報の完了履歴に記録されることがある。

```powershell
mdstart
mdstart -Gui
mdstart -Gui -NoOpen -SkipDb
mdstart -NoOpen
mdstart -SkipDb
mdstart -Profile
mdstart -NoOpen -SkipDb -Verbose
```

| オプション | 動作 |
|---|---|
| `-NoOpen` | 自動ファイル表示をすべて省略 |
| `-SkipDb` | Status・Sync・Rebuildをすべて省略 |
| `-Verbose` | 実行する段階の詳細ログを表示 |
| `-Profile` | 各工程と全体の経過時間をサマリーの後にミリ秒で表示。他のオプションと併用可 |

`-Profile` は Daily、TODO、DB Status、DB Sync、DB Rebuild、VS Code、Other、Total を表示する。未実行の工程は `Skipped`、警告付きの工程は `Warning`、失敗した工程は `Failed` と表示する。VS Code は表示対象の解決から起動要求までを計測する。Other は全体から各工程を差し引いた時間。計測結果は画面に表示する。

Statusが正常でDBが未初期化なら一度だけRebuildする。初期化済みならSyncする。Dailyが失敗した場合はTODOとDBを省略し、TODOの更新・完了記録が失敗した場合はDBを省略する。Statusの失敗・不正応答・破損を検出した場合はDB更新を中止する。Syncの部分成功と表示失敗は警告として集計する。利用可能なファイルの表示とサマリーは、先行する段階で失敗しても続行する。

表示対象は `startup.open_files` の配列に設定する。既定は `{todo}`、`{previous_daily}`、`{today_daily}`。絶対パス、MDHルート基準の相対パス、`{quicknotes}\Projects\MDH.md` のように先頭にフォルダー参照を1個置いたパスを指定できる。不正な指定や存在しない対象は警告してスキップし、前回の日報がない場合は警告なしで省略する。設定の省略、空配列、`null` では表示要求を行わない。VS Code CLIに重複を除いた設定順で `--reuse-window` 付きの要求を送り、サマリーに表示要求件数を示す。[取扱説明書](03_daily-workflow.md#朝の作業を始める)

---

### GUIからの統合起動

`mdstart -Gui` は画面を表示してから、Homeの起動処理を一度実行します。日報とTODOを更新する場合があります。`-NoOpen` はファイル表示だけを、`-SkipDb` はDB処理だけを省略します。`-Profile` と `-ProfileDetail` の計測値は実行詳細で確認できます。`-Verbose` では画面を閉じるまで起動元を使用します。

既にGUIが起動している場合は案内を表示して終了します。起動や処理が失敗しても自動再実行しません。結果不明時は日報・TODOを確認してから再実行してください。表示のみなら `mdgui`、従来のCLI操作には `mdstart` を使用します。

## 9. DB・検索コマンド

| コマンド | 動作 |
|---|---|
| `md-db` / `md-db -Status` | 読取り専用。初期化有無、世代、状態別件数、最終試行日時、最終完全成功日時を返す。 |
| `md-db -Sync` | 既存世代を増分同期する。部分成功・保留でも結果と診断を返す。 |
| `md-db -Sync -ConfirmDeletions <string[]>` | Dailyルート基準の相対パスを個別確認する。例は下記。 |
| `md-db -Rebuild` | 初回構築、または検証済みの新世代へ切替。運用世代で未確定の欠落が1件でもあれば公開を中止する。 |
| `md-db -Rebuild -WhatIf` | 実行予定を表示して終了する。Pythonを起動せずストアも作らない。`-Confirm` も使用できる。 |
| `mdsearch "図書 CSV"` | 日本語部分一致。Unicode空白で語を分け、同一検索グループ内のANDを評価する。LIKEの `%`、`_`、`\` はリテラル。 |

`-Sync`、`-Rebuild`、`-Status` は排他的。削除確認は `-Sync` 専用で、絶対パス、親ディレクトリ参照、未観測のパスは拒否する。確認後も連続2回の正常走査、大量不在ガード、確定直前の再検査が必要。削除対象は派生DBの行のみ。

```powershell
md-db -Sync -ConfirmDeletions @('2026/2026-11/2026-11-20.md')
mdsearch '図書 CSV' -From '2026-11-01' -To '2026-11-30' -IncludeStale
mdsearch '図書 CSV' -FullPath
mdsearch '図書 CSV' -DebugInfo
$response = mdsearch '図書 CSV' -Raw
```

`-From`、`-To` は各境界を含む `yyyy-MM-dd`。期間指定時の日付不明 INVALID は別集計する。既定では CURRENT のみを検索する。`-IncludeStale` で追加される結果は最後の正常スナップショットの位置を返す。結果には Dailyルート基準のパス、見出し、抜粋、行・列番号（1始まり）、原文オフセット（BOMを除く Unicode コードポイント、0始まり・終端排他）が含まれる。0件でも完全性情報を返し、検索・状態確認は同期やDB作成を行わない。

PowerShellは `$LASTEXITCODE` に操作結果を設定する。Python CLIは `contract_version`（1）、`operation`、`exit_code`、`result`、`diagnostics` を含むUTF-8 JSONを標準出力に1件返す。

検索語に `-Type`、`-Concept`、`-From`、`-To` を組み合わせると、指定したすべての条件を満たす結果を返す。条件があれば検索語は省略でき、明示した空白の検索語も条件抽出に使える。空の検索語だけなら0件。Type・ConceptはDailyのTopicに適用する。Typeは `[Type]` 接頭辞に正規化した値で完全一致し、接頭辞なしと `[未分類]` を同じ分類として扱う。Conceptは登録名から解決し、Typeを除いたタイトルで集約と同じ所属規則を使う。登録済みConcept名はタブ補完できる。

例として `mdsearch -From '2026-12-01' -Type 開発 -Limit 10` は、条件に一致するTopicを最大10件表示する。通常表示は既定で全検索元合計20グループ、各グループ5一致行まで。Daily、QuickNotesの順序を維持する。`-Limit 0` でグループ数の上限を解除でき、各グループの5行上限は維持される。総一致、返却、省略と、各グループの省略行を表示する。`-List` は通常表示と同じ。`-DebugInfo` は構造化応答を情報ストリームに表示する。

通常表示は引用符のない絶対パスを使う。`-FullPath` も同じ表示になる。明示的な `-FullPath:$false` は、相対化できる場合に実行開始時のファイルシステム位置を基準に表示する。Rawのパスは従来どおり検索元ルート基準。原文ハッシュを確認できたDailyは `path.md:行番号` を表示する。STALEや原文を確認できない場合は索引位置を区別する。QuickNotesは検索取得時の行番号を表示する。

```powershell
mdsearch "SQLite index" -Scope Daily
mdsearch "SQLite index" -Scope QuickNotes
mdsearch "SQLite index" -Scope All -From '2026-11-01'
$response = mdsearch "SQLite index" -Scope All -Raw
```

`-Scope` の既定は `Daily`。Dailyは索引上の同一検索グループ、QuickNotesは同一ファイルを単位として、空白区切りの語をANDで検索する。ASCII英字のみ大文字・小文字を同一視する。`QuickNotes` は仮想ドライブを含む `paths.quicknotes` 以下のMarkdownを読み取り専用で検索し、Daily DBの初期化や同期は不要。Cloud Filesで管理される項目も読み取り対象とする。編集内容は次回の検索に反映する。配下のjunction、シンボリックリンク、未対応のリパースポイントは追跡せず、除外を診断に記録する。

QuickNotes内のハードリンクは、リンク数にかかわらず通常のMarkdownとして検索する。ルート外のファイル名と同じファイル実体を共有する場合も、その内容が検索対象になる。検索ルートはファイルの探索範囲を定めるもので、アクセス権限を分離するセキュリティ境界ではない。集約出力では引き続きハードリンクを拒否する。

`-From`、`-To`、`-IncludeStale` はDailyの条件で、`QuickNotes` 単独では指定できない。`All` はDaily、QuickNotesの順に表示し、期間指定はDailyに適用する。Type・Concept指定時と、検索語なしで日付だけを指定した場合は、AllのQuickNotesを除外して理由を表示する。QuickNotes単独でこれらの条件を指定すると入力エラーになる。

Dailyの `-Raw` は従来の構造化応答を返す。QuickNotesとAllの `-Raw` は `search_contract_version: 1` の応答を1件返し、実行した検索元の状態と結果を `sources` に含める。Allの `sources.daily.response` は従来のDaily応答そのもの。状態は `success`、`partial`、`error` で、`$LASTEXITCODE` は順に0、1、4。検索要求が不正な場合は実行前に終了コード2を返す。個別ファイルを読めずに続行した場合はQuickNotes結果の `incomplete` と `diagnostics` を確認する。エラー時は構造化応答を成功ストリームに送ってからエラーストリームに通知する。`-ErrorAction Stop` で中断しても応答を保持したい場合は、パイプラインで受け取った応答を処理する。

Rawは既定で全グループ・全一致行を返す。明示 `-Limit` はグループ数だけを制限し、各 `matches` とQuickNotesの `lines` は全件返す。`search_window` に検索全体と検索元別の `total_groups`、`returned_groups`、`omitted_groups`、`total_matching_lines` を追加する。QuickNotesの `files_matched`、`matching_lines` は返却配列に対応し、`files_scanned` は検索全体の件数を維持する。意図的な検索元除外は `excluded_sources` に記録し、その検索元は `sources` に含めない。除外だけでは失敗・部分失敗にならない。条件抽出の `matches` は空配列で、`start_line` は確認できた索引上の開始行または `null`。Rawの `path` は従来の検索元ルート基準。

`-Related` は非空の検索語とともにDailyまたはAllで指定する。登録Conceptを手掛かりに、直接一致しなかった日報Topicを理由付きで表示する。Type・Concept・日付・状態の条件は関連候補にも適用する。Allでは従来どおりQuickNotesの直接検索も行う。

```powershell
mdsearch 'SQLite' -Related -Type 開発
$response = mdsearch 'SQLite' -Scope All -Related -Limit 5 -Raw
$response.sources.daily.response.result.related
```

通常は関連候補を最大10件表示する。`-Limit` は直接一致の件数を指定し、Rawは全関連候補と採用理由を返す。Daily単独のRawでは `result.related` に格納する。`active_concepts` が空の場合は、検索語に一致した登録Conceptがない。開始行を特定できない場合は `start_line` に `null` を返す。

索引と原文のSHA-256が一致する場合は一致行を表示し、対応する端末では一致語を色で強調する。SHA不一致・原文不在・読取り不能・STALEの場合は索引の抜粋を使い、行番号を `索引 L24` のように表示する。`-Raw` の位置は常に `snapshot_hash` が識別する索引元の位置。0件の場合は日本語の案内を表示し、不完全の可能性がある場合は除外件数と最終完全成功日時を表示する。

`hits` は検索グループ単位。`matches` は検索語・スパン・一致行ごとの先頭位置で、同じ行での全出現位置や出現回数は返さない。通常表示の総件数は検索グループ内の一致行数を合計した値。

| コード | 意味 |
|---|---|
| 0 | 成功。検索0件、不完全性を伴う検索、未初期化の状態確認を含む。 |
| 1 | 同期の部分成功・保留。結果と診断を保持し、警告を出す。 |
| 2 | 引数・設定エラー |
| 3 | Python環境・依存関係エラー |
| 4 | DB状態異常・日報ルート不一致・未初期化の検索または同期・同期全体の中止 |
| 5 | writer lockの競合 |
| 6 | 再構築の検証・公開失敗 |

`md-db -Status` は索引の日報ルートを `daily_root`、現在の設定を `configured_daily_root`、照合結果を `daily_root_matches` で返す。不一致時はStatusと検索が警告し、終了コード4を返す。検索結果の表示は省略する。

導入は[取扱説明書](01_getting-started.md)、異常時は運用・検証を参照。

### 画像・URLの絞り込み

`mdsearch "MDH" -Kind Image`、`-Kind Url`、`-Kind Image,Url` は、検索語に一致した同一グループ内の画像／HTTP(S)リンクを抽出します。別Sectionのリンクも対象とし、別Topicは混在させません。`mdsearch -Kind Image` のように検索語を省略できます。Kind未指定は従来どおりです。既存の期間・Type・Concept・Scope・IncludeStale条件とQuickNotes固有の制限は維持します。`-Related` との併用は入力エラーです。

Markdownの画像・HTTP(S)リンク、自動リンク、裸のHTTP(S) URL、表・引用・リスト内、リンク付き画像を扱います。裸URL末尾の文末句読点と余分な閉じ括弧を除き、内部の記号は保持します。参照形式・HTML・コードブロック・インラインコードは対象外です。構文境界が不確かな非連続断片は省略し、不完全性を通知します。Kind指定時のRawだけに `hits[].links`（`resource_kind`、`target`、原文位置、Section情報）を追加し、既存 `kind` の意味は変えません。上限は抽出後のグループへ適用し、Topic数・画像数・URL数と返却／省略を区別します。

GUI Searchの検索欄直下に「絞り込み □画像 □URL」を表示します。未選択は通常検索、両方はOR検索です。チェック変更だけでは実行せず、検索ボタン／Enterで実行します。条件クリアで両方解除します。Kind選択中は関連候補を解除・無効化します。詳細条件は初期展開し、セッション内の開閉状態を保持します。初期展開では候補取得Workerを起動しません。

画像／URLボタンは明示操作でだけ開きます。起動前に原文ハッシュと同じ位置のリンクを再照合し、不一致は起動せず再検索を案内します。HTTP(S)とWeb画像は既定ブラウザ、ローカル画像は既定ビューアーを使います。ローカル画像は原文の親基準で所属Daily／QuickNotesルート内に限定し、配下のリンクを拒否します。対応拡張子はPNG・JPEG・WebP・GIF・BMP・TIFFです。消失・起動失敗でも検索結果を保持します。既存の原文起動は変更しません。検索／描画中の外部取得・サムネイル表示は行いません。

CLIでRaw結果のリンクを明示的に開く場合は、`Open-MdhSearchLink -Source daily -Path $hit.path -Hash $hit.snapshot_hash -Link $hit.links[0]` を使用できます。QuickNotesでは `-Source quicknotes` を指定します。

## 管理コマンド

- `mdversion` は読み込み元の製品ルートにある `VERSION` を表示します。`-Raw` は `product` と `version` を持つPowerShellオブジェクト1件を返します。
- `mdlist [config|concept|type]` の既定は `config` です。`config` はセッションで解決済みのパス、日報・TODO・QuickLinks・DB・Python設定、Startupの指定順を表示します。Startupの動的プレースホルダーは設定値のまま表示します。Conceptは実行時に設定ファイルから読み直します。
- `mdlist concept` は登録名、Category、キーワード、登録件数を表示します。`-Count` はconcept専用で、集約と同じ照合規則でDaily Markdownを一度走査します。集計失敗時は定義を保持し、`topic_count` を `null` とします。
- `mdlist type` はDaily Markdownの集約対象Topicを既存のType正規化規則でまとめます。代表名には集約順で最初の表記を用います。未分類は `name`・`key` ともに `null` です。合計件数はSQLiteの全Topic件数と異なる場合があります。
- `mdlist -Raw` は `contract_version`、`target`、`status`、`result`、`diagnostics` を持つPowerShellオブジェクト1件を返します。取得結果は `success`、`partial`、`error` のいずれかです。不正な引数は引数エラーになります。
- `mdhelp` は全公開コマンドと概要を表示します。`mdhelp mdsearch -Examples` のように個別ヘルプを参照できます。`-Detailed`・`-Examples`・`-Full` はコマンド名とともに1つだけ指定します。

## `mdopen`

`mdopen` は手入力のQuickLinksをカテゴリー別に表示します。`mdopen docs` はAliasが一致するリンクを1件開きます。`quicklinks` はTODO内のQuick Links管理領域を自動更新します。

```markdown
# QuickLinks

## 資料

- **操作ガイド** [docs]
    - `.\操作ガイド.pdf`
    - 参照資料

- サンプルサイト [site]
    - `https://example.com`

- 共有資料
    - `.\共有資料`
```

H2見出しを省略すると「未分類」に表示されます。親箇条書きの末尾に任意の `[alias]`、子箇条書きに起動先を単独のインラインコードで1つ書きます。その他の子箇条書きは補足に使えます。AliasはASCII英数字、ハイフン、アンダースコアを使用できます。大文字・小文字を区別せず、文書全体で一意にします。`mdopen do<Tab>` で有効なAliasを前方一致で補完できます。ハイフンから始まるAliasは `mdopen '-docs'` のように引用します。

既定の配置は `{quicknotes}\quicklinks.md` です。`quicklinks.file` で変更できます。初回実行時には、既存の親ディレクトリ内にコメント付きの空テンプレートを作成し、その場所を表示します。登録済みのファイルは一覧・補完・起動で読み取ります。相対的な起動先はQuickLinksファイルの親ディレクトリから解決します。

ファイル、フォルダ、HTTP(S) URL、ショートカット、実行可能ファイルはWindowsの関連付けや既定アプリで開きます。起動先には信頼できる対象を登録してください。実行時に追加のコマンドライン引数は渡しません。


## `mdcopy`

1. エディターでMarkdownを選択し、通常の Ctrl+C でコピーします。未保存の文章でも使用できます。
2. MDHを読み込んだPowerShell 7で `mdcopy` を実行します。
3. 貼り付け先で Ctrl+V を押します。書式を受け付けるアプリでは表・太字・TODOなどがHTMLで貼り付けられ、テキスト用にはMarkdown原文が利用できます。書式の保持範囲は貼り付け先によって異なります。

引数は不要です。WindowsとPython 3.10以上、既存の製品用 `requirements.txt` の依存が必要です。`.venv/Scripts/python.exe`、PATH上の `python.exe` の順に確認します。DBは不要です。MDHをプロファイルに登録済みであれば、任意のショートカットから `pwsh -Command 'mdcopy; exit $LASTEXITCODE'` で呼び出せます。

終了コード（PowerShellの `$LASTEXITCODE`）は 0 が二形式の格納成功、1 が原文のみ格納、2 が入力なし・不正、3 が環境・依存不足、4 が競合・読書き失敗です。競合時はコピーし直してから実行してください。書込失敗時は元のClipboard内容を完全には復元できない場合があります。

WindowsのClipboard履歴・クラウド同期と、貼り付け先アプリによる通信はMDHの制御外です。

## `mdgui`

Full・Compact共通のヘッダーにある **Markdown Copy (mdcopy)** からも実行できます。コピー済みのMarkdownを変換し、成功時はそのまま貼り付けられます。

WindowsのPowerShell 7.1以上とWPFを使います。MDHを読み込んだPowerShellで `mdgui` を実行すると、独立したデスクトップ画面が開きます。通常／コンパクト表示と最前面を手動で切り替えられます。FullのサイドバーでHome、Search、Knowledge、MDH Filesを切り替えます。Compactでは基本操作の下にQuickLinksが並びます。Full・CompactともにCategory見出しをクリックすると個別に開閉できます。最初は全Categoryが閉じています。開閉状態はGUI終了まで保持します。「Search →」「Knowledge →」「すべてのMDH Files →」からFullの各画面を開けます。

Compactに切り替えると、現在のウィンドウ中心から近い側の作業領域端に寄ります。高さは表示内容に応じて作業領域の上限まで変わります。Fullに戻すと元の位置・サイズと通常表示／最大化の状態を復元します。作業領域に収まらない場合は位置やサイズを調整します。

- Homeでは、mdstart、日付指定を含むDaily更新、TODO更新を実行できます。mdstartの「DB同期を省略」「ファイルを開かない」はその実行に限り有効です。
- MDH Filesでは、既存の日報を日付・月別一覧から選び、TODOとQuickNotesの直下のMarkdownも開けます。カレンダーの緑の点は、日報がある日を示します。日報一覧では、行をダブルクリックするか、行を選んで Enter キーを押すと日報が開きます。開く操作はファイルを更新しません。
- QuickLinksでは、有効な登録をカテゴリー別に開けます。登録ファイルがなければCLIで mdopen を実行して作成します。「一覧再読み込み」は読み取り専用で、「TODO内のリンクを更新」はTODOに書き込みます。
- 実行中は別の操作を開始できません。結果不明や部分失敗の場合は「実行詳細」と対象Markdownを確認してから再実行してください。CLIは同じPowerShellのコマンドを引き続き使えます。
- 画面を切り替えても、取得済みの月別日報・QuickNotes・QuickLinksはGUIを閉じるまで再利用します。外部で追加・変更したファイルやリンクを反映するには、該当画面の「一覧再読み込み」を押してください。
- 一覧取得に失敗した場合は古いファイル一覧やカレンダーの存在表示を現在の情報として扱わず、関連するファイル起動を保留します。mdstart、日報・TODO更新、一覧の再取得は引き続き利用できます。再取得に成功すると一覧の操作が復帰します。

Knowledgeの「＋ Category」「＋ Concept」で登録し、各行の「編集」で名前、所属、Keywordsを変更します。Keywordsは1行に1件です。空行や重複を含む入力は文字列配列として扱い、照合時は従来どおり空白だけの語を除外し、正規化した語をまとめます。キャンセルすると書き込みません。外部編集と競合した場合は再読み込みしてから編集してください。

削除には確認が必要です。Categoryを削除できるのは空の場合だけです。必須の「未分類」は改名・削除できません。設定を保存しても既存の原文や集約ファイルは移動・削除されません。必要に応じて再集約してください。

「Knowledge」ではCategoryを展開し、Concept名を絞り込めます。各行の「↻」でそのCategory全体または個別Conceptを集約します。「全件集約」は絞り込みに関係なく全Conceptを対象とします。Monthly・Weeklyは選択日を含む月・週を「生成」で集約します。条件の詳細指定には `mdrun` を使用してください。警告は同じ出典・行・内容の重複を除いて件数と種類を表示し、詳細から確認できます。

「↗」またはConcept名のダブルクリックで生成済みファイルを開きます。生成後に自動では開きません。該当なしの場合も以前のファイルが残ることがあります。外部で設定を変更したら「再読み込み」を押してください。

Compactの「Search →」はFullの検索画面を開きます。検索対象とキーワードを指定し、必要に応じて日付、Type、Concept、STALE、関連候補を詳細条件で指定します。詳細条件は検索期間、分類条件、検索オプションに分かれています。TypeとConceptは候補から選ぶか、手入力できます。Conceptの候補は初めは全Categoryが閉じています。選択済みのConceptがある場合は、候補を開くと所属Categoryが展開されます。選択するとConcept名だけが条件になります。空欄にするとConceptを指定せずに検索できます。Type・Conceptの候補は設定変更やDBの切り替え・更新を検出すると次に候補を開く際に再取得します。検索画面内で F5 を押すと、入力を保ったまま候補を再取得できます。候補を取得できない場合も、入力欄は使用できます。条件クリアや画面移動では検索しません。結果の適用条件には、検索を実行した時点の値が表示されます。

Dailyの一致行は索引時点の本文を表示し、本文が得られない場合は「一致語句のみ」と表示します。STALEの表示は現在の原文と異なる場合があります。見出し・一致行のダブルクリックや原文ボタンでVS Codeを開けます。読み取れた原文のハッシュが検索結果と異なる場合は、警告を表示して行番号なしで開きます。

Daily・QuickNotesの保存先が検索時と異なる場合や、原文の実パスと内容を確認できない場合は起動しません。保存先が変わったときは再検索してください。保存先自体やその配下のリンクは使用できません。上位フォルダーのリンクは、ドライブ文字またはVolume GUIDを指す単一のジャンクションで、実パスと保存先の識別情報を確認できる場合に限り許可します。FileIdInfo非対応時は、ボリュームGUID形式の実パスと旧APIのファイルID・作成時刻を取得し、IDから同じフォルダーを開き直せる必要があります。オンラインストレージの仮想ドライブは未検証です。未知のリンクや解決できない経路は拒否します。

`mdgui -Verbose`、`mdgui -Profile`、`mdgui -Verbose -Profile` では画面を閉じるまで起動元を使用し、診断をPowerShellに表示します。必要な場合は `Start-Transcript` で手動保存できます。通常起動は同じWindowsユーザーセッション内で1画面までです。

処理中は操作が完了してから画面を閉じてください。詳細は展開して手動でコピーできます。部分失敗や結果不明の場合は、再実行前に日報と前後の日報を確認してください。画面を閉じた後も `daily` や `mdlist config` をPowerShellで使えます。

終了コード（PowerShellの `$LASTEXITCODE`）は 0 が二形式の格納成功、1 が原文のみ格納、2 が入力なし・不正、3 が環境・依存不足、4 が競合・読書き失敗です。競合時はコピーし直してから実行してください。書込失敗時は元のClipboard内容を完全には復元できない場合があります。

WindowsのClipboard履歴・クラウド同期と、貼り付け先アプリによる通信はMDHの制御外です。
