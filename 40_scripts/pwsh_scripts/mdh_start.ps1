function New-MdhStartupProfileDetail {
    return [ordered]@{
        ConfigReadMs = 0.0
        DailyListCalls = 0
        DailyListFiles = 0
        DailyListEntries = 0
        DailyListMs = 0.0
        DailyRootChecks = 0
        DailyFileReads = 0
        DailyFileReadMs = 0.0
        DailyFileWrites = 0
        DailyFileWriteMs = 0.0
        TodoFileReads = 0
        TodoFileReadMs = 0.0
        TodoFileWrites = 0
        TodoFileWriteMs = 0.0
        OutlookCalls = 0
        OutlookMs = 0.0
        QuickLinksCalls = 0
        QuickLinksMs = 0.0
        OpenTargets = 0
        OpenResolveMs = 0.0
        OpenCliCalls = 0
        OpenCliMs = 0.0
        PythonEnvironmentChecks = 0
        PythonEnvironmentMs = 0.0
        AggregateProcessCalls = 0
        AggregateProcessMs = 0.0
        DbProcessCalls = 0
        DbProcessMs = 0.0
    }
}

function Write-MdhStartupProfileDetail {
    param([System.Collections.IDictionary]$Metrics)

    $culture = [Globalization.CultureInfo]::InvariantCulture
    Write-Host ''
    Write-Host '[Detailed Performance Profile]'
    Write-Host ('Config load       {0} ms' -f $Metrics.ConfigReadMs.ToString('0.00', $culture))
    Write-Host ('Daily lists       {0} calls | {1} files | {2} dates | {3} ms' -f
        $Metrics.DailyListCalls, $Metrics.DailyListFiles, $Metrics.DailyListEntries,
        $Metrics.DailyListMs.ToString('0.00', $culture))
    Write-Host ('Daily root checks {0}' -f $Metrics.DailyRootChecks)
    Write-Host ('Daily files       {0} reads / {1} ms | {2} writes / {3} ms' -f
        $Metrics.DailyFileReads, $Metrics.DailyFileReadMs.ToString('0.00', $culture),
        $Metrics.DailyFileWrites, $Metrics.DailyFileWriteMs.ToString('0.00', $culture))
    Write-Host ('TODO files        {0} reads / {1} ms | {2} writes / {3} ms' -f
        $Metrics.TodoFileReads, $Metrics.TodoFileReadMs.ToString('0.00', $culture),
        $Metrics.TodoFileWrites, $Metrics.TodoFileWriteMs.ToString('0.00', $culture))
    Write-Host ('Outlook           {0} calls | {1} ms' -f
        $Metrics.OutlookCalls, $Metrics.OutlookMs.ToString('0.00', $culture))
    Write-Host ('Quick Links       {0} calls | {1} ms' -f
        $Metrics.QuickLinksCalls, $Metrics.QuickLinksMs.ToString('0.00', $culture))
    Write-Host ('VS Code           {0} targets | {1} CLI calls | resolve {2} ms | CLI {3} ms' -f
        $Metrics.OpenTargets, $Metrics.OpenCliCalls,
        $Metrics.OpenResolveMs.ToString('0.00', $culture), $Metrics.OpenCliMs.ToString('0.00', $culture))
    Write-Host ('Python environment {0} checks | {1} ms' -f
        $Metrics.PythonEnvironmentChecks, $Metrics.PythonEnvironmentMs.ToString('0.00', $culture))
    Write-Host ('Aggregate process {0} calls | {1} ms' -f
        $Metrics.AggregateProcessCalls, $Metrics.AggregateProcessMs.ToString('0.00', $culture))
    Write-Host ('DB processes      {0} calls | {1} ms' -f
        $Metrics.DbProcessCalls, $Metrics.DbProcessMs.ToString('0.00', $culture))
}

function Invoke-MdhStartupDb {
    param([hashtable]$ProfileStages, $Context, [System.Collections.IDictionary]$ProfileDetail, [ref]$Stages)

    $operation = 'status'
    $stageResults = [ordered]@{ Status = 'FAILED'; Operation = $null; Outcome = 'SKIP'; Failed = $null; Missing = $null }
    if ($Stages) { $Stages.Value = $stageResults }
    $profileStage = $null
    try {
        if ($null -ne $ProfileStages) { $profileStage = Start-MdhProfileStage $ProfileStages 'DB Status' }
        $response = Invoke-MdhDbCommand -Context $Context -Operation $operation -ProfileDetail $ProfileDetail
        Assert-MdhStartupDbResponse -Response $response -Operation $operation
        $state = $response.result
        if ($state.initialized -isnot [bool] -or $state.incomplete -isnot [bool]) {
            throw 'DB 状態の初期化フラグまたは完全性フラグが不正です。'
        }
        foreach ($name in 'generation', 'counts', 'last_attempt', 'last_full_success') {
            if (-not $state.PSObject.Properties[$name]) {
                throw "DB 状態に $name がありません。"
            }
        }
        foreach ($name in 'CURRENT', 'STALE', 'INVALID', 'MISSING', 'DELETED') {
            $count = $state.counts.$name
            if (($count -isnot [int] -and $count -isnot [long]) -or $count -lt 0 -or
                (-not $state.initialized -and $count -ne 0)) {
                throw "DB 状態の $name 件数が不正です。"
            }
        }
        if ($state.initialized) {
            if ($state.generation -isnot [string] -or $state.generation -cnotmatch '^db-[a-f0-9]{32}\.sqlite\z') {
                throw 'DB の世代名が不正です。'
            }
        }
        elseif ($null -ne $state.generation -or $null -ne $state.last_attempt -or
            $null -ne $state.last_full_success -or -not $state.incomplete) {
            throw 'DB が正常な未初期化状態であることを確認できません。'
        }

        if ($null -ne $profileStage) {
            $profileStage.Timer.Stop()
            $profileStage.State = 'OK'
            $profileStage = $null
        }

        $stageResults.Status = 'OK'
        $arguments = @()
        if ($state.initialized) {
            $operation = 'sync'
        }
        else {
            $operation = 'rebuild'
            $arguments = @('--only-if-uninitialized')
        }
        $stageResults.Operation = $operation
        $stageResults.Outcome = 'FAILED'
        Write-Verbose "DB $operation"
        if ($null -ne $ProfileStages) { $profileStage = Start-MdhProfileStage $ProfileStages "DB $operation" }
        $response = Invoke-MdhDbCommand -Context $Context -Operation $operation -Arguments $arguments -ProfileDetail $ProfileDetail
        Assert-MdhStartupDbResponse -Response $response -Operation $operation
        $result = $response.result
        if ($operation -eq 'sync') {
            if ($result.completed -isnot [bool] -or
                ($result.failed -isnot [int] -and $result.failed -isnot [long]) -or
                ($result.missing -isnot [int] -and $result.missing -isnot [long]) -or
                $result.failed -lt 0 -or $result.missing -lt 0 -or
                -not $result.PSObject.Properties['scan_error'] -or $null -ne $result.scan_error) {
                throw 'Sync の結果が不正です。'
            }
            if ($response.exit_code -eq 1 -or -not $result.completed -or
                $result.failed -ne 0 -or $result.missing -ne 0 -or $response.diagnostics.Count -gt 0 -or
                ($result.PSObject.Properties['incomplete'] -and $result.incomplete -ne $false)) {
                $detail = $response.diagnostics.code -join ', '
                Write-Warning "DB Sync は不完全です（failed=$($result.failed), missing=$($result.missing)）。$detail"
                if ($null -ne $profileStage) { $profileStage.State = 'Warning' }
                $stageResults.Outcome = 'WARNING'
                $stageResults.Failed = $result.failed
                $stageResults.Missing = $result.missing
                return 'Sync WARNING'
            }
        }
        elseif ([string]::IsNullOrWhiteSpace($result.path) -or
            ($result.indexed -isnot [int] -and $result.indexed -isnot [long]) -or $result.indexed -lt 0) {
            throw 'Rebuild の結果が不正です。'
        }
        if ($null -ne $profileStage) { $profileStage.State = 'OK' }
        $stageResults.Outcome = 'OK'
        return "$operation OK"
    }
    catch {
        Write-Warning "DB ${operation}: $($_.Exception.Message)"
        return "$operation FAILED"
    }
    finally {
        if ($null -ne $profileStage) { $profileStage.Timer.Stop() }
    }
}

function Invoke-MdhStartupAggregate {
    [CmdletBinding()]
    param($Context, [string]$DateText, [string]$DbState, [hashtable]$ProfileStages,
        [System.Collections.IDictionary]$ProfileDetail)

    $enabled = $Context.Config.startup.auto_aggregate
    if ($null -ne $enabled -and $enabled -isnot [bool]) {
        Write-Warning 'startup.auto_aggregate は JSON の true / false で指定してください。自動集約を省略します。'
        return [ordered]@{ Status = 'WARN'; Outcome = 'Skip (invalid Config)' }
    }
    if ($enabled -ne $true) { return [ordered]@{ Status = 'SKIP'; Outcome = 'OFF' } }
    if ($DbState -ne 'OK') { return [ordered]@{ Status = 'SKIP'; Outcome = 'Skip (DB not ready)' } }
    $stage = $null
    $previousExitCode = $global:LASTEXITCODE
    try {
        if ($null -ne $ProfileStages) { $stage = Start-MdhProfileStage $ProfileStages 'Auto Aggregate' }
        $response = Invoke-MdhAggregate -Operation startup -Arguments @("--today=$DateText") `
            -WorkingDirectory $Context.Root -Raw -Context $Context -ProfileDetail $ProfileDetail
        if ($null -eq $response -or $response.exit_code -ne 0) {
            throw "自動集約に失敗しました。$($response.diagnostics.message -join ' / ')"
        }
        foreach ($message in $response.result.warnings) { Write-Warning $message }
        $status = if ($response.result.warnings.Count) { 'WARN' } else { 'OK' }
        if ($stage) { $stage.State = if ($status -eq 'OK') { 'OK' } else { 'Warning' } }
        return [ordered]@{ Status = $status; Outcome = '完了' }
    }
    catch {
        if ($stage) { $stage.State = 'Warning' }
        Write-Warning "Auto Aggregate: $($_.Exception.Message)"
        return [ordered]@{ Status = 'WARN'; Outcome = '失敗（Daily・TODO・DBの結果は維持）' }
    }
    finally {
        $global:LASTEXITCODE = $previousExitCode
        if ($stage) { $stage.Timer.Stop() }
    }
}

function Assert-MdhStartupDbResponse {
    param($Response, [string]$Operation)

    if ($Response -isnot [pscustomobject] -or $Response.operation -cne $Operation -or
        ($Response.contract_version -isnot [int] -and $Response.contract_version -isnot [long]) -or
        $Response.contract_version -ne 1 -or
        ($Response.exit_code -isnot [int] -and $Response.exit_code -isnot [long]) -or
        $Response.diagnostics -isnot [array]) {
        throw 'DB の応答形式が不正です。'
    }
    if ($Response.exit_code -ne 0 -and ($Operation -ne 'sync' -or $Response.exit_code -ne 1)) {
        $detail = ($Response.diagnostics | ForEach-Object { "$($_.code) $($_.message)" }) -join ' / '
        throw "終了コード $($Response.exit_code)。$detail"
    }
    if ($Response.result -isnot [pscustomobject] -or ($Operation -ne 'sync' -and $Response.diagnostics.Count -ne 0)) {
        throw 'DB の結果または診断情報が不正です。'
    }
}

function Open-MdhStartupFiles {
    [CmdletBinding()]
    param(
        [string]$DateText,
        [string[]]$DailyDates,
        $Context,
        [System.Collections.IDictionary]$ProfileDetail
    )

    $opened = 0
    $warnings = 0
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $resolvedPaths = [Collections.Generic.List[string]]::new()
    $entries = $Context.Config.startup.open_files
    if ($null -ne $entries -and $entries -isnot [array]) {
        Write-Warning 'startup.open_files は配列で指定してください。'
        return '0 items, 1 warning'
    }

    $pathValues = @{ MDH_root = $Context.Root }
    foreach ($name in 'quicknotes', 'daily', 'aggregate') {
        $directory = $Context.Config.paths.$name
        if (-not [string]::IsNullOrWhiteSpace($directory)) {
            $pathValues[$name] = $directory
        }
    }

    foreach ($entry in $entries) {
        $resolutionTimer = if ($ProfileDetail) { [System.Diagnostics.Stopwatch]::StartNew() }
        try {
            if ($entry -isnot [string] -or [string]::IsNullOrWhiteSpace($entry)) {
                throw '表示対象は空でない文字列で指定してください。'
            }
            $path = switch ($entry) {
                '{todo}' { Get-MdhTodoPath -Context $Context }
                '{today_daily}' { Get-MdhDailyPath -Context $Context -DateText $DateText -ProfileDetail $ProfileDetail }
                '{previous_daily}' {
                    $previous = Get-MdhLastDailyDate -Context $Context -BeforeDate $DateText `
                        -DailyDates $DailyDates -ProfileDetail $ProfileDetail
                    if ($previous) { Get-MdhDailyPath -Context $Context -DateText $previous -ProfileDetail $ProfileDetail }
                }
                default {
                    $expanded = Expand-MdhPathPlaceholders -Value $entry -PathValues $pathValues -Setting 'startup.open_files' -RejectIncomplete
                    if ($entry.Contains('{') -and $entry -notmatch '^\{[^{}]+\}(?:[\\/](?![\\/]|[a-z]:)[^{}]*)?$') {
                        throw 'ディレクトリ参照はパスの先頭に1個だけ指定し、後ろには相対パスを指定してください。'
                    }
                    Get-MdhDbAbsolutePath -Root $Context.Root -Value $expanded
                }
            }
            if (-not $path -and $entry -eq '{previous_daily}') { continue }
            if (-not $path -or -not (Test-Path -LiteralPath $path)) { throw '表示対象が見つかりません。' }

            $item = Get-Item -LiteralPath $path -Force
            $directoryReference = $entry -match '^\{([^{}]+)\}$' -and $pathValues.ContainsKey($Matches[1])
            if (($directoryReference -and -not $item.PSIsContainer) -or
                ($entry -in '{todo}', '{today_daily}', '{previous_daily}' -and $item.PSIsContainer)) {
                throw '表示対象のファイル種別が設定と一致しません。'
            }
            $normalized = [IO.Path]::TrimEndingDirectorySeparator($item.FullName)
            if ($seen.Add($normalized)) {
                $resolvedPaths.Add($normalized)
                if ($ProfileDetail) { $ProfileDetail.OpenTargets++ }
            }
        }
        catch {
            Write-Warning "Open ($entry): $($_.Exception.Message)"
            $warnings++
        }
        finally {
            if ($resolutionTimer) {
                $resolutionTimer.Stop()
                $ProfileDetail.OpenResolveMs += $resolutionTimer.Elapsed.TotalMilliseconds
            }
        }
    }
    if ($resolvedPaths.Count -gt 0) {
        $skippedPaths = @()
        $launchFailure = $null
        try {
            $openArguments = @{
                Path         = $resolvedPaths.ToArray()
                RequireCode  = $true
                SkippedPaths = [ref]$skippedPaths
            }
            if ($ProfileDetail) { $openArguments.ProfileDetail = $ProfileDetail }
            Open-IfExist @openArguments
        }
        catch {
            $launchFailure = $_.Exception.Message
        }

        $skippedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($path in $skippedPaths) { $null = $skippedSet.Add($path) }
        foreach ($path in $resolvedPaths) {
            if ($skippedSet.Contains($path)) {
                Write-Warning "Open ($path): 起動直前に表示対象が見つかりません: $path"
                $warnings++
            }
            elseif ($launchFailure) {
                Write-Warning "Open ($path): $launchFailure"
                $warnings++
            }
        }
        if (-not $launchFailure) { $opened = $resolvedPaths.Count - $skippedSet.Count }
    }

    $itemLabel = if ($opened -eq 1) { 'item' } else { 'items' }
    $requests = "Requested $opened $itemLabel"
    if ($warnings -eq 1) { return "$requests, 1 warning" }
    if ($warnings -gt 1) { return "$requests, $warnings warnings" }
    return $requests
}

<#
.SYNOPSIS
当日の日報・TODO・検索用DBを準備します。
.DESCRIPTION
Daily、TODO、DB、有効時の自動集約の順に処理し、設定された項目を VS Code に表示要求します。前段の失敗に応じて後段を省略します。
.PARAMETER Gui
GUIの初回描画後に起動処理を一度実行します。
.PARAMETER NoOpen
VS Code への表示要求を省略します。
.PARAMETER SkipDb
DB の状態確認・同期・再構築を省略します。
.PARAMETER Profile
実行した工程と全体の経過時間をサマリーの後に表示します。
.PARAMETER ProfileDetail
工程別時間に加え、主要なファイル操作・一覧取得・外部プロセスを集計して表示します。
.EXAMPLE
mdstart -NoOpen -SkipDb
.EXAMPLE
mdstart -Profile -NoOpen
.NOTES
表示とDBを省略しても日報とTODOを更新することがあります。
#>
function mdstart {
    [CmdletBinding()]
    param([switch]$NoOpen, [switch]$SkipDb, [switch]$Profile, [switch]$ProfileDetail, [switch]$Gui)

    if ($Gui) {
        Start-MdhGuiProcess -RunStartup -NoOpen:$NoOpen -SkipDb:$SkipDb -StartupProfile:$Profile -ProfileDetail:$ProfileDetail -Verbose:([bool]$PSBoundParameters['Verbose'])
        return
    }
    [void]$PSBoundParameters.Remove('Gui')
    Invoke-MdhStartup @PSBoundParameters
}

function Invoke-MdhStartup {
    [CmdletBinding()]
    param([switch]$NoOpen, [switch]$SkipDb, [switch]$Profile, [switch]$ProfileDetail, [ref]$Result)

    $profileStages = $null
    $profileMetrics = $null
    if ($Profile -or $ProfileDetail) {
        $profileTotal = [System.Diagnostics.Stopwatch]::StartNew()
        $profileStages = @{}
    }
    if ($ProfileDetail) { $profileMetrics = New-MdhStartupProfileDetail }
    $dailyStage = $todoStage = $openStage = $null

    try {
        $ErrorActionPreference = 'Stop'
        $dateText = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        $palette = Get-MdhCliPalette
        Write-Host (Format-MdhCliText "mdstart | $dateText" 'heading' $palette)
        $dailySave = $todoSummary = $dailyDates = $null
        $dailyResult = 'FAILED'
        $todoResult = 'Skip (Daily failed)'
        $dbResult = 'Skip (Daily failed)'
        $dbStages = $null
        $openResult = 'Skip (-NoOpen)'
        $dailyWarnings = @()
        $todoWarnings = @()
        $openWarnings = @()

        try {
            $configTimer = if ($profileMetrics) { [System.Diagnostics.Stopwatch]::StartNew() }
            try {
                $Context = Get-MdhConfigContext
            }
            finally {
                if ($configTimer) {
                    $configTimer.Stop()
                    $profileMetrics.ConfigReadMs += $configTimer.Elapsed.TotalMilliseconds
                }
            }
            Write-Verbose "Daily $dateText"
            if ($Profile -or $ProfileDetail) { $dailyStage = Start-MdhProfileStage $profileStages 'Daily' }
            Start-MdhDaily -Context $Context -DateText $dateText -NoOpen -SaveResultForStartup ([ref]$dailySave) `
                -DailyDatesForStartup ([ref]$dailyDates) -WarningVariable dailyWarnings -ProfileDetail $profileMetrics
            if (-not (Test-Path -LiteralPath (Get-MdhDailyPath -Context $Context -DateText $dateText `
                        -ProfileDetail $profileMetrics) -PathType Leaf)) {
                throw '当日日報を確認できません。'
            }
            $dailyResult = 'OK'
            if ($null -ne $dailyStage) {
                $dailyStage.State = if ($dailyWarnings.Count) { 'Warning' } else { 'OK' }
            }
        }
        catch {
            Write-Warning "Daily: $($_.Exception.Message)"
        }
        finally {
            if ($null -ne $dailyStage) { $dailyStage.Timer.Stop() }
        }

        $dailyState = if ($dailyResult -eq 'FAILED') { 'ERROR' } elseif ($dailyWarnings.Count) { 'WARN' } else { 'OK' }
        $saved = if ($dailySave) { Format-MdhDailySaveState $dailySave.SaveState }
        $dailyDisplay = if ($dailyState -eq 'ERROR') {
            if ($saved) { "失敗 | 対象日報: $saved" } else { '失敗' }
        }
        elseif ($saved) { $saved } else { '完了' }
        if ($dailyState -eq 'WARN') { $dailyDisplay += '（警告付き完了）' }
        Write-MdhCliStatus $dailyState "Daily | $dailyDisplay" $palette

        if ($dailyResult -eq 'OK') {
            $todoResult = 'FAILED'
            $dbResult = 'Skip (TODO failed)'
            try {
                Write-Verbose "TODO $dateText"
                if ($Profile -or $ProfileDetail) { $todoStage = Start-MdhProfileStage $profileStages 'TODO' }
                Update-MdhTodo -Context $Context -DateText $dateText -NoOpen -RequireArchive `
                    -SummaryForStartup ([ref]$todoSummary) -DailyDates $dailyDates `
                    -WarningVariable todoWarnings -ProfileDetail $profileMetrics
                $todoResult = if ($todoWarnings.Count) { 'WARNING' } else { 'OK' }
                if ($null -ne $todoStage) {
                    $todoStage.State = if ($todoWarnings.Count) { 'Warning' } else { 'OK' }
                }
            }
            catch {
                Write-Warning "TODO: $($_.Exception.Message)"
            }
            finally {
                if ($null -ne $todoStage) { $todoStage.Timer.Stop() }
            }
        }
        $todoState = switch ($todoResult) {
            'OK' { 'OK' }
            'WARNING' { 'WARN' }
            'FAILED' { 'ERROR' }
            default { 'SKIP' }
        }
        $todoCounts = if ($todoSummary) { Format-MdhTodoCounts $todoSummary }
        $todoDisplay = switch ($todoState) {
            'OK' { if ($todoCounts) { $todoCounts } else { '完了' } }
            'WARN' { if ($todoCounts) { "警告付き完了 | $todoCounts" } else { '警告付き完了' } }
            'ERROR' {
                $details = @(
                    if ($todoCounts) { $todoCounts }
                    if ($todoSummary -and $null -eq $todoSummary.RoutineAdded -and $null -ne $todoSummary.ArchivedCount) {
                        'TODOへの反映は未確定'
                    }
                )
                if ($details.Count) { "失敗 | $($details -join '、')" } else { '失敗' }
            }
            'SKIP' { '省略（Daily 失敗）' }
        }
        Write-MdhCliStatus $todoState "TODO | $todoDisplay" $palette
        if ($dailyResult -eq 'OK' -and $todoResult -ne 'FAILED') {
            $dbResult = if ($SkipDb) { 'Skip (-SkipDb)' } else {
                Write-Verbose 'DB Status'
                $dbArguments = @{ Context = $Context; ProfileStages = $profileStages; ProfileDetail = $profileMetrics }
                if ($Result) { $dbArguments.Stages = [ref]$dbStages }
                Invoke-MdhStartupDb @dbArguments
            }
        }
        $dbState = switch -Wildcard ($dbResult) {
            'Skip *' { 'SKIP' }
            '* FAILED' { 'ERROR' }
            '* WARNING' { 'WARN' }
            default { 'OK' }
        }
        $dbDisplay = switch ($dbResult) {
            'Skip (Daily failed)' { '省略（Daily 失敗）' }
            'Skip (TODO failed)' { '省略（TODO 失敗）' }
            'Skip (-SkipDb)' { '省略（-SkipDb）' }
            default { $dbResult -replace ' OK$', ' 完了' -replace ' FAILED$', ' 失敗' -replace ' WARNING$', ' 警告付き完了' }
        }
        Write-MdhCliStatus $dbState "DB | $dbDisplay" $palette
        $aggregateResult = Invoke-MdhStartupAggregate -Context $Context -DateText $dateText -DbState $dbState `
            -ProfileStages $profileStages -ProfileDetail $profileMetrics
        if ($aggregateResult.Outcome -ne 'OFF') {
            Write-MdhCliStatus $aggregateResult.Status "Auto Aggregate | $($aggregateResult.Outcome)" $palette
        }
        if (-not $NoOpen) {
            try {
                Write-Verbose 'Open startup.open_files'
                if ($Profile -or $ProfileDetail) { $openStage = Start-MdhProfileStage $profileStages 'VS Code' }
                $openResult = Open-MdhStartupFiles -Context $Context -DateText $dateText `
                    -DailyDates $dailyDates -WarningVariable openWarnings -ProfileDetail $profileMetrics
                if ($null -ne $openStage) {
                    $openStage.State = if ($openWarnings.Count -or $openResult -like '* warning*') { 'Warning' } else { 'OK' }
                }
            }
            catch {
                Write-Warning "Open: $($_.Exception.Message)"
                $openResult = '0 items, display failed'
                $openWarnings = @($_)
            }
            finally {
                if ($null -ne $openStage) { $openStage.Timer.Stop() }
            }
        }

        $openState = if ($NoOpen) { 'SKIP' } elseif ($openWarnings.Count) { 'WARN' } else { 'OK' }
        $openDisplay = switch -Regex ($openResult) {
            '^Skip ' { '省略（-NoOpen）' }
            '^Requested (\d+) items?, (\d+) warnings?$' { "表示要求 $($Matches[1]) 件、警告 $($Matches[2]) 件" }
            '^Requested (\d+) items?$' { "表示要求 $($Matches[1]) 件" }
            '^0 items, 1 warning$' { '表示要求 0 件、警告 1 件' }
            default {
                if ($openState -eq 'OK') { $openState = 'ERROR' }
                '表示要求に失敗'
            }
        }
        Write-MdhCliStatus $openState "VS Code | $openDisplay" $palette
        if ($null -ne $Result) {
            $Result.Value = [ordered]@{
                Date = $dateText
                Daily = [ordered]@{ Status = $dailyState; Save = $dailySave.SaveState }
                Todo = [ordered]@{ Status = $todoState; Counts = $todoSummary }
                Database = [ordered]@{ Status = $dbState; Outcome = $dbResult; Stages = $dbStages }
                Aggregate = $aggregateResult
                Open = [ordered]@{ Status = $openState; SkippedByRequest = [bool]$NoOpen }
            }
        }

        if ($dailyState -eq 'ERROR') { Write-MdhCliStatus ERROR '失敗' $palette }
        elseif ($todoState -eq 'ERROR' -or $dbState -eq 'ERROR') { Write-MdhCliStatus ERROR '部分失敗' $palette }
        elseif ($dailyState -eq 'WARN' -or $todoState -eq 'WARN' -or $dbState -eq 'WARN' -or $aggregateResult.Status -eq 'WARN' -or $openWarnings.Count) {
            Write-MdhCliStatus WARN '警告付き完了' $palette
        }
        else { Write-MdhCliStatus OK '完了' $palette }
    }
    finally {
        if ($Profile -or $ProfileDetail) {
            $profileTotal.Stop()
            Write-MdhPerformanceProfile -Total $profileTotal -Stages $profileStages -Names @(
                'Daily', 'TODO', 'DB Status', 'DB Sync', 'DB Rebuild', 'Auto Aggregate', 'VS Code'
            )
            if ($profileMetrics) { Write-MdhStartupProfileDetail -Metrics $profileMetrics }
        }
    }
}
