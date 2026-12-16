<#
.SYNOPSIS
MDHのデスクトップ画面を開きます。
.DESCRIPTION
通常は独立したウィンドウで開きます。診断起動ではウィンドウを閉じるまで起動元を使用します。
.PARAMETER Profile
GUIと操作の処理時間をPowerShellに表示します。
.EXAMPLE
mdgui -Verbose -Profile
#>
function mdgui {
    [CmdletBinding()]
    param([switch]$Profile)

    Start-MdhGuiProcess @PSBoundParameters
}

function Start-MdhGuiProcess {
    [CmdletBinding()]
    param([switch]$Profile, [switch]$RunStartup, [switch]$NoOpen, [switch]$SkipDb,
          [switch]$StartupProfile, [switch]$ProfileDetail)

    try {
        if (-not $IsWindows -or $PSVersionTable.PSVersion -lt [version]'7.1') {
            throw 'Windows の PowerShell 7.1 以上を使用してください。'
        }
        $entry = Join-Path $PSScriptRoot '../gui/GuiMain.ps1'
        $pwsh = Join-Path $PSHOME 'pwsh.exe'
        if (-not (Test-Path -LiteralPath $entry -PathType Leaf)) { throw 'GUIファイルが見つかりません。' }
        $arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-Sta', '-File', $entry)
        if ($RunStartup) {
            $arguments += '-RunStartup'
            if ($NoOpen) { $arguments += '-NoOpen' }
            if ($SkipDb) { $arguments += '-SkipDb' }
            if ($StartupProfile) { $arguments += '-StartupProfile' }
            if ($ProfileDetail) { $arguments += '-ProfileDetail' }
        }
        $verboseMode = [bool]$PSBoundParameters['Verbose']
        if ($verboseMode -or $Profile) {
            if ($verboseMode) { $arguments += '-VerboseMode' }
            if ($Profile) { $arguments += '-ProfileMode' }
            & $pwsh @arguments
            return
        }
        $start = [Diagnostics.ProcessStartInfo]::new($pwsh)
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
        $child = [Diagnostics.Process]::Start($start)
        $child.Dispose()
    }
    catch { Write-Warning "MDH GUIを起動できません。$($_.Exception.Message)" }
}
