# Diagnostics deliberately bypass Initialize-MDH and the normal loader.
function Get-MdhWpfDiagnostic {
    try {
        if ($env:OS -ne 'Windows_NT') { throw 'WPF は Windows 専用です。' }
        Add-Type -AssemblyName PresentationFramework -ErrorAction Stop
        [pscustomobject]@{ State = '正常'; Detail = 'PresentationFramework を読み込めます。' }
    }
    catch {
        [pscustomobject]@{ State = '利用不可'; Detail = "GUI を利用できません。Windows の PowerShell 7 と .NET/WPF 環境を確認してください。$($_.Exception.Message)" }
    }
}

function Get-MdhPythonDiagnostic {
    param($Settings)
    $failures = $null
    try {
        $selected = Resolve-MdhDbPython -Settings $Settings -SkipWindowsAppsAlias -IncludeEnvironment -FailureDetails ([ref]$failures)
        [pscustomobject]@{ State = '正常'; Python = $selected.Path; Detail = "選択: $($selected.Path) | Python $($selected.Environment.python) | SQLite $($selected.Environment.sqlite) | $($selected.Environment.dependencies | ConvertTo-Json -Compress)" }
    }
    catch {
        $detail = $_.Exception.Message + ' Python 3.10以上・SQLite 3.35以上と製品 requirements.txt、db.python / .venv / PATH を確認してください。明示指定の不備では代替しません。'
        foreach ($failure in $failures) {
            if ($failure.DependencyFailure) {
                $exe = "'" + $failure.Path.Replace("'", "''") + "'"
                $requirements = "'" + (Join-Path $Settings.Root '40_scripts/py_scripts/mdh_db/requirements.txt').Replace("'", "''") + "'"
                $detail += "`n依存関係を修正する場合の候補 $($failure.Path): & $exe -m pip install -r $requirements`n導入後に診断を再実行し、採用先を確認してください。"
            }
        }
        [pscustomobject]@{ State = '利用不可'; Python = $null; Detail = $detail }
    }
}

<#
.SYNOPSIS
環境・設定・保存先・DBを読み取り専用で診断します。
.PARAMETER Raw
構造化された診断項目を返します。
.EXAMPLE
mddoctor
.EXAMPLE
mddoctor -Raw
.NOTES
未導入環境ではルートの diagnose.ps1 を pwsh -NoProfile で実行してください。
#>
function mddoctor {
    [CmdletBinding()]
    param([switch]$Raw, [string]$Root = ([IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))))

    $items = [Collections.Generic.List[object]]::new()
    $Root = [IO.Path]::GetFullPath($Root)
    $platform = $env:OS -eq 'Windows_NT' -and $PSVersionTable.PSVersion -ge [version]'7.1'
    $items.Add([pscustomobject]@{ Check = 'PowerShell・OS'; State = $(if ($platform) { '正常' } else { '利用不可' }); Detail = "$($PSVersionTable.PSVersion) | $([Runtime.InteropServices.RuntimeInformation]::OSDescription) | 必要条件: Windows / PowerShell 7.1以上" })
    $wpf = Get-MdhWpfDiagnostic
    $items.Add([pscustomobject]@{ Check = 'WPF'; State = $wpf.State; Detail = $wpf.Detail })
    $configPath = Join-Path $Root '50_settings/config.json'
    $config = $null
    $configState = '正常'
    try {
        # Get-Item distinguishes missing paths from access errors; never generate Config.
        $entry = Get-Item -LiteralPath $configPath -Force -ErrorAction Stop
        if ($entry.PSIsContainer) { throw 'Config のパスがディレクトリです。' }
        $config = Read-MdhConfiguration -MDHRoot $Root -MDHConfig $configPath
        $detail = "$configPath | 共通設定を検証済み。Concept等の機能固有設定は各コマンドで検証します。"
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        $configState = '未設定'; $detail = "$configPath | install.ps1 -WhatIf で計画を確認し、install.ps1 を実行してください。"
    }
    catch { $configState = '異常'; $detail = "$configPath | $($_.Exception.Message) 設定を手動で確認してください。" }
    $items.Add([pscustomobject]@{ Check = 'Config'; State = $configState; Detail = $detail })

    foreach ($name in 'daily', 'quicknotes', 'aggregate') {
        $state = '未設定'; $detail = 'Config を確認後、再診断してください。'
        if ($config) {
            $path = $config.paths.$name
            try {
                $entry = Get-Item -LiteralPath $path -Force -ErrorAction Stop
                if (-not $entry.PSIsContainer) { throw '保存先がディレクトリではありません。' }
                $state = '正常'; $detail = "$path | 存在を確認（書込可否の実書込試験は行いません）。"
            }
            catch { $state = '異常'; $detail = "$path | $($_.Exception.Message) 接続状態と設定を確認してください。診断では作成しません。" }
        }
        $items.Add([pscustomobject]@{ Check = "保存先.$name"; State = $state; Detail = $detail })
    }

    $python = $null
    try {
        if ($configState -eq '異常') { throw 'Config の異常を修正してから再診断してください。' }
        $settings = @{ Root = $Root; Python = $null }
        if ($config) {
            if ($null -ne $config.db -and $config.db -isnot [pscustomobject]) { throw 'config.db は JSON オブジェクトで指定してください。' }
            if ($null -ne $config.db.python -and $config.db.python -isnot [string]) { throw 'db.python は文字列で指定してください。' }
            if ($config.db.python) { $settings.Python = Get-MdhDbAbsolutePath -Value $config.db.python -Root $Root }
        }
        $python = Get-MdhPythonDiagnostic $settings
        $items.Add([pscustomobject]@{ Check = 'Python・SQLite・依存'; State = $python.State; Detail = $python.Detail })
    }
    catch { $items.Add([pscustomobject]@{ Check = 'Python・SQLite・依存'; State = '異常'; Detail = $_.Exception.Message }) }

    $state = '利用不可'; $detail = 'Config と Python 環境を確認して再診断してください。'
    if ($config -and $python.Python) {
        try {
            $db = Get-MdhDbSettings -Context ([pscustomobject]@{ Root = $Root; Config = $config })
            # Existing status uses mode=ro and does not initialize the store or take a writer lock.
            $response = Invoke-MdhDbProcess -Python $python.Python -Operation status -Timeout 10000 -Arguments @("--store=$($db.Store)", "--daily-root=$($db.Daily)")
            if ($response.exit_code -ne 0) { throw ($response.diagnostics.message -join '; ') }
            if (-not $response.result.initialized) {
                $state = '未設定'; $detail = "$($db.Store) | DB未初期化。保存先確認後、必要なら md-db -Rebuild を実行してください。"
            }
            elseif ($response.result.incomplete) {
                $state = '異常'; $detail = "$($db.Store) | 索引は不完全な可能性があります。md-db -Status で詳細を確認し、必要なら md-db -Sync を実行してください。"
            }
            else { $state = '正常'; $detail = "$($db.Store) | 世代 $($response.result.generation) | 最終完全成功 $($response.result.last_full_success)" }
        }
        catch { $state = '異常'; $detail = "$($_.Exception.Message) md-db -Status と保存先・接続状態を確認してください。既存DBを削除せず、再構築の必要性を判断してください。" }
    }
    $items.Add([pscustomobject]@{ Check = 'DB'; State = $state; Detail = $detail })
    $global:LASTEXITCODE = if (@($items | Where-Object State -ne '正常').Count) { 1 } else { 0 }
    if ($Raw) { return $items.ToArray() }
    foreach ($item in $items) { Write-Host "[$($item.State)] $($item.Check): $($item.Detail)" }
}
