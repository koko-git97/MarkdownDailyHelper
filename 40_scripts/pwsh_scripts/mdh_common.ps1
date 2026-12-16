function Test-MdhCliTerminal {
    $Host.UI.SupportsVirtualTerminal -and -not [Console]::IsOutputRedirected
}

function Test-MdhCliColor {
    (Test-MdhCliTerminal) -and -not (Test-Path Env:NO_COLOR) -and
        ($PSVersionTable.PSVersion -lt [version]'7.2' -or $PSStyle.OutputRendering -ne 'PlainText')
}

function Get-MdhCliPalette {
    if (-not (Test-MdhCliColor)) { return }
    $theme = $env:MDH_CLI_THEME
    if ([string]::IsNullOrEmpty($theme)) { $theme = 'dark' }
    if ($theme -cnotin @('dark', 'light')) { return }

    try {
        $path = Join-Path (Join-Path $PSScriptRoot '../..') '50_settings/CliPalette.json'
        $data = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($data -isnot [System.Collections.IDictionary] -or $data.default -cne 'dark') { return }
        $palette = @{}
        foreach ($name in 'dark', 'light') {
            if ($data[$name] -isnot [System.Collections.IDictionary]) { return }
            foreach ($role in 'heading', 'group', 'item', 'highlight', 'muted', 'link',
                    'success', 'warning', 'error', 'skipped', 'info') {
                $rgb = $data[$name][$role]
                if ($rgb -isnot [string] -or $rgb -notmatch '\A#[0-9a-fA-F]{6}\z') { return }
                if ($name -ceq $theme) {
                    $red = [Convert]::ToInt32($rgb.Substring(1, 2), 16)
                    $green = [Convert]::ToInt32($rgb.Substring(3, 2), 16)
                    $blue = [Convert]::ToInt32($rgb.Substring(5, 2), 16)
                    $palette[$role] = "$([char]27)[38;2;$red;$green;$($blue)m"
                }
            }
        }
        return $palette
    }
    catch {
        # A palette is optional for command execution.
    }
}

function Format-MdhCliText {
    param([string]$Text, [string]$Role, [hashtable]$Palette)
    if ($Palette -and $Palette.ContainsKey($Role)) {
        return "$($Palette[$Role])$Text$([char]27)[0m"
    }
    return $Text
}

function Write-MdhCliStatus {
    param([string]$State, [string]$Text, [hashtable]$Palette, [string]$Indent)
    $roles = @{ OK = 'success'; WARN = 'warning'; ERROR = 'error'; SKIP = 'skipped'; INFO = 'info' }
    $label = Format-MdhCliText "[$State]" $roles[$State] $Palette
    Write-Host "$Indent$label $Text"
}

# 計測を開始した工程だけを記録する。終了状態を記録できなかった工程は失敗として表示する。
function Start-MdhProfileStage {
    param([System.Collections.IDictionary]$Stages, [string]$Name)

    $stage = [pscustomobject]@{
        Timer = [System.Diagnostics.Stopwatch]::StartNew()
        State = 'Failed'
    }
    $Stages[$Name] = $stage
    return $stage
}

function Write-MdhPerformanceProfile {
    param(
        [System.Diagnostics.Stopwatch]$Total,
        [System.Collections.IDictionary]$Stages,
        [string[]]$Names
    )

    $other = $Total.Elapsed.TotalMilliseconds
    Write-Host ''
    Write-Host '[Performance Profile]'
    foreach ($name in $Names) {
        $stage = $Stages[$name]
        if ($null -eq $stage) {
            Write-Host ('{0,-12} {1,10}  Skipped' -f $name, '-')
            continue
        }
        $milliseconds = $stage.Timer.Elapsed.TotalMilliseconds
        $other -= $milliseconds
        $state = if ($stage.State -ne 'OK') { '  ' + $stage.State } else { '' }
        Write-Host ('{0,-12} {1,7:0} ms{2}' -f $name, $milliseconds, $state)
    }
    Write-Host ('{0,-12} {1,7:0} ms' -f 'Other', [Math]::Max(0, $other))
    Write-Host '-----------------------'
    Write-Host ('{0,-12} {1,7:0} ms' -f 'Total', $Total.Elapsed.TotalMilliseconds)
}

function Get-MdhPublicCommandNames {
    'mdstart', 'daily', 'mdtoday', 'todo', 'quicklinks', 'mdopen', 'md-db', 'mdsearch',
    'mdrun', 'mdversion', 'mdlist', 'mdhelp', 'mdcopy', 'mdgui'
}

# 許可されたパス参照を一度だけ展開する。
function Expand-MdhPathPlaceholders {
    param(
        [string]$Value,
        [hashtable]$PathValues,
        [string]$Setting,
        [switch]$RejectIncomplete
    )

    $pattern = '\{([^{}]+)\}'
    if ($RejectIncomplete) { $pattern += '|[{}]' }

    return [regex]::Replace($Value, $pattern, {
        param($match)

        if (-not $match.Groups[1].Success) {
            throw "$Setting に不完全なパス参照があります。"
        }
        $key = $match.Groups[1].Value
        if (-not $PathValues.ContainsKey($key)) {
            throw "$Setting に未定義のパス参照があります: {$key}"
        }
        return $PathValues[$key]
    })
}

# ファイルに行を書き込み、UTF-8（BOM付き）で保存する。
function Write-Utf8 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$Content
    )

    $encoding = [System.Text.UTF8Encoding]::new($true)
    [System.IO.File]::WriteAllLines($Path, $Content, $encoding)
}

# ディレクトリが存在しない場合は作成する。パスがファイルを指している場合はエラーを投げる。
function Ensure-Directory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        throw "ディレクトリとして使用するパスにファイルが存在します: $Path"
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null
    }
}

# UTF-8 Markdownファイルを厳密に読み込み、同時変更検知に使う情報を返す。
function Read-MdhTextFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasUtf8Bom = $bytes.Length -ge 3 -and
        $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $offset = if ($hasUtf8Bom) { 3 } else { 0 }
    $encoding = [System.Text.UTF8Encoding]::new($false, $true)
    $content = $encoding.GetString($bytes, $offset, $bytes.Length - $offset)
    $hash = [BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::HashData($bytes)
    ).Replace('-', '')

    return [pscustomobject]@{
        Content    = $content
        HasUtf8Bom = $hasUtf8Bom
        Hash       = $hash
    }
}

# UTF-8 Markdownファイルを一時ファイル経由で保存し、既存内容の競合を拒否する。
function Get-MdhMarkdownMutexName {
    param([string]$Path)

    $fullPath = [IO.Path]::GetFullPath($Path)
    if ($IsWindows) { $fullPath = $fullPath.ToUpperInvariant() }
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($fullPath)))
    return "Global\MDH.Markdown.$digest"
}

function Write-MdhTextFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Content,

        [switch]$CreateNew,

        [switch]$Utf8Bom,

        [string]$ExpectedHash,

        [string]$Label = 'Markdownファイル',

        [switch]$RequireExistingDirectory
    )

    $directory = Split-Path -Parent $Path
    if ($RequireExistingDirectory) {
        if (-not ([IO.File]::GetAttributes($directory) -band [IO.FileAttributes]::Directory)) {
            throw "保存先はディレクトリではありません: $directory"
        }
    }
    else { Ensure-Directory -Path $directory }

    if (-not $CreateNew -and [string]::IsNullOrWhiteSpace($ExpectedHash)) {
        throw "既存${Label}の安全な更新に必要な ExpectedHash が指定されていません。"
    }

    $temporaryPath = Join-Path $directory ('.{0}.{1}.tmp' -f `
        [System.IO.Path]::GetFileName($Path), [guid]::NewGuid().ToString('N'))
    $encoding = [System.Text.UTF8Encoding]::new($Utf8Bom.IsPresent)
    $mutex = [Threading.Mutex]::new($false, (Get-MdhMarkdownMutexName -Path $Path))
    $ownsMutex = $false

    try {
        try {
            $ownsMutex = $mutex.WaitOne([TimeSpan]::FromSeconds(15))
        }
        catch [Threading.AbandonedMutexException] {
            # The OS transferred ownership. Recheck the destination before writing.
            $ownsMutex = $true
        }
        if (-not $ownsMutex) { throw "${Label}の別プロセスによる保存が完了しないため中止しました: $Path" }
        [System.IO.File]::WriteAllText($temporaryPath, $Content, $encoding)
        if ($CreateNew) {
            [System.IO.File]::Move($temporaryPath, $Path)
        }
        else {
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
                throw "更新対象の${Label}が見つかりません: $Path"
            }

            $targetStream = [System.IO.File]::Open(
                $Path,
                [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read,
                [System.IO.FileShare]::Read
            )
            try {
                $currentHash = [BitConverter]::ToString(
                    [System.Security.Cryptography.SHA256]::HashData($targetStream)
                ).Replace('-', '')
            }
            finally {
                $targetStream.Dispose()
            }

            if ($currentHash -ne $ExpectedHash) {
                throw "${Label}が読み込み後に変更されたため、上書きを中止しました: $Path"
            }

            [System.IO.File]::Move($temporaryPath, $Path, $true)
        }
    }
    finally {
        try {
            if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
                Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
            }
        }
        finally {
            if ($ownsMutex) { $mutex.ReleaseMutex() }
            $mutex.Dispose()
        }
    }
}

# VS Codeが利用可能な場合は、既存のファイルまたはディレクトリをVS Codeで開く。
# 利用できない場合は、OSの既定のアプリケーションで開く。
# パスが存在しない場合は、意図的に何もせず処理を終了する。
function Open-IfExist {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Path,

        [switch]$RequireCode,
        [System.Collections.IDictionary]$ProfileDetail,
        [ref]$SkippedPaths,
        [ValidateRange(0,2147483647)][int]$LineNumber
    )

    if ($LineNumber -and (-not $RequireCode -or $Path.Count -ne 1)) {
        throw '行指定にはVS Codeと単一のファイルが必要です。'
    }
    $existingPaths = [Collections.Generic.List[string]]::new()
    foreach ($targetPath in $Path) {
        if (-not (Test-Path -LiteralPath $targetPath)) {
            if ($RequireCode) {
                if ($Path.Count -eq 1 -or $null -eq $SkippedPaths) {
                    throw "起動直前に表示対象が見つかりません: $targetPath"
                }
                $SkippedPaths.Value += $targetPath
            }
            continue
        }
        $existingPaths.Add($targetPath)
    }
    if ($existingPaths.Count -eq 0) {
        return
    }

    if ($RequireCode) {
        $code = Get-Command code -CommandType Application -TotalCount 1 -ErrorAction SilentlyContinue
        if (-not $code) {
            throw 'VS Code の code コマンドが見つかりません。'
        }
        $timer = if ($ProfileDetail) { [Diagnostics.Stopwatch]::StartNew() }
        if ($ProfileDetail) { $ProfileDetail.OpenCliCalls++ }
        try {
            $targets = if ($LineNumber) { @("$($existingPaths[0]):$LineNumber") } else { $existingPaths.ToArray() }
            $gotoOption = if ($LineNumber) { '--goto ' } else { '' }
            if ($IsWindows -and [IO.Path]::GetExtension($code.Source) -in '.cmd', '.bat') {
                $start = [Diagnostics.ProcessStartInfo]::new()
                $start.FileName = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
                $start.Arguments = '/d /v:off /s /c ""%MDH_START_CODE%" --reuse-window {0}%MDH_START_PATHS% 2>NUL"' -f $gotoOption
                $start.UseShellExecute = $false
                $start.RedirectStandardOutput = $true
                $start.Environment['MDH_START_CODE'] = $code.Source
                # Environment expansion keeps literal percent signs from being reparsed by cmd.
                $quotedPaths = foreach ($targetPath in $targets) {
                    # Preserve a trailing backslash before each closing quote.
                    '"' + ($targetPath -replace '(\\+)$', '$1$1') + '"'
                }
                $start.Environment['MDH_START_PATHS'] = $quotedPaths -join ' '
                $process = [Diagnostics.Process]::Start($start)
                try {
                    $null = $process.StandardOutput.ReadToEnd()
                    $process.WaitForExit()
                    $exitCode = $process.ExitCode
                }
                finally {
                    $process.Dispose()
                }
            }
            else {
                $arguments = @('--reuse-window')
                if ($LineNumber) { $arguments += '--goto' }
                $arguments += $targets
                & $code.Source @arguments | Out-Null
                $exitCode = $LASTEXITCODE
            }
            if ($exitCode -ne 0) {
                throw "VS Code の起動要求に失敗しました（終了コード $exitCode）。"
            }
        }
        finally {
            if ($timer) {
                $timer.Stop()
                $ProfileDetail.OpenCliMs += $timer.Elapsed.TotalMilliseconds
            }
        }
    }
    elseif (Get-Command code -ErrorAction SilentlyContinue) {
        foreach ($targetPath in $existingPaths) {
            Start-Process -FilePath code -ArgumentList ('"{0}"' -f $targetPath) -ErrorAction Stop
        }
    }
    else {
        foreach ($targetPath in $existingPaths) {
            Start-Process -FilePath $targetPath -ErrorAction Stop
        }
    }
}

# Markdownのコードフェンス行を判定し、フェンス内外の状態を更新する。
function Test-MdhMarkdownFenceLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Line,

        [Parameter(Mandatory)]
        [hashtable]$State
    )

    if ($State.Inside) {
        if ($Line -match '^[ \t]{0,3}(?<fence>`{3,}|~{3,})[ \t]*$' -and
            $Matches.fence[0] -eq $State.Character -and
            $Matches.fence.Length -ge $State.Length) {
            $State.Inside = $false
            $State.Character = ''
            $State.Length = 0
        }
        return $true
    }

    if ($Line -match '^[ \t]{0,3}(?<fence>`{3,}|~{3,}).*$') {
        $State.Inside = $true
        $State.Character = $Matches.fence[0]
        $State.Length = $Matches.fence.Length
        return $true
    }

    return $false
}

# 更新対象の探索から front matter、コードフェンス、複数行コメントを除外し、原文の位置を維持する。
function Get-MdhMarkdownSyntax {
    param([string]$Content, [switch]$BodyOnly, [ref]$HasOpenBlock)

    $state = @{ Inside = $false; Character = ''; Length = 0 }
    $state.FrontMatter = -not $BodyOnly -and $Content -match '\A---[ \t]*(?:\r\n|\n|\r)'
    $state.Comment = $false
    $state.HtmlEnd = ''
    $state.HtmlUntilBlank = $false
    $syntax = [regex]::Replace($Content, '(?<line>[^\r\n]*)(?<end>\r\n|\r|\n|\z)', {
        param($match)

        $line = $match.Groups['line'].Value
        $end = $match.Groups['end'].Value
        $masked = (' ' * $line.Length) + $end
        if ($state.FrontMatter) {
            if ($match.Index -gt 0 -and $line -match '^(?:---|\.\.\.)[ \t]*$') {
                $state.FrontMatter = $false
            }
            return $masked
        }
        if ($state.Comment) {
            $state.Comment = -not $line.Contains('-->')
            return $masked
        }
        if ($state.HtmlEnd) {
            if ($line -match $state.HtmlEnd) { $state.HtmlEnd = '' }
            return $masked
        }
        if ($state.HtmlUntilBlank) {
            if ([string]::IsNullOrWhiteSpace($line)) { $state.HtmlUntilBlank = $false }
            return $masked
        }
        if (Test-MdhMarkdownFenceLine -Line $line -State $state) {
            return $masked
        }
        $html = switch -Regex ($line) {
            '^ {0,3}<(pre|script|style|textarea)(?:[ \t>]|$)' { "</$($Matches[1])>"; break }
            '^ {0,3}<\?' { '\?>'; break }
            '^ {0,3}<!\[CDATA\[' { '\]\]>'; break }
            '^ {0,3}<![A-Z]' { '>'; break }
        }
        if ($html) {
            if ($line -notmatch $html) { $state.HtmlEnd = $html }
            return $masked
        }
        if ($line -match '^ {0,3}</?[A-Za-z][A-Za-z0-9-]*(?:[ \t/>]|$)') {
            $state.HtmlUntilBlank = $true
            return $masked
        }
        $unclosedComment = ($line -replace '<!--.*?-->', '').Contains('<!--')
        if ($unclosedComment) {
            $state.Comment = $true
            return $masked
        }
        return $match.Value
    })
    if ($HasOpenBlock) {
        $HasOpenBlock.Value = $state.Inside -or $state.Comment -or $state.FrontMatter -or [bool]$state.HtmlEnd
    }
    return $syntax
}

# JSON の true だけを Outlook 連携の有効値とする。
function Test-MdhOutlookEnabled {
    param($Value)
    return $Value -is [bool] -and $Value
}
