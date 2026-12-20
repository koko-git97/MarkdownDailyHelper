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
# WScript.Shell does not expose System.AppUserModel.ID. Set it on the temporary
# link so the Shell can associate its icon and arguments with the GUI process.
if (-not ('Mdh.Native.ShortcutIdentity' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

namespace Mdh.Native {
    public static class ShortcutIdentity {
        [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
        class ShellLink {}

        [StructLayout(LayoutKind.Sequential)]
        struct PropertyKey { public Guid format; public uint id; }

        [StructLayout(LayoutKind.Explicit, Size = 24)]
        struct PropVariant {
            [FieldOffset(0)] public ushort type;
            [FieldOffset(8)] public IntPtr text;
        }

        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"),
         InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IPropertyStore {
            void GetCount(out uint count);
            void GetAt(uint index, out PropertyKey key);
            void GetValue(ref PropertyKey key, out PropVariant value);
            void SetValue(ref PropertyKey key, ref PropVariant value);
            void Commit();
        }

        public static void Set(string path, string appId) {
            var link = new ShellLink();
            var value = new PropVariant { type = (ushort)VarEnum.VT_LPWSTR,
                                          text = Marshal.StringToCoTaskMemUni(appId) };
            try {
                var file = (IPersistFile)link;
                file.Load(path, 2); // STGM_READWRITE
                var key = new PropertyKey {
                    format = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), id = 5
                };
                ((IPropertyStore)link).SetValue(ref key, ref value);
                file.Save(path, true);
            } finally {
                Marshal.FreeCoTaskMem(value.text);
                Marshal.ReleaseComObject(link);
            }
        }
    }
}
'@
}
$shortcut.Save()
try {
    [Mdh.Native.ShortcutIdentity]::Set($temp, 'MarkdownDailyHelper.Gui')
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
