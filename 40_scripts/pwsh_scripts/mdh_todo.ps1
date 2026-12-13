# todo.md の設定パスを解決し、絶対パスを取得する。
function Get-MdhTodoPath {
    [CmdletBinding()]
    param($Context)

    if (-not $Context.Config -or -not $Context.Config.todo) {
        throw 'config.todo が初期化されていません。MDH の初期化を実行してください。'
    }

    $mdhRoot = if (-not [string]::IsNullOrWhiteSpace([string]$Context.Root)) {
        [System.IO.Path]::GetFullPath([string]$Context.Root)
    }
    elseif (-not [string]::IsNullOrWhiteSpace([string]$Context.Config.paths.MDH_root)) {
        [System.IO.Path]::GetFullPath([string]$Context.Config.paths.MDH_root)
    }
    else {
        throw 'MDH のルートパスが初期化されていません。'
    }

    $todoFile = [string]$Context.Config.todo.file
    if ([string]::IsNullOrWhiteSpace($todoFile)) {
        $todoFile = '{quicknotes}\00_TODO.md'
    }

    $pathValues = @{
        MDH_root = $mdhRoot
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Context.Config.paths.quicknotes)) {
        $pathValues.quicknotes = [string]$Context.Config.paths.quicknotes
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Context.Config.paths.daily)) {
        $pathValues.daily = [string]$Context.Config.paths.daily
    }

    $resolved = Expand-MdhPathPlaceholders -Value $todoFile -PathValues $pathValues -Setting 'todo.file'

    if (-not [System.IO.Path]::IsPathRooted($resolved)) {
        $resolved = Join-Path $mdhRoot $resolved
    }

    return [System.IO.Path]::GetFullPath($resolved)
}

function Read-MdhTodoTextFile {
    param([string]$Path, [System.Collections.IDictionary]$ProfileDetail)

    $timer = if ($ProfileDetail) { [System.Diagnostics.Stopwatch]::StartNew() }
    if ($ProfileDetail) { $ProfileDetail.TodoFileReads++ }
    try {
        return Read-MdhTextFile -Path $Path
    }
    finally {
        if ($timer) {
            $timer.Stop()
            $ProfileDetail.TodoFileReadMs += $timer.Elapsed.TotalMilliseconds
        }
    }
}

function Write-MdhTodoTextFile {
    param(
        [string]$Path,
        [string]$Content,
        [switch]$CreateNew,
        [switch]$Utf8Bom,
        [string]$ExpectedHash,
        [System.Collections.IDictionary]$ProfileDetail
    )

    $timer = if ($ProfileDetail) { [System.Diagnostics.Stopwatch]::StartNew() }
    if ($ProfileDetail) { $ProfileDetail.TodoFileWrites++ }
    try {
        Write-MdhTextFile -Path $Path -Content $Content -CreateNew:$CreateNew `
            -Utf8Bom:$Utf8Bom -ExpectedHash $ExpectedHash
    }
    finally {
        if ($timer) {
            $timer.Stop()
            $ProfileDetail.TodoFileWriteMs += $timer.Elapsed.TotalMilliseconds
        }
    }
}

# ルーティンファイルの設定パスを絶対パスに解決する。
function Get-MdhTodoRoutinePath {
    [CmdletBinding()]
    param($Context)

    $mdhRoot = if (-not [string]::IsNullOrWhiteSpace([string]$Context.Root)) {
        [System.IO.Path]::GetFullPath([string]$Context.Root)
    }
    elseif (-not [string]::IsNullOrWhiteSpace([string]$Context.Config.paths.MDH_root)) {
        [System.IO.Path]::GetFullPath([string]$Context.Config.paths.MDH_root)
    }
    else {
        throw 'MDH のルートパスが初期化されていません。'
    }

    $routineFile = [string]$Context.Config.todo.routine_file
    if ([string]::IsNullOrWhiteSpace($routineFile)) {
        $routineFile = '50_settings\templates\TodoRoutine.md'
    }

    if (-not [System.IO.Path]::IsPathRooted($routineFile)) {
        $routineFile = Join-Path $mdhRoot $routineFile
    }

    return [System.IO.Path]::GetFullPath($routineFile)
}

# Markdown本文を行単位に分割し、改行コードとともに返す。
function ConvertTo-MdhTodoLines {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Content
    )

    $endings = [regex]::Matches($Content, '\r\n|\n|\r')
    return [pscustomobject]@{
        Lines   = [string[]][regex]::Split($Content, '\r\n|\n|\r')
        Offsets = @(0; foreach ($ending in $endings) { $ending.Index + $ending.Length }; $Content.Length)
        Endings = $endings
    }
}

# 元の行境界で部分置換し、新規行には直近の既存改行を使う。
function Edit-MdhTodoLines {
    param([string]$Content, $Document, [int]$Start, [int]$Count = 0, [string[]]$Lines = @())

    $from = $Document.Offsets[$Start]
    $to = $Document.Offsets[$Start + $Count]
    $replacement = ''
    if ($Lines.Count) {
        $endingIndex = [Math]::Min($Start - 1, $Document.Endings.Count - 1)
        $newline = if ($Document.Endings.Count) { $Document.Endings[[Math]::Max(0, $endingIndex)].Value } else { [Environment]::NewLine }
        $replacement = $Lines -join $newline
        if ($Start + $Count -lt $Document.Lines.Count) {
            $replacement += $newline
        }
        elseif ($Start -eq $Document.Lines.Count -and $Content.Length) {
            $replacement = $newline + $replacement
        }
    }
    return $Content.Remove($from, $to - $from).Insert($from, $replacement)
}

# Markdownのチェックボックス行を解析し、完了状態とタスク内容を取得する。
function ConvertFrom-MdhTodoCheckbox {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Line
    )

    if ($Line -notmatch '^(?<indent>[ \t]*)(?:[-*+]|\d+[.)])[ \t]+\[(?<state>[ xX])\][ \t]+(?<text>.*?)[ \t]*$') {
        return $null
    }

    $taskText = [string]$Matches.text
    if ([string]::IsNullOrWhiteSpace($taskText)) {
        return $null
    }

    return [pscustomobject]@{
        IsComplete = $Matches.state -match '[xX]'
        Text       = $taskText.Trim()
    }
}

# ルーティン定義ファイルからタスク一覧を取得する。
function Get-MdhTodoRoutineTasks {
    [CmdletBinding()]
    param($Context, [System.Collections.IDictionary]$ProfileDetail)

    $legacyRoutines = $Context.Config.todo.PSObject.Properties['routines']
    if ($legacyRoutines -and @($legacyRoutines.Value).Count -gt 0) {
        Write-Warning 'config.todo.routines は使われません。項目を routine_file のMarkdownファイルへ移してください。'
    }

    $routinePath = Get-MdhTodoRoutinePath -Context $Context
    if (-not (Test-Path -LiteralPath $routinePath -PathType Leaf)) {
        Write-Warning "ルーティンファイルがありません。ルーティンの反映をスキップします: $routinePath"
        return @()
    }

    $routineContent = (Read-MdhTodoTextFile -Path $routinePath -ProfileDetail $ProfileDetail).Content
    foreach ($block in @(Get-MdhTodoBlocks -Content $routineContent)) {
        if ($block.IsSafe -and -not $block.Suffix) { $block.Text }
    }
}

# 指定日以前に存在する最新の日報を取得する。
function Get-MdhLatestTodoDaily {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$BeforeOrOnDate,
        $Context,
        [System.Collections.IDictionary]$ProfileDetail,
        [string[]]$DailyDates
    )

    $existingDates = if ($PSBoundParameters.ContainsKey('DailyDates') -and $DailyDates -is [array]) {
        @($DailyDates)
    }
    else {
        @(Get-MdhExistingDailyDates -Context $Context -ProfileDetail $ProfileDetail)
    }
    $latestDate = @($existingDates |
        Where-Object { $_ -le $BeforeOrOnDate } |
        Sort-Object -Descending |
        Select-Object -First 1)

    if ($latestDate.Count -eq 0) {
        return $null
    }

    $dateText = [string]$latestDate[0]
    return [pscustomobject]@{
        DateText = $dateText
        Path     = Get-MdhDailyPath -Context $Context -DateText $dateText -ProfileDetail $ProfileDetail
    }
}

function Get-MdhDailyTodoSyntax {
    param([string]$Content)

    $syntax = Get-MdhMarkdownSyntax -Content $Content
    if ($syntax -notmatch '(?m)^ {2,3}#{1,2}[ \t]+') { return $syntax }

    # List-owned lines can look like section headings in a line-based scan.
    $document = ConvertTo-MdhTodoLines -Content $Content
    $masked = [Text.StringBuilder]::new($syntax)
    foreach ($block in @(Get-MdhTodoBlocks -Content $Content -History)) {
        for ($index = $block.LineIndex + 1; $index -le $block.Last; $index++) {
            $line = $document.Lines[$index]
            if ($line -match '^ {2,3}#{1,2}[ \t]+') {
                $offset = $document.Offsets[$index]
                $null = $masked.Remove($offset, $line.Length).Insert($offset, (' ' * $line.Length))
            }
        }
    }
    return $masked.ToString()
}

function Get-MdhDailyTodoRegion {
    param([string]$Syntax)

    $automationHeadings = [regex]::Matches($Syntax, '(?m)^[ ]{0,3}#[ \t]+🤖[ \t]+自動入力(?:[ \t]+#+)?[ \t]*\r?$')
    if ($automationHeadings.Count -ne 1) {
        return
    }

    $automation = $automationHeadings[0]
    $nextH1 = [regex]::new('(?m)^[ ]{0,3}#[ \t]+').Match($Syntax, $automation.Index + $automation.Length)
    $automationEnd = if ($nextH1.Success) { $nextH1.Index } else { $Syntax.Length }
    $children = $Syntax.Substring($automation.Index, $automationEnd - $automation.Index)
    $doneHeadings = [regex]::Matches($children, '(?m)^[ ]{0,3}##[ \t]+done(?:[ \t]+#+)?[ \t]*(?<newline>\r?\n|\z)')
    if ($doneHeadings.Count -ne 1) {
        return
    }

    $done = $doneHeadings[0]
    $start = $automation.Index + $done.Index + $done.Length
    $nextH2 = [regex]::new('(?m)^[ ]{0,3}##[ \t]+').Match($Syntax, $start)
    $end = if ($nextH2.Success -and $nextH2.Index -lt $automationEnd) {
        $nextH2.Index
    }
    else {
        $automationEnd
    }

    return [pscustomobject]@{
        Start = $start
        End = $end
        NewLine = $done.Groups['newline'].Value
        AutomationStart = $automation.Index
        AutomationEnd = $automationEnd
    }
}

function Get-MdhLegacyTodoHistory {
    param([string]$Syntax, $Region)

    $h1Pattern = [regex]::new('(?m)^[ ]{0,3}#[ \t]+')
    foreach ($heading in [regex]::Matches($Syntax, '(?m)^[ ]{0,3}#{1,2}[ \t]+✅[ \t]*やったこと(?:[ \t]+#+)?[ \t]*\r?$')) {
        if ($Region -and $heading.Index -ge $Region.AutomationStart -and
            $heading.Index -lt $Region.AutomationEnd) {
            continue
        }
        # Include sibling H2 headings because legacy TODO could insert an H2 after an H2 work heading.
        $start = $heading.Index + $heading.Length
        $next = $h1Pattern.Match($Syntax, $start)
        $end = if ($next.Success) { $next.Index } else { $Syntax.Length }
        $Syntax.Substring($start, $end - $start)
    }
}

# 日報に記録済みのルーティンタスクを取得する。
function Get-MdhRecordedRoutineTasks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DailyContent,

        [Parameter(Mandatory)]
        [string]$DateText
    )

    $recorded = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $syntax = Get-MdhDailyTodoSyntax -Content $DailyContent
    $region = Get-MdhDailyTodoRegion -Syntax $syntax
    $history = @(Get-MdhLegacyTodoHistory -Syntax $syntax -Region $region)
    if ($region) {
        $history += $syntax.Substring($region.Start, $region.End - $region.Start)
    }
    foreach ($line in [regex]::Split(($history -join "`n"), '\r\n|\n|\r')) {
        if ($line -match '^[-*+][ \t]+\[TODO (?<date>\d{4}-\d{2}-\d{2})\][ \t]+ルーティン:[ \t]*(?<task>.*?)[ \t]*$' -and
            $Matches.date -eq $DateText) {
            $recorded.Add(([string]$Matches.task).Trim()) | Out-Null
        }
    }

    return @($recorded)
}

# todo.mdのルーティンセクションに未登録のルーティンタスクを追加する。
function Update-MdhTodoRoutineSection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Content,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$RoutineTasks,

        [AllowEmptyCollection()]
        [string[]]$RecordedRoutineTasks = @(),

        [ref]$AddedCount
    )

    $document = ConvertTo-MdhTodoLines -Content $Content
    $openBlock = $false
    $syntax = [regex]::Split((Get-MdhMarkdownSyntax -Content $Content -HasOpenBlock ([ref]$openBlock)), '\r\n|\n|\r')
    if ($openBlock) {
        Write-Warning 'todo.md に閉じていないMarkdownブロックがあるため、ルーティンを更新しません。'
        return $Content
    }

    $routineHeaders = @()
    $legacyHeadings = @()
    $presentTasks = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    for ($index = 0; $index -lt $syntax.Count; $index++) {
        $line = $syntax[$index]
        if ($line -match '^###[ \t]+(?:ルーティン|やること)(?:[ \t]+#+)?[ \t]*$') {
            $legacyHeadings += $index
            $line = $line.Substring(1)
            $syntax[$index] = $line
        }
        if ($line -match '^##[ \t]+ルーティン(?:[ \t]+#+)?[ \t]*$') {
            $routineHeaders += $index
        }
    }
    foreach ($block in @(Get-MdhTodoBlocks -Content $Content)) {
        $null = $presentTasks.Add($block.Text)
    }
    if ($routineHeaders.Count -gt 1) {
        Write-Warning 'todo.md のルーティン見出しが複数あるため、ルーティンを追加しません。'
        return $Content
    }

    foreach ($task in $RecordedRoutineTasks) { $null = $presentTasks.Add($task.Trim()) }
    $newTasks = foreach ($task in $RoutineTasks) {
        $normalized = $task.Trim()
        if ($normalized -and $presentTasks.Add($normalized)) { "- [ ] $normalized" }
    }
    if ($AddedCount) { $AddedCount.Value = if ($null -eq $newTasks) { 0 } else { @($newTasks).Count } }
    if ($routineHeaders.Count -eq 0) {
        $insertIndex = $document.Lines.Count
        $newTasks = @(
            if (-not [string]::IsNullOrWhiteSpace($document.Lines[-1])) { '' }
            '## ルーティン'
            $newTasks
        )
    }
    else {
        if (-not $newTasks) { return $Content }

        $routineStart = $routineHeaders[0]
        $insertIndex = $syntax.Count
        for ($index = $routineStart + 1; $index -lt $syntax.Count; $index++) {
            if ($syntax[$index] -match '^ {0,3}#{1,2}[ \t]+') {
                $insertIndex = $index
                break
            }
        }
        while ($insertIndex -gt $routineStart + 1 -and
            [string]::IsNullOrWhiteSpace($document.Lines[$insertIndex - 1])) {
            $insertIndex--
        }
        if ($insertIndex -gt $routineStart + 1) { $newTasks = @('') + @($newTasks) }
    }

    $updated = Edit-MdhTodoLines -Content $Content -Document $document -Start $insertIndex -Lines $newTasks
    $insertedLength = $updated.Length - $Content.Length
    for ($index = $legacyHeadings.Count - 1; $index -ge 0; $index--) {
        $heading = $legacyHeadings[$index]
        $offset = $document.Offsets[$heading]
        if ($heading -ge $insertIndex) { $offset += $insertedLength }
        $updated = $updated.Remove($offset, 1)
    }
    return $updated
}

# リスト項目の本文開始列を基準に所属を判定し、原文の範囲を返す。
function Get-MdhTodoBlocks {
    param([AllowEmptyString()][string]$Content, [switch]$History, [switch]$BodyOnly)

    $document = ConvertTo-MdhTodoLines -Content $Content
    $open = $false
    $syntax = [regex]::Split((Get-MdhMarkdownSyntax -Content $Content -BodyOnly:$BodyOnly -HasOpenBlock ([ref]$open)), '\r\n|\n|\r')
    $section = 'その他'
    $blocks = [Collections.Generic.List[object]]::new()
    $columns = [Collections.Generic.List[int]]::new()
    $block = $null
    $quickLinks = $false
    $fence = @{ Inside = $false; Character = ''; Length = 0 }
    $fenceColumn = 0
    $comment = $false
    $blank = $false
    for ($index = 0; $index -lt $syntax.Count; $index++) {
        $line = $document.Lines[$index]
        if ([string]::IsNullOrWhiteSpace($line)) { $blank = $true; continue }
        $indent = [regex]::Match($line, '^ *').Length
        $masked = [string]::IsNullOrWhiteSpace($syntax[$index])
        if ($comment) {
            if ($indent -lt $block.Column) { $block.IsSafe = $false; break }
            $comment = -not $line.Contains('-->')
            $block.Last = $index
            $blank = $false
            continue
        }
        if ($fence.Inside) {
            if ($indent -lt $fenceColumn) { $block.IsSafe = $false; break }
            $null = Test-MdhMarkdownFenceLine -Line $line.Substring($fenceColumn) -State $fence
            $block.Last = $index
            $blank = $false
            continue
        }
        if (-not $masked -and $line -match '^ {0,3}<!-- MDH:QUICKLINKS:(START|END) -->[ \t]*$') {
            $quickLinks = $Matches[1] -eq 'START'
            $block = $null
            $columns.Clear()
            continue
        }
        if ($quickLinks) { continue }
        if (-not $masked -and $line -match '^ *(?:[-*+]|[0-9]+[.)])? *\t') {
            if ($block) { $block.IsSafe = $false }
            elseif (-not $columns.Count) { $columns.Add($indent + 2) }
            continue
        }
        $item = [regex]::Match($syntax[$index], '^(?<indent> *)(?<marker>[-*+]|[0-9]{1,9}[.)])(?:(?<padding> +)(?<body>\S.*)| *)$')
        while ($columns.Count -and $indent -lt $columns[$columns.Count - 1] -and ($item.Success -or $block)) {
            $columns.RemoveAt($columns.Count - 1)
        }
        if ($block -and $indent -ge $block.Column) {
            $column = $block.Column
            if ($columns.Count) { $column = $columns[$columns.Count - 1] }
            $relative = $indent - $column
            if (-not $masked -and $line -match '^[ ]+#{1,6}[ 	]+') { $block.IsSafe = $false }
            $block.Last = $index
            if ($relative -ge 0 -and $relative -lt 4) {
                if (Test-MdhMarkdownFenceLine -Line $line.Substring($column) -State $fence) {
                    $fenceColumn = $column
                }
                elseif (($line -replace '<!--.*?-->', '').Contains('<!--')) {
                    $comment = $true
                }
                elseif ($item.Success) {
                    $padding = $item.Groups['padding'].Length
                    if ($padding -le 4) {
                        $checkbox = ConvertFrom-MdhTodoCheckbox -Line $line
                        if ($checkbox -and -not $checkbox.IsComplete) { $block.IsComplete = $false }
                    }
                    $bodyPadding = if ($padding -ge 1 -and $padding -le 4) { $padding } else { 1 }
                    $columns.Add($indent + $item.Groups['marker'].Length + $bodyPadding)
                    if ($item.Groups['body'].Value -match '^(?:`{3,}|~{3,}|<!--|<[A-Za-z])') { $block.IsSafe = $false }
                }
                elseif ($line.Substring($indent) -match '^<(?:/?[A-Za-z][A-Za-z0-9-]*(?:[ \t/>]|$)|[!?])' -and $line.Substring($indent) -notmatch '^<!--') {
                    $block.IsSafe = $false
                }
            }
            $blank = $false
            continue
        }
        if ($block -and -not $item.Success -and -not $blank -and -not $masked -and
            $line -notmatch '^ {0,3}(?:#{1,6}[ \t]+|>|(?:-(?:[ \t]*-){2,}|\*(?:[ \t]*\*){2,}|_(?:[ \t]*_){2,})[ \t]*$)') {
            $block.IsSafe = $false
        }
        $block = $null
        if ($masked) {
            if (-not $columns.Count -and $line -match '^ {0,3}(?:[-*+]|[0-9]{1,9}[.)]) +.*<!--') {
                # A comment may hide the parent line from the syntax mask.
                # Keep indented items under that parent out of the root scan.
                $columns.Add($indent + 2)
            }
            continue
        }
        if ($syntax[$index] -match '^ {0,3}#{1,6}[ \t]+(?<heading>.+?)[ \t]*#*[ \t]*$') {
            $section = [string]$Matches.heading
        }
        if (-not $item.Success) {
            if ($blank -or $line -match '^ {0,3}#{1,6}[ \t]+') { $columns.Clear() }
            continue
        }
        $blank = $false
        if ($columns.Count -or $indent -ge 4) { continue }
        $padding = $item.Groups['padding'].Length
        $bodyPadding = if ($padding -ge 1 -and $padding -le 4) { $padding } else { 1 }
        $columns.Add($indent + $item.Groups['marker'].Length + $bodyPadding)
        if ($padding -gt 4) { continue }
        $checkbox = if ($History) {
            if ($line -cmatch '^- \[TODO (?<date>[0-9]{4}-[0-9]{2}-[0-9]{2})\] \S.*: .*\S[ \t]*$') {
                $date = [datetime]::MinValue
                if ([datetime]::TryParseExact($Matches.date, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::None, [ref]$date)) {
                    @{ Text = $line.TrimEnd(); IsComplete = $true }
                }
            }
        }
        else { ConvertFrom-MdhTodoCheckbox -Line $line }
        if ($checkbox) {
            # Only move to the canonical Daily marker if the original body
            # column is compatible with it. Singleton tasks retain legacy syntax.
            $block = [pscustomobject]@{
                LineIndex = $index; Last = $index; Column = $columns[0]; Section = $section
                Text = $checkbox.Text; IsComplete = $checkbox.IsComplete; IsSafe = $true
                Suffix = ''
            }
            $blocks.Add($block)
        }
    }
    if (($fence.Inside -or $comment) -and $block) { $block.IsSafe = $false }
    foreach ($itemBlock in $blocks) {
        if ($itemBlock.Last -gt $itemBlock.LineIndex) {
            $start = $document.Offsets[$itemBlock.LineIndex + 1]
            $end = $document.Offsets[$itemBlock.Last] + $document.Lines[$itemBlock.Last].Length
            $itemBlock.Suffix = $document.Endings[$itemBlock.LineIndex].Value + $Content.Substring($start, $end - $start)
            if ($itemBlock.Column -ne 2) { $itemBlock.IsSafe = $false }
        }
        if ($open -or $quickLinks) { $itemBlock.IsSafe = $false }
        $itemBlock
    }
}

function Get-MdhTodoCompletedTasks {
    param([AllowEmptyString()][string]$Content)

    foreach ($block in @(Get-MdhTodoBlocks -Content $Content)) {
        if (-not $block.IsComplete) { continue }
        if ($block.IsSafe) { $block }
        else { Write-Warning "TODO の $($block.LineIndex + 1) 行目は複数行の所属を安全に判定できないため保持します。" }
    }
}

# 完了済みタスクを日報の「やったこと」内の末尾にある「## done」へ記録する。
function Update-MdhDailyTodoCompletions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DailyPath,

        [Parameter(Mandatory)]
        [string]$DateText,

        [Parameter(Mandatory)]
        [object[]]$Tasks,

        [ref]$ArchivedCount,
        [System.Collections.IDictionary]$ProfileDetail
    )

    $dailyFile = Read-MdhDailyFile -Path $DailyPath -ProfileDetail $ProfileDetail -ErrorAction Stop
    $syntax = Get-MdhDailyTodoSyntax -Content $dailyFile.Content
    $region = Get-MdhDailyTodoRegion -Syntax $syntax
    if (-not $region) {
        Write-Warning '日報の「# 🤖 自動入力」または配下の「## done」が一意に見つからないため、完了チェックを保持します。'
        return [pscustomobject]@{ Succeeded = $false }
    }

    $legacyEntries = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($line in [regex]::Split((@(Get-MdhLegacyTodoHistory -Syntax $syntax -Region $region) -join "`n"), '\r\n|\n|\r')) {
        $null = $legacyEntries.Add($line.Trim())
    }

    $existingEntryCounts = [System.Collections.Generic.Dictionary[string, int]]::new(
        [System.StringComparer]::Ordinal
    )
    $doneContent = $dailyFile.Content.Substring($region.Start, $region.End - $region.Start)
    $hasOpenBlock = $false
    $null = Get-MdhMarkdownSyntax -BodyOnly -Content $doneContent -HasOpenBlock ([ref]$hasOpenBlock)
    if ($hasOpenBlock) {
        Write-Warning '「## done」に閉じていないコードフェンスまたはコメントがあるため、完了チェックを保持します。'
        return [pscustomobject]@{ Succeeded = $false }
    }

    $doneLines = (ConvertTo-MdhTodoLines -Content $doneContent).Lines
    $doneBlocks = @(Get-MdhTodoBlocks -Content $doneContent -History -BodyOnly)
    $covered = [Collections.Generic.HashSet[int]]::new()
    foreach ($block in $doneBlocks) {
        if (-not $block.IsSafe -or -not $block.IsComplete) {
            Write-Warning '「## done」に不明確な完了履歴があるため、完了チェックを保持します。'
            return [pscustomobject]@{ Succeeded = $false }
        }
        for ($index = $block.LineIndex; $index -le $block.Last; $index++) { $null = $covered.Add($index) }
        $entry = $block.Text + ($block.Suffix -replace '\r\n|\r', "`n")
        if (-not $existingEntryCounts.ContainsKey($entry)) { $existingEntryCounts[$entry] = 0 }
        $existingEntryCounts[$entry]++
    }
    for ($index = 0; $index -lt $doneLines.Count; $index++) {
        if ($covered.Contains($index)) { $doneLines[$index] = '' }
    }
    $remaining = [regex]::Replace(($doneLines -join "`n"), '(?m)^ {0,3}<!--(?:(?!-->)[\s\S])*-->[ \t]*$', '')
    foreach ($line in ($remaining -split "`n")) {
        if ($line -notmatch '^(?:[ \t]*| {0,3}(?:-(?:[ \t]*-){2,}|\*(?:[ \t]*\*){2,}|_(?:[ \t]*_){2,})[ \t]*)$') {
            Write-Warning '「## done」に完了履歴として識別できない行があるため、完了チェックを保持します。'
            return [pscustomobject]@{ Succeeded = $false }
        }
    }

    $requestedEntryCounts = [System.Collections.Generic.Dictionary[string, int]]::new(
        [System.StringComparer]::Ordinal
    )
    $entriesToAdd = [System.Collections.Generic.List[string]]::new()
    foreach ($task in $Tasks) {
        $header = "- [TODO $DateText] $($task.Section): $($task.Text)"
        $entry = $header + ($task.Suffix -replace '\r\n|\r', "`n")
        if ($legacyEntries.Contains($header)) {
            Write-Warning '旧形式の完了履歴に一致する記録があるため、転記せず完了チェックを保持します。'
            return [pscustomobject]@{ Succeeded = $false }
        }
        if (-not $requestedEntryCounts.ContainsKey($entry)) {
            $requestedEntryCounts[$entry] = 0
        }
        $requestedEntryCounts[$entry]++

        $existingCount = if ($existingEntryCounts.ContainsKey($entry)) {
            $existingEntryCounts[$entry]
        }
        else {
            0
        }
        if ($requestedEntryCounts[$entry] -gt $existingCount) {
            $entriesToAdd.Add($header + $task.Suffix)
        }
    }

    if ($entriesToAdd.Count -eq 0) {
        return [pscustomobject]@{ Succeeded = $true }
    }

    $newline = $region.NewLine
    if (-not $newline) {
        $newline = if ($dailyFile.Content.Contains("`r`n")) { "`r`n" } else { "`n" }
    }
    $trailingBlankLines = [regex]::Match($doneContent, '(?m)(?:^[ \t]*\r?\n)+\z')
    $insertAt = if ($trailingBlankLines.Success) {
        $region.Start + $trailingBlankLines.Index
    }
    else {
        $region.End
    }
    $insertion = $entriesToAdd -join $newline
    if ($insertAt -gt 0 -and $dailyFile.Content[$insertAt - 1] -ne "`n") {
        $insertion = $newline + $insertion
    }
    if ($insertAt -lt $dailyFile.Content.Length -or $dailyFile.Content.EndsWith("`n")) {
        $insertion += $newline
    }

    $updatedContent = $dailyFile.Content.Insert($insertAt, $insertion)
    Write-MdhDailyFile -Path $DailyPath -Content $updatedContent `
        -Utf8Bom:$dailyFile.HasUtf8Bom -ExpectedHash $dailyFile.Hash `
        -ProfileDetail $ProfileDetail -ErrorAction Stop
    if ($ArchivedCount) { $ArchivedCount.Value = $entriesToAdd.Count }
    return [pscustomobject]@{ Succeeded = $true }
}

# 日報への記録が成功した完了済みタスクをtodo.mdから削除する。
function Remove-MdhTodoCompletedTasks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Content,

        [Parameter(Mandatory)]
        [object[]]$Tasks
    )

    $document = ConvertTo-MdhTodoLines -Content $Content
    foreach ($task in @($Tasks | Sort-Object LineIndex -Descending)) {
        $Content = Edit-MdhTodoLines -Content $Content -Document $document -Start $task.LineIndex -Count ($task.Last - $task.LineIndex + 1)
    }
    return $Content
}


# todo.mdの初期Markdown本文を生成する。
function Get-MdhTodoInitialContent {
    $newline = [System.Environment]::NewLine
    return @(
        '# TODO'
        ''
        '## ルーティン'
        ''
        '## やること'
        ''
    ) -join $newline
}

function Format-MdhTodoCounts {
    param($Result)

    $parts = @(
        if ($null -ne $Result.RoutineAdded) { "ルーティン追加 $($Result.RoutineAdded) 件" }
        if ($null -ne $Result.ArchivedCount) { "新規転記 $($Result.ArchivedCount) 件" }
        if ($null -ne $Result.HeldCount) { "チェック保持 $($Result.HeldCount) 件" }
    )
    $parts -join '、'
}

# ルーティンの反映、完了タスクの日報記録、Quick Linksの更新を行い、todo.mdを開く。
function Update-MdhTodo {
    [CmdletBinding()]
    param(
        [string]$DateText,
        [switch]$NoOpen,
        [switch]$RequireArchive,
        [ref]$SummaryForStartup,
        $Context,
        [System.Collections.IDictionary]$ProfileDetail,
        [string[]]$DailyDates
    )

    $todoPath = Get-MdhTodoPath -Context $Context
    Write-Verbose "TODO の保存先を確認: $todoPath"
    $routinePath = Get-MdhTodoRoutinePath -Context $Context
    if ($todoPath -ieq $routinePath) {
        throw "todo.file と todo.routine_file に同じファイルは指定できません: $todoPath"
    }

    $dailyRoot = Get-MdhDailyRoot -Context $Context -ProfileDetail $ProfileDetail
    $dailyPrefix = [System.IO.Path]::GetFullPath($dailyRoot).TrimEnd('\') + '\'
    if ($todoPath.StartsWith($dailyPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "todo.file を日報保存先の配下には配置できません: $todoPath"
    }

    if (-not (Test-Path -LiteralPath $todoPath -PathType Leaf)) {
        if (Test-Path -LiteralPath $todoPath) {
            throw "todo.md の保存先にファイル以外が存在します: $todoPath"
        }

        Write-MdhTodoTextFile `
            -Path $todoPath `
            -Content (Get-MdhTodoInitialContent) `
            -CreateNew `
            -Utf8Bom `
            -ProfileDetail $ProfileDetail
    }

    $todoFile = Read-MdhTodoTextFile -Path $todoPath -ProfileDetail $ProfileDetail
    $todoContent = $todoFile.Content
    $todayText = $DateText
    if (-not $todayText) {
        $todayText = (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
    }
    $latestDaily = Get-MdhLatestTodoDaily -Context $Context -BeforeOrOnDate $todayText `
        -DailyDates $DailyDates -ProfileDetail $ProfileDetail
    $recordedRoutineTasks = @()

    if ($latestDaily) {
        $latestDailyContent = (Read-MdhDailyFile -Path $latestDaily.Path -ProfileDetail $ProfileDetail).Content
        $recordedRoutineTasks = @(Get-MdhRecordedRoutineTasks `
                -DailyContent $latestDailyContent `
                -DateText $todayText)
    }

    $routineAdded = 0
    $routineTasks = @(Get-MdhTodoRoutineTasks -Context $Context -ProfileDetail $ProfileDetail `
        -WarningVariable routineReadWarnings)
    $todoContent = Update-MdhTodoRoutineSection `
        -Content $todoContent `
        -RoutineTasks $routineTasks `
        -RecordedRoutineTasks $recordedRoutineTasks -AddedCount ([ref]$routineAdded) -WarningVariable routineWarnings

    $archivedCount = 0
    $archiveSucceeded = $true
    $completedTasks = @(Get-MdhTodoCompletedTasks -Content $todoContent)
    # A null count remains unconfirmed until the corresponding operation finishes.
    $result = [pscustomobject]@{ RoutineAdded = $null; ArchivedCount = $null; HeldCount = $null }
    if ($null -ne $SummaryForStartup) { $SummaryForStartup.Value = $result }
    if ($completedTasks.Count -gt 0) {
        if (-not $latestDaily) {
            $archiveSucceeded = $false
            $result.HeldCount = $completedTasks.Count
            Write-Warning "日報がないため完了タスクを記録できません。チェックを保持します（$($completedTasks.Count)件）。日報を用意して再実行してください。"
        }
        else {
            $dailyResult = Update-MdhDailyTodoCompletions `
                -DailyPath $latestDaily.Path `
                -DateText $todayText `
                -Tasks $completedTasks -ArchivedCount ([ref]$archivedCount) `
                -ProfileDetail $ProfileDetail
            $archiveSucceeded = $dailyResult.Succeeded
            if ($archiveSucceeded) {
                $result.ArchivedCount = $archivedCount
                $todoContent = Remove-MdhTodoCompletedTasks `
                    -Content $todoContent `
                    -Tasks $completedTasks
            }
            else {
                $held = "転記を保留（チェック保持 $($completedTasks.Count) 件）"
                $result.HeldCount = $completedTasks.Count
                if ($null -eq $SummaryForStartup) { Write-MdhCliStatus WARN "todo | $held | $todoPath。日報の `"## done`" と警告を確認してください。" (Get-MdhCliPalette) }
                if ($RequireArchive) { throw '完了タスクを日報に記録できなかったため、チェックを保持しました。' }
                if (-not $NoOpen) { Open-IfExist -Path $todoPath }
                return
            }
        }
    }

    if ($todoContent -cne $todoFile.Content) {
        Write-MdhTodoTextFile `
            -Path $todoPath `
            -Content $todoContent `
            -Utf8Bom:$todoFile.HasUtf8Bom `
            -ExpectedHash $todoFile.Hash `
            -ProfileDetail $ProfileDetail
    }

    $result.RoutineAdded = $routineAdded
    if ($archiveSucceeded) { $result.ArchivedCount = $archivedCount }
    $quickLinksTimer = if ($ProfileDetail) { [System.Diagnostics.Stopwatch]::StartNew() }
    if ($ProfileDetail) { $ProfileDetail.QuickLinksCalls++ }
    try {
        Update-MdhQuickLinks -Context $Context -Path $todoPath -DateText $todayText `
            -DailyDates $DailyDates -ProfileDetail $ProfileDetail -WarningVariable linkWarnings
    }
    finally {
        if ($quickLinksTimer) {
            $quickLinksTimer.Stop()
            $ProfileDetail.QuickLinksMs += $quickLinksTimer.Elapsed.TotalMilliseconds
        }
    }
    if ($RequireArchive -and -not $archiveSucceeded) {
        throw '完了タスクを日報に記録できなかったため、チェックを保持しました。'
    }
    $warned = -not $archiveSucceeded -or $routineReadWarnings -or $routineWarnings -or $linkWarnings
    $status = if ($warned) { '警告付き完了' } else { '処理完了' }
    if ($null -eq $SummaryForStartup) {
        $state = if ($warned) { 'WARN' } else { 'OK' }
        Write-MdhCliStatus $state "todo | $status | $(Format-MdhTodoCounts $result) | $todoPath" (Get-MdhCliPalette)
    }
    if (-not $NoOpen) {
        Open-IfExist -Path $todoPath
    }
}

<#
.SYNOPSIS
TODOを整理して開きます。
.DESCRIPTION
ルーティンを補い、完了タスクを対象の日報へ転記し、Quick Links を更新します。
.EXAMPLE
todo
.NOTES
転記できなかった完了タスクのチェックは保持されます。
#>
function todo {
    [CmdletBinding()]
    param()

    $Context = Get-MdhConfigContext
    Update-MdhTodo -Context $Context
}
