# DB commands resolve configuration and Python only when invoked.

function Get-MdhDbAbsolutePath {
    param([string]$Value, [string]$Root)

    if ([IO.Path]::IsPathRooted($Value) -and -not [IO.Path]::IsPathFullyQualified($Value)) {
        throw "ドライブ相対・ルート相対のパスは指定できません: $Value"
    }
    return [IO.Path]::GetFullPath($Value, $Root)
}

function Get-MdhDbStorePath {
    param([string]$Root, $Db)

    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Root))
    if ($null -ne $Db -and $Db -isnot [pscustomobject] -and $Db -isnot [System.Collections.IDictionary]) {
        throw 'config.db は JSON オブジェクトで指定してください。'
    }
    if ($null -ne $Db.store_dir -and $Db.store_dir -isnot [string]) {
        throw 'config.db.store_dir は文字列で指定してください。'
    }
    $store = if ([string]::IsNullOrWhiteSpace($Db.store_dir)) {
        if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA) -or
            -not [IO.Path]::IsPathFullyQualified($env:LOCALAPPDATA)) {
            throw 'LOCALAPPDATA が利用できません。config.db.store_dir を指定してください。'
        }
        $normalized = $root.Replace('/', '\').ToUpperInvariant()
        $sha256 = [Security.Cryptography.SHA256]::Create()
        try { $hash = $sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($normalized)) }
        finally { $sha256.Dispose() }
        $identifier = [BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()
        Join-Path $env:LOCALAPPDATA ('MarkdownDailyHelper\db\' + $identifier)
    }
    else {
        Get-MdhDbAbsolutePath -Value $Db.store_dir -Root $root
    }
    if ($store.StartsWith('\\')) {
        throw 'DB 保存先には Windows のローカルパスを指定してください。'
    }
    return $store
}

function Get-MdhDbSettings {
    param($Context)

    if (-not $Context.Root -or -not $Context.Config.paths.daily) {
        throw 'MDH を読み込んでから DB コマンドを実行してください。'
    }
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Context.Root))
    $db = $Context.Config.db
    if ($null -ne $db -and $db -isnot [pscustomobject] -and $db -isnot [System.Collections.IDictionary]) {
        throw 'config.db は JSON オブジェクトで指定してください。'
    }
    foreach ($value in @($db.store_dir, $db.python)) {
        if ($null -ne $value -and $value -isnot [string]) {
            throw 'config.db.store_dir と config.db.python は文字列で指定してください。'
        }
    }
    $store = Get-MdhDbStorePath -Root $root -Db $db
    [pscustomobject]@{
        Root = $root
        Store = $store
        Daily = Get-MdhDbAbsolutePath -Value $Context.Config.paths.daily -Root $root
        Python = if ($db.python) { Get-MdhDbAbsolutePath -Value $db.python -Root $root }
    }
}

function New-MdhDbFailure {
    param([string]$Operation, [int]$Code, [string]$DiagnosticCode, [string]$Message)

    [pscustomobject]@{
        contract_version = 1
        operation = $Operation
        exit_code = $Code
        result = $null
        diagnostics = @([pscustomobject]@{ code = $DiagnosticCode; message = $Message })
    }
}

function Invoke-MdhDbProcess {
    param([string]$Python, [string]$Operation, [string[]]$Arguments = @(), [int]$Timeout = -1, [string]$Module = 'mdh_db')

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Python
    $start.WorkingDirectory = Join-Path (Split-Path -Parent $PSScriptRoot) 'py_scripts'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($argument in @('-B', '-X', 'utf8', '-m', $Module, $Operation) + $Arguments) {
        $start.ArgumentList.Add($argument)
    }

    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($Timeout)) {
            $process.Kill()
            $process.WaitForExit()
            throw "Python の応答がありません: $Python"
        }
        $errorText = $stderr.GetAwaiter().GetResult().Trim()
        try {
            $jsonOptions = @{ Depth = 100; NoEnumerate = $true; ErrorAction = 'Stop' }
            if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
                $jsonOptions.DateKind = 'String'
            }
            $response = $stdout.GetAwaiter().GetResult() | ConvertFrom-Json @jsonOptions
            if ($response -isnot [pscustomobject] -or
                $response.contract_version -ne 1 -or $response.operation -ne $Operation -or
                $null -eq $response.exit_code -or $response.exit_code -ne $process.ExitCode -or
                $response.exit_code -notin 0..6 -or
                -not $response.PSObject.Properties['result'] -or -not $response.PSObject.Properties['diagnostics']) {
                throw 'Python CLI の応答が JSON 契約と一致しません。'
            }
        }
        catch {
            throw "Python CLI の応答を解釈できません（終了コード $($process.ExitCode)）。$errorText $($_.Exception.Message)"
        }
        if ($errorText) { Write-Verbose $errorText }
        return $response
    }
    finally {
        $process.Dispose()
    }
}

function Resolve-MdhDbPython {
    param($Settings, [string]$Module = 'mdh_db', [switch]$SkipWindowsAppsAlias, [switch]$IncludeEnvironment, [ref]$FailureDetails)

    $attempts = [Collections.Generic.List[object]]::new()
    if ($FailureDetails) { $FailureDetails.Value = $attempts }
    if ($Settings.Python) {
        $candidates = @($Settings.Python)
    }
    else {
        $candidates = @()
        $venv = Join-Path $Settings.Root '.venv\Scripts\python.exe'
        if (Test-Path -LiteralPath $venv -PathType Leaf) {
            $candidates += $venv
        }
        $candidates += @(Get-Command python.exe -All -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty Source)
    }
    if (-not $candidates.Count) {
        throw 'Python が見つかりません。config.db.python、専用 venv、または PATH を確認してください。'
    }
    $failures = foreach ($candidate in $candidates | Select-Object -Unique) {
        if ($SkipWindowsAppsAlias -and $candidate -match '[\\/]Microsoft[\\/]WindowsApps[\\/]python\.exe$') {
            "$candidate : Microsoft Store の起動エイリアスを診断対象から除外しました。"
            continue
        }
        try {
            $probe = Invoke-MdhDbProcess -Python $candidate -Operation 'environment' -Timeout 10000 -Module $Module
            if ($probe.exit_code -eq 0) {
                if ($IncludeEnvironment) {
                    return [pscustomobject]@{ Path = $candidate; Environment = $probe.result }
                }
                return $candidate
            }
            $attempts.Add([pscustomobject]@{ Path = $candidate; Message = ($probe.diagnostics.message -join '; ')
                DependencyFailure = ($probe.exit_code -eq 3 -and ($probe.diagnostics.message -join ' ') -match 'requirements.txt|No module named') })
            "$candidate : $($probe.diagnostics.message -join '; ')"
        }
        catch {
            $attempts.Add([pscustomobject]@{ Path = $candidate; Message = $_.Exception.Message; DependencyFailure = $false })
            "$candidate : $($_.Exception.Message)"
        }
    }
    throw "利用できる Python 環境がありません。$($failures -join ' ')"
}

function Invoke-MdhDbCommand {
    param([string]$Operation, [string[]]$Arguments = @(), $Context, [System.Collections.IDictionary]$ProfileDetail)

    try {
        $settings = Get-MdhDbSettings -Context $Context
    }
    catch {
        return New-MdhDbFailure $Operation 2 'INVALID_CONFIG' $_.Exception.Message
    }
    $environmentTimer = if ($ProfileDetail) { [System.Diagnostics.Stopwatch]::StartNew() }
    if ($ProfileDetail) { $ProfileDetail.PythonEnvironmentChecks++ }
    try {
        $python = Resolve-MdhDbPython -Settings $settings
    }
    catch {
        return New-MdhDbFailure $Operation 3 'PYTHON_ENVIRONMENT' $_.Exception.Message
    }
    finally {
        if ($environmentTimer) {
            $environmentTimer.Stop()
            $ProfileDetail.PythonEnvironmentMs += $environmentTimer.Elapsed.TotalMilliseconds
        }
    }

    $argumentsToSend = @("--store=$($settings.Store)", "--daily-root=$($settings.Daily)")
    $processTimer = if ($ProfileDetail) { [System.Diagnostics.Stopwatch]::StartNew() }
    if ($ProfileDetail) { $ProfileDetail.DbProcessCalls++ }
    try {
        $response = Invoke-MdhDbProcess -Python $python -Operation $Operation -Arguments ($argumentsToSend + $Arguments)
        foreach ($diagnostic in $response.diagnostics) {
            if ($diagnostic.code -in 'DAILY_ROOT_MISMATCH', 'ACTIVE_ROOT_MISMATCH') {
                $diagnostic.message += " 現在の日報: $($settings.Daily)。DB保存先: $($settings.Store)。別の db.store_dir を指定し、md-db -Rebuild で構築してください。"
            }
        }
        return $response
    }
    catch {
        $code = if ($Operation -eq 'rebuild') { 6 } else { 4 }
        return New-MdhDbFailure $Operation $code 'PYTHON_PROCESS_FAILED' $_.Exception.Message
    }
    finally {
        if ($processTimer) {
            $processTimer.Stop()
            $ProfileDetail.DbProcessMs += $processTimer.Elapsed.TotalMilliseconds
        }
    }
}

function Write-MdhDbResult {
    param($Response, [switch]$DisplayOnly, [switch]$SafeSearchText)

    $global:LASTEXITCODE = [int]$Response.exit_code
    if ($Response.operation -in 'status', 'sync', 'rebuild') {
        $state = if ($Response.exit_code -ge 2) { '失敗' }
        elseif ($Response.exit_code -eq 1) { '部分成功または保留' }
        elseif ($Response.result.incomplete) { '警告付き完了' }
        else { '完了' }
        $counts = @(foreach ($field in @(
            @{ Name = 'indexed'; Label = '索引反映' }
            @{ Name = 'unchanged'; Label = '変更なし' }
            @{ Name = 'failed'; Label = '失敗' }
            @{ Name = 'missing'; Label = '不在' }
            @{ Name = 'deleted'; Label = '削除確定' }
        )) {
            if ($Response.result -and $Response.result.PSObject.Properties[$field.Name]) {
                "$($field.Label) $($Response.result.($field.Name)) 件"
            }
        })
        Write-Host ((@("md-db $($Response.operation)", "$state (終了コード $($Response.exit_code))") + $counts) -join ' | ')
        foreach ($diagnostic in $Response.diagnostics) {
            Write-Verbose "$($diagnostic.code) $($diagnostic.message)"
        }
    }
    if ($Response.exit_code -eq 1) {
        Write-Warning '同期が部分成功または保留になりました。結果と診断情報を確認してください。'
    }
    if ($Response.exit_code -eq 0 -and $Response.result.incomplete) {
        if ($Response.operation -eq 'status' -and -not $Response.result.initialized) {
            Write-Warning 'DB は未初期化です。初回構築には md-db -Rebuild を使用してください。'
        }
        else {
            Write-Warning '結果が不完全な可能性があります。除外件数と最終完全成功日時を確認してください。'
        }
    }
    if ($Response.result.stale_in_scope -gt 0) {
        Write-Warning '検索対象に旧スナップショットが含まれます。STALE の位置は現在の原文と異なる可能性があります。'
    }
    if ($Response.exit_code -ge 2) {
        if (-not $DisplayOnly) { Write-Output $Response }
        $message = $Response.diagnostics.message -join ' '
        if ($SafeSearchText) { $message = ConvertTo-MdhSafeSearchText $message }
        if ($Response.diagnostics.code -contains 'DAILY_ROOT_MISMATCH') {
            Write-Warning $message
            return
        }
        Write-Error -Message $message -ErrorId "MDH_DB_$($Response.exit_code)"
        return
    }
    if (-not $DisplayOnly) { Write-Output $Response }
}

<#
.SYNOPSIS
検索用DBの状態確認、同期、または再構築を行います。
.DESCRIPTION
既定は状態確認です。処理の構造化応答を返し、終了コードを LASTEXITCODE に設定します。
.PARAMETER Status
索引の初期化状態や完全性を確認します。
.PARAMETER Sync
日報の変更を索引に反映します。
.PARAMETER Rebuild
日報から索引を再構築します。
.PARAMETER ConfirmDeletions
Sync 時に削除を確認済みの日報を、Daily ルート相対パスで指定します。
.EXAMPLE
md-db -Status
.EXAMPLE
md-db -Sync -WhatIf
.NOTES
Sync と Rebuild は WhatIf と Confirm に対応します。終了コード 1 は部分成功または保留です。
#>
function md-db {
    [CmdletBinding(DefaultParameterSetName = 'Status', SupportsShouldProcess)]
    param(
        [Parameter(ParameterSetName = 'Status')]
        [switch]$Status,

        [Parameter(ParameterSetName = 'Sync', Mandatory)]
        [switch]$Sync,

        [Parameter(ParameterSetName = 'Rebuild', Mandatory)]
        [switch]$Rebuild,

        [Parameter(ParameterSetName = 'Sync')]
        [string[]]$ConfirmDeletions
    )

    $operation = if ($Rebuild) { 'rebuild' } elseif ($Sync) { 'sync' } else { 'status' }
    if ($Rebuild -and -not $PSCmdlet.ShouldProcess('MDH データベース', '全件再構築')) { return }
    if ($Sync -and -not $PSCmdlet.ShouldProcess('MDH データベース', '増分同期')) { return }
    try { $Context = Get-MdhConfigContext }
    catch {
        Write-MdhDbResult (New-MdhDbFailure $operation 2 'INVALID_CONFIG' $_.Exception.Message)
        return
    }
    $arguments = @(foreach ($path in $ConfirmDeletions) { "--confirm-deletion=$path" })
    Write-MdhDbResult (Invoke-MdhDbCommand -Context $Context -Operation $operation -Arguments $arguments)
}

function ConvertTo-MdhSafeSearchText {
    param([string]$Text)

    [regex]::Replace($Text, '[\p{Cc}\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]', {
        param($control)
        '\u{0:X4}' -f [int][char]$control.Value
    })
}

function Format-MdhSearchLine {
    param([string]$Line, $Matches, [hashtable]$Palette)

    if (-not $Palette) { return ConvertTo-MdhSafeSearchText $Line }
    # SQLite positions count Unicode code points while .NET indexes UTF-16.
    $characters = [regex]::Matches($Line, '[\uD800-\uDBFF][\uDC00-\uDFFF]|.')
    $ranges = [Collections.Generic.List[object]]::new()
    $terms = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($hit in $Matches) {
        $column = [int]$hit.column - 1
        $excerpt = [string]$hit.excerpt
        if ($column -lt 0 -or $column -ge $characters.Count -or -not $excerpt.Length) { continue }
        $start = $characters[$column].Index
        if ($start + $excerpt.Length -gt $Line.Length -or
            $Line.Substring($start, $excerpt.Length) -cne $excerpt) { continue }
        $ranges.Add(@{ Start = $start; Stop = $start + $excerpt.Length })
        if ($hit.term) { $null = $terms.Add([string]$hit.term) }
    }
    if ($terms.Count) {
        # Unlike Unicode case folding, SQLite LIKE folds only ASCII A-Z.
        $fold = { param($m) $m.Value.ToLowerInvariant() }
        $folded = [regex]::Replace($Line, '[A-Z]', $fold)
        foreach ($term in $terms) {
            $needle = [regex]::Replace($term, '[A-Z]', $fold)
            for ($start = $folded.IndexOf($needle, [StringComparison]::Ordinal); $start -ge 0;
                $start = $folded.IndexOf($needle, $start + 1, [StringComparison]::Ordinal)) {
                $ranges.Add(@{ Start = $start; Stop = $start + $needle.Length })
            }
        }
    }
    $merged = [Collections.Generic.List[object]]::new()
    foreach ($range in ($ranges | Sort-Object { $_.Start })) {
        if ($merged.Count -and $range.Start -le $merged[$merged.Count - 1].Stop) {
            $previous = $merged[$merged.Count - 1]
            $previous.Stop = [Math]::Max($previous.Stop, $range.Stop)
        }
        else { $merged.Add($range) }
    }
    $cursor = 0
    $parts = foreach ($range in $merged) {
        ConvertTo-MdhSafeSearchText $Line.Substring($cursor, $range.Start - $cursor)
        Format-MdhCliText (ConvertTo-MdhSafeSearchText $Line.Substring($range.Start, $range.Stop - $range.Start)) 'highlight' $Palette
        $cursor = $range.Stop
    }
    return ($parts -join '') + (ConvertTo-MdhSafeSearchText $Line.Substring($cursor))
}

function Get-MdhSearchDisplayPath {
    param([string]$Path, [string]$Root, [switch]$FullPath)

    if ($FullPath -or -not $Root) { return $Path }
    return [IO.Path]::GetRelativePath($Root, $Path)
}

function Write-MdhSearchRows {
    param($Rows, $Lines, [hashtable]$SnapshotLines, [hashtable]$Palette)

    foreach ($row in ($Rows | Select-Object -First 5)) {
        $number = [int]$row.Name
        if ($null -ne $SnapshotLines -and $SnapshotLines.ContainsKey($number)) {
            $text = Format-MdhSearchLine -Line $SnapshotLines[$number] -Matches $row.Group -Palette $Palette
            Write-Host "  取得時 L$number | $text"
        }
        elseif ($null -ne $Lines -and $number -ge 1 -and $number -le $Lines.Count) {
            $text = Format-MdhSearchLine -Line $Lines[$number - 1] -Matches $row.Group -Palette $Palette
            Write-Host "  L$number | $text"
        }
        else {
            $text = ConvertTo-MdhSafeSearchText (($row.Group.excerpt | Select-Object -Unique) -join ' / ')
            Write-Host "  索引 L$number | $text"
        }
    }
    if ($Rows.Count -gt 5) { Write-Host "  ほか $($Rows.Count - 5) 一致行を省略" }
}

function Get-MdhSearchLineCount {
    param($Hits)
    $count = 0
    $numbers = [Collections.Generic.HashSet[int]]::new()
    foreach ($hit in $Hits) {
        $numbers.Clear()
        foreach ($match in $hit.matches) { [void]$numbers.Add([int]$match.line) }
        $count += $numbers.Count
    }
    $count
}

function Get-MdhSearchWindow {
    param($DailyResult, $QuickResult, [int]$Limit, [switch]$Raw, [switch]$ResourceSearch)
    $sources = [ordered]@{}
    $remaining = $Limit
    $total = $returned = $totalLines = 0
    $resourceCounts = @{ image=0; url=0; returned_image=0; returned_url=0; topics=0 }
    $hasResources = [bool]$ResourceSearch
    foreach ($name in 'daily', 'quicknotes') {
        $result = if ($name -eq 'daily') { $DailyResult } else { $QuickResult }
        if ($null -eq $result) { continue }
        $count = $result.hits.Count
        if (@($result.hits | Where-Object { $_.links }).Count) { $hasResources = $true }
        $take = if ($Limit) { [Math]::Min($count, $remaining) } else { $count }
        $lines = if ($name -eq 'daily') { Get-MdhSearchLineCount $result.hits } else { $result.matching_lines }
        $sources[$name] = [pscustomobject]@{
            total_groups = $count; returned_groups = $take; omitted_groups = $count - $take
            total_matching_lines = $lines
        }
        for ($i=0; $i -lt $count; $i++) {
            $hit = $result.hits[$i]
            if ($hit.kind -eq 'topic') { $resourceCounts.topics++ }
            foreach ($resource in $hit.links) {
                $resourceCounts[$resource.resource_kind]++
                if ($i -lt $take) { $resourceCounts['returned_' + $resource.resource_kind]++ }
            }
        }
        $total += $count
        $returned += $take
        $totalLines += $lines
        $remaining -= $take
        if ($Raw -and $take -lt $count) {
            $result.hits = @($result.hits | Select-Object -First $take)
            if ($name -eq 'quicknotes') {
                $result.files_matched = $take
                $result.matching_lines = Get-MdhSearchLineCount $result.hits
            }
        }
    }
    $window = [pscustomobject]@{
        total_groups = $total; returned_groups = $returned; omitted_groups = $total - $returned
        total_matching_lines = $totalLines; sources = [pscustomobject]$sources
    }
    if ($hasResources) { $window | Add-Member NoteProperty resources ([pscustomobject]$resourceCounts) }
    $window
}

function Write-MdhSearchWindow {
    param($Window)
    Write-Host "総一致 $($Window.total_groups) / 返却 $($Window.returned_groups) / 省略 $($Window.omitted_groups) グループ"
    if ($Window.resources) {
        $c = $Window.resources
        Write-Host "$($c.topics) Topic / 画像 $($c.image)（表示 $($c.returned_image) / 省略 $($c.image-$c.returned_image)） / URL $($c.url)（表示 $($c.returned_url) / 省略 $($c.url-$c.returned_url)）"
    }
    if ($Window.sources.quicknotes.omitted_groups) {
        Write-Host "QuickNotes の一致 $($Window.sources.quicknotes.omitted_groups) 件を省略しました。"
    }
}

function Get-MdhSearchGroups {
    param($Hits)

    foreach ($hit in $Hits) {
        [pscustomobject]@{ Hit = $hit; Rows = @($hit.matches | Group-Object line | Sort-Object { [int]$_.Name }) }
    }
}

function Get-MdhDailySearchLocation {
    param($Hit, [string]$DailyRoot, [string]$DisplayRoot, [switch]$FullPath, [hashtable]$SourceLines)
    $path = $Hit.path
    $lines = $null
    $stale = $Hit.from_last_good_snapshot -or $Hit.status -eq 'STALE'
    if (-not [IO.Path]::IsPathRooted($path) -and ($path -split '[/\\]') -notcontains '..') {
        $absolute = Get-MdhDbAbsolutePath -Value $path -Root $DailyRoot
        $path = Get-MdhSearchDisplayPath -Path $absolute -Root $DisplayRoot -FullPath:$FullPath
        if (-not $stale) {
            $key = "$absolute|$($Hit.snapshot_hash)"
            if (-not $SourceLines.ContainsKey($key)) {
                $SourceLines[$key] = $null
                try {
                    $source = Read-MdhTextFile -Path $absolute
                    if ($source.Hash -eq $Hit.snapshot_hash) {
                        $SourceLines[$key] = $source.Content -split '\r\n|\r|\n'
                    }
                }
                catch {
                    # Indexed positions remain available if the source cannot be read.
                }
            }
            $lines = $SourceLines[$key]
        }
    }
    [pscustomobject]@{ Path = $path; Lines = $lines; Stale = $stale }
}

function Write-MdhRelatedSearchList {
    param($Related, $Context, [string]$DisplayRoot, [switch]$FullPath)
    $dailyRoot = Get-MdhDbAbsolutePath -Value $Context.Config.paths.daily -Root $Context.Root
    $palette = Get-MdhCliPalette
    $sourceLines = @{}
    $take = [Math]::Min(10, $Related.total_groups)
    Write-Host ''
    Write-Host (Format-MdhCliText 'RELATED' 'group' $palette)
    Write-Host "$($Related.total_groups) Topic / 表示 $take / 省略 $($Related.total_groups - $take)"
    if (-not $Related.active_concepts.Count) { Write-Host '検索語に一致する登録Conceptはありませんでした。' }
    foreach ($hit in ($Related.hits | Select-Object -First $take)) {
        $reason = $hit.reasons[0]
        $detail = "タイトル：$($reason.title_terms -join '、')"
        if ($reason.body_terms.Count) { $detail += " / 本文：$($reason.body_terms -join '、')" }
        $more = if ($hit.reasons.Count -gt 1) { " ほか$($hit.reasons.Count - 1)件" } else { '' }
        Write-Host (Format-MdhCliText (ConvertTo-MdhSafeSearchText "$($hit.day) | $($hit.title)") 'item' $palette)
        Write-Host (ConvertTo-MdhSafeSearchText "関連：$($reason.concept)（${detail}）$more")
        $location = Get-MdhDailySearchLocation -Hit $hit -DailyRoot $dailyRoot -DisplayRoot $DisplayRoot -FullPath:$FullPath -SourceLines $sourceLines
        $path = $location.Path
        $line = $hit.start_line
        if ($hit.status -eq 'CURRENT' -and $line -gt 0 -and $line -le $location.Lines.Count) {
            $path = "${path}:$line"
        }
        elseif ($line) {
            $state = if ($location.Stale) { 'STALE' } else { '原文未確認' }
            $path += " (索引 L$line / $state)"
        }
        else { $path += ' (開始行不明)' }
        Write-Host (Format-MdhCliText (ConvertTo-MdhSafeSearchText $path) 'link' $palette)
    }
}

function Write-MdhSearchList {
    param([string]$Query, $Result, [switch]$FullPath, [switch]$HideQuery, $Groups, $Context, [string]$DisplayRoot, [int]$Take = 20)

    $root = [IO.Path]::GetFullPath($Context.Root)
    $dailyRoot = Get-MdhDbAbsolutePath -Value $Context.Config.paths.daily -Root $root
    $sourceLines = @{}
    $palette = Get-MdhCliPalette
    $hits = @($Result.hits)
    if ($null -eq $Groups) { $Groups = @(Get-MdhSearchGroups ($hits | Select-Object -First $Take)) }
    $topics = @($Groups.Hit | Where-Object kind -eq 'topic').Count
    $count = 0
    foreach ($group in $groups) { $count += [Math]::Min(5, $group.Rows.Count) }
    if (-not $HideQuery) { Write-Host (Format-MdhCliText "mdsearch | $(ConvertTo-MdhSafeSearchText $Query)" 'heading' $palette) }
    Write-Host (Format-MdhCliText 'DAILY' 'group' $palette)
    $groupLabel = if ($Groups.Count -eq $topics) { "$topics Topic" } else { "$($Groups.Count) グループ ($topics Topic)" }
    Write-Host "$groupLabel / $count 一致行"

    foreach ($group in $groups) {
        $hit = $group.Hit
        $location = Get-MdhDailySearchLocation -Hit $hit -DailyRoot $dailyRoot -DisplayRoot $DisplayRoot -FullPath:$FullPath -SourceLines $sourceLines
        $path = $location.Path
        $snapshotNote = $null
        $lines = $location.Lines
        if ($location.Stale) {
            $snapshotNote = '  ⚠ STALE・最後の正常スナップショット上の位置です。現在のファイル位置と一致する保証はありません。'
        }
        $line = if ($group.Rows.Count) { [int]$group.Rows[0].Name } else { $hit.start_line }
        if (-not $snapshotNote -and ($null -eq $lines -or $line -lt 1 -or $line -gt $lines.Count -or
            @($group.Rows | Where-Object { [int]$_.Name -lt 1 -or [int]$_.Name -gt $lines.Count }).Count)) {
            $snapshotNote = '  ⚠ 現在の原文位置を確認できません。行番号は索引作成時の位置です。'
        }
        $kind = switch ($hit.kind) {
            'topic' { 'Topic' }
            'preamble' { '前文' }
            'completion' { '完了記録' }
            default { '日報セクション' }
        }
        $title = if ($hit.title -and $hit.kind -ne 'topic') { "[$kind] $($hit.title)" }
        elseif ($hit.title) { $hit.title }
        else { $kind }
        Write-Host ''
        Write-Host (Format-MdhCliText "$(ConvertTo-MdhSafeSearchText $hit.day) | $(ConvertTo-MdhSafeSearchText $title)" 'item' $palette)
        if (-not $snapshotNote -and $line -gt 0) { $path = "${path}:$line" }
        Write-Host (Format-MdhCliText (ConvertTo-MdhSafeSearchText $path) 'link' $palette)
        if (-not $group.Rows.Count) {
            if ($line -and $snapshotNote) { Write-Host "  索引 L$line" }
            elseif (-not $line) { Write-Host '  グループ開始行を確認できません。' }
        }
        Write-MdhSearchRows -Rows $group.Rows -Lines $lines -Palette $palette
        if ($hit.links) { Write-MdhSearchResources $hit }
        if ($snapshotNote) { Write-Host (Format-MdhCliText $snapshotNote 'muted' $palette) }
    }

    if ($hits.Count -eq 0) { Write-Host '一致する日報はありませんでした。' }
    if (-not $Result.incomplete) { return }
    $excluded = foreach ($property in $Result.excluded.PSObject.Properties) {
        '{0}={1}' -f $property.Name, $property.Value
    }
    $lastSuccess = if ($Result.last_full_success) { $Result.last_full_success } else { '未記録' }
    $coverage = '完全性: 不完全の可能性あり | 除外 {0} | 日付不明INVALID {1} | 最終完全成功 {2}' -f
        ($excluded -join ', '), $Result.undated_invalid, $lastSuccess
    Write-Host (Format-MdhCliText (ConvertTo-MdhSafeSearchText $coverage) 'muted' $palette)
}

function Invoke-MdhQuickNotesSearch {
    param([string]$Query, $Context, [string[]]$Kind)

    try {
        if (-not $Context.Root -or -not $Context.Config.paths.quicknotes) {
            throw 'MDH の QuickNotes 保存先が初期化されていません。'
        }
        $root = Get-MdhDbAbsolutePath -Value $Context.Config.paths.quicknotes -Root $Context.Root
        $pythonPath = $Context.Config.db.python
        if ($null -ne $pythonPath -and $pythonPath -isnot [string]) {
            throw 'config.db.python は文字列で指定してください。'
        }
        $settings = @{ Root = $Context.Root; Python = if ($pythonPath) {
            Get-MdhDbAbsolutePath -Value $pythonPath -Root $Context.Root
        } }
    }
    catch { return New-MdhDbFailure 'quicknotes' 2 'INVALID_CONFIG' $_.Exception.Message }
    try { $python = Resolve-MdhDbPython -Settings $settings }
    catch { return New-MdhDbFailure 'quicknotes' 3 'PYTHON_ENVIRONMENT' $_.Exception.Message }
    try {
        $arguments = @("--root=$root", "--query=$Query")
        foreach ($item in $Kind) { $arguments += "--kind=$($item.ToLowerInvariant())" }
        Invoke-MdhDbProcess -Python $python -Operation 'quicknotes' -Arguments $arguments
    }
    catch { return New-MdhDbFailure 'quicknotes' 4 'PYTHON_PROCESS_FAILED' $_.Exception.Message }
}

function Write-MdhQuickNotesSearchList {
    param($Result, [switch]$FullPath, $Context, [string]$DisplayRoot, [int]$Take = 20)

    $root = [IO.Path]::GetFullPath($Context.Root)
    $quicknotesRoot = Get-MdhDbAbsolutePath -Value $Context.Config.paths.quicknotes -Root $root
    $palette = Get-MdhCliPalette
    Write-Host "$($Result.files_matched) ファイル / $($Result.matching_lines) 一致行"
    foreach ($group in (Get-MdhSearchGroups ($Result.hits | Select-Object -First $Take))) {
        $hit = $group.Hit
        $absolute = Get-MdhDbAbsolutePath -Value $hit.path -Root $quicknotesRoot
        $path = Get-MdhSearchDisplayPath -Path $absolute -Root $DisplayRoot -FullPath:$FullPath
        $snapshot = @{}
        foreach ($line in $hit.lines) { $snapshot[[int]$line.line] = [string]$line.text }
        Write-Host ''
        Write-Host (Format-MdhCliText (ConvertTo-MdhSafeSearchText $hit.title) 'item' $palette)
        Write-Host (Format-MdhCliText (ConvertTo-MdhSafeSearchText $path) 'link' $palette)
        Write-MdhSearchRows -Rows $group.Rows -SnapshotLines $snapshot -Palette $palette
        if ($hit.links) { Write-MdhSearchResources $hit }
    }
    foreach ($diagnostic in $Result.diagnostics) {
        $detail = '{0} | {1} | {2}' -f $diagnostic.code, $diagnostic.path, $diagnostic.message
        Write-Host (Format-MdhCliText (ConvertTo-MdhSafeSearchText $detail) 'muted' $palette)
    }
}

function Write-MdhSearchDebug {
    param($Response)

    Write-Host '検索の詳細'
    foreach ($line in (($Response | ConvertTo-Json -Depth 100) -split '\r?\n')) {
        Write-Host (ConvertTo-MdhSafeSearchText $line)
    }
}

function Get-MdhSearchRequestError {
    param($Options)
    if (([string]$Options.Query).Contains([char]0)) { '検索語に NUL は使用できません。' }
    elseif ($Options.Kind -and $Options.Related) { '-Kind と -Related は併用できません。' }
    elseif ($Options.ContainsKey('Kind') -and (-not $Options.Kind.Count -or @($Options.Kind | Where-Object { $_ -notin 'Image','Url' }).Count)) { '-Kind は Image / Url を指定してください。' }
    elseif ($Options.Related -and ([string]$Options.Query -match '^[\s\x1c-\x1f]*$')) {
        '-Related には空白以外の検索語を指定してください。'
    }
    elseif ($Options.Related -and $Options.Scope -eq 'QuickNotes') {
        'QuickNotes では -Related を指定できません。'
    }
    elseif (-not $Options.ContainsKey('Query') -and -not ($Options.ContainsKey('Type') -or
        $Options.ContainsKey('Concept') -or $Options.ContainsKey('From') -or $Options.ContainsKey('To') -or $Options.Kind)) {
        '検索語、分類条件、日付条件のいずれかを指定してください。'
    }
    elseif ($Options.ContainsKey('Limit') -and $Options.Limit -lt 0) { '-Limit は 0 以上を指定してください。' }
    elseif ($Options.ContainsKey('Type') -and ($Options.Type -match '^[\s\x1c-\x1f]*$' -or $Options.Type.Contains([char]0))) {
        '-Type には空白のみの値や NUL を指定できません。'
    }
    elseif ($Options.ContainsKey('Concept') -and ($Options.Concept -match '^[\s\x1c-\x1f]*$' -or $Options.Concept.Contains([char]0))) {
        '-Concept には空白のみの値や NUL を指定できません。'
    }
    elseif ($Options.Scope -eq 'QuickNotes' -and
        ($Options.ContainsKey('From') -or $Options.ContainsKey('To') -or $Options.ContainsKey('IncludeStale') -or
         $Options.ContainsKey('Type') -or $Options.ContainsKey('Concept'))) {
        'QuickNotes では -From、-To、-IncludeStale、-Type、-Concept を指定できません。'
    }
    else {
        foreach ($bound in 'From', 'To') {
            if (-not $Options.ContainsKey($bound)) { continue }
            $parsed = [datetime]::MinValue
            if ($Options[$bound] -cnotmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}\z' -or
                -not [datetime]::TryParseExact($Options[$bound], 'yyyy-MM-dd',
                    [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
                "検索日付 -$bound は有効な yyyy-MM-dd で指定してください。"
                break
            }
        }
        if ($Options.From -and $Options.To -and $Options.From -gt $Options.To) {
            '開始日は終了日以前を指定してください。'
        }
    }

}

function Invoke-MdhExtendedSearch {
    param($Options, [string[]]$Arguments, [string]$DisplayRoot, [int]$DisplayLimit, $Context)

    $scope = $Options.Scope
    $query = [string]$Options.Query
    $excludeNotes = $scope -eq 'All' -and ($Options.ContainsKey('Type') -or $Options.ContainsKey('Concept') -or
        ($query -match '^[\s\x1c-\x1f]*$' -and ($Options.ContainsKey('From') -or $Options.ContainsKey('To'))))
    $response = [pscustomobject]@{
        search_contract_version = 1; scope = $scope; query = $query; status = 'error'
        exit_code = 2; sources = [pscustomobject]@{}; diagnostics = @()
    }
    $errorMessage = Get-MdhSearchRequestError $Options

    if ($errorMessage) {
        $response.diagnostics = @([pscustomobject]@{ code = 'INVALID_ARGUMENT'; message = $errorMessage -join ' ' })
    }
    else {
        $configError = $null
        try {
            if (-not $Context) { $Context = Get-MdhConfigContext }
        }
        catch {
            $configError = $_.Exception.Message
        }
        $daily = if ($scope -eq 'All') {
            if ($configError) { New-MdhDbFailure 'search' 2 'INVALID_CONFIG' $configError }
            else {
                Invoke-MdhDbCommand -Context $Context -Operation 'search' -Arguments (
                    $Arguments + @(Get-MdhSearchConceptArguments $Options $Context))
            }
        }
        $invalidRelatedConfig = $Options.Related -and $daily.exit_code -eq 2 -and
            $daily.diagnostics[0].code -in 'INVALID_CONFIG', 'INVALID_CONCEPT_CONFIG', 'UNKNOWN_CONCEPT'
        $quicknotes = if (-not $excludeNotes -and -not $invalidRelatedConfig) {
            if ($configError) { New-MdhDbFailure 'search' 2 'INVALID_CONFIG' $configError }
            else { Invoke-MdhQuickNotesSearch -Context $Context -Query $query -Kind $Options.Kind }
        }
        $quickStatus = if ($quicknotes.exit_code -eq 0) { 'success' } else { 'error' }
        $sources = [ordered]@{}
        if ($scope -eq 'All') {
            $dailyStatus = if ($daily.exit_code -eq 0) { 'success' } else { 'error' }
            $sources.daily = [pscustomobject]@{
                status = $dailyStatus; response = $daily
                filters = [pscustomobject]@{ from = $Options.From; to = $Options.To; include_stale = [bool]$Options.IncludeStale }
            }
        }
        if ($excludeNotes) {
            $response | Add-Member -NotePropertyName excluded_sources -NotePropertyValue @(
                [pscustomobject]@{ source = 'quicknotes'; reason = 'UNSUPPORTED_CONDITIONS' })
        }
        elseif (-not $invalidRelatedConfig) {
            $sources.quicknotes = [pscustomobject]@{
                status = $quickStatus; exit_code = $quicknotes.exit_code
                result = $quicknotes.result; diagnostics = $quicknotes.diagnostics
            }
        }
        $response.sources = [pscustomobject]$sources
        $successes = @($sources.Values | Where-Object status -eq 'success').Count
        if ($successes -eq $sources.Count) { $response.status = 'success'; $response.exit_code = 0 }
        elseif ($successes) { $response.status = 'partial'; $response.exit_code = 1 }
        elseif ($invalidRelatedConfig -or ($excludeNotes -and $daily.exit_code -eq 2 -and
            $daily.diagnostics[0].code -in 'UNKNOWN_CONCEPT', 'INVALID_CONCEPT_CONFIG')) {
            $response.exit_code = 2
            $response.diagnostics = $daily.diagnostics
        }
        else { $response.exit_code = 4 }

        $window = if ($Options.Raw -and $Options.ContainsKey('Limit')) {
            Get-MdhSearchWindow -DailyResult $daily.result -QuickResult $quicknotes.result -Limit $Options.Limit -Raw -ResourceSearch:([bool]$Options.Kind)
        }
        elseif (-not $Options.Raw) {
            Get-MdhSearchWindow -DailyResult $daily.result -QuickResult $quicknotes.result -Limit $DisplayLimit -ResourceSearch:([bool]$Options.Kind)
        }
        if ($Options.Raw -and -not $window -and $Options.Kind) {
            $window = Get-MdhSearchWindow -DailyResult $daily.result -QuickResult $quicknotes.result -Raw -ResourceSearch
        }
        if ($Options.Raw -and $window) {
            $response | Add-Member -NotePropertyName search_window -NotePropertyValue $window
        }
        if (-not $Options.Raw -and -not $invalidRelatedConfig) {
            $palette = Get-MdhCliPalette
            Write-Host (Format-MdhCliText "mdsearch | $(ConvertTo-MdhSafeSearchText $query)" 'heading' $palette)
            if ($successes) { Write-MdhSearchWindow $window }
            if ($scope -eq 'All') {
                $lines = $window.total_matching_lines
                $count = $window.total_groups
                $totals = if ($response.status -eq 'success') { '' } else { '（成功した検索元のみ）' }
                if ($successes) { Write-Host "$count グループ / $lines 一致行$totals" }
                Write-Host ''
                if ($dailyStatus -eq 'success') {
                    Write-MdhSearchList -Context $Context -Query $query -Result $daily.result -FullPath:$Options.FullPath -HideQuery -DisplayRoot $DisplayRoot -Take $window.sources.daily.returned_groups
                }
                else {
                    Write-Host (Format-MdhCliText 'DAILY' 'group' $palette)
                    Write-Host "検索失敗: $(ConvertTo-MdhSafeSearchText ($daily.diagnostics.message -join ' '))"
                }
                Write-Host ''
            }
            Write-Host (Format-MdhCliText 'QUICKNOTES' 'group' $palette)
            if (-not $excludeNotes -and $scope -eq 'All' -and ($Options.From -or $Options.To)) {
                Write-Host 'QuickNotesには日付制限を適用しません。'
            }
            if ($excludeNotes) { Write-Host 'QuickNotes は指定条件に対応しないため検索対象外です。' }
            elseif ($quickStatus -eq 'success') {
                Write-MdhQuickNotesSearchList -Context $Context -Result $quicknotes.result -FullPath:$Options.FullPath -DisplayRoot $DisplayRoot -Take $window.sources.quicknotes.returned_groups
            }
            else {
                Write-Host "検索失敗: $(ConvertTo-MdhSafeSearchText ($quicknotes.diagnostics.message -join ' '))"
            }
            if ($daily.result.related) {
                Write-MdhRelatedSearchList -Related $daily.result.related -Context $Context -FullPath:$Options.FullPath -DisplayRoot $DisplayRoot
            }
            if ($response.status -eq 'partial') { Write-Host '検索状態: 部分失敗。成功した検索元の結果を表示しています。' }
        }
    }

    $global:LASTEXITCODE = $response.exit_code
    if ($Options.Raw) { Write-Output $response }
    if ($Options.DebugInfo) { Write-MdhSearchDebug $response }
    if ($response.sources.daily.response.result.incomplete -or $response.sources.quicknotes.result.incomplete) {
        Write-Warning '検索結果が不完全です。各検索元の状態と診断を確認してください。'
    }
    if ($response.status -ne 'success') {
        $summary = if ($response.diagnostics.Count) { $response.diagnostics[0].message }
        elseif ($response.status -eq 'partial') { '検索が部分失敗しました。' }
        else { '検索に失敗しました。' }
        Write-Error -Message $summary -ErrorId "MDH_SEARCH_$($response.exit_code)"
    }
}

function Get-MdhSearchConceptArguments {
    param($Options, $Context)
    if ($Options.ContainsKey('Concept')) {
        "--concept=$($Options.Concept)"
    }
    if ($Options.Related) { '--related' }
    if ($Options.Related -or $Options.ContainsKey('Concept')) {
        "--config=$($Context.ConfigPath)"
        "--expected-config-hash=$($Context.ConfigHash)"
    }
}

<#
.SYNOPSIS
日報・QuickNotes を検索します。
.DESCRIPTION
検索語の部分一致を表示します。空白区切りの複数語は AND です。
.PARAMETER Query
検索語を指定します。Type、Concept、From、To、Kind のいずれかがあれば省略できます。
.PARAMETER Type
日報の Topic を単一の Type で絞ります。
.PARAMETER Concept
日報の Topic を登録済みの単一 Concept で絞ります。
.PARAMETER Related
検索語と登録Conceptを使って、関連する日報Topicを直接一致の後に表示します。
Daily、Allで指定できます。通常は関連候補10件、Rawでは全件を返します。
.PARAMETER Limit
グループの上限です。0 は全件。既定は通常表示で 20、Raw で全件です。
通常表示は各グループの先頭 5 一致行を表示します。
.PARAMETER From
検索開始日を yyyy-MM-dd で指定します。当日を含みます。
.PARAMETER To
検索終了日を yyyy-MM-dd で指定します。当日を含みます。
.PARAMETER IncludeStale
STALE の最後の正常スナップショットも検索します。
.PARAMETER List
通常と同じ検索結果一覧を表示します。
.PARAMETER FullPath
一覧のファイルパスを絶対パスで表示します（既定）。明示的な -FullPath:$false は従来の相対表示を使います。
.PARAMETER Raw
一覧表示を省略し、構造化応答を返します。
.PARAMETER DebugInfo
JSON 応答の詳細を情報ストリームに表示します。
.PARAMETER Scope
検索元として Daily、QuickNotes、All を指定します。既定は Daily です。
.PARAMETER Kind
Image、Url、または両方で、該当グループ内のリンクを絞ります。検索語を省略できます。Relatedとの併用はできません。
.EXAMPLE
mdsearch '図書 CSV' -Raw
.EXAMPLE
mdsearch -Concept DB技術 -From 2026-12-01 -Limit 10
.EXAMPLE
mdsearch 'SQLite' -Scope All -Related
.NOTES
索引の位置は現在の原文と異なる場合があります。
#>
function mdsearch {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)]
        [AllowEmptyString()]
        [string]$Query,

        [string]$From,
        [Alias('T')]
        [string]$To,
        [switch]$IncludeStale,
        [Alias('L', 'Li')]
        [switch]$List,
        [switch]$FullPath = $true,
        [Alias('R')]
        [switch]$Raw,
        [switch]$DebugInfo,
        [ValidateSet('Daily', 'QuickNotes', 'All')]
        [string]$Scope = 'Daily',
        [string]$Type,
        [string]$Concept,
        [int]$Limit,
        [switch]$Related,
        [ValidateSet('Image', 'Url')]
        [string[]]$Kind
    )

    $options = @{} + $PSBoundParameters
    $options.FullPath = $FullPath
    $options.Scope = switch ($Scope) { 'All' { 'All' } 'QuickNotes' { 'QuickNotes' } default { 'Daily' } }
    Invoke-MdhSearch -Options $options
}

function Invoke-MdhSearch {
    param([hashtable]$Options, $Context)

    $location = Get-Location
    $displayRoot = if ($location.Provider.Name -eq 'FileSystem') { $location.ProviderPath }
    $displayLimit = if ($Options.ContainsKey('Limit')) { $Options.Limit } else { 20 }
    $query = [string]$Options.Query
    $raw = [bool]$Options.Raw
    $fullPath = [bool]$Options.FullPath
    $arguments = @("--query=$Query")
    if ($Options.ContainsKey('Type')) { $arguments += "--type=$($Options.Type)" }
    if ($Options.ContainsKey('From')) { $arguments += "--from=$($Options.From)" }
    if ($Options.ContainsKey('To')) { $arguments += "--to=$($Options.To)" }
    if ($Options.IncludeStale) { $arguments += '--include-stale' }
    foreach ($kind in $Options.Kind) { $arguments += "--kind=$($kind.ToLowerInvariant())" }
    if ($Options.Scope -ne 'Daily') {
        Invoke-MdhExtendedSearch -Options $options -Arguments $arguments -DisplayRoot $displayRoot -DisplayLimit $displayLimit -Context $Context
        return
    }
    $requestError = Get-MdhSearchRequestError $options
    if ($requestError) {
        $response = New-MdhDbFailure 'search' 2 'INVALID_ARGUMENT' ($requestError -join ' ')
    }
    else {
        try {
            if (-not $Context) { $Context = Get-MdhConfigContext }
            $response = Invoke-MdhDbCommand -Context $Context -Operation 'search' -Arguments (
                $arguments + @(Get-MdhSearchConceptArguments $options $Context))
        }
        catch {
            $response = New-MdhDbFailure 'search' 2 'INVALID_CONFIG' $_.Exception.Message
        }
    }
    if ($response.exit_code -eq 0) {
        if (-not $Raw) {
            $window = Get-MdhSearchWindow -DailyResult $response.result -Limit $displayLimit -ResourceSearch:([bool]$Options.Kind)
            Write-MdhSearchList -Context $Context -Query $Query -Result $response.result -FullPath:$FullPath -DisplayRoot $displayRoot -Take $window.returned_groups
            Write-MdhSearchWindow $window
            if ($response.result.related) {
                Write-MdhRelatedSearchList -Related $response.result.related -Context $Context -FullPath:$FullPath -DisplayRoot $displayRoot
            }
        }
        elseif ($Options.ContainsKey('Limit') -or $Options.Kind) {
            $window = Get-MdhSearchWindow -DailyResult $response.result -Limit $Options.Limit -Raw -ResourceSearch:([bool]$Options.Kind)
            $response | Add-Member -NotePropertyName search_window -NotePropertyValue $window
        }
    }
    if ($Options.DebugInfo) {
        Write-MdhSearchDebug $response
    }
    if (-not $Raw -and $response.exit_code -ge 2) {
        Write-Host 'mdsearch | 検索に失敗しました。診断を確認し、索引の状態は md-db -Status で確認できます。'
    }
    Write-MdhDbResult $response -DisplayOnly:(-not $Raw) -SafeSearchText:(-not $Raw)
}


function Write-MdhSearchResources {
    param($Hit)
    $palette = Get-MdhCliPalette
    foreach ($resource in $Hit.links) {
        $icon = if ($resource.resource_kind -eq 'image') { '▧ 画像' } else { '↗ URL' }
        $section = if ($resource.section_title) { "$($resource.section_title) | " } else { '' }
        Write-Host (Format-MdhCliText (ConvertTo-MdhSafeSearchText "  $icon | ${section}L$($resource.line) | $($resource.target)") 'link' $palette)
    }
}

function Open-MdhSearchResource {
    param([string]$Target)
    Start-Process -FilePath $Target -ErrorAction Stop | Out-Null
}

function Open-MdhSearchLink {
    [CmdletBinding()]
    param([ValidateSet('daily','quicknotes')][string]$Source, [string]$Path, [string]$Hash, $Link, $Context)
    if (-not $Context) { $Context = Get-MdhConfigContext }
    if ($Hash -cnotmatch '^[0-9a-f]{64}$' -or $null -eq $Link -or $Link.resource_kind -notin 'image','url') {
        throw 'リンク情報が不正です。再検索してください。'
    }
    $value = if ($Source -eq 'daily') { $Context.Config.paths.daily } else { $Context.Config.paths.quicknotes }
    $root = Get-MdhDbAbsolutePath -Value $value -Root $Context.Root
    $settings = @{ Root=$Context.Root; Python=if ($Context.Config.db.python) { Get-MdhDbAbsolutePath -Value $Context.Config.db.python -Root $Context.Root } }
    $python = Resolve-MdhDbPython -Settings $settings
    $response = Invoke-MdhDbProcess -Python $python -Operation 'resolve-link' -Arguments @(
        "--root=$root", "--source=$Path", "--hash=$Hash", "--start=$($Link.start)", "--stop=$($Link.stop)",
        "--resource-kind=$($Link.resource_kind)", "--target=$($Link.target)")
    if ($response.exit_code -ne 0 -or -not $response.result.target) {
        throw "リンクを確認できません。再検索してください。$($response.diagnostics.message -join ' / ')"
    }
    Open-MdhSearchResource $response.result.target
}
