function Test-MdhSameAggregateOutputFile {
    param([string]$ActualPath, [string]$LogicalPath)

    if (-not $IsWindows) { return $false }
    try {
        if (-not ('MdhAggregateDisplayFileIdentity' -as [type])) {
            Add-Type -TypeDefinition @'
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class MdhAggregateDisplayFileIdentity
{
    private const int FileIdInfoClass = 18;

    [StructLayout(LayoutKind.Sequential)]
    private struct FileIdInfo
    {
        public ulong VolumeSerialNumber;
        public ulong FileIdLow;
        public ulong FileIdHigh;
    }

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandleEx(
        SafeFileHandle handle, int informationClass, out FileIdInfo info, uint size);

    public static bool SameFile(string actualPath, string logicalPath)
    {
        const FileShare share = FileShare.ReadWrite | FileShare.Delete;
        using (var actual = new FileStream(actualPath, FileMode.Open, FileAccess.Read, share))
        using (var logical = new FileStream(logicalPath, FileMode.Open, FileAccess.Read, share))
        {
            const uint size = 24;
            return GetFileInformationByHandleEx(actual.SafeFileHandle, FileIdInfoClass, out var a, size)
                && GetFileInformationByHandleEx(logical.SafeFileHandle, FileIdInfoClass, out var b, size)
                && (a.FileIdLow != 0 || a.FileIdHigh != 0)
                && a.VolumeSerialNumber == b.VolumeSerialNumber
                && a.FileIdLow == b.FileIdLow
                && a.FileIdHigh == b.FileIdHigh;
        }
    }
}
'@ -ErrorAction Stop
        }
        [MdhAggregateDisplayFileIdentity]::SameFile($ActualPath, $LogicalPath)
    }
    catch {
        Write-Verbose '集約出力ファイルの同一性を確認できませんでした。'
        $false
    }
}

function Format-MdhAggregateDisplayPath {
    param(
        [string]$Path,
        [string]$Root,
        [string]$AggregateRoot,
        [ValidateSet('Concept', 'Monthly', 'Weekly')]
        [string]$OutputKind,
        [string]$PeriodKey
    )

    if (-not [IO.Path]::IsPathFullyQualified($Path)) { return $Path }
    try {
        $logicalRoot = Get-MdhDbAbsolutePath -Value $AggregateRoot -Root $Root
        $logicalRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($logicalRoot))
    }
    catch {
        return $Path
    }

    $relativePath = $null
    $segments = $Path -split '[\\/]'
    switch ($OutputKind) {
        'Concept' {
            if ($segments.Count -lt 5 -or $segments[-3] -ne 'Concept' -or
                [IO.Path]::GetExtension($segments[-1]) -ne '.md' -or $segments[-2] -in '.', '..') {
                return $Path
            }
            $relativePath = Join-Path 'Concept' (Join-Path $segments[-2] $segments[-1])
        }
        { $_ -in 'Monthly', 'Weekly' } {
            if ($segments.Count -lt 3 -or $segments[-2] -ne $OutputKind -or
                $segments[-1] -cne "$PeriodKey.md") {
                return $Path
            }
            $relativePath = Join-Path $OutputKind $segments[-1]
        }
    }

    if (-not $relativePath) { return $Path }

    try {
        $logicalPath = Get-MdhDbAbsolutePath -Value $relativePath -Root $logicalRoot
        if ($logicalPath -ceq $Path) { return $Path }
        if (Test-MdhSameAggregateOutputFile -ActualPath $Path -LogicalPath $logicalPath) {
            return $logicalPath
        }
    }
    catch {
        Write-Verbose '論理表示パスを組み立てられないため、実際のパスを表示します。'
    }
    return $Path
}

function Invoke-MdhAggregate {
    [CmdletBinding()]
    param([string]$Operation, [string[]]$Arguments = @(), [string]$WorkingDirectory,
        [string]$ScopeLabel, [switch]$All, [switch]$Raw, $Context,
        [System.Collections.IDictionary]$ProfileDetail)

    $module = 'mdh_db.aggregate_cli'
    try {
        if (-not $Raw) { $Context = Get-MdhConfigContext }
        $root = $Context.Root
        if (-not $root -or -not $Context.Config.paths.daily -or -not $Context.Config.paths.aggregate) {
            throw 'MDH を読み込んでから集約コマンドを実行してください。'
        }
        $configuredPython = $Context.Config.db.python
        if ($null -ne $configuredPython -and $configuredPython -isnot [string]) {
            throw 'config.db.python は文字列で指定してください。'
        }
        $settings = @{
            Root = $root
            Python = if ($configuredPython) { Get-MdhDbAbsolutePath -Root $root -Value $configuredPython }
        }
    }
    catch {
        $global:LASTEXITCODE = 2
        Write-Error $_
        return
    }

    $environmentTimer = if ($ProfileDetail) { [Diagnostics.Stopwatch]::StartNew() }
    if ($ProfileDetail) { $ProfileDetail.PythonEnvironmentChecks++ }
    try {
        $python = Resolve-MdhDbPython -Settings $settings -Module $module
    }
    catch {
        $global:LASTEXITCODE = 3
        Write-Error $_
        return
    }
    finally {
        if ($environmentTimer) {
            $environmentTimer.Stop()
            $ProfileDetail.PythonEnvironmentMs += $environmentTimer.Elapsed.TotalMilliseconds
        }
    }
    try {
        $argumentsToSend = @(
            "--config=$($Context.ConfigPath)"
            "--expected-config-hash=$($Context.ConfigHash)"
            "--daily-root=$($Context.Config.paths.daily)"
            "--aggregate-root=$($Context.Config.paths.aggregate)"
            "--cwd=$WorkingDirectory"
        ) + $Arguments
        if ($Context.Config.paths.quicknotes) {
            $argumentsToSend += "--quicknotes-root=$($Context.Config.paths.quicknotes)"
        }
        if ($Context.Config.todo) {
            $argumentsToSend += "--todo-file=$(Get-MdhTodoPath -Context $Context)"
        }
        $processTimer = if ($ProfileDetail) { [Diagnostics.Stopwatch]::StartNew() }
        if ($ProfileDetail) { $ProfileDetail.AggregateProcessCalls++ }
        try { $result = Invoke-MdhDbProcess -Python $python -Module $module -Operation $Operation -Arguments $argumentsToSend }
        catch {
            if ($Raw) { $_.Exception.Data['MdhResponseLost'] = $true }
            throw
        }
        finally {
            if ($processTimer) {
                $processTimer.Stop()
                $ProfileDetail.AggregateProcessMs += $processTimer.Elapsed.TotalMilliseconds
            }
        }
    }
    catch {
        $global:LASTEXITCODE = 4
        Write-Error $_
        return
    }

    if ($Raw) { return $result }
    $global:LASTEXITCODE = [int]$result.exit_code
    if ($Operation -in 'monthly', 'weekly') {
        if ($result.exit_code -eq 0) {
            $palette = Get-MdhCliPalette
            $record = $result.result
            $outputKind = if ($Operation -eq 'monthly') { 'Monthly' } else { 'Weekly' }
            $displayPath = Format-MdhAggregateDisplayPath -Path $record.path -Root $Context.Root `
                -AggregateRoot $Context.Config.paths.aggregate -OutputKind $outputKind -PeriodKey $record.period.key
            $state = if ($record.changed) { '更新' } else { '変更なし' }
            Write-MdhCliStatus OK "$ScopeLabel $($record.period.key) | 記録 $($record.recorded_days) 日 | Topic $($record.topic_count) 件 | 完了TODO $($record.completion_count) 件 | $state" $palette
            Write-Host (Format-MdhCliText (ConvertTo-MdhManagementText $displayPath) 'link' $palette)
        }
    }
    elseif (-not $result.result.markdown) {
        $palette = Get-MdhCliPalette
        Write-Host (Format-MdhCliText "mdrun | $(ConvertTo-MdhManagementText $ScopeLabel)" 'heading' $palette)
        if ($result.result.registered) { Write-MdhCliStatus OK 'Concept を登録しました。' $palette }

        $changed = $unchanged = $empty = 0
        $entries = @($result.result.concepts | Where-Object { $null -ne $_ })
        foreach ($group in ($entries | Group-Object -CaseSensitive -Property category)) {
            $indent = if ($group.Name) { '  ' } else { '' }
            if ($group.Name) {
                Write-Host (Format-MdhCliText (ConvertTo-MdhManagementText $group.Name) 'group' $palette)
            }
            foreach ($entry in $group.Group) {
                $name = ConvertTo-MdhManagementText $entry.name
                if (-not $entry.topics) {
                    $empty++
                    Write-MdhCliStatus INFO "$name | 0 Topic | 該当なし" $palette $indent
                }
                elseif ($entry.path) {
                    $state = if ($entry.changed) { $changed++; '更新' } else { $unchanged++; '変更なし' }
                    $displayPath = Format-MdhAggregateDisplayPath -Path $entry.path -Root $Context.Root `
                        -AggregateRoot $Context.Config.paths.aggregate -OutputKind Concept
                    Write-MdhCliStatus OK "$name | $($entry.topics) Topic | $state" $palette $indent
                    Write-Host (Format-MdhCliText "$indent  $(ConvertTo-MdhManagementText $displayPath)" 'link' $palette)
                }
            }
        }
        if ($Operation -eq 'run' -and $result.exit_code -in 0, 1) {
            $state = if ($result.exit_code -eq 0) { 'OK' } else { 'WARN' }
            $summary = if ($state -eq 'OK') { '完了' } else { '成功分' }
            Write-MdhCliStatus $state "$summary | $($entries.Count) Concept | 更新 $changed / 変更なし $unchanged / 該当なし $empty" $palette
            if ($All -and $result.exit_code -eq 0) {
                $indexState = if ($result.result.index_changed) { '更新' } else { '変更なし' }
                Write-MdhCliStatus INFO "index.md：$indexState" $palette
            }
        }
    }
    if ($result.result.PSObject.Properties['warnings']) {
        foreach ($warning in $result.result.warnings) { Write-Warning $warning }
    }
    if ($Operation -notin 'monthly', 'weekly' -and $result.result.markdown) {
        Write-Output $result.result.markdown
    }
    if ($result.exit_code -ne 0) {
        $summary = if ($result.exit_code -eq 1) { '集約は一部失敗しました。' } else { '集約に失敗しました。' }
        Write-Error "$summary $($result.diagnostics.message -join ' / ')"
    }
}

<#
.SYNOPSIS
日報のTopicをConceptで集約します。
.DESCRIPTION
引数なしで全登録Conceptを集約し、全件成功時にindexを更新します。
個別、Category指定、登録、プレビュー、exportではindexを更新しません。
.PARAMETER Concept
対象のConceptを指定します。位置引数としても指定できます。
.PARAMETER Category
集約対象または登録先の既存Categoryを指定します。
.PARAMETER Register
登録して集約するConcept名を指定します。新規Conceptの登録先の既定は未分類です。
.PARAMETER Type
個別集約のTypeを指定します。OutputPathを省略するとMarkdownを出力ストリームに返します。
.PARAMETER OutputPath
個別集約のexport先を指定します。相対パスは現在の作業ディレクトリ基準です。
.PARAMETER Monthly
月次レポートを生成します。
.PARAMETER Weekly
月曜始まりの週次レポートを生成します。
.PARAMETER Period
月次は yyyy-MM、週次は週内の日付 yyyy-MM-dd を指定します。
.PARAMETER Previous
前の暦月または暦週を指定します。Period と併用できません。
.PARAMETER Help
このコマンドの詳細ヘルプを表示します。
.EXAMPLE
mdrun
.EXAMPLE
mdrun -Category '学習'
.EXAMPLE
mdrun -Register 'Python' -Category '学習'
.EXAMPLE
mdrun 'Python' -Type Meeting -OutputPath './Python.md'
.EXAMPLE
mdrun -Monthly 2026-11
.EXAMPLE
mdrun -Weekly -Previous
.NOTES
Topicが0件のときは既存の集約・exportを保持します。
#>
function mdrun {
    [CmdletBinding(DefaultParameterSetName = 'All', PositionalBinding = $false)]
    param(
        [Parameter(Position = 0, ParameterSetName = 'All')]
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Single')]
        [ValidateNotNullOrEmpty()]
        [string]$Concept,
        [Parameter(Mandatory, ParameterSetName = 'Category')]
        [Parameter(ParameterSetName = 'Register')]
        [ValidateNotNullOrEmpty()]
        [string]$Category,
        [Parameter(Mandatory, ParameterSetName = 'Register')]
        [ValidateNotNullOrEmpty()]
        [string]$Register,
        [Parameter(ParameterSetName = 'Single')]
        [ValidateNotNullOrEmpty()]
        [string]$Type,
        [Parameter(ParameterSetName = 'Single')]
        [ValidateNotNullOrEmpty()]
        [string]$OutputPath,
        [Parameter(Mandatory, ParameterSetName = 'Monthly')]
        [switch]$Monthly,
        [Parameter(Mandatory, ParameterSetName = 'Weekly')]
        [switch]$Weekly,
        [Parameter(Position = 0, ParameterSetName = 'Monthly')]
        [Parameter(Position = 0, ParameterSetName = 'Weekly')]
        [ValidateNotNullOrEmpty()]
        [string]$Period,
        [Parameter(ParameterSetName = 'Monthly')]
        [Parameter(ParameterSetName = 'Weekly')]
        [switch]$Previous,
        [Parameter(Mandatory, ParameterSetName = 'Help')]
        [switch]$Help
    )

    if ($PSCmdlet.ParameterSetName -eq 'Help') {
        Get-Help -Name mdrun -Full
        return
    }

    $mode = $PSCmdlet.ParameterSetName
    if ($mode -eq 'All' -and $PSBoundParameters.ContainsKey('Concept')) { $mode = 'Single' }
    if ($mode -in 'Monthly', 'Weekly') {
        if (($mode -eq 'Monthly' -and -not $Monthly) -or ($mode -eq 'Weekly' -and -not $Weekly) -or
            ($Previous -and $PSBoundParameters.ContainsKey('Period'))) {
            $global:LASTEXITCODE = 2
            Write-Error '有効な Monthly または Weekly を指定し、Period と Previous はどちらか一方を指定してください。'
            return
        }
        $today = (Get-Date).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    }
    $workingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
    $operation = 'run'
    $scopeLabel = '全Concept'
    $arguments = @()
    switch ($mode) {
        { $_ -in 'Monthly', 'Weekly' } {
            $operation = $mode.ToLowerInvariant()
            $scopeLabel = if ($Monthly) { '月次' } else { '週次' }
            $arguments += "--today=$today"
            if ($PSBoundParameters.ContainsKey('Period')) { $arguments += "--period=$Period" }
            if ($Previous) { $arguments += '--previous' }
        }
        'Single' {
            $scopeLabel = "Concept $Concept"
            $operation = 'reverse'
            $arguments += "--concept=$Concept"
            if ($PSBoundParameters.ContainsKey('Type')) { $arguments += "--type=$Type" }
            if ($PSBoundParameters.ContainsKey('OutputPath')) {
                try {
                    $arguments += "--output=$(Get-MdhDbAbsolutePath -Value $OutputPath -Root $workingDirectory)"
                }
                catch {
                    $global:LASTEXITCODE = 2
                    Write-Error $_
                    return
                }
            }
        }
        'Category' { $scopeLabel = "Category $Category" }
        'Register' {
            $scopeLabel = "登録 $Register"
            if ($PSBoundParameters.ContainsKey('Category')) { $scopeLabel += " | Category $Category" }
            $operation = 'reverse'
            $arguments += "--concept=$Register", '--register'
        }
    }
    if ($PSBoundParameters.ContainsKey('Category')) { $arguments += "--category=$Category" }

    Invoke-MdhAggregate -Operation $operation -Arguments $arguments -WorkingDirectory $workingDirectory -ScopeLabel $scopeLabel -All:($mode -eq 'All')
}

foreach ($mdrunParameter in "Concept", "Register", "Category") {
    $completionCommands = if ($mdrunParameter -eq 'Concept') { 'mdrun', 'mdsearch' } else { 'mdrun' }
    Register-ArgumentCompleter -CommandName $completionCommands -ParameterName $mdrunParameter -ScriptBlock {
        param($commandName, $parameterName, $wordToComplete)

        try {
            $module = 'mdh_db.management_cli'
            $context = Get-MdhConfigContext
            $settings = Get-MdhManagementPythonSettings -Root $context.Root -Context $context
            $python = Resolve-MdhDbPython -Settings $settings -Module $module -SkipWindowsAppsAlias
            $kind = if ($parameterName -eq 'Category') { 'category' } else { 'concept' }
            $prefix = $wordToComplete
            if ($prefix.StartsWith("'")) { $prefix = $prefix.Substring(1).Replace("''", "'").TrimEnd("'") }
            elseif ($prefix.StartsWith('"')) { $prefix = $prefix.Substring(1).TrimEnd('"') }
            $argumentsToSend = @("--config=$($context.ConfigPath)", "--expected-config-hash=$($context.ConfigHash)", "--kind=$kind", "--prefix=$prefix")
            $response = Invoke-MdhDbProcess -Python $python -Module $module -Operation completion -Arguments $argumentsToSend -Timeout 10000
            if ($response.exit_code -eq 0) {
                foreach ($name in $response.result.names) {
                    $quoted = "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($name) + "'"
                    [System.Management.Automation.CompletionResult]::new($quoted, $name, 'ParameterValue', $name)
                }
            }
        }
        catch {
            # Completion remains optional when configuration or Python is unavailable.
        }
    }
}
Remove-Variable mdrunParameter, completionCommands
