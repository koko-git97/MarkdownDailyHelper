#Requires -Version 7.1
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Destination = [Environment]::GetFolderPath('DesktopDirectory')
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Windowsで実行してください。' }
$folder = Get-Item -LiteralPath $Destination -ErrorAction Stop
if ($folder -isnot [IO.DirectoryInfo]) { throw '作成先フォルダーを指定してください。' }

$pwsh = Join-Path $PSHOME 'pwsh.exe'
$entry = Join-Path $PSScriptRoot 'GuiMain.ps1'
$icon = Join-Path $PSScriptRoot 'mdh.ico'
foreach ($path in $pwsh,$entry,$icon) {
    if (-not [IO.File]::Exists($path)) { throw "必要なファイルがありません: $path" }
}
$link = Join-Path $folder.FullName 'Markdown Daily Helper.lnk'
if (Test-Path -LiteralPath $link) { throw "同名の項目があります。上書きしません: $link" }

# WScript.Shell.Save can overwrite. Publish with a non-replacing rename.
$temp = Join-Path $folder.FullName ("MDH-" + [guid]::NewGuid() + '.lnk')
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($temp)
$shortcut.TargetPath = $pwsh
$shortcut.Arguments = '-NoLogo -NoProfile -NonInteractive -Sta -WindowStyle Hidden -File "' + $entry + '" -RunStartup'
$shortcut.WorkingDirectory = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$shortcut.IconLocation = "$icon,0"
$shortcut.Description = '日報とTODOを準備してMarkdown Daily Helperを使う'
$shortcut.Save()
try {
    [IO.File]::Move($temp,$link)
}
catch {
    $item = Get-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    if ($item -is [IO.FileInfo] -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        [IO.File]::Delete($temp)
    }
    throw
}
$link
