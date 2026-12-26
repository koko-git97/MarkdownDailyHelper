param($Operation, [switch]$VerboseMode, [switch]$ProfileMode, [string]$Payload)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$watch = [Diagnostics.Stopwatch]::StartNew()
$result = @{ version = 1; operation = $Operation; status = 'success'; summary = '処理が完了しました。'; detail = '' }
$save = $null
$warnings = @()
function Get-MdhGuiFileList($Context, [string]$Date) {
    $root = Get-MdhDailyRoot -Context $Context
    $month = $Date.Substring(0,7)
    $folder = Join-Path $root (Join-Path $month.Substring(0,4) $month)
    $notesRoot = $Context.Config.paths.quicknotes
    $todoPath = if ($Context.Config.todo) { Get-MdhTodoPath -Context $Context }
    $dates = @(
        if (Test-Path -LiteralPath $folder -PathType Container) {
            Get-ChildItem -LiteralPath $folder -File -Filter '*.md' |
                Where-Object {
                    $parsed = [datetime]::MinValue
                    $_.BaseName.StartsWith($month + '-') -and [datetime]::TryParseExact(
                        $_.BaseName, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::None, [ref]$parsed)
                } | Sort-Object Name -Descending | ForEach-Object BaseName
        }
    )
    $notes = @(
        if (Test-Path -LiteralPath $notesRoot -PathType Container) {
            Get-ChildItem -LiteralPath $notesRoot -File -Filter '*.md' |
                Where-Object { -not $_.LinkType -and $_.FullName -ine $todoPath } |
                Sort-Object Name | ForEach-Object Name
        }
    )
    @{ dates = $dates; notes = $notes; month = $month }
}

function Get-MdhGuiListResult([string]$Name, $Context, [string]$Date) {
    $section = @{ operation = $Name; status = 'success'; summary = '一覧を取得しました。'; detail = '' }
    try {
        if ($Name -eq 'files') {
            $section.data = Get-MdhGuiFileList $Context $Date
        }
        else {
            $path = Get-MdhQuickLinksPath -Context $Context
            $links = Read-MdhQuickLinks -Path $path
            if ($null -eq $links) {
                $section.status = 'warning'
                $section.summary = '登録ファイルがありません。PowerShellで mdopen を実行してください。'
                $section.detail = $path
            }
            else {
                $section.data = @($links.Entries | ForEach-Object {
                    @{ Category = $_.Category; Name = $_.Name; Target = $_.Targets[0]; Issue = $_.Issue }
                })
            }
        }
    }
    catch {
        $section.status = 'failure'
        $section.summary = '一覧を取得できませんでした。'
        $section.detail = $_.Exception.Message
    }
    $section
}

function Get-MdhGuiSearchRoots($Context) {
    @{
        daily = [IO.Path]::TrimEndingDirectorySeparator(([IO.Path]::GetFullPath($Context.Config.paths.daily)))
        quicknotes = [IO.Path]::TrimEndingDirectorySeparator($Context.Config.paths.quicknotes)
    }
}

try {
    $schema = @{
        mdcopy = @()
        knowledge = @()
        saveKnowledge = @('configHash','edit')
        aggregate = @('kind','name','period','configHash')
        openAggregate = @('kind','name','period','configHash')
        searchOptions = @()
        search = @('query','scope','from','to','type','concept','includeStale','related','kind'); openSearchResult = @('source','path','hash','line','searchRoot','rootId')
        openSearchLink = @('source','path','hash','line','searchRoot','rootId','start','stop','target','resourceKind')
        config = @(); daily = @('date','previous'); start = @('noOpen','skipDb','profile','profileDetail'); todo = @()
        files = @('date'); lists = @('date'); links = @(); updateLinks = @(); openDaily = @('date'); openPrevious = @()
        openNote = @('name'); openTodo = @(); editLinks = @(); launchLink = @('index','name','target')
    }
    if ($args.Count -or $Operation -isnot [string] -or $Operation -cnotin $schema.Keys) {
        throw '許可されていないGUI操作または引数です。'
    }
    try { $inputData = if ($Payload) { ConvertFrom-Json $Payload -AsHashtable -NoEnumerate } else { @{} } }
    catch { throw '許可されていないGUI引数です。' }
    if ($inputData -isnot [Collections.IDictionary]) { throw '操作引数が不正です。' }
    foreach ($key in $inputData.Keys) {
        if ($key -cnotin $schema[$Operation]) { throw "不明な操作引数です: $key" }
        $value = $inputData[$key]
        if ($Operation -ceq 'search' -and $key -ceq 'kind') {
            if ($value -isnot [array] -or $value.Count -eq 0 -or @($value | Where-Object { $_ -isnot [string] -or $_ -cnotin 'Image','Url' }).Count) { throw '画像・URL条件が不正です。' }
        } elseif ($key -cin 'noOpen', 'skipDb', 'profile', 'profileDetail', 'previous', 'includeStale', 'related') {
            if ($value -isnot [bool]) { throw "真偽値を指定してください: $key" }
        } elseif ($key -cin 'index','line','start','stop') {
            if ($value -isnot [long] -or $value -lt 0) { throw '登録番号が不正です。' }
        } elseif ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) {
            throw "文字列を指定してください: $key"
        }
    }

    if ($VerboseMode) { [Console]::Error.WriteLine("VERBOSE 操作開始: $Operation") }
    if ($Operation -eq 'mdcopy') {
        . (Join-Path $PSScriptRoot '../pwsh_scripts/mdh_clipboard.ps1')
    } elseif ($Operation -in 'files','links','lists','searchOptions') {
        # Only display operations share the validated initialization snapshot.
        $context = $null
        . (Join-Path $PSScriptRoot '../pwsh_scripts/mdh.ps1') -RequireExisting -DisplayContext ([ref]$context)
        $result.configHash = $context.ConfigHash
    } else {
        . (Join-Path $PSScriptRoot '../pwsh_scripts/mdh.ps1') -RequireExisting
        if ($Operation -ne 'start') { $context = Get-MdhConfigContext }
    }
    $initialized = $watch.Elapsed.TotalMilliseconds
    if ($ProfileMode) { [Console]::Error.WriteLine(('PROFILE Worker初期化 {0:F0} ms' -f $initialized)) }
    $WarningPreference = 'SilentlyContinue'
    $today = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $date = if ($inputData.date) { (ConvertTo-MdhDailyDate $inputData.date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } else { $today }

    switch -CaseSensitive ($Operation) {
        mdcopy {
            mdcopy *> $null
            $code = $LASTEXITCODE
            $result.status, $result.summary = switch ($code) {
                0 { 'success', '書式付きコピーが完了しました。貼り付け先で Ctrl+V を押してください。' }
                1 { 'warning', '書式を格納できませんでした。Markdown原文を貼り付けられます。' }
                2 { 'warning', '変換できるテキストがありません。Markdownをコピーしてください。' }
                3 { 'failure', 'Pythonと依存関係を確認してください。' }
                4 { 'failure', '変換またはクリップボード操作を完了できませんでした。' }
                default { exit 1 }
            }
        }
        { $_ -cin 'knowledge','aggregate','openAggregate','saveKnowledge' } {
            . (Join-Path $PSScriptRoot 'GuiRunner.ps1')
            if ($Operation -eq 'knowledge') { $inputData.kind = 'catalog' }
            elseif ($inputData.configHash -cne $context.ConfigHash) {
                throw '設定が変更されています。Knowledgeを再読み込みしてください。'
            }
            if ($Operation -eq 'saveKnowledge') {
                if (-not $inputData.edit) { throw '編集内容がありません。' }
                $inputData.kind = 'save'
            }
            $command = 'run'
            $arguments = @()
            switch ($inputData.kind) {
                save { if ($Operation -ne 'saveKnowledge') { throw '不正な操作です。' } }
                catalog { if ($Operation -ne 'knowledge') { throw '不正な操作です。' } }
                all {}
                category {
                    if (-not $inputData.name) { throw 'Categoryを指定してください。' }
                    $arguments = @("--category=$($inputData.name)")
                }
                concept {
                    if (-not $inputData.name) { throw 'Conceptを指定してください。' }
                    $command = 'reverse'
                    $arguments = @("--concept=$($inputData.name)")
                }
                { $_ -cin 'monthly','weekly' } {
                    if (-not $inputData.period) { throw '期間を指定してください。' }
                    $command = $inputData.kind
                    $arguments = @("--period=$($inputData.period)")
                }
                default { throw '集約の種類が不正です。' }
            }
            if ($Operation -ne 'aggregate') {
                $command = 'knowledge'
                $arguments = @("--request=$(ConvertTo-Json $inputData -Compress)")
            }
            $response = Invoke-MdhAggregate -Operation $command -Arguments $arguments -WorkingDirectory $context.Root -Raw -Context $context
            if (-not $response) { throw '集約結果を確認できません。' }
            $report = $response.result
            $result.detail = $response.diagnostics.message -join [Environment]::NewLine
            if ($Operation -eq 'aggregate') {
                $result.status = switch ($response.exit_code) { 0 {'success'} 1 {'partial'} default {'failure'} }
                $notice = Format-MdhGuiAggregateWarnings $report.warnings
                $lines = @(foreach ($item in $report.concepts) {
                    $state = if (-not $item.topics) { '該当なし' } elseif ($item.changed) { '更新' } else { '変更なし' }
                    "$($item.name) | $($item.topics) Topic | $state"
                })
                $label = if ($report.period) { "$($report.period.key) | $($report.topic_count) Topic" }
                    else { "$($lines.Count) Concept" }
                $result.summary = "集約 | $label | $($notice.summary)"
                $result.detail = (@($result.detail) + $lines + $notice.details -join [Environment]::NewLine).Trim()
                $result.data = $report
            }
            elseif ($response.exit_code) { throw $result.detail }
            elseif ($Operation -in 'knowledge','saveKnowledge') {
                $result.data = @{ groups=$report.groups; configHash=$context.ConfigHash }
                if ($Operation -eq 'saveKnowledge') {
                    $result.data.configHash = $report.hash
                    $result.summary = if ($report.changed) { '設定を保存しました。必要に応じて再集約してください。' } else { '設定に変更はありません。' }
                }
            }
            else {
                if (-not $report.path) { throw '生成済みファイルを確認できません。' }
                Open-IfExist -Path $report.path -RequireCode
                $result.summary = '生成済みファイルを開きました。'
            }
        }
        searchOptions {
            . (Join-Path $PSScriptRoot 'GuiRunner.ps1')
            $result.store = (Get-MdhDbSettings $context).Store
            $result.dbStamp = Get-MdhGuiDbStamp $result.store
            $response = Invoke-MdhDbCommand -Operation 'search-options' -Context $context -Arguments @(
                "--config=$($context.ConfigPath)", "--expected-config-hash=$($context.ConfigHash)"
            )
            if ((Get-MdhConfigContext).ConfigHash -cne $context.ConfigHash) {
                throw '候補取得中にConfigが変更されました。'
            }
            $result.status = if ($response.exit_code -or $response.diagnostics.Count) { 'warning' } else { 'success' }
            $result.summary = if ($result.status -eq 'warning') { '一部の候補を取得できません。手入力できます。' }
                else { '候補を更新しました。' }
            $result.detail = $response.diagnostics.message -join [Environment]::NewLine
            # Use the CLI-validated names; Category is display metadata only.
            $groups = @(foreach ($group in $context.Config.categories.PSObject.Properties) {
                $names = @($group.Value.concepts.PSObject.Properties.Name | Where-Object { $_ -and $_ -cin $response.result.concepts })
                if ($names.Count) { @{name=$group.Name; names=$names} }
            })
            $result.data = @{types=$response.result.types; concepts=$response.result.concepts; groups=$groups; configHash=$context.ConfigHash}
        }
        search {
            $options = @{ Raw = $true; Scope = $inputData.scope; Limit = 20 }
            foreach ($name in 'query','from','to','type','concept','includeStale','related','kind') {
                if ($inputData.Contains($name)) { $options[$name] = $inputData[$name] }
            }
            $roots = Get-MdhGuiSearchRoots $context
            . (Join-Path $PSScriptRoot 'GuiRunner.ps1')
            $rootIds = @{}
            foreach ($source in $roots.Keys) {
                try { $rootIds[$source] = Get-MdhGuiRootIdentity $roots[$source] }
                catch { $rootIds[$source] = 'unavailable' }
            }
            $response = Invoke-MdhSearch -Options $options -Context $context
            foreach ($source in $roots.Keys) {
                try {
                    if (-not [string]::Equals($rootIds[$source], (Get-MdhGuiRootIdentity $roots[$source]), [StringComparison]::Ordinal)) { $rootIds[$source] = 'unavailable' }
                }
                catch { $rootIds[$source] = 'unavailable' }
            }
            $result.status = if ($response.exit_code -eq 0) { 'success' }
                elseif ($response.status -eq 'partial') { 'partial' } else { 'failure' }
            $result.summary = '検索が終了しました。'
            $result.data = @{ response = $response; conditions = $inputData; roots = $roots; rootIds = $rootIds }
        }
        { $_ -cin 'openSearchResult','openSearchLink' } {
            if ($inputData.source -cnotin 'daily','quicknotes' -or
                $inputData.hash -cnotmatch '\A[0-9a-f]{64}\z' -or
                [IO.Path]::IsPathRooted($inputData.path) -or
                [IO.Path]::GetExtension($inputData.path) -ine '.md') { throw '原文の参照情報が不正です。' }
            $parts = $inputData.path -split '[\\/]'
            if ($parts -match '(?:[. ]$|[:<>|"*?\x00-\x1f]|^(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\.|$))' -or
                $parts -contains '') { throw '原文が設定ルート外または不適格です。' }
            $root = (Get-MdhGuiSearchRoots $context)[$inputData.source]
            if (-not [string]::Equals($root, $inputData.searchRoot, [StringComparison]::OrdinalIgnoreCase)) {
                throw '検索時から保存先が変更されています。再検索してください。'
            }
            $path = [IO.Path]::GetFullPath((Join-Path $root $inputData.path))
            $relative = [IO.Path]::GetRelativePath($root,$path)
            if ([IO.Path]::IsPathRooted($relative) -or $relative -eq '..' -or $relative.StartsWith('..' + [IO.Path]::DirectorySeparatorChar) -or
                $relative -match '[:<>|"*?\x00-\x1f]') { throw '原文が設定ルート外または不適格です。' }
            . (Join-Path $PSScriptRoot 'GuiRunner.ps1')
            $id = Get-MdhGuiRootIdentity $root
            if (-not [string]::Equals($id, $inputData.rootId, [StringComparison]::Ordinal)) {
                throw '検索時の保存先と同一であることを確認できません。再検索してください。'
            }
            $entry = $root
            foreach ($part in $parts) {
                $entry = [IO.Path]::Combine($entry, $part)
                if ([IO.File]::GetAttributes($entry) -band [IO.FileAttributes]::ReparsePoint) {
                    throw '原文のパスにリンクがあります。'
                }
            }
            $line = 0
            $stream = [IO.File]::OpenRead($path)
            try {
                $resolved = $id.Split('|',2)[1]
                $guid = $resolved.StartsWith('\\?\Volume{',[StringComparison]::OrdinalIgnoreCase)
                $expected = [IO.Path]::Combine($resolved, $relative)
                if (-not [string]::Equals([MdhSearchPath]::FinalPath($stream.SafeFileHandle,$guid), $expected, [StringComparison]::Ordinal)) {
                    throw '原文の実パスが保存先と一致しません。'
                }
                $buffer = [IO.MemoryStream]::new()
                try { $stream.CopyTo($buffer); $bytes = $buffer.ToArray() }
                finally { $buffer.Dispose() }
            }
            finally { $stream.Dispose() }
            if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ieq $inputData.hash) {
                $line = $inputData.line
                if ($line -gt ([regex]::Matches([Text.Encoding]::UTF8.GetString($bytes), '\r\n|\r|\n').Count + 1)) {
                    throw '指定行が原文の範囲外です。'
                }
            } else {
                if ($Operation -eq 'openSearchLink') { throw '原文が変更されています。再検索してください。' }
                $result.status = 'warning'
                $result.summary = '索引取得時と原文の一致を確認できないため、行指定なしで開きました。'
            }
            if ($Operation -eq 'openSearchLink') {
                $link = @{ start=$inputData.start; stop=$inputData.stop; target=$inputData.target; resource_kind=$inputData.resourceKind }
                Open-MdhSearchLink -Source $inputData.source -Path $inputData.path -Hash $inputData.hash -Link $link -Context $context
                $result.summary = 'リンクを開きました。'
            } else { Open-IfExist -Path $path -RequireCode -LineNumber $line }
            $result.detail = $path
        }
        config {
            $result.summary = '設定を読み込みました。'
            $links = if ($context.Config.daily.update_links -eq $false) { '無効' } else { '有効' }
            $outlook = if (Test-MdhOutlookEnabled $context.Config.daily.outlook_enabled) { '有効' } else { '無効' }
            $result.detail = "日報リンク更新: $links" + [Environment]::NewLine + "Classic Outlook予定取得: $outlook"
        }
        daily {
            $options = @{
                Context = $context; DateText = $date
                NoOpen = $true; SaveResultForStartup = [ref]$save; WarningVariable = 'warnings'
            }
            if ($inputData.previous) { $options.Prev = $true }
            Start-MdhDaily @options | Out-Null
            $result.summary = switch ($save.SaveState) {
                Created { '日報を作成しました。' }
                Updated { '日報を更新しました。' }
                Unchanged { '日報は変更なしでした。' }
                default { '日報の処理をスキップしました。' }
            }
            if ($null -eq $save) { $result.status = 'skipped' }
            $result.detail = if ($save.TargetDate) { "対象日: $($save.TargetDate)" } else { "基準日: $date" }
            $result.data = $save
        }
        start {
            $options = @{ NoOpen = [bool]$inputData.noOpen; SkipDb = [bool]$inputData.skipDb; Result = [ref]$save }
            $options.Profile = [bool]$inputData.profile
            $options.ProfileDetail = [bool]$inputData.profileDetail
            Invoke-MdhStartup @options -WarningVariable warnings -InformationVariable startupInfo 6>$null
            $result.data = $save
            $result.status = if ($save.Daily.Status -eq 'ERROR') { 'failure' }
                elseif ('ERROR' -in @($save.Todo.Status,$save.Database.Status,$save.Open.Status)) { 'partial' }
                elseif ('WARN' -in @($save.Daily.Status,$save.Todo.Status,$save.Database.Status,$save.Aggregate.Status,$save.Open.Status)) { 'warning' }
                else { 'success' }
            $result.summary = 'mdstartの処理が終了しました。'
            $detailLines = @(
                "基準日: $($save.Date)"
                "Daily: $($save.Daily.Status) $($save.Daily.Save)"
                "TODO: $($save.Todo.Status) $(Format-MdhTodoCounts $save.Todo.Counts)"
                if ($save.Database.Stages) {
                    $db = $save.Database.Stages
                    "DB Status: $($db.Status)"
                    if ($db.Operation) { "DB $($db.Operation): $($db.Outcome)" }
                    if ($null -ne $db.Failed) { "同期失敗 $($db.Failed) 件、不在 $($db.Missing) 件" }
                } else { "DB: $($save.Database.Outcome)" }
                "Auto Aggregate: $($save.Aggregate.Status) $($save.Aggregate.Outcome)"
                "VS Code: $($save.Open.Status)"
                if ($options.Profile -or $options.ProfileDetail) {
                    $lines = @($startupInfo | ForEach-Object { $_.ToString() })
                    $first = [Array]::LastIndexOf($lines, '[Performance Profile]')
                    if ($first -ge 0) { $lines[$first..($lines.Count - 1)] }
                }
            )
            $result.detail = $detailLines -join [Environment]::NewLine
        }
        todo {
            Update-MdhTodo -Context $context -NoOpen -SummaryForStartup ([ref]$save) -WarningVariable warnings
            $result.data = $save
            $result.detail = [string](Format-MdhTodoCounts $save)
        }
        updateLinks {
            Update-MdhQuickLinks -Context $context -Result ([ref]$save) -WarningVariable warnings
            $result.data = $save
            $result.detail = "保存結果: $save"
        }
        { $_ -cin 'files', 'links' } {
            foreach ($item in (Get-MdhGuiListResult $Operation $context $date).GetEnumerator()) {
                $result[$item.Key] = $item.Value
            }
        }
        lists {
            $result.data = @{
                files = Get-MdhGuiListResult files $context $date
                links = Get-MdhGuiListResult links $context $date
            }
        }
        launchLink {
            $path = Get-MdhQuickLinksPath -Context $context
            $links = Read-MdhQuickLinks -Path $path
            if ($null -eq $links) {
                $result.status = 'warning'
                $result.summary = '登録ファイルがありません。PowerShellで mdopen を実行してください。'
                $result.detail = $path
                break
            }
            if ($inputData.index -isnot [long] -or $inputData.index -ge $links.Entries.Count) {
                throw '登録が変更されました。一覧を再読み込みしてください。'
            }
            $entry = $links.Entries[$inputData.index]
            if ($entry.Issue -or $entry.Name -cne $inputData.name -or $entry.Targets[0] -cne $inputData.target) {
                throw '登録が無効または変更されています。一覧を再読み込みしてください。'
            }
            Invoke-MdhQuickLinkTarget -Target $entry.Targets[0] -Directory ([IO.Path]::GetDirectoryName($path))
            $result.summary = '登録リンクの起動を要求しました。'
        }
        default {
            $path = switch ($Operation) {
                openDaily { Get-MdhDailyPath -Context $context -DateText $date }
                openPrevious {
                    $previous = Get-MdhLastDailyDate -Context $context -BeforeDate $today
                    if ($previous) { Get-MdhDailyPath -Context $context -DateText $previous }
                }
                openTodo { Get-MdhTodoPath -Context $context }
                editLinks { Get-MdhQuickLinksPath -Context $context }
                openNote {
                    $name = $inputData.name
                    if ([string]::IsNullOrEmpty($name) -or [IO.Path]::GetFileName($name) -cne $name -or
                        $name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or [IO.Path]::GetExtension($name) -ine '.md') { throw 'Markdownファイル名が不正です。' }
                    $note = Get-Item -LiteralPath (Join-Path $context.Config.paths.quicknotes $name) -Force
                    if ($note.LinkType -or $note.PSIsContainer) { throw '通常のMarkdownファイルを指定してください。' }
                    $note.FullName
                }
            }
            if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) {
                $result.status = 'skipped'
                $result.summary = '対象ファイルは存在しません。'
                $result.detail = [string]$path
                break
            }
            Open-IfExist -Path $path -RequireCode
            $result.summary = 'VS Codeに表示を要求しました。'
            $result.detail = $path
        }
    }
    if ($result.status -eq 'success' -and $warnings.Count) { $result.status = 'warning' }
    if ($ProfileMode) { [Console]::Error.WriteLine(('PROFILE 既存処理 {0:F0} ms' -f ($watch.Elapsed.TotalMilliseconds - $initialized))) }
}
catch {
    if ($Operation -eq 'mdcopy' -or $_.Exception.Data['MdhResponseLost']) { exit 1 }
    $result.status = if ($save) { 'partial' } else { 'failure' }
    $result.summary = if ($save) { '一部の処理が完了した可能性があります。再実行前に対象ファイルを確認してください。' }
        else { '処理を完了できませんでした。' }
    $result.detail = $_.Exception.Message
    if ($Operation -eq 'daily' -and $save) {
        $result.data = $save
        if ($save.TargetDate) {
            $result.detail += [Environment]::NewLine + "対象日: $($save.TargetDate) ($($save.SaveState))"
        }
    }
}
if ($warnings.Count) { $result.detail = ($result.detail, ($warnings -join [Environment]::NewLine) -join [Environment]::NewLine).Trim() }
if ($VerboseMode) { [Console]::Error.WriteLine("VERBOSE 結果: $($result.status)") }
[Console]::Out.WriteLine((ConvertTo-Json -InputObject $result -Depth 20 -Compress))
