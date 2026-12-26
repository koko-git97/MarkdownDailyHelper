# Markdown Daily Helper (MDH)

**mdの自由度と構造化の両立を目指して、、、**
MDHは、Windows向けのMarkdownベースの日報・TODO・知識管理ツールです。
日々の記録を残すだけでなく、蓄積した情報を検索し、必要な形に再構成して活用することを目指しています。
## v4.1.0

v4.0.0の機能改善リリースです。

- 起動時の任意自動集約に対応しました。
  - 初期設定では無効です。
  - `startup.auto_aggregate` で有効化できます。
- GUIのスクロール操作を改善しました。
- Weekly・Monthly・Conceptの集約書式を改善しました。
- 画像・URLを対象とした検索機能を追加しました。
- v4.0.0からのオフライン更新に対応しました。
- 従来の更新対応バージョンも維持しています。

導入・更新方法および保証範囲は、
[利用者向けマニュアル](30_docs/user/01_getting-started.md)
を確認してください。

## v4.0.0 の変更点（公開当時）

Windows / PowerShell 7.1以上向けに、CLIとWPF GUIによる日報・TODO・検索・集約・Knowledge管理を提供します。

- 公開v3.0.0、v4.0.0-alpha.1〜alpha.5からのオフライン更新、WhatIf、製品ファイルのバックアップ・復旧に対応します。
- `mddoctor` と `pwsh -NoProfile -File .\diagnose.ps1` で、実行環境・Config・保存先・DBを読み取り専用で診断できます。
- Markdownを唯一の正本として保持し、DBは再生成可能な索引として扱います。更新ではConfig・既存テンプレート・利用者ファイルを保護します。
- GUIのFull/Compact、検索、集約、Knowledge・設定管理、`mdstart -Gui`、専用ショートカットを利用できます。

配布区分と受入状況はGitHub Releaseを確認してください。QA用Pre-releaseは正式公開前の受入候補です。v4.0.0の正式な保証範囲は、MDH本体・Installer・UpdaterをローカルのFixed（固定ディスク）／NTFS環境へ配置する構成です。本体のオンライン・仮想ドライブ配置は正式保証の対象外で、将来の互換性改善課題です。Daily・QuickNotes・Aggregate等のデータ保存先は本体配置とは別の条件で扱い、既存の対応範囲・検証条件を維持します。オンラインドライブの種類や任意のネットワーク環境を一律に保証するものではありません。DBは従来どおりローカルに配置します。PowerShellプロファイルには、既存の限定的なCloudディレクトリ許可を維持します。更新前には利用者データをバックアップし、[導入・更新](30_docs/user/01_getting-started.md)、[診断と復旧](30_docs/user/05_troubleshooting.md)を確認してください。

## v4.0.0-alpha.5 の変更点（公開当時）

### Added

- 製品ファイルの更新を支援するオフラインUpdater。
- 更新前に変更予定を確認できる `-WhatIf`。
- 更新対象ファイルのバックアップと、通常の更新失敗時の復旧処理。

### Improved

- Installer・Updaterのパス同一性検証。
- 確認済み上位Junction経由の導入・更新。
- Markdown・Config・利用者ファイルの保護。
- 未対応リンクや操作前の参照先変更を検出した場合の安全停止。

### Known limitations

- 開発中のプレリリースです。安定版はv3.0.0です。
- オンラインドライブ実環境での受入試験は未完了です。
- 任意の仮想ドライブやネットワークドライブの動作は保証しません。
- Installer・UpdaterでのVolume GUIDの直接指定には対応していません。
- Updaterの確認済み更新元は公開v4.0.0-alpha.4です。
- 更新前に利用者データを別途バックアップし、GUI・CLI・同期処理を終了してください。
- 強制終了等で未完了の更新が残った場合は、[復旧手順](30_docs/user/05_troubleshooting.md#オフライン更新の停止と復旧)を確認してください。

### Next steps

- 仮想ドライブ実機受入。
- 実行環境診断・初期設定支援。
- v4正式公開に向けた統合品質保証。

## v4.0.0-alpha.4 の変更点

- MDHとPowerShellのタスクバー上のアプリケーション識別を分離しました。
- VS Code起動時のstderrパイプ継承によるWorker出力回収失敗を改善しました。

## v4.0.0-alpha.3 の変更点

Windows向けの試用版です。安定版は v3.0.0 です。更新前に日報・設定・集約出力をバックアップしてください。

- `mdstart -Gui` でGUIの初回表示後に日報・TODOの準備を一度実行できます。専用アイコン付きのWindowsショートカットは[導入後に任意で作成](30_docs/user/01_getting-started.md#デスクトップから日報を準備する)できます。
- GUI原文表示で、Volume GUID形式の保存先を改善しました。
- 保存先識別で、旧Windows APIによるディレクトリ識別のフォールバックを追加しました。
- Full・Compact双方で、QuickLinksのCategoryを個別に開閉できます。

既知の制約: 一部のオンライン・仮想ドライブ環境は実環境未検証です。すべての仮想ドライブへの対応は保証しません。alpha.3公開当時の安定版はv3.0.0でした。

[導入・更新と最初の検索](30_docs/user/01_getting-started.md#最初の検索)

## なぜMDHを作ったのか
学生時代、私はUbuntu × tmux × Emacsという環境で、ExcelやWordに極力頼らず研究活動を行っていました。いわゆるEmacs信者です、、、
尊敬する師匠がOrg modeを駆使して大規模な個人開発や研究進捗の管理を行う姿に憧れ、私も真似しようとしましたが、文法やEmacs Lispの難しさから、使いこなすには至りませんでした。

社会人になってからは、Excelとマクロを中心とした情報管理に不満を感じるようになりました。

- 検索性の低さ
- データ管理の煩雑さ
- Pythonなどによるデータ処理の手間
- 何より、マウス操作を前提としたUI

一方で、学生時代の環境を再現することも難しく、AIとの壁打ちを通じてVS CodeのEmacs風カスタマイズとMarkdownによる情報管理にたどり着きました。

かつてOrg modeで実現したかった情報管理環境を、自分なりの方法で作ろうと試行錯誤した結果、生まれたのがMDHです。

## MDHが目指すもの
目標は、日々の情報管理においてOneNoteやExcelを超えることです。
もちろん、あらゆる機能で競うつもりはありません。

日々の出来事や考えたことを、普通のMarkdownとして書き残す。
過去の記録が必要になれば、`mdsearch`で検索する。
特定のテーマについて蓄積した情報をまとめたければ、`mdrun`で集約する。

この2つのコマンドがMDHの肝です。
日々の記録を、単なる過去のメモではなく、将来も活用できる知識にしていきたいと考えています。

### 設計思想
- **書くときは自由に、使うときは構造的に。** 日々の記録に余計な手間をかけず、必要になったときに検索・集約する。
- **データはユーザーのもの。** Markdownを唯一の正本とし、SQLite索引は再生成可能なものとして扱う。MDHを使わなくなっても、記録は普通のMarkdownとして残る。

### 現在地とこれから
個人的には、日々のメモや知識の管理という用途において、MDHは既にExcelを使ったメモ管理を超えられたと感じています。
一方で、OneNoteを超えられたかと聞かれれば、まだそうは思いません。OneNoteの美しいUI、直感的な操作性、自由なレイアウトには、現状のMDHにはない魅力があります。
それでも、`mdsearch`と`mdrun`による情報の検索・再構成には、既存のメモ管理ツールとは異なる可能性を感じています。
OneNoteと同じものを作るのではなく、OneNoteとは異なる魅力を持ったツールを作りたい。そして、同じような悩みを持つ人にも使ってもらえるツールにしたい。

そんな思いで、現在も開発を行っています。

## 主な機能

| コマンド     | 機能                               |
| ------------ | ---------------------------------- |
| `daily`      | 日報の作成・更新・表示             |
| `todo`       | TODO管理と完了タスクの日報への記録 |
| `quicklinks` | Quick Linksの更新                  |
| `mdopen` | 手入力のQuickLinksの一覧・起動 |
| `mdstart`    | 日報・TODO・DB処理の一括実行       |
| `md-db`      | SQLite索引の状態確認・同期・再構築 |
| `mdsearch`   | 日報・QuickNotesの検索             |
| `mdrun`      | Concept・Categoryで日報を集約  |
| `mdversion`  | 製品バージョンの確認               |
| `mdlist`     | 有効設定・Concept・Typeの確認      |
| `mdhelp`     | コマンドのヘルプ表示               |

詳細は[コマンドリファレンス](30_docs/user/04_commands.md)を参照してください。

## 導入

WindowsとPowerShell 7.1以上が必要です。リポジトリのルートで実行してください。

```powershell
.\install.ps1 -WhatIf
.\install.ps1
```

初回導入後は新しいPowerShellを開き、`daily` と `todo` で最初の日報とTODOを作ります。
`mdstart` は日報、TODO、DBの順に処理します。ファイル表示を省くには `-NoOpen`、DB処理を省くには `-SkipDb` を指定します。
別のMDHがプロファイルに登録されている場合は既存登録を確認してください。一時セッションでの手動ロードは[導入ガイド](30_docs/user/01_getting-started.md)を参照してください。

## 保存先と検索

既定の保存先は本体配下の `01_Daily/`、`00_QuickNotes/`、`10_Aggregate/` です。
外部に分けるには `50_settings/config.json` の `paths.daily`、`paths.quicknotes`、`paths.aggregate` を設定します。
DBにはPython 3.10以上とSQLite 3.35以上が必要です。選んだPythonで次を実行します。

```powershell
python -m pip install -r .\40_scripts\py_scripts\mdh_db\requirements.txt
md-db -Rebuild
mdsearch '図書 CSV'
```

PythonはDaily・TODOの利用に不要です。VS CodeのCLIがないときは `mdstart -NoOpen` を使えます。
リンクやジャンクションを経由する保存先は導入時に拒否されることがあります。

## ガイドとテスト

[利用ガイド](30_docs/README.md)と[架空のサンプル](examples/README.md)を参照してください。
テストにはPesterと製品のPython依存が必要です。DB統合テストには `MDH_TEST_PYTHON_EXECUTABLE` にPythonの絶対パスを指定します。

```powershell
Invoke-Pester -Path .\tests\powershell
python -B -m unittest discover -s tests/python/mdh_db
```

ライセンスは[MIT](LICENSE)です。

`mdrun -Monthly` と `mdrun -Weekly` で、日報から月次・週次レポートを生成できます。v3.0.0ではConceptの保存先も変わります。旧ファイルを保持したまま `mdrun` で新しい `Concept/index.md` を再生成できます。

## GUI

WindowsとWPFに対応する `mdgui` で日報・TODOの更新、検索、既存ファイルや登録リンクの起動、Markdown Copyを利用できます。[起動方法](30_docs/user/01_getting-started.md#guiを起動する)と[コマンド説明](30_docs/user/04_commands.md#mdgui)を参照してください。

Aggregate、Settings、SystemのGUI画面は未実装です。検索画面は既存の `mdsearch` 条件と結果を利用し、Markdown Copyは既存の `mdcopy` 変換処理を利用します。入力欄のコントラストは今後の改善対象です。
