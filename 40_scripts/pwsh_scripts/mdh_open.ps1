function Get-MdhQuickLinksPath {
    param($Context)

    $settings = $Context.Config.quicklinks
    if ($null -ne $settings -and $settings -isnot [pscustomobject] -and $settings -isnot [Collections.IDictionary]) {
        throw 'config.quicklinks は JSON オブジェクトで指定してください。'
    }
    $file = '{quicknotes}\quicklinks.md'
    if ($settings -and ($settings.PSObject.Properties['file'] -or
            ($settings -is [Collections.IDictionary] -and $settings.Contains('file')))) {
        $file = $settings.file
        if ($file -isnot [string] -or [string]::IsNullOrWhiteSpace($file)) {
            throw 'quicklinks.file は空でない文字列で指定してください。'
        }
    }
    $values = @{
        MDH_root = $Context.Root
        quicknotes = $Context.Config.paths.quicknotes
        daily = $Context.Config.paths.daily
    }
    $resolved = Expand-MdhPathPlaceholders -Value $file -PathValues $values -Setting 'quicklinks.file' -RejectIncomplete
    [IO.Path]::GetFullPath($resolved, $Context.Root)
}

function Get-MdhQuickLinksIndent {
    param([string]$Whitespace, [int]$Column = 0)

    foreach ($character in $Whitespace.ToCharArray()) {
        if ($character -eq [char]9) { $Column += 4 - ($Column % 4) }
        else { $Column++ }
    }
    $Column
}

function ConvertFrom-MdhQuickLinks {
    param([AllowEmptyString()][string]$Content)

    $entries = [Collections.Generic.List[object]]::new()
    $category = '未分類'
    $section = 0
    $entry = $null
    $state = @{ Inside = $false; Character = ''; Length = 0; Comment = $false }
    $fenceIndent = 0
    $codeSpan = '(?>(?<!\x60)(?<ticks>\x60+)(?!\x60)(?<code>.*?)(?<!\x60)\k<ticks>(?!\x60))'
    $lineNumber = 0
    foreach ($line in [regex]::Split($Content, '\r\n|\n|\r')) {
        $lineNumber++
        if ($state.Inside) {
            $leading = [regex]::Match($line, '^[ \t]*').Value
            $columns = Get-MdhQuickLinksIndent -Whitespace $leading
            if ($columns -ge $fenceIndent -or [string]::IsNullOrWhiteSpace($line)) {
                $null = Test-MdhMarkdownFenceLine -Line $line.TrimStart() -State $state
                continue
            }
            # A fenced block nested in a list ends when the list is left.
            $state.Inside = $false
        }

        $visible = $line
        if ($state.Comment) {
            $end = $visible.IndexOf('-->', [StringComparison]::Ordinal)
            if ($end -lt 0) { continue }
            $state.Comment = $false
            $visible = $visible.Substring($end + 3)
        }
        if ($entry -and $visible -match '^([ \t]*)<!--' -and
            (Get-MdhQuickLinksIndent -Whitespace $Matches[1]) -lt $entry.ChildIndent) {
            $entry = $null
        }
        # Match code spans before comment delimiters so literal paths retain their text.
        $visible = [regex]::Replace($visible, ($codeSpan + '|<!--.*?(?:-->|$)'), {
            param($token)
            if ($token.Value.StartsWith('<!--')) {
                $state.Comment = -not $token.Value.EndsWith('-->')
                return ''
            }
            return $token.Value
        })
        if ([string]::IsNullOrWhiteSpace($visible)) { continue }

        $indent = Get-MdhQuickLinksIndent -Whitespace ([regex]::Match($visible, '^[ \t]*').Value)
        $body = $visible.Trim()
        $isChild = $entry -and $indent -ge $entry.ChildIndent
        if ($isChild -or $indent -le 3) {
            $fenceLine = $body -replace '^[-*+][ \t]+(?=`{3,}|~{3,})', ''
            if ($fenceLine -notmatch '^\x60{3,}(?!\x60)[^\x60]*\x60' -and
                (Test-MdhMarkdownFenceLine -Line $fenceLine -State $state)) {
                $fenceIndent = 0
                if ($fenceLine -ne $body) { $fenceIndent = $indent + 2 }
                elseif ($isChild) { $fenceIndent = $entry.ChildIndent }
                if (-not $isChild) { $entry = $null }
                continue
            }
        }

        if ($isChild) {
            if ($body -match '^[-*+][ \t]+(.+)$') {
                $child = $Matches[1]
                if ($null -eq $entry.ListIndent) { $entry.ListIndent = $indent }
                if ($indent -eq $entry.ListIndent -and $child -match ("^$codeSpan$")) {
                    $target = $Matches.code.Trim()
                    if ($target) { $entry.Targets.Add($target) }
                }
            }
            continue
        }
        if ($indent -gt 3) { continue }
        $entry = $null
        if ($body -match '^##[ \t]+(.+)$') {
            $category = ($Matches[1] -replace '[ \t]+#+$', '').Trim()
            $section++
        }
        elseif ($body -match '^#[ \t]+') {
            $category = '未分類'
            $section++
        }
        elseif ($body -match '^[-*+]([ \t]+)(.+)$') {
            $childIndent = Get-MdhQuickLinksIndent -Whitespace $Matches[1] -Column ($indent + 1)
            $name = $Matches[2]
            $alias = $null
            if ($name -match '^(.*?)[ \t]*\[([^\[\]]*)\]$') {
                $name = $Matches[1]
                $alias = $Matches[2]
            }
            $name = ($name -replace '(\*\*|__|\*|_|~~)(?=\S)(.+?)(?<=\S)\1', '$2').Trim()
            $entry = [pscustomobject]@{
                Category = $category; Section = $section; Name = $name; Alias = $alias
                ChildIndent = $childIndent; ListIndent = $null; Line = $lineNumber
                Targets = [Collections.Generic.List[string]]::new()
                Issue = $null
            }
            $entries.Add($entry)
        }
    }

    $aliases = @{}
    foreach ($entry in $entries) {
        if ($null -ne $entry.Alias -and $entry.Alias -cmatch '\A[A-Za-z0-9_-]+\z') {
            if (-not $aliases.ContainsKey($entry.Alias)) {
                $aliases[$entry.Alias] = [Collections.Generic.List[object]]::new()
            }
            $aliases[$entry.Alias].Add($entry)
        }
    }
    foreach ($entry in $entries) {
        $entry.Issue = if ($null -ne $entry.Alias -and $entry.Alias -cnotmatch '\A[A-Za-z0-9_-]+\z') {
            "不正な Alias [$($entry.Alias)]"
        }
        elseif ($entry.Alias -and $aliases[$entry.Alias].Count -gt 1) {
            "Alias [$($entry.Alias)] が重複しています"
        }
        elseif (-not $entry.Name) { 'リンク名がありません' }
        elseif ($entry.Targets.Count -ne 1) {
            "起動先は1件必要です（$($entry.Targets.Count) 件）"
        }
    }
    [pscustomobject]@{ Entries = $entries; Aliases = $aliases }
}

function Read-MdhQuickLinks {
    param([string]$Path, [switch]$Create)

    try {
        $file = Read-MdhTextFile -Path $Path
    }
    catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -isnot [IO.FileNotFoundException]) {
            throw "QuickLinks を読み取れません: $Path ($($cause.Message))"
        }
        if (-not $Create) { return }

        $template = @'
# QuickLinks

<!--
記述例：

## カテゴリー

- リンク名 [alias]
    - `ファイル・フォルダのパスまたはURL`
    - 補足説明（任意）

Aliasは省略可能です。
相対パスはこのファイルの配置場所を基準とします。
-->
'@
        try {
            Write-MdhTextFile -Path $Path -Content ($template + [Environment]::NewLine) -CreateNew -Utf8Bom -RequireExistingDirectory
            Write-Host "QuickLinks を作成しました: $Path"
        }
        catch {
            throw "QuickLinks を作成できません: $Path ($($_.Exception.Message))"
        }
        return ConvertFrom-MdhQuickLinks -Content ''
    }
    ConvertFrom-MdhQuickLinks -Content $file.Content
}

function Invoke-MdhQuickLinkTarget {
    param([string]$Target, [string]$Directory)

    $uri = $null
    if ($Target -match '^https?://') {
        if (-not [Uri]::TryCreate($Target, [UriKind]::Absolute, [ref]$uri) -or -not $uri.Host) {
            throw "HTTP(S) URL が不正です: $Target"
        }
        $destination = $Target
    }
    else {
        if ($Target -match '^[a-z][a-z0-9+.-]+://') { throw "対応していない URL です: $Target" }
        if ($Target -match '^[^\\/:]+:[\\/]') {
            $path = $Target
        }
        else { $path = [IO.Path]::GetFullPath($Target, $Directory) }
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item.PSProvider.Name -ne 'FileSystem') { throw "ファイルシステム上のパスを指定してください: $Target" }
        $destination = $item.FullName
        if ($IsWindows -and $item.PSIsContainer) {
            $explorer = Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe'
            # Escape trailing backslashes before the closing command-line quote.
            $argument = '"{0}"' -f ($destination -replace '(\\+)$', '$1$1')
            Start-Process -FilePath $explorer -ArgumentList $argument -ErrorAction Stop
            return
        }
    }
    Start-Process -FilePath $destination -ErrorAction Stop
}

# An empty completion list suppresses PowerShell's filename fallback.
class MdhQuickLinksCompleter : System.Management.Automation.IArgumentCompleter {
    [System.Collections.Generic.IEnumerable[System.Management.Automation.CompletionResult]] CompleteArgument(
        [string]$commandName, [string]$parameterName, [string]$wordToComplete,
        [System.Management.Automation.Language.CommandAst]$commandAst, [System.Collections.IDictionary]$fakeBoundParameters
    ) {
        $results = [Collections.Generic.List[Management.Automation.CompletionResult]]::new()
        try {
            $context = Get-MdhConfigContext
            $links = Read-MdhQuickLinks -Path (Get-MdhQuickLinksPath -Context $context)
            $prefix = $wordToComplete.TrimStart([char]39, [char]34)
            foreach ($entry in $links.Entries) {
                if (-not $entry.Issue -and $entry.Alias -and
                    $entry.Alias.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                    $completion = $entry.Alias
                    if ($completion.StartsWith('-')) { $completion = "'$completion'" }
                    $results.Add([Management.Automation.CompletionResult]::new(
                        $completion, $entry.Alias, 'ParameterValue', $entry.Name))
                }
            }
        }
        catch { return $results }
        return $results
    }
}

<#
.SYNOPSIS
Markdownで管理するQuickLinksを表示し、Aliasでリンクを開きます。
.DESCRIPTION
初回はQuickLinksファイルを作成します。相対パスはそのファイルの親ディレクトリを基準にします。
.PARAMETER Alias
起動対象のAliasを1つ指定します。省略するとカテゴリー別一覧を表示します。
.EXAMPLE
mdopen
.EXAMPLE
mdopen docs
#>
function mdopen {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)]
        [ArgumentCompleter([MdhQuickLinksCompleter])]
        [string]$Alias
    )

    $Context = Get-MdhConfigContext
    $path = Get-MdhQuickLinksPath -Context $Context
    $links = Read-MdhQuickLinks -Path $path -Create
    if ($PSBoundParameters.ContainsKey('Alias')) {
        if ($Alias -cnotmatch '\A[A-Za-z0-9_-]+\z') { throw "不正な Alias [$Alias] です。" }
        if (-not $links.Aliases.ContainsKey($Alias)) { throw "Alias [$Alias] は未登録です: $path" }
        $entry = $links.Aliases[$Alias][0]
        if ($entry.Issue) { throw "$path ($($entry.Line) 行目): $($entry.Issue)" }
        try {
            Invoke-MdhQuickLinkTarget -Target $entry.Targets[0] -Directory ([IO.Path]::GetDirectoryName($path))
        }
        catch { throw "Alias [$Alias] を起動できません: $($_.Exception.Message)" }
        return
    }

    Write-Host '[QuickLinks]'
    $section = -1
    $linkCount = 0
    $aliasCount = 0
    foreach ($entry in $links.Entries) {
        if ($entry.Issue) {
            Write-Warning "$path ($($entry.Line) 行目): $($entry.Issue)"
            continue
        }
        if ($section -ne $entry.Section) {
            Write-Host ("`n" + $entry.Category)
            $section = $entry.Section
        }
        $label = '-'
        if ($entry.Alias) {
            $label = $entry.Alias
            $aliasCount++
        }
        Write-Host "  $label  $($entry.Name)"
        $linkCount++
    }
    Write-Host "`n$linkCount links / $aliasCount aliases"
}
