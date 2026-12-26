# MDHの個人設定

編集するファイルは `50_settings/config.json` です。初回のひな形は [config.template.json](../../50_settings/config.template.json) にあります。既存の個人設定は、ひな形の更新時にもそのまま残ります。WindowsパスをJSON文字列に書く場合は、例のように逆斜線を二重にします。

## 本体とデータの配置

本体・Installer・Updaterの正式保証はローカルFixed／NTFSです。`paths.daily`、`paths.quicknotes`、`paths.aggregate` 等のデータ保存先は本体の配置条件と区別し、既存の対応範囲を維持します。オンラインドライブ上の保存先を使う場合も、既存の経路・同一性検証、権限、同期競合時の停止等の条件は変わりません。データ保存先を変更するために本体を移設する必要はありません。DBは従来どおりローカルへ置き、実データの一括移行は行いません。

## 個人設定を整える

初回読み込み時、`50_settings/config.json` がなければ `50_settings/config.template.json` から作成されます。この JSON は個人設定で、Git 管理対象外です。

初期設定で特に確認する項目:

| 設定 | 設定内容 |
|---|---|
| `paths.MDH_root` | 空欄なら読み込んだリポジトリのルートを使う。値を入れる場合は実際のルートと一致させる |
| `paths.daily` | 空欄ならリポジトリ内の `01_Daily`。必要なら日報保存先を指定 |
| `paths.quicknotes` | 空欄なら `00_QuickNotes`。既定のTODOの親ディレクトリ |
| `paths.aggregate` | 空欄なら `10_Aggregate`。Concept・月次・週次レポートの保存ルート |
| `daily.template` | 実在するテンプレートを指定。現在のファイルは `50_settings\templates\DailyTemplate.md` |
| `daily.update_links` | 既存日報の前後リンク更新を制御 |
| `daily.update_schedule` | Outlookが有効な場合の既存日報の予定取得・管理領域更新を制御。`false` なら既存日報を維持 |
| `daily.outlook_enabled` | JSONの `true` で Classic Outlook の予定取得を有効化。既定は `false` |
| `todo.file` | todoファイルの保存先。既定は `{quicknotes}\00_TODO.md` |
| `quicklinks.file` | mdopenで読み込むQuickLinksファイル。既定は `{quicknotes}\quicklinks.md` |
| `todo.routine_file` | ルーティン元ファイル。既定は `50_settings\templates\TodoRoutine.md` |

新しく作成される `config.json` は新テンプレートを参照します。既存の `config.json` が旧テンプレートや存在しない `mdtoday.md` を参照している場合は、次の値に変更してから MDH を再読み込みしてください。

```json
"template": "50_settings\\templates\\DailyTemplate.md"
```

テンプレート相対パスはリポジトリルートから解決されます。テンプレートを見つけられない場合、新規日報は作成されずエラーになります。

## 設定の変更

PowerShell セッションで読み込まれている設定は、初期化時に `config.json` から読み込まれます。設定ファイルを編集した後は、MDH を再度読み込むために新しい PowerShell セッションを開くか、必要に応じて設定とスクリプトを再読み込みしてください。

`paths.daily`、`paths.quicknotes`、`paths.aggregate` の相対パスはMDHルート基準です。これらは表の順に解決され、`{MDH_root}` と先に解決済みのパスを参照できます。変更すると次回以降の読込先や書込先が変わるため、実行前に保存先を確認してください。

## 起動・Concept・Quick Links

既存の `startup` に `"auto_aggregate": true` を追加すると、CLIの `mdstart`、`mdstart -Gui`、GUI Homeの起動処理で、DB同期・初回構築の成功後に全Concept、当週・前週、当月・前月を順に生成します。週は月曜始まり、月は暦月です。それ以前の期間は `mdrun` で手動生成します。`-SkipDb`、DB失敗・STALE等の不完全な同期では自動集約を省略します。失敗は独立した警告になり、Daily・TODO・DBの結果と表示処理を維持します。`mdstart -Profile`（または `-ProfileDetail`）の `Auto Aggregate` で追加時間を確認できます。全Conceptは全Dailyを読むため、業務PCではOFF/ONの所要時間を比較して使用してください。個人設定は自動変更しません。


| 設定 | 設定内容 |
| --- | --- |
| `startup.auto_aggregate` | JSONの `true` で起動時の自動集約を有効化。省略・初期値は `false`（OFF）。 |
| `startup.open_files` | `mdstart` が設定順に表示を要求するファイル・フォルダーの配列。配布時の順序と参照の種類は[朝の作業](03_daily-workflow.md#朝の作業を始める)を参照 |
| `categories` | Category名をキーにし、各Categoryの `concepts` にConcept名と照合用の `keywords` を設定します。正式名称 `未分類` のCategoryが必須です。 |
| `tasks` | Quick Linksの既存ページへのリンク設定。項目名が表示名、`rel_dir` の省略時は項目名がディレクトリ名。対応するページが実在する場合に表示 |
| `dotfiles`、`paths.MY_root` | 配布テンプレートにある将来用・旧項目。現行機能の設定には使われない |

`tasks` の `mode` は `aggregate` と `monthly_archive` で `index.md`、`tag_index` で `tag.md` を参照します。探索先はMDHルートの下の「年 / rel_dir / ファイル名」です。この設定からリンク先ページの生成処理が開始されることはありません。Conceptの詳しい照合規則とCategoryの制約は集約設計を参照してください。

例えば、Conceptと起動時の表示を変更する場合は既存JSONの対応箇所に次の値を設定します。

```json
{
  "startup": {
    "open_files": [
      "{quicknotes}\\Overview.md",
      "{quicknotes}\\Ideas.md",
      "{quicknotes}\\Projects\\MDH.md",
      "{todo}",
      "{previous_daily}",
      "{today_daily}"
    ]
  },
  "categories": {
    "検証": {"concepts": {"耐湿試験": {"keywords": ["耐湿", "湿熱"]}}},
    "未分類": {"concepts": {}}
  }
}
```

### 旧Concept設定からの移行

1. 編集前に `50_settings/config.json` を安全な場所へバックアップします。機密設定を外部AIサービスへ送信しないでください。
2. トップレベルに `categories` を追加し、旧 `concepts` の各項目を旧 `category` 名に対応するCategoryの `concepts` に移します。Category未指定の項目は `未分類` の `concepts` に移します。該当項目がなくても上の例のように `未分類` を用意します。
3. 移したConceptから旧 `category` 属性を取り除き、トップレベルの旧 `concepts` を削除します。空白だけの名前や、Unicode NFKC＋casefoldで一致する名前を修正します。Category名はCategory間、Concept名は所属を問わず全Concept間で一意にします。
4. 保存後に `mdlist concept` で定義を確認します。通常の集約先は `10_Aggregate/Concept/Category/Concept.md` です。既存の集約は旧保存先に残ります。

移行は手動で行います。旧設定の自動変換や上書きは行われません。旧形式やConcept設定の異常は集約とConcept一覧で報告されます。日報、TODO、通常検索、DB同期、QuickLinksは共通設定が正常なら引き続き利用できます。

既存の `config.json` で `daily.outlook_enabled` を JSON の真偽値 `true` にすると、Classic Outlook の既定カレンダーから日報の対象日に重なる予定を取得します。既存の `daily` オブジェクトに項目を追加し、MDHを読み込み直してください。未設定・`false`・不正な値の場合はOutlookにアクセスしません。`mdlist config` で有効値を確認できます。

`daily.update_schedule` が `false` の場合も、新規日報はOutlookが有効なら予定を取得します。既存日報を更新するには両方を有効にしてください。

## DBの保存先とPython

`50_settings/config.json` の任意の `db` セクションに `store_dir` と `python` を指定できます。どちらも文字列で、相対パスはMDHルート基準です。既定のストアは `%LOCALAPPDATA%\MarkdownDailyHelper\db\<識別子>` です。識別子はWindowsの大文字・小文字と区切りを正規化したMDHルートの絶対パスから生成する64桁のSHA-256です。

MDHルートを移動すると既定のストアも変わります。日報ルートだけを変更した場合は、`md-db -Status` で現在の設定と索引のルートを確認してください。不一致時の初回構築手順は運用・検証を参照してください。

## QuickLinksの配置

`quicklinks.file` を省略すると `{quicknotes}\quicklinks.md` を使用します。絶対パス、MDHルート相対パス、および `{quicknotes}`、`{MDH_root}`、`{daily}` のパス参照を使用できます。

```json
"quicklinks": {
  "file": "{quicknotes}\\links.md"
}
```

`mdlist config` の `quicklinks_file` に解決済みのパスを表示します。初回の `mdopen` 実行前に、保存先の親ディレクトリを用意してください。構文と操作は[コマンドリファレンス](04_commands.md#mdopen)を参照してください。
