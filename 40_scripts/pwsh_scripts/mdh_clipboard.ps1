<#
.SYNOPSIS
コピーしたMarkdownを貼り付け用の書式付きデータに変換します。
.EXAMPLE
mdcopy
通常のCtrl+CでMarkdownをコピーしてから実行します。
#>
function mdcopy {
    [CmdletBinding(PositionalBinding = $false)]
    param()

    $code = 3
    if ($IsWindows) {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $scriptPath = Join-Path $root '40_scripts/py_scripts/mdh_clipboard.py'
        $venv = Join-Path $root '.venv/Scripts/python.exe'
        $candidates = @(
            if (Test-Path -LiteralPath $venv -PathType Leaf) { $venv }
            Get-Command python.exe -All -CommandType Application -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty Source
        )
        foreach ($python in $candidates | Select-Object -Unique) {
            if ($python -match '[\\/]Microsoft[\\/]WindowsApps[\\/]python\.exe$') { continue }

            $code = Invoke-MdhClipboardPython -Python $python -ScriptPath $scriptPath
            if ($code -ne 3) { break }
        }
    }

    $global:LASTEXITCODE = $code
    switch ($code) {
        0 { Write-Host 'Markdownの書式付きコピーができました。貼り付け先で Ctrl+V を押してください。' }
        1 { Write-Warning '書式の格納に失敗しました。Markdown原文は貼り付けられます。' }
        2 { Write-Warning '変換できるテキストがありません。Markdownをコピーしてから実行してください。' }
        3 { Write-Warning 'Windows用Python 3.10以上と markdown-it-py が必要です。専用venvまたはPATHを確認してください。' }
        default { Write-Warning '書式付きコピーを完了できませんでした。必要に応じて元のMarkdownをコピーし直して再実行してください。' }
    }
}

function Invoke-MdhClipboardPython {
    param([string]$Python, [string]$ScriptPath)

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Python
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($argument in @('-E', '-B', '-X', 'utf8', $ScriptPath)) {
        $start.ArgumentList.Add($argument)
    }

    try { $process = [Diagnostics.Process]::Start($start) }
    catch { return 3 }
    try {
        $stdout = $process.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
        $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        $process.WaitForExit()
        $null = $stdout.GetAwaiter().GetResult()
        $null = $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -in 10..14) { return ($process.ExitCode - 10) }
        return 4
    }
    finally { $process.Dispose() }
}
