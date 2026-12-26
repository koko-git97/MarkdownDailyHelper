#requires -Version 7.1
[CmdletBinding(SupportsShouldProcess)]
param([Parameter(Mandatory)][string]$Target)
$ErrorActionPreference = 'Stop'
if (!$IsWindows) { throw 'Windows NTFS が必要です。' }
$source = $PSScriptRoot
# Reviewed published paths: common files and version-specific additions.
$supportedFrom = '3.0.0','4.0.0-alpha.1','4.0.0-alpha.2','4.0.0-alpha.3','4.0.0-alpha.4','4.0.0-alpha.5','4.0.0'
$managedCommon = @'
30_docs/README.md
30_docs/user/01_getting-started.md
30_docs/user/02_configuration.md
30_docs/user/03_daily-workflow.md
30_docs/user/04_commands.md
30_docs/user/05_troubleshooting.md
40_scripts/pwsh_scripts/mdh.ps1
40_scripts/pwsh_scripts/mdh_aggregate.ps1
40_scripts/pwsh_scripts/mdh_clipboard.ps1
40_scripts/pwsh_scripts/mdh_common.ps1
40_scripts/pwsh_scripts/mdh_daily.ps1
40_scripts/pwsh_scripts/mdh_db.ps1
40_scripts/pwsh_scripts/mdh_init.ps1
40_scripts/pwsh_scripts/mdh_management.ps1
40_scripts/pwsh_scripts/mdh_open.ps1
40_scripts/pwsh_scripts/mdh_quicklinks.ps1
40_scripts/pwsh_scripts/mdh_start.ps1
40_scripts/pwsh_scripts/mdh_todo.ps1
40_scripts/py_scripts/mdh_clipboard.py
40_scripts/py_scripts/mdh_db/__init__.py
40_scripts/py_scripts/mdh_db/__main__.py
40_scripts/py_scripts/mdh_db/aggregate.py
40_scripts/py_scripts/mdh_db/aggregate_cli.py
40_scripts/py_scripts/mdh_db/aggregate_markdown.py
40_scripts/py_scripts/mdh_db/aggregate_output.py
40_scripts/py_scripts/mdh_db/generation.py
40_scripts/py_scripts/mdh_db/management_cli.py
40_scripts/py_scripts/mdh_db/parser.py
40_scripts/py_scripts/mdh_db/period.py
40_scripts/py_scripts/mdh_db/period_markdown.py
40_scripts/py_scripts/mdh_db/quicknotes_search.py
40_scripts/py_scripts/mdh_db/related.py
40_scripts/py_scripts/mdh_db/requirements.txt
40_scripts/py_scripts/mdh_db/schema.sql
40_scripts/py_scripts/mdh_db/search.py
40_scripts/py_scripts/mdh_db/storage.py
40_scripts/py_scripts/mdh_db/sync.py
50_settings/CliPalette.json
50_settings/config.template.json
50_settings/templates/DailyTemplate.md
50_settings/templates/TodoRoutine.md
LICENSE
README.md
VERSION
install.ps1
'@ -split '\r?\n'
$managedGui = @'
40_scripts/gui/GuiMain.ps1
40_scripts/gui/GuiRunner.ps1
40_scripts/gui/GuiWorker.ps1
40_scripts/gui/MainWindow.xaml
40_scripts/gui/Styles.xaml
40_scripts/pwsh_scripts/mdh_gui.ps1
'@ -split '\r?\n'
$managedShortcuts = @'
40_scripts/gui/New-MdhShortcut.ps1
40_scripts/gui/mdh.ico
'@ -split '\r?\n'
$managedUpdater = @'
40_scripts/pwsh_scripts/mdh_setup_path.ps1
update-manifest.json
update.ps1
'@ -split '\r?\n'
$managedV410 = @'
40_scripts/py_scripts/mdh_db/search_links.py
'@ -split '\r?\n'
$templates = '50_settings/config.template.json','50_settings/templates/DailyTemplate.md','50_settings/templates/TodoRoutine.md'
$manifestName = 'update-manifest.json'
# Distribution permission is independent of overwrite permission for the installed version.
$allowed = $managedCommon + $managedGui + $managedShortcuts + $managedV410 +
    'update.ps1' + '40_scripts/pwsh_scripts/mdh_setup_path.ps1' +
    'diagnose.ps1' + '40_scripts/pwsh_scripts/mdh_diagnostics.ps1'
function Get-ManagedPaths([string]$Version) {
    Require ($Version -cin $supportedFrom) "未対応版 $Version"
    $files = $managedCommon
    if ($Version -cne '3.0.0') { $files += $managedGui }
    if ($Version -cin '4.0.0-alpha.3','4.0.0-alpha.4','4.0.0-alpha.5','4.0.0') {
        $files += $managedShortcuts
    }
    if ($Version -cin '4.0.0-alpha.5','4.0.0') {
        $files += $managedUpdater
    }
    if ($Version -ceq '4.0.0') {
        $files += 'diagnose.ps1','40_scripts/pwsh_scripts/mdh_diagnostics.ps1'
    }
    return $files
}
function Require($condition, $reason) {
    if (!$condition) { throw "更新停止: $reason" }
}
function Overlap([string]$a,[string]$b) {
    $a = $a.TrimEnd('\') + '\'
    $b = $b.TrimEnd('\') + '\'
    $a.StartsWith($b,5) -or $b.StartsWith($a,5)
}
function CheckPath([string]$path,[switch]$ConfirmPhysical) {
    Require ($path -match '^[a-z]:\\' -and $path.Substring(2) -notmatch '[:*?"<>|~]|[. ](\\|$)|(^|\\)(nul|con|prn|aux|com\d|lpt\d)(\.|\\|$)') "不正なパス $path"
    $null=$paths.Resolve($path,$false,$ConfirmPhysical.IsPresent)
}
function Stamp($path) {
    CheckPath $path
    if ([IO.File]::Exists($path)) {
        Require (!(Get-Item -Force -LiteralPath $path).LinkType) "リンク $path"
        return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    }
    Require (![IO.Directory]::Exists($path)) "ファイル競合 $path"
    return '-'
}
function LocalRoot([string]$value) {
    Require ($value -notmatch '(^[\\/]{2}|^[^\\/]+:(?![\\/])|(^|[\\/])\.\.([\\/]|$))') "ルート $value"
    $path=[IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($value,$PWD.Path))
    Require ($path.Length -gt 3) 'ドライブルート'
    $physical=$paths.Resolve($path,$true)
    for ($dir=$physical; $dir; $dir=[IO.Path]::GetDirectoryName($dir)) {
        $git=[IO.Path]::Combine($dir,'.git')
        Require (![IO.File]::Exists($git) -and ![IO.Directory]::Exists($git)) "Git $dir"
    }
    for ($p=$path; $p; $p=[IO.Path]::GetDirectoryName($p)) {
        Require (!(Test-Path -LiteralPath (Join-Path $p '.git'))) "Git $p"
    }
    return $path
}
function Fields($obj,$names) {
    Require ($obj -is [pscustomobject] -and ($obj.PSObject.Properties.Name.Count -eq $names.Count)) 'manifest 構造'
    foreach ($key in $names) { Require ($key -cin $obj.PSObject.Properties.Name) "manifest $key" }
}
function ReadPackage {
    $file=Join-Path $source $manifestName
    $hash=Stamp $file
    $raw=[IO.File]::ReadAllText($file,[Text.UTF8Encoding]::new($false,$true))
    $settings=[Newtonsoft.Json.Linq.JsonLoadSettings]::new()
    $settings.DuplicatePropertyNameHandling='Error'
    $null=[Newtonsoft.Json.Linq.JObject]::Parse($raw,$settings)
    $m=ConvertFrom-Json -InputObject $raw
    Fields $m @('schemaVersion','product','version','supportedFrom','files')
    Require ($m.schemaVersion -is [long] -and $m.schemaVersion -eq 1 -and $m.product -is [string] -and $m.product -ceq 'MarkdownDailyHelper') '製品識別'
    Require ($m.supportedFrom -is [array] -and $m.supportedFrom.Count -eq $supportedFrom.Count) 'supportedFrom'
    for ($i=0; $i -lt $supportedFrom.Count; $i++) {
        Require ($m.supportedFrom[$i] -is [string] -and $m.supportedFrom[$i] -ceq $supportedFrom[$i]) 'supportedFrom'
    }
    Require ($m.files -is [array] -and $m.files.Count -eq $allowed.Count) 'ファイル数'
    $seen=@{}
    foreach ($f in $m.files) {
        Fields $f @('path','sha256','policy')
        $name=$f.path
        Require ($name -is [string] -and $name -cmatch '\A[A-Za-z0-9_./-]+\z' -and $name -cin $allowed -and !$seen.ContainsKey($name)) "許可パス $name"
        $seen[$name]=$true
        $policy=if ($name -in $templates) {'create-if-missing'} else {'replace'}
        Require ($f.policy -is [string] -and $f.policy -ceq $policy -and $f.sha256 -is [string] -and $f.sha256 -match '\A[a-f0-9]{64}\z') "policy/hash $name"
    }
    foreach ($f in $m.files) {
        $name=$f.path
        Require ((Stamp (Join-Path $source $name)) -eq $f.sha256) "破損 $name"
    }
    Require ($m.version -is [string] -and $m.version -cmatch '\A\d+\.\d+\.\d+(-[a-z]+\.\d+)?\z' -and $m.version -ceq [IO.File]::ReadAllText("$source\VERSION").Trim()) 'VERSION'
    $m.files += [pscustomobject]@{path=$manifestName;sha256=$hash;policy='replace'}
    return $m
}

function ProtectedPaths {
    $cfg=Read-MdhConfiguration -MDHRoot $root -MDHConfig $configPath
    foreach ($value in @($cfg.todo.file,$cfg.todo.routine_file,$cfg.daily.template,$cfg.db.python)) {
        Require ($null -eq $value -or $value -is [string]) 'Config パスの型'
    }
    $ctx=@{Root=$root;Config=$cfg}
    $cfg.paths.daily
    $cfg.paths.quicknotes
    $cfg.paths.aggregate
    Get-MdhTodoPath $ctx
    Get-MdhQuickLinksPath $ctx
    Get-MdhDbStorePath $root $cfg.db
    if ($cfg.db.python) {
        $python=Get-MdhDbAbsolutePath $cfg.db.python $root
        Split-Path -Parent $python
    }
    foreach ($pair in @(
        @{file=(Get-MdhDailyTemplatePath $ctx);name=$templates[1]}
        @{file=(Get-MdhTodoRoutinePath $ctx);name=$templates[2]}
    )){
        $full=[IO.Path]::GetFullPath($pair.file)
        if ($full -ne (Join-Path $root $pair.name)) { $full }
    }
}
function Guard {
    CheckPath $source
    CheckPath $root
    Require (([IO.DirectoryInfo]::new($root)).CreationTimeUtc.Ticks -eq $birth -and (Stamp $configPath) -eq $configHash) 'ルートまたはConfig変更'
    foreach ($p in $protected) { CheckPath $p -ConfirmPhysical }
    CheckPath $store
}
function Previous {
    if (!(Test-Path -LiteralPath $store)) { return }
    $dirs=@(Get-ChildItem -LiteralPath $store -Force)
    Require ($dirs.Count -eq 1 -and $dirs[0].Name -cmatch '^complete-[A-F0-9]{64}$') "未完了または既存項目 $store。手動復旧手順を確認してください"
    $folder=$dirs[0].FullName
    $record="$folder\record.json"
    Require ((Stamp $record) -eq $dirs[0].Name.Substring(9)) '旧記録が破損'
    $info=Get-Content -LiteralPath $record -Raw | ConvertFrom-Json
    Require ($info.product -ceq 'MarkdownDailyHelper' -and $info.root -eq $root -and $info.files.Count) '旧記録の識別'
    $known=@($record)
    $hashes=@{}
    $hashes[$record]=$dirs[0].Name.Substring(9)
    foreach ($entry in $info.files) {
        Require ($entry.path -cin ($allowed + $manifestName)) '旧記録のパス'
        if ($entry.before -eq '-') { continue }
        $backup=Join-Path $folder ($entry.path.Replace('/','!')+'.bak')
        Require ((Stamp $backup) -eq $entry.before) "旧退避の破損 $backup"
        $known+=$backup
        $hashes[$backup]=$entry.before
    }
    Require (@(Get-ChildItem -LiteralPath $folder -Force).Count -eq $known.Count) '退避内の追加項目'

    return @{folder=$folder;known=$known;hashes=$hashes}
}
function Plan {
    Guard
    $null=Previous
    $old=[IO.File]::ReadAllText("$root\VERSION").Trim()
    $same=$old -ceq $package.version
    Require ($same -or ($old -cin $package.supportedFrom -and [semver]$package.version -gt [semver]$old)) "未対応版 $old"
    $oldManaged = if (!$same) { @(Get-ManagedPaths $old) } else { @() }
    $physicalProtected=foreach ($p in $protected) { $paths.Resolve($p,$false,$true) }
    $physicalStore=$paths.Resolve($store)
    $required=1MB
    $list=@()
    $gui=$null
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if ([Threading.Mutex]::TryOpenExisting("Local\MarkdownDailyHelper.Gui.$sid",[ref]$gui)) {
        $gui.Dispose()
        throw 'MDH GUI を終了してください。'
    }
    foreach ($f in ($package.files | Sort-Object {$_.path -eq 'VERSION'})) {
        $name=$f.path
        $dest=Join-Path $root $name
        $before=Stamp $dest
        $physicalDest=$paths.Resolve($dest)
        foreach ($p in $physicalProtected) { Require (!(Overlap $physicalDest $p) -and !(Overlap $physicalStore $p)) "保存先衝突 $p" }
        if (!$same -and $before -ne '-') { Require ($name -cin $oldManaged) "独自ファイル $name" }
        if ($before -eq $f.sha256) { continue }
        if ($before -ne '-' -and $f.policy -eq 'create-if-missing') {
            Write-Warning "既存維持。必要な変更は手動比較してください: $name"
            continue
        }
        Require (!$same) "同一版の内容不一致 $name"
        if ($before -ne '-') {
            Require (!([IO.File]::GetAttributes($dest) -band 1)) "読み取り専用 $dest"
            # Probe existing handles without requesting write access, including in WhatIf.
            $probe=[IO.File]::Open($dest,'Open','Read','None')
            try { $required+=$probe.Length } finally { $probe.Dispose() }
        }
        $required+=[IO.FileInfo]::new((Join-Path $source $name)).Length
        $list+=[pscustomobject]@{path=$name;before=$before;after=$f.sha256}
    }
    Require ($paths.Available($root) -ge $required) '容量不足'
    $list
}
function BackupName($entry) {
    Join-Path $pending ($entry.path.Replace('/','!')+'.bak')
}
function VerifyEntry($entry) {
    Guard
    $now=Stamp (Join-Path $root $entry.path)
    Require ($now -eq $entry.before -or $now -eq $entry.after) "外部編集 $($entry.path)"
    if ($entry.before -ne '-') { Require ((Stamp (BackupName $entry)) -eq $entry.before) "退避破損 $($entry.path)" }
    return $now
}
function Place($entry,[switch]$Restore,$Attempts) {
    $dest=Join-Path $root $entry.path
    $from=Join-Path $source $entry.path
    $expected=$entry.before
    $next=$entry.after
    if ($Restore) {
        $from=BackupName $entry
        $expected=$entry.after
        $next=$entry.before
    }
    Require ((VerifyEntry $entry) -eq $expected) "競合 $dest"
    if ($next -eq '-') { [IO.File]::Delete($dest); return }
    $parent=[IO.Path]::GetDirectoryName($dest)
    $null=[IO.Directory]::CreateDirectory($parent)
    $temp=Join-Path $parent ([guid]::NewGuid().ToString('N')+'.tmp')
    CheckPath $from
    CheckPath $temp
    [IO.File]::Copy($from,$temp,$false)
    try {
        Require ((Stamp $temp) -eq $next) "一時配置 $dest"
        Require ((VerifyEntry $entry) -eq $expected) "直前競合 $dest"
        # Include failures in post-write cleanup. Rollback still requires the exact after hash.
        if (!$Restore) { $Attempts.Push($entry) }
        if ($expected -eq '-') { [IO.File]::Move($temp,$dest) }
        else { [IO.File]::Replace($temp,$dest,[NullString]::Value) }
    } finally {
        Guard
        if ((Stamp $temp) -eq $next) { [IO.File]::Delete($temp) }
    }
}
function VerifyProduct {
    Guard
    foreach ($f in $package.files) {
        $actual=Stamp (Join-Path $root $f.path)
        Require ($actual -eq $f.sha256 -or ($actual -ne '-' -and $f.policy -eq 'create-if-missing')) "配置検証 $($f.path)"
    }
    $cfg=Read-MdhConfiguration -MDHRoot $root -MDHConfig $configPath
    $missing=@($cfg.paths.daily,$cfg.paths.quicknotes,$cfg.paths.aggregate | Where-Object { ![IO.Directory]::Exists($_) })
    $loader=(Join-Path $root '40_scripts/pwsh_scripts/mdh.ps1').Replace("'","''")
    $code="& { " + '$ErrorActionPreference="Stop"; ' + ". '$loader' -RequireExisting; Get-Command (Get-MdhPublicCommandNames) -CommandType Function | Out-Null; mdversion -Raw | Out-Null }"
    # Preserve a machine-readable indication even when pwsh encodes stderr as CLIXML.
    $code='try { '+$code+' } catch { [Console]::Out.WriteLine($_.Exception.Message); exit 1 }'
    $result=& "$PSHOME\pwsh.exe" -NoProfile -NonInteractive -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))) 2>&1
    if ($LASTEXITCODE) {
        if ($missing.Count -and "$result" -match '保存先が存在しません') { Write-Warning "既存保存先不足。ロード未確認 $missing" }
        else { throw "基本ロード失敗 $result" }
    }
}

function ApplyPlan {
    $prior=Previous
    Guard
    $null=[IO.Directory]::CreateDirectory($store)
    Guard
    Require (!(Test-Path -LiteralPath $pending)) '未完了'
    CheckPath $pending
    $null=[IO.Directory]::CreateDirectory($pending)
    $record="$pending\record.json"
    foreach ($entry in $changes) {
        if ($entry.before -eq '-') { continue }
        Guard
        $original=Join-Path $root $entry.path
        Require ((Stamp $original) -eq $entry.before) "退避前競合 $original"
        $backup=BackupName $entry
        CheckPath $backup
        [IO.File]::Copy($original,$backup,$false)
        Require ((Stamp $backup) -eq $entry.before) '退避失敗'
    }
    $data=[ordered]@{product='MarkdownDailyHelper';root=$root;version=$package.version;files=$changes}
    $bytes=[Text.Encoding]::UTF8.GetBytes(($data | ConvertTo-Json -Depth 5))
    CheckPath $record
    Guard
    $stream=[IO.File]::Open($record,'CreateNew','Write','None')
    try { $stream.Write($bytes,0,$bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
    $id=Stamp $record
    Require ($id -eq [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))) '記録の照合失敗'
    foreach ($entry in $changes) { Require ((VerifyEntry $entry) -eq $entry.before) '配置前競合' }
    $attempted=[Collections.Generic.Stack[object]]::new()
    try {
        foreach ($entry in $changes) {
            Place $entry -Attempts $attempted
        }
        VerifyProduct
        Require ((Stamp $record) -eq $id) '未完了記録変更'
        foreach ($entry in $changes) { Require ((VerifyEntry $entry) -eq $entry.after) '最終検証' }
    } catch {
        $failure=$_.Exception.Message
        Require ((Stamp $record) -eq $id) '復旧記録変更'
        foreach ($entry in $changes) { $null=VerifyEntry $entry }
        foreach ($entry in ($attempted | Sort-Object {$_.path -eq 'VERSION'})) {
            if ((VerifyEntry $entry) -eq $entry.after) { Place $entry -Restore }
        }
        foreach ($entry in $changes) { Require ((VerifyEntry $entry) -eq $entry.before) '復旧確認失敗' }
        throw "製品ファイル復旧済み。記録は確認用に保持。$failure"
    }
    # Until this last directory rename any interruption is an incomplete update.
    if ($prior) {
        foreach ($file in $prior.known) {
            Guard
            CheckPath $file
            Require ((Stamp $file) -eq $prior.hashes[$file]) '旧退避変更'
            [IO.File]::Delete($file)
        }
        Guard
        $paths.ReleaseDirectory($prior.folder)
        [IO.Directory]::Delete($prior.folder,$false)
    }
    Guard
    Require ((Stamp $record) -eq $id) '記録変更'
    CheckPath "$store\complete-$id"
    $paths.ReleaseDirectory($pending)
    [IO.Directory]::Move($pending,"$store\complete-$id")
}

$mutex=[Threading.Mutex]::new($false,'Global\MarkdownDailyHelper.OfflineUpdate')
$owned=$false
# Validate the fixed internal chain before executing the shared validator.
foreach ($relative in '40_scripts','40_scripts\pwsh_scripts','40_scripts\pwsh_scripts\mdh_setup_path.ps1') {
    $entry=Get-Item -LiteralPath (Join-Path $PSScriptRoot $relative) -Force -ErrorAction Stop
    if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint -or $entry.LinkType) {
        throw "未許可の内部リンク: $relative"
    }
}

. "$PSScriptRoot/40_scripts/pwsh_scripts/mdh_setup_path.ps1"
$paths=[MdhSetupPaths]::new()
try {
    try { $owned=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned=$true }
    Require $owned '別の更新が実行中'
    $source=LocalRoot $source
    $root=LocalRoot $Target
    Require (!(Overlap ($paths.Resolve($source)) ($paths.Resolve($root)))) '更新元と更新先が重複'
    $store="$root\.mdh-update"
    $pending="$store\pending"
    $birth=([IO.DirectoryInfo]::new($root)).CreationTimeUtc.Ticks
    foreach ($dir in '40_scripts/pwsh_scripts','40_scripts/gui') {
        CheckPath (Join-Path $source $dir)
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $source $dir) -Filter '*.ps1') {
            CheckPath $file.FullName
            Require (!(Get-Item -LiteralPath $file.FullName -Force).LinkType) '内部リンク'
        }
    }
    $package=ReadPackage
    CheckPath $store
    $null=Previous
    foreach ($key in 'VERSION','install.ps1','40_scripts/pwsh_scripts/mdh.ps1','50_settings/config.json') {
        Require ((Stamp (Join-Path $root $key)) -ne '-') "MDH識別 $key"
    }
    $configPath="$root\50_settings\config.json"
    $configHash=Stamp $configPath
    foreach ($module in 'init','common','daily','todo','open','db') {
        . "$source\40_scripts\pwsh_scripts\mdh_$module.ps1"
    }
    $protected=@(ProtectedPaths)
    foreach ($p in $protected) { Require (!(Overlap ($paths.Resolve($source)) ($paths.Resolve($p,$false,$true)))) "更新元と保存先が重複 $p" }
    $changes=@(Plan)
    if (!$changes.Count) { Write-Host '変更不要'; return }
    foreach ($entry in $changes) { Write-Host "更新 $($entry.path)" }
    if (!$PSCmdlet.ShouldProcess($root,'MDH 更新 (GUI・CLIを終了してください)')) { return }
    Require ((ConvertTo-Json @(Plan) -Compress) -ceq (ConvertTo-Json $changes -Compress)) '計画変更'
    try { ApplyPlan } catch { throw "$($_.Exception.Message) 自動再試行禁止。$pending の record.json と退避を確認し手動復旧してください。" }
    Write-Host "更新完了 $($package.version)。新しいPowerShellで確認してください。Python依存は未検査です。requirements.txt を確認してください。"
} finally {
    $paths.Dispose()
    if ($owned) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
