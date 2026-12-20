# MDHの導入と初回確認

## はじめに

MDH は PowerShell から Markdown の日報とtodoを作成・更新して開くツールです。`md-db` と `mdsearch` で日報を索引化・検索できます。Markdownが唯一の正本であり、SQLite DBはMarkdownから再生成できる派生データです。

## 初期設定

### インストーラーで登録する

MDH本体を配置し、PowerShell 7.1以上でそのルートに移動します。

```powershell
.\install.ps1 -WhatIf
.\install.ps1
```

`-WhatIf` で設定・保存先・プロファイルの計画を確認します。このモードでは外部プログラムを起動せず、Pythonのバージョンや依存関係は通常実行時に確認します。通常実行では、不足している設定と許可されたディレクトリを作り、隔離プロセスでのロード確認後に現在のユーザーの AllHosts プロファイルへ登録します。既存設定と同じ本体への登録は保持されます。別の本体や判断できない登録があれば、表示されたプロファイルを確認してください。Pythonと VS Code は診断のみで、導入を続行できます。

新しい PowerShell 7 セッションで次を実行し、関数が表示されることを確認します。

```powershell
mdversion
mdhelp
```

一部適用の場合は表示された原因を解消し、同じ入口を再実行します。[プロファイルの復旧手順](05_troubleshooting.md#インストーラーが停止したとき)も参照してください。

### 起動スクリプトを手動で読み込む

Windows の PowerShell 7.6.10 で動作確認しています。PowerShell 7.1 が利用API上の下限で、7.1の実機検証は未実施です。一致語のANSI強調は対応端末とPowerShell 7.2以上で有効です。Windows PowerShell 5.1 は対象外です。リポジトリのルートに移動し、次を実行します。

```powershell
. .\40_scripts\pwsh_scripts\mdh.ps1
```

これはドットソースであり、関数を現在の PowerShell セッションに読み込みます。新しいセッションで利用するには再度実行してください。複数のセッションで使う場合は、上記のインストーラーで登録できます。

初回は `50_settings/config.json` が配布テンプレートから作成され、設定された保存先ディレクトリも必要に応じて作られます。初回ロードの後は、次のコマンドで利用者向け関数が読み込まれたことを確認できます。

```powershell
mdversion
mdhelp
```

[個人設定](02_configuration.md)で保存先を確認してから、[日常操作](03_daily-workflow.md)に進みます。`daily`、`todo`、`mdstart` はMarkdownを書き換えることがあるため、試用する場合は個人データを含まない作業コピーを使ってください。起動時のファイル表示にはVS Codeの `code` CLIが必要です。表示とDBを省略する指定は[コマンド一覧](04_commands.md)にあります。

### 既存環境の更新方法を選ぶ

**未完了の更新があれば復旧を優先します。** `.mdh-update/pending` がある場合や更新中に停止した場合は、再実行や手動上書きをせず、[復旧手順](05_troubleshooting.md#オフライン更新の停止と復旧)を確認してください。

対応版は次の Updater を優先します。未対応版の手動更新は後述の手順に従ってください。リンク、SUBST、ハッシュ不一致などの安全確認で停止した場合は原因を解消し、手動更新で検査を回避しないでください。

### オフライン更新に対応した配布版を使う

`update.ps1` と `update-manifest.json` の両方がある新版が対象です。現在の更新元は導入済みの公開 4.0.0-alpha.4 です。Windows の通常のローカル NTFS、PowerShell 7.1 以上を使います。Git 作業コピー、未確認のリンク経由の保存先、未確認の仮想ドライブ、旧版への書き戻しには対応しません。

1. 既存の製品、利用者データ、設定、プロファイルを別の安全な場所にバックアップします。GUI・CLI・同期処理を終了してください。旧版との完全な排他はありません。
2. `Get-FileHash -Algorithm SHA256 .\配布版.zip` の結果と信頼できる配布元の公開値を照合してから、既存環境の外に展開します。同梱ハッシュは破損検出用です。
3. 新版の `update.ps1` がある場所で、既存ルートを指定します。最初のコマンドで変更予定を確認し、問題がなければ次を実行します。

```powershell
pwsh -NoProfile -File .\update.ps1 -Target "C:\MDH" -WhatIf
pwsh -NoProfile -File .\update.ps1 -Target "C:\MDH"
```

同一版で管理内容が一致すれば変更はありません。同一版の相違は停止します。製品コードや CliPalette の独自変更は置換されます。既存の config.json、日報・TODO・QuickLinks、DB、集約、独自ファイルは維持します。設定・日報・ルーティンのテンプレートは欠落時のみ追加します。差異があれば新版と比較して必要な変更を手動で取り込んでください。

完了後は新しいセッションで `mdversion` を確認し、Python 利用時は以下の依存条件を確認してください。自動導入や索引の再構築は行いません。エラー時は[復旧手順](05_troubleshooting.md)を確認してください。


### Updater が対応していない版を手動更新する

更新元の版が対象外、または新版に Updater がない場合は、対象版の配布案内で互換性と移行手順を確認します。手動更新が案内されている場合に限り、GUI・CLI を終了して製品本体、利用者データ、設定、プロファイルをバックアップし、公開 ZIP の SHA-256 を照合して別の場所に展開します。

既存ルートを維持して、配布案内に従い製品ファイルだけを個別に更新します。対象は製品スクリプト、GUI・アイコン、依存定義、CliPalette、install.ps1、製品文書、VERSION などです。ディレクトリの一括上書きは避け、config.json、日報、TODO、QuickNotes、QuickLinks、集約、DB、独自ファイルを保持します。設定・日報・ルーティンのテンプレートは比較して必要な変更だけを取り込みます。

既存の本体ルートで `.\install.ps1 -WhatIf` を実行し、設定とプロファイルの扱いを確認します。続けて `.\install.ps1` を実行し、新しいPowerShellセッションで `mdversion` を確認します。同じ本体パスとDB保存先を維持した場合、既存の索引状態は `md-db -Status` で確認できます。索引が利用できない場合は、Markdownを保持したまま `md-db -Rebuild` で再生成できます。

## Python環境を用意する

DB機能のランタイム条件は Windows、Python 3.10以上、SQLite 3.35以上です。実機検証は Python 3.13 / PowerShell 7.6.10 で行っています。選択するPythonに、[製品用 requirements.txt](../../40_scripts/py_scripts/mdh_db/requirements.txt) の `markdown-it-py==4.3.0` と `mdurl==0.1.2` を導入します。更新時にも以下のコマンドを実行してください。旧版とPython環境を共有すると旧版の依存チェックに失敗します。旧版を残す場合は別の仮想環境を使い、設定の `db.python` にその版専用のPythonを指定してください。

```powershell
# 準備した Python の絶対パスに置き換えて実行
& 'C:\path\to\python.exe' -m pip install -r .\40_scripts\py_scripts\mdh_db\requirements.txt
```

探索順は `db.python` で指定した実行ファイル、リポジトリの `.venv\Scripts\python.exe`、PATH上の `python.exe` です。venvは任意です。明示指定が不正な場合はエラーを返します。MDH操作時の自動インストールはありません。

## GUIを起動する

MDHを読み込んだWindowsのPowerShell 7.1以上で `mdgui` を実行します。WPFを利用できるデスクトップセッションが必要です。GUIを使う前に通常の導入手順で設定と保存先を準備してください。GUIの起動や表示切り替えでは設定や日報を更新しません。

### デスクトップから日報を準備する

導入後、MDHのルートでPowerShell 7から次のコマンドを一度実行します。通常の導入・更新では作成されません。

```powershell
.\40_scripts\gui\New-MdhShortcut.ps1
```

デスクトップの **Markdown Daily Helper** を開くと、GUI初回表示後に `mdstart -Gui` と同じ処理が一度走ります。日報・TODOの更新、DB処理、設定したファイルの表示を伴います。起動済みの場合は再実行しません。表示だけが必要な場合は `mdgui` を使います。

`-Destination` に既存フォルダーを指定すると作成先を変更できます。同名の項目は上書きしません。MDHやPowerShellを移動した場合は、以前のリンク先を確認して自分で作成したショートカットを別名に変更し、再作成してください。PowerShellのプロファイル登録は不要です。起動時のコンソールは非表示を指定しています。画面が開かない場合はMDHを読み込んで `mdgui -Verbose` で起動を診断し、日報とTODOの状態を確認してください。

### 表示専用のショートカット

プロファイルにMDHを登録済みなら、Windowsで手動作成するショートカットのリンク先を `pwsh.exe -Command "mdgui"` に設定できます。起動後はPowerShellを閉じてもGUIを使用できます。日常操作GUIの使い方は[コマンド一覧](04_commands.md#mdgui)を参照してください。

## 最初の検索

導入後に新しい PowerShell 7 を開き、日報の「やったこと」に見出しと本文を保存します。例えば見出しを「図書一覧のCSV確認」、本文を「貸出タグの表記を確認した。」とします。既存の日報を使う場合は、検索語をその本文に含まれる語に置き換えてください。

```powershell
mdversion
md-db -Rebuild
mdsearch '貸出タグ' -Scope Daily
mdgui
```

初回の索引構築が成功したら、検索結果の日付と見出しを確認します。GUI では Search で同じ語を検索できます。以後の変更は `md-db -Sync` で同期できます。

QuickLinks の起動先は Windows が処理し、ネットワークに接続する場合があります。外部から受け取った設定は起動先を確認してから使ってください。Markdown Copy の失敗時にクリップボードの内容が失われる場合があります。元の文書を保存し、必要に応じてコピーし直してください。

確認済み上位 Junction は、通常ローカル NTFS または Volume GUID 参照先に限定して検証します。MDH ルート自体と内部のリンク、多段リンク、SUBST、UNC、未知タグ、解決不能な経路は拒否します。Volume GUID の直接指定は対象外です。利用者指定の経路と Volume GUID に正規化した実体を比較し、操作前に同一性を再確認します。改名の阻止または差替え検出による安全停止を行います。実 Box Drive は隔離実機受入前であり、正式対応済みではありません。