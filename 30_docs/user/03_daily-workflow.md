# 日報・TODO・検索の使い方

## 日報の作成・更新

### 朝の作業を始める

```powershell
mdstart
```

当日日報を作成・更新し、TODOとQuick Linksを更新してから検索用DBを準備します。DBが正常に未初期化と判定された初回は全件構築し、以降は差分同期します。完了タスクは、前日以前の未整理分も当日日報に記録される場合があります。

最後に `config.json` の `startup.open_files` を設定順に開きます。配布テンプレートには次の順序で設定されています。

1. `{todo}` — `todo.file` で指定したTODOファイル
2. `{previous_daily}` — 当日より前の最新日報。該当する日報がなければ省略
3. `{today_daily}` — 当日日報

絶対パスとMDHルート基準の相対パスを指定できます。`{MDH_root}`、`{quicknotes}`、`{daily}`、`{aggregate}` はフォルダー参照です。パスの先頭に1個だけ指定し、単独ならフォルダーを、`{quicknotes}\Projects\MDH.md` のように相対パスを続けると指定したファイルやサブフォルダーを開きます。QuickNotesの保存先は `paths.quicknotes` で指定し、その中の構成は自由です。上の3つのファイル参照は単独で使います。

フォルダーを開くと、再利用されるウィンドウの作業フォルダーが切り替わる場合があります。不正な参照や存在しない対象は警告してスキップします。ワイルドカードは展開されません。[JSONでの設定例](02_configuration.md#起動conceptquick-links)

同じパスへの要求は一度だけ送ります。VS Code CLIの `--reuse-window` は最後にアクティブだったウィンドウを再利用します。複数ウィンドウがある場合、実行元と異なるウィンドウが選ばれることがあります。`Open` はCLIへの起動要求件数です。CLIが失敗した場合や対象が見つからない場合は警告を表示します。[VS Code CLI](https://code.visualstudio.com/docs/configure/command-line)

表示を省略するには `mdstart -NoOpen`、DBを省略するには `mdstart -SkipDb` を使います。両方の指定や、詳細ログ用の `-Verbose` を併用できます。

### 今日の日報

対象日報を作成・更新すると、実在する直近の前後日報のナビゲーションも更新します。既存日報のリンク更新を省略するには `daily.update_links` を `false` にします。

```powershell
daily
```

日報がなければテンプレートから作成し、存在すれば設定に従って対象部分を更新します。処理後にファイルを開きます。

### 日付を指定

```powershell
daily -DateText '2026-10-31'
daily '2026-10-31'
```

日付形式は `yyyy-MM-dd` です。存在しない日付や別形式はエラーです。

### 直近の過去日報

```powershell
daily -Prev
daily -DateText '2026-10-31' -Prev
```

基準日より前に保存されている最も新しい日報を開きます。前の日報がない場合は警告して終了します。

### 互換コマンド

```powershell
mdtoday
mdtoday -DateText '2026-10-31' -Open
```

`mdtoday` は互換入口です。`-Open` は受け付けますが、現在は常にファイルを開き、スイッチの指定で動作は変わりません。

## 日報の保存先と編集

既定の配置:

```text
01_Daily/
  yyyy/
    yyyy-MM/
      yyyy-MM-dd.md
```

日報は通常の Markdown ファイルです。利用者はエディターで直接編集できます。既存日報を `daily` で再処理すると、更新フラグに従ってナビゲーションと予定の自動管理領域を更新します。ヘッダーのナビゲーションはMarkdownリンク一行で、正常な旧マーカーはその日報のリンク更新時に移行します。新規日報では `## 📅 今日の予定` の `MDH:APPOINTMENTS:END` より後に予定を手入力してください。作業の記録は `# ✅ やったこと` に記入します。

`daily.outlook_enabled` を `true` にすると、Classic Outlook の既定カレンダーから日報の対象日に重なる予定を取得します。Outlookが閉じている場合はCOM経由で起動します。終日予定を先に並べ、時刻付きの予定は `[HH:mm - HH:mm]` に続けて `[会議]` または `[予約]`、件名の順で表示します。場所がある場合は `@` に続けてインラインコードで表示します。例えば次の形式です。

```text
- [09:00 - 09:30] [会議] 朝会 @`会議室A`
```

複数日にまたがる予定は開始日と終了日も表示します。Teams会議の専用表示は行わず、会議予定として表示します。

取得に成功して0件なら `- 予定なし` と表示します。無効時や取得失敗時は新規日報の予定欄を空欄にし、既存日報の予定を保持します。有効時は自動管理マーカーの内側が更新されるため、手入力の予定はマーカーの外に書いてください。

## todoとQuick Links

### タスクを編集する

```powershell
todo
```

初回実行時、既定で `00_QuickNotes\00_TODO.md` を作成して開きます。基本の見出しはH2の `## ルーティン` と `## やること` です。見出しやチェックボックスはMarkdownとして自由に編集できます。ルーティンの元項目は `50_settings\templates\TodoRoutine.md` に記載してください。Routineファイル内のチェック状態は無視され、todoに追加される項目は未完了になります。同じタスク名がtodo内にあれば、見出しにかかわらず新たに追加しません。

`todo` は今日以前で最新の日報の `# 🤖 自動入力` 配下にある `## done` に、完了項目を実行日と見出し付きで記録してから整理します。最新日報が旧形式、転記先が欠落・重複、または旧履歴との照合が曖昧な場合は、警告して完了チェックを残します。`# ✅ やったこと` や旧履歴はそのまま保持します。ルーティンは当日記録済みなら再追加せず、翌日以降に未完了として再登場します。


親と子孫をまとめて管理するには、親の下をスペースでインデントします。親とすべての子孫をチェックすると、日報では親が `- [TODO YYYY-MM-DD] やること: 旅行の準備` になり、子孫と補足はその下に残ります。

```markdown
## やること

- [x] 旅行の準備
  - [x] 宿を予約
    - [x] キャンセル条件を確認
  - 参考：[旅行計画](./travel.md)
```

ネストは2スペースまたは4スペースで記述できます。子孫に未完了があれば親ごと残り、補足にはチェック不要です。相対リンクは転記後に参照先が変わる場合があります。ルーティン定義は単独タスクで記述します。日報の親・子孫・補足は `mdsearch` で検索でき、同じブロックの履歴として表示されます。


### Quick Linksを更新する

```powershell
quicklinks
```

Quick Linksだけを独立して更新できます。`todo` 実行時にも専用関数が呼ばれます。管理マーカー外に手入力したリンクやタスクは変更されません。

旧設定 `todo.routines` にルーティンが残っている場合は、項目を `todo.routine_file` のMarkdownファイルへ移してください。

詳しい更新範囲と失敗時の保護はtodo・Quick Links仕様を参照してください。

## 日報のDB検索を使う

Python環境は[導入](01_getting-started.md#python環境を用意する)を参照してください。

### 初回構築と日常操作

```powershell
. .\40_scripts\pwsh_scripts\mdh.ps1
md-db -Status
md-db -Rebuild -WhatIf
md-db -Rebuild
md-db -Sync
mdsearch '図書 CSV'
$search = mdsearch '図書 CSV' -Raw
mdsearch -From '2026-12-01' -Type 開発 -Limit 10
$search.result.hits
$search.result.incomplete
mdsearch 'SQLite' -Related
```

`-Related` を指定すると、登録Conceptの名前やKeywordを手掛かりに関連する日報Topicを探し、直接一致の後の `RELATED` に理由と原文位置を表示します。通常は関連候補10件まで表示します。QuickNotesも検索する場合は `-Scope All` を指定します。

初回構築には `-Rebuild` を使います。日報を編集した後は `-Sync` で反映します。通常検索は CURRENT が対象です。検索0件の場合も、`result.incomplete`、`result.excluded`、`result.last_full_success` を確認してください。明示的な `-IncludeStale` で参照する位置は最後の正常スナップショットの位置です。検索・状態確認は暗黙に同期しません。

引数の詳細は[コマンド仕様](04_commands.md)、失敗時の手順は運用・検証を参照してください。

## Concept別の日報を集約する

日報の `# ✅ やったこと` 配下に、例えば `## [Meeting] 図書整理の打合せ` と書き、その下に本文を記録します。続く例では、Concept名がTopicの見出しに含まれるため集約対象になります。Typeを指定したプレビューでは、見出し先頭の `[Meeting]` で絞り込みます。

```powershell
mdrun -Register '図書整理'
mdrun '図書整理' -Type Meeting
mdrun '図書整理' -OutputPath './report.md'
mdrun
```

`-Register` で追加されたConceptには、`50_settings/config.json` の `categories` 内の該当Categoryの `concepts` 配下で `keywords` を指定できます。個別・Category集約は既定の `10_Aggregate/Concept/Category/Concept.md` に出力し、引数なしの `mdrun` は全Conceptの処理に成功した場合だけ `Concept/index.md` を更新します。Type表示のみの場合は、作業ディレクトリを基準に相対リンクを作ります。

`config.json` の編集中は `mdrun -Register` を実行しないでください。編集内容を保存し、編集を終えてから実行してください。

集約にはDBコマンドと同じPython環境・Markdownライブラリを使います。Dailyを直接読むため、索引の作成や同期は不要です。Dailyの解析が失敗したら、表示された相対パスと解析理由を確認してください。集約の基本設計

### 月次・週次レポートと v3.0.0 の保存先変更

```powershell
mdrun -Monthly 2026-11
mdrun -Weekly -Period 2026-11-25
mdrun -Weekly -Previous
```

日報から記録日数、活動Topic、完了TODO、Type別・Concept別件数を集計します。週は月曜始まりです。期間を省略すると現在の暦月・暦週、`-Previous` は直前の暦月・暦週を選びます。指定期間に日報がなくても0件のレポートを保存します。

v3.0.0ではConcept集約先が変更されます。旧ファイルはその場に残るため、まず `mdrun` を実行して新しい `Concept/index.md` と登録済みConceptを生成し、保存先を直接参照しているリンクを更新してください。必要な月・週は `mdrun -Monthly`、`mdrun -Weekly` で生成します。`todo` または `quicklinks` の実行時に、存在するConcept一覧と当月・前月・当週・前週のレポートがQuick Linksに反映されます。

原文が別ドライブにある場合、集約Markdownのリンクは `file:` URIになります。リンクを開けるかは閲覧環境に依存します。
