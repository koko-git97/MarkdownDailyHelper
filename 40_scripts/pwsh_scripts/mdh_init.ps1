# 40_scripts/pwsh_scripts/mdh_init.ps1

function Assert-MdhConfigKeys {
    param([string]$Json)

    # Use the same JSON reader family as ConvertFrom-Json, including comments and trailing commas.
    $reader = [Newtonsoft.Json.JsonTextReader]::new([IO.StringReader]::new($Json))
    $reader.MaxDepth = 1024
    $reader.DateParseHandling = [Newtonsoft.Json.DateParseHandling]::None
    $rootKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $sectionKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $section = ''
    try {
        do {
            if (-not $reader.Read()) { throw 'config.json は JSON オブジェクトで指定してください。' }
        } while ($reader.TokenType -eq [Newtonsoft.Json.JsonToken]::Comment)
        if ($reader.TokenType -ne [Newtonsoft.Json.JsonToken]::StartObject) {
            throw 'config.json は JSON オブジェクトで指定してください。'
        }
        while ($reader.Read()) {
            if ($reader.TokenType -ne [Newtonsoft.Json.JsonToken]::PropertyName) { continue }
            $key = [string]$reader.Value
            if ($reader.Depth -eq 1) {
                $section = $key
                $sectionKeys.Clear()
                if ($key -in 'paths', 'todo' -and -not $rootKeys.Add($key)) {
                    throw "設定キーが重複しています: $key"
                }
            }
            elseif ($reader.Depth -eq 2 -and ($section -eq 'paths' -or ($section -eq 'todo' -and $key -eq 'file'))) {
                if (-not $sectionKeys.Add($key)) {
                    throw "設定キーが重複しています: $section.$key"
                }
                if ($section -eq 'todo' -or $key -in 'MDH_root', 'daily', 'quicknotes', 'aggregate') {
                    do {
                        if (-not $reader.Read()) { throw "設定値がありません: $section.$key" }
                    } while ($reader.TokenType -eq [Newtonsoft.Json.JsonToken]::Comment)
                    if ($reader.TokenType -notin 'String', 'Null') {
                        throw "設定値は文字列で指定してください: $section.$key"
                    }
                }
            }
        }
    }
    finally { $reader.Dispose() }
}

function Get-MdhConfigContext {
    if (-not $script:MDHRoot -or -not $script:MDHConfigPath) {
        throw 'MDH を読み込んでください。'
    }
    $bytes = [IO.File]::ReadAllBytes($script:MDHConfigPath)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
    [pscustomobject]@{
        Root = $script:MDHRoot
        ConfigPath = $script:MDHConfigPath
        Config = Read-MdhConfiguration -MDHRoot $script:MDHRoot -MDHConfig $script:MDHConfigPath -Bytes $bytes
        ConfigHash = $hash
    }
}

function Read-MdhConfiguration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$MDHRoot,

        [Parameter(Mandatory)]
        [string]$MDHConfig,

        [byte[]]$Bytes
    )

    $MDHRoot = [System.IO.Path]::GetFullPath($MDHRoot)
    $MDHConfig = [System.IO.Path]::GetFullPath($MDHConfig)

    try {
        if (-not $PSBoundParameters.ContainsKey('Bytes')) { $Bytes = [IO.File]::ReadAllBytes($MDHConfig) }
        # Preserve BOM-based decoding and reject malformed byte sequences.
        $encoding = [Text.UTF8Encoding]::new($true, $true)
        $bom = [BitConverter]::ToString($Bytes, 0, [Math]::Min(4, $Bytes.Length))
        switch -Wildcard ($bom) {
            'FF-FE-00-00' { $encoding = [Text.UTF32Encoding]::new($false, $true, $true); break }
            '00-00-FE-FF' { $encoding = [Text.UTF32Encoding]::new($true, $true, $true); break }
            'FF-FE*'     { $encoding = [Text.UnicodeEncoding]::new($false, $true, $true); break }
            'FE-FF*'     { $encoding = [Text.UnicodeEncoding]::new($true, $true, $true); break }
        }
        $stream = [IO.MemoryStream]::new($Bytes)
        $reader = [IO.StreamReader]::new($stream, $encoding, $false)
        try { $json = $reader.ReadToEnd() }
        finally { $reader.Dispose() }
        Assert-MdhConfigKeys -Json $json
        try {
            $config = $json | ConvertFrom-Json -NoEnumerate -ErrorAction Stop
        }
        catch {
            if ($_.FullyQualifiedErrorId -notlike 'KeysWithDifferentCasingInJsonString,*' -and
                $_.FullyQualifiedErrorId -notlike 'EmptyKeyInJsonString,*') { throw }
            $commonConfig = $json | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
            if ($commonConfig -isnot [System.Collections.IDictionary] -or
                (-not $commonConfig.Contains('concepts') -and -not $commonConfig.Contains('categories'))) { throw }
            # Python validates the original Concept settings independently of common settings.
            $commonConfig.Remove('concepts')
            $commonConfig.Remove('categories')
            $config = $commonConfig | ConvertTo-Json -Depth 100 | ConvertFrom-Json -ErrorAction Stop
        }
    }
    catch {
        throw "config.json の読み込みに失敗しました: $($_.Exception.Message)"
    }

    if ($config -isnot [pscustomobject] -or $config.paths -isnot [pscustomobject]) {
        throw "config.json の paths は JSON オブジェクトで指定してください。"
    }

    if ($null -ne $config.todo -and $config.todo -isnot [pscustomobject]) {
        throw "config.json の todo は JSON オブジェクトで指定してください。"
    }

    $configuredRoot = if ($config.paths -and $config.paths.MDH_root) {
        [System.IO.Path]::GetFullPath([string]$config.paths.MDH_root)
    }
    else {
        $MDHRoot
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$config.paths.MDH_root)) {
        if ($configuredRoot -ne $MDHRoot) {
            throw "MDHRoot と config.paths.MDH_root が一致しません。"
        }
    }

    $pathValues = @{
        "MDH_root" = $MDHRoot
    }

    $resolvedNames = @("daily", "quicknotes", "aggregate")
    foreach ($name in $resolvedNames) {
        $value = [string]($config.paths.$name)

        if ([string]::IsNullOrWhiteSpace($value)) {
            switch ($name) {
                "daily" { $value = "01_Daily" }
                "quicknotes" { $value = "00_QuickNotes" }
                "aggregate" { $value = "10_Aggregate" }
            }
        }

        $resolved = [regex]::Replace(
            $value,
            '\{([^{}]+)\}',
            {
                param($match)

                $key = $match.Groups[1].Value

                if (-not $pathValues.ContainsKey($key)) {
                    throw "未定義のパス参照です: {$key}"
                }

                return $pathValues[$key]
            }
        )

        if (-not [System.IO.Path]::IsPathRooted($resolved)) {
            $resolved = Join-Path $MDHRoot $resolved
        }

        $pathValues[$name] = [System.IO.Path]::GetFullPath($resolved)
    }

    $config.paths | Add-Member -NotePropertyName MDH_root -NotePropertyValue $MDHRoot -Force
    foreach ($name in $resolvedNames) {
        $config.paths | Add-Member `
            -MemberType NoteProperty `
            -Name $name `
            -Value $pathValues[$name] `
            -Force
    }

    return $config
}

function Initialize-MDH {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MDHRoot,
        [Parameter(Mandatory)][string]$MDHConfig,
        [switch]$RequireExisting,
        [switch]$AllowInvalidConfiguration,
        [ref]$DisplayContext
    )

    $script:MDHRoot = [IO.Path]::GetFullPath($MDHRoot)
    $script:MDHConfigPath = [IO.Path]::GetFullPath($MDHConfig)
    try {
        if ($DisplayContext) {
            $snapshot = Get-MdhConfigContext
            $config = $snapshot.Config
        }
        else { $config = Read-MdhConfiguration -MDHRoot $MDHRoot -MDHConfig $MDHConfig }
    }
    catch {
        if (-not $AllowInvalidConfiguration -or $RequireExisting) { throw }
        Write-Warning $_.Exception.Message
        return
    }
    foreach ($dir in @($config.paths.daily, $config.paths.quicknotes, $config.paths.aggregate)) {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            if ($RequireExisting) { throw "保存先が存在しません: $dir" }
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }
    if ($DisplayContext) { $DisplayContext.Value = $snapshot }
}
