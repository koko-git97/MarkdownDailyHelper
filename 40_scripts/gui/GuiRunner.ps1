# Search cards bind to the directory itself, not just its configured spelling.
function Get-MdhGuiRootIdentity([string]$Root) {
    if (-not ('MdhSearchPath' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Text;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class MdhSearchPath {
    [StructLayout(LayoutKind.Sequential)]
    struct FileId { public ulong Volume, Low, High; }

    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
        IntPtr security, uint creation, uint flags, IntPtr template);
    [StructLayout(LayoutKind.Sequential)]
    struct LegacyInfo {
        public uint Attributes, CreatedLow, CreatedHigh, AccessLow, AccessHigh,
            WriteLow, WriteHigh, Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [StructLayout(LayoutKind.Sequential, Size=24)]
    struct Descriptor { public uint Size, Type; public ulong Index; }
    [DllImport("kernel32.dll")]
    static extern bool GetFileInformationByHandle(SafeFileHandle h, out LegacyInfo info);
    [DllImport("kernel32.dll")]
    static extern SafeFileHandle OpenFileById(SafeFileHandle volume, ref Descriptor id,
        uint access, uint share, IntPtr security, uint flags);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetFileInformationByHandleEx(SafeFileHandle h, int kind, out FileId id, uint size);
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
    static extern uint GetFinalPathNameByHandleW(SafeFileHandle h, StringBuilder path, uint size, uint flags);

    public static string FinalPath(SafeFileHandle handle, bool guid) {
        var path = new StringBuilder(32768);
        uint n = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, guid ? 1u : 0u);
        if (n == 0 || n >= path.Capacity) throw new IOException("実パスを確認できません。");
        return path.ToString();
    }

    static string LegacyKey(SafeFileHandle h, out ulong index) {
        if (!GetFileInformationByHandle(h, out var info) || info.Volume == 0 ||
            (info.Attributes & 0x410) != 0x10 || (info.CreatedLow | info.CreatedHigh) == 0)
            throw new IOException("保存先の属性を確認できません。");
        index = ((ulong)info.IndexHigh << 32) | info.IndexLow;
        if (index == 0 || index == ulong.MaxValue) throw new IOException("無効なファイルIDです。");
        return $"legacy:{info.Volume:X8}{index:X16}{info.CreatedHigh:X8}{info.CreatedLow:X8}";
    }

    public static string RootId(string path, bool guid) {
        const uint directory = 0x02000000;
        using (var h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, directory, IntPtr.Zero)) {
            if (h.IsInvalid) throw new IOException("保存先を開けません。");
            if (GetFileInformationByHandleEx(h, 18, out var id, 24)) {
                if (id.Volume == 0 || (id.Low | id.High) == 0 || (id.Low & id.High) == ulong.MaxValue) throw new IOException("無効なファイルIDです。");
                return $"id128:{id.Volume:X16}{id.Low:X16}{id.High:X16}|" + FinalPath(h, guid);
            }
            int error = Marshal.GetLastWin32Error();
            if (error != 1 && error != 50 && error != 87)
                throw new IOException("保存先の識別情報を確認できません。");

            // Require an independent lookup by ID. A stable value derived from a path is insufficient.
            string key = LegacyKey(h, out ulong index);
            string resolved = FinalPath(h, true);
            var descriptor = new Descriptor { Size = 24, Type = 0, Index = index };
            using (var check = OpenFileById(h, ref descriptor, 0, 7, IntPtr.Zero, directory)) {
                if (check.IsInvalid || key != LegacyKey(check, out _) || resolved != FinalPath(check, true))
                    throw new IOException("保存先をファイルIDで再確認できません。");
            }
            return key + "|" + resolved;
        }
    }
}
"@ -ErrorAction Stop
    }
    $directory = [IO.DirectoryInfo]::new($Root)
    if (-not $directory.Exists -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw '保存先自体がリンクまたは確認不能です。'
    }
    $guid = $false
    $junction = $null
    for ($parent = $directory.Parent; $parent; $parent = $parent.Parent) {
        if (-not $parent.Exists) { throw '保存先の上位を確認できません。' }
        if (-not ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        $entry = Get-Item -LiteralPath $parent.FullName -Force -ErrorAction Stop
        $destination = [string]$entry.LinkTarget
        if ($destination.StartsWith('\??\')) { $destination = '\\?\' + $destination.Substring(4) }
        # .NET strips the NT namespace prefix from junction targets.
        if ($destination.StartsWith('Volume{',[StringComparison]::OrdinalIgnoreCase)) { $destination = '\\?\' + $destination }
        $guid = $destination -match '^\\\\\?\\Volume\{[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\}\\'
        if ($junction -or $entry.LinkType -cne 'Junction' -or
            (-not $guid -and $destination -notmatch '^[A-Za-z]:\\') -or
            $destination -match '(?:^|\\)\.{1,2}(?:\\|$)|/') {
            throw '保存先の上位に未対応のリンクがあります。'
        }
        $junction = $entry
        for ($target = [IO.DirectoryInfo]::new($destination); $target; $target = $target.Parent) {
            if (-not $target.Exists -or ($target.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'リンク先に別のリンクがあるか確認不能です。'
            }
        }
    }
    $id = [MdhSearchPath]::RootId($Root,$guid)
    if ($junction) {
        $expected = [IO.Path]::Combine($destination, [IO.Path]::GetRelativePath($junction.FullName,$Root))
        if (-not [string]::Equals($id, [MdhSearchPath]::RootId($expected,$guid), [StringComparison]::Ordinal)) { throw '上位リンクの解決先が一致しません。' }
    }
    return $id
}

# Display freshness only. Rebuild replaces active, Sync can change the same database.
function Get-MdhGuiDbStamp([string]$Store) {
    try {
        $pointer = [IO.FileInfo]::new([IO.Path]::Combine($Store, 'active'))
        if (-not $pointer.Exists -or $pointer.Length -ne 43 -or ($pointer.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
        $name = [IO.File]::ReadAllText($pointer.FullName)
        if ($name -cnotmatch '\Adb-[a-f0-9]{32}\.sqlite\n\z') { return }
        $db = [IO.FileInfo]::new([IO.Path]::Combine($Store, $name.TrimEnd()))
        if (-not $db.Exists) { return }
        $wal = [IO.FileInfo]::new($db.FullName + '-wal')
        return "$($db.Name):$($db.LastWriteTimeUtc.Ticks):$($db.Length):$($wal.LastWriteTimeUtc.Ticks)"
    }
    catch { return $null }
}

function Format-MdhGuiAggregateWarnings($Messages) {
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $types = [ordered]@{}
    $details = @(foreach ($message in $Messages) {
        # Keep the complete path, line and original message in the comparison.
        if (-not $seen.Add($message)) { continue }
        $kind = ($message -replace '^.*?:\d+: ', '' -split ': ',2)[0]
        if ($kind -match '^Completion date ') { $kind = 'Completion date mismatch' }
        $types[$kind]++
        $message
    })
    $labels = foreach ($key in $types.Keys) { "$key × $($types[$key])" }
    @{ details=$details; summary="警告 $($details.Count) 件 " + ($labels -join ' / ') }
}

function Start-MdhGuiStreamRead($Reader) {
    return ,$Reader.ReadToEndAsync()
}

function Start-MdhGuiWorker {
    param([string]$Operation, [switch]$VerboseMode, [switch]$ProfileMode, [hashtable]$InputData)

    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    $arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-Sta', '-File',
        (Join-Path $PSScriptRoot 'GuiWorker.ps1'), '-Operation', $Operation)
    if ($InputData) { $arguments += '-Payload', (ConvertTo-Json -InputObject $InputData -Compress) }
    if ($VerboseMode) { $arguments += '-VerboseMode' }
    if ($ProfileMode) { $arguments += '-ProfileMode' }
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }

    $job = @{
        Process = [Diagnostics.Process]::Start($start)
        Output = $null
        Diagnostics = $null
        CaptureError = $null
        Watch = [Diagnostics.Stopwatch]::StartNew()
        Operation = $Operation
    }
    foreach ($key in 'Output', 'Diagnostics') {
        $reader = $null
        try {
            $reader = if ($key -eq 'Output') { $job.Process.StandardOutput } else { $job.Process.StandardError }
            $job[$key] = Start-MdhGuiStreamRead $reader
        }
        catch {
            $job.CaptureError = $_.Exception.Message
            # This pipe has no asynchronous consumer. Close it so the worker cannot block on a full buffer.
            if ($reader) { try { $reader.Dispose() } catch { } }
        }
    }
    $job
}

function Test-MdhGuiWorkerComplete($Job) {
    if (-not $Job.Process.HasExited) { return $false }
    if ($null -eq $Job.ExitObservedAt) { $Job.ExitObservedAt = $Job.Watch.Elapsed }
    if (($Job.Watch.Elapsed - $Job.ExitObservedAt).TotalSeconds -ge 5 -and
        (($Job.Output -and -not $Job.Output.IsCompleted) -or ($Job.Diagnostics -and -not $Job.Diagnostics.IsCompleted))) {
        $Job.CaptureError = 'Worker終了後も出力パイプが閉じませんでした。'
        foreach ($reader in $Job.Process.StandardOutput, $Job.Process.StandardError) {
            try { $reader.Dispose() } catch { }
        }
        return $true
    }

    ($null -eq $Job.Output -or $Job.Output.IsCompleted) -and
        ($null -eq $Job.Diagnostics -or $Job.Diagnostics.IsCompleted)
}

function Receive-MdhGuiWorker {
    param($Job, [switch]$VerboseMode, [switch]$ProfileMode)

    if ($Job.CaptureError) { throw "Workerの出力を回収できませんでした。$($Job.CaptureError)" }
    $output = $Job.Output.GetAwaiter().GetResult()
    $diagnostics = $Job.Diagnostics.GetAwaiter().GetResult()
    foreach ($line in ($diagnostics -split '\r?\n')) {
        if ($VerboseMode -and $line -cmatch '^VERBOSE (.+)$') { Write-Verbose $Matches[1] -Verbose }
        if ($ProfileMode -and $line -cmatch '^PROFILE (.+)$') { Write-Host "[MDH GUI] $($Matches[1])" }
    }
    if ($ProfileMode) { Write-Host ('[MDH GUI] Worker結果受取まで {0:F0} ms' -f $Job.Watch.Elapsed.TotalMilliseconds) }
    if ($Job.Process.ExitCode -ne 0) { throw 'Workerが異常終了しました。' }
    $result = ConvertFrom-Json -InputObject $output -AsHashtable -NoEnumerate -ErrorAction Stop
    if ($result -isnot [Collections.IDictionary] -or $result.version -isnot [long] -or $result.version -ne 1 -or
        $result.operation -isnot [string] -or $result.operation -cne $Job.Operation -or
        $result.status -isnot [string] -or $result.status -cnotin @('success', 'warning', 'failure', 'partial', 'skipped') -or
        $result.summary -isnot [string] -or [string]::IsNullOrWhiteSpace($result.summary) -or
        $result.detail -isnot [string]) {
        throw 'Workerの結果形式が正しくありません。'
    }
    if ($result.operation -eq 'search' -and ($result.status -in 'success','partial' -or $result.data)) {
        $response = $result.data.response
        if ($result.data.conditions -isnot [Collections.IDictionary] -or
            $response -isnot [Collections.IDictionary] -or $response.exit_code -isnot [long] -or
            $response.diagnostics -isnot [array]) {
            throw '検索結果の形式が正しくありません。'
        }
        $sources = @()
        if ($response.result) { $sources += $response.result }
        if ($response.sources.daily.response.result) { $sources += $response.sources.daily.response.result }
        if ($response.sources.quicknotes.result) { $sources += $response.sources.quicknotes.result }
        if ($result.status -in 'success','partial' -and -not $sources.Count) { throw '検索結果がありません。' }
        if ($result.status -in 'success','partial') {
            $roots = $result.data.roots
            if ($roots -isnot [Collections.IDictionary] -or
                $roots.daily -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($roots.daily) -or
                $roots.quicknotes -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($roots.quicknotes)) {
                throw '検索元の保存先情報が不正です。'
            }
        }
        foreach ($source in $sources) {
            if ($source.hits -isnot [array]) { throw '検索結果の一覧が不正です。' }
            foreach ($hit in @($source.hits) + @($source.related.hits | Where-Object { $_ })) {
                if ($hit -isnot [Collections.IDictionary] -or $hit.path -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($hit.path) -or $hit.title -isnot [string] -or
                    $hit.snapshot_hash -cnotmatch '\A[0-9a-f]{64}\z') {
                    throw '原文の参照情報が不正です。'
                }
            }
            foreach ($hit in $source.hits) {
                if ($hit.matches -isnot [array] -or ($hit.Contains('lines') -and $hit.lines -isnot [array])) {
                    throw '一致行の配列が不正です。'
                }
                foreach ($match in $hit.matches) {
                    if ($match -isnot [Collections.IDictionary] -or $match.line -isnot [long] -or $match.line -lt 1 -or
                        $match.column -isnot [long] -or $match.column -lt 1 -or $match.excerpt -isnot [string]) {
                        throw '一致箇所の情報が不正です。'
                    }
                }
                foreach ($line in $hit.lines) {
                    if ($line -isnot [Collections.IDictionary] -or $line.line -isnot [long] -or $line.line -lt 1 -or
                        $line.text -isnot [string]) { throw '一致行の本文情報が不正です。' }
                }
            }
        }
    }
    if ($result.status -eq 'success') {
        if ($result.operation -eq 'lists') {
            if ($result.data -isnot [Collections.IDictionary] -or $result.data.Count -ne 2) {
                throw '初期一覧の結果形式が正しくありません。'
            }
            foreach ($name in 'files','links') {
                try { Assert-MdhGuiListResult $result.data[$name] $name }
                catch {
                    $result.data[$name] = @{
                        operation = $name; status = 'failure'; summary = '一覧の結果を確認できませんでした。'
                        detail = $_.Exception.Message
                    }
                }
            }
        }
        elseif ($result.operation -in 'files','links') { Assert-MdhGuiListResult $result $result.operation }
    }
    $result
}

function Assert-MdhGuiListResult($Result, [string]$Name) {
    if ($Result -isnot [Collections.IDictionary] -or $Result.operation -cne $Name -or
        $Result.status -isnot [string] -or $Result.status -cnotin 'success','warning','failure' -or
        $Result.summary -isnot [string] -or $Result.detail -isnot [string]) {
        throw "一覧の結果形式が正しくありません: $Name"
    }
    if ($Result.status -ne 'success') { return }
    if ($Name -eq 'files') {
        if ($Result.data -isnot [Collections.IDictionary] -or $Result.data.month -isnot [string] -or
            $Result.data.month -cnotmatch '\A[0-9]{4}-(0[1-9]|1[0-2])\z' -or
            $Result.data.dates -isnot [array] -or $Result.data.notes -isnot [array]) {
            throw 'ファイル一覧の結果形式が正しくありません。'
        }
        foreach ($date in $Result.data.dates) {
            if ($date -isnot [string] -or $date -cnotmatch ('\A' + $Result.data.month + '-[0-9]{2}\z')) {
                throw 'ファイル一覧の日付が正しくありません。'
            }
        }
        foreach ($note in $Result.data.notes) {
            if ($note -isnot [string] -or [string]::IsNullOrWhiteSpace($note)) { throw 'メモ一覧の名前が不正です。' }
        }
    }
    else {
        if ($Result.data -isnot [array]) { throw '登録リンク一覧の結果形式が正しくありません。' }
        foreach ($entry in $Result.data) {
            if ($entry -isnot [Collections.IDictionary] -or $entry.Category -isnot [string] -or
                $entry.Name -isnot [string] -or ($null -ne $entry.Issue -and $entry.Issue -isnot [string]) -or
                (-not $entry.Issue -and $entry.Target -isnot [string])) {
                throw '登録リンクの結果形式が正しくありません。'
            }
        }
    }
}
