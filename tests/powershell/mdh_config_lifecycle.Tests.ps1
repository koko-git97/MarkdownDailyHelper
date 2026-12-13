
$repository = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path

Describe 'MDH command Config context' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $scripts = Join-Path $root '40_scripts/pwsh_scripts'
        $settings = Join-Path $root '50_settings'
        $null = [IO.Directory]::CreateDirectory($scripts)
        $null = [IO.Directory]::CreateDirectory($settings)
        Copy-Item (Join-Path $repository '40_scripts/pwsh_scripts/mdh*.ps1') -Destination $scripts
        Copy-Item (Join-Path $repository 'VERSION') -Destination $root
        $config = Join-Path $settings 'config.json'
        [IO.File]::WriteAllText($config, '{"paths":{"daily":"DailyA"}}', [Text.UTF8Encoding]::new($true))
        . (Join-Path $scripts 'mdh.ps1')
    }

    It 'uses new bytes next time and does not fall back or create folders on read' {
        $first = Get-MdhConfigContext
        $first.ConfigHash | Should Be ((Get-FileHash $config).Hash.ToLowerInvariant())
        $first.Config.paths.daily | Should Be (Join-Path $root 'DailyA')
        [IO.File]::WriteAllText($config, '{"paths":{"daily":"DailyB"}}')
        (mdlist config -Raw).result.daily | Should Be (Join-Path $root 'DailyB')
        (mdlist config -Raw).result.source | Should Be 'session'
        $first.Config.paths.daily | Should Be (Join-Path $root 'DailyA')
        Test-Path -LiteralPath (Join-Path $root 'DailyB') | Should Be $false
        [IO.File]::WriteAllText($config, '{bad')
        (mdlist config -Raw).status | Should Be 'error'
        [IO.File]::Delete($config)
        (mdlist config -Raw).status | Should Be 'error'
        Test-Path -LiteralPath $config | Should Be $false
        [IO.File]::WriteAllText($config, '{"paths":{"daily":"DailyC"}}')
        (mdlist config -Raw).result.daily | Should Be (Join-Path $root 'DailyC')
    }

    It 'rejects ambiguous protection keys while isolating Concept keys' {
        foreach ($bad in @('{"paths":{},"paths":{}}','{"paths":{},"PATHS":{}}','{"paths":{"daily":"A","daily":"B"}}',
            '{"paths":{"daily":"A","Daily":"B"}}','{"paths":{},"todo":{"file":"A","File":"B"}}',
            '{"paths":{"d\u0061ily":"A","daily":"B"}}','{"paths":{},"todo":{"file":"A","file":"B"}}',
            '{"paths":{"aggregate":12}}','{"paths":{"quicknotes":[]}}','{"paths":{},"todo":{"file":{}}}',
            '{"paths":{},"todo":[]}','[{"paths":{}}]')) {
            [IO.File]::WriteAllText($config, $bad)
            (mdlist config -Raw).status | Should Be 'error'
        }
        [IO.File]::WriteAllText($config, '{"paths":{},"categories":{"Work":{},"work":{},"":{}}}')
        (Get-MdhConfigContext).Config.paths.daily | Should Be (Join-Path $root '01_Daily')
        [IO.File]::WriteAllText($config, "{/* sample */ paths:{ daily:'Journal',},}")
        (Get-MdhConfigContext).Config.paths.daily | Should Be (Join-Path $root 'Journal')
    }

    It 'rejects invalid UTF-8 without replacing bytes in a protected path' {
        $bytes = [Text.Encoding]::UTF8.GetBytes('{"paths":{"daily":"A"}}')
        $bytes[[Array]::IndexOf($bytes, [byte]65)] = 0xFF
        [IO.File]::WriteAllBytes($config, $bytes)
        (mdlist config -Raw).status | Should Be 'error'
    }

    It 'registers help and version with invalid existing configuration while strict loading rejects it' {
        [IO.File]::WriteAllText($config, '{broken')
        $loader = Join-Path $scripts 'mdh.ps1'
        $warnings = @(. $loader 3>&1)
        @($warnings | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count | Should Be 1
        $expectedVersion = [IO.File]::ReadAllText((Join-Path $root 'VERSION')).Trim()
        (mdversion -Raw).version | Should Be $expectedVersion
        (mdrun -Help).Synopsis | Should Match '集約'
        (mdlist config -Raw).status | Should Be 'error'
        $failure = try { . $loader -RequireExisting; '' } catch { $_.Exception.Message }
        $failure | Should Match 'config.json'
    }

    It 'keeps one snapshot for both sources and paths in an All search' {
        $script:seenContexts = [Collections.Generic.List[object]]::new()
        Mock Invoke-MdhDbCommand {
            $script:seenContexts.Add($Context)
            [IO.File]::WriteAllText($Context.ConfigPath, '{"paths":{"daily":"DailyB","quicknotes":"NotesB"}}')
            New-MdhDbFailure 'search' 4 'DAILY_ROOT_MISMATCH' 'fixture'
        }
        Mock Invoke-MdhQuickNotesSearch {
            $script:seenContexts.Add($Context)
            [pscustomobject]@{ exit_code = 0; result = [pscustomobject]@{ matching_lines = 0 }; diagnostics = @() }
        }
        (mdsearch 'Sample' -Scope All -Raw -ErrorAction SilentlyContinue).status | Should Be 'partial'
        $script:seenContexts.Count | Should Be 2
        [object]::ReferenceEquals($script:seenContexts[0], $script:seenContexts[1]) | Should Be $true
        $script:seenContexts[1].Config.paths.daily | Should Be (Join-Path $root 'DailyA')
        (Get-MdhConfigContext).Config.paths.daily | Should Be (Join-Path $root 'DailyB')
    }

    It 'shares mdstart settings through Daily and TODO even when Daily changes Config' {
        Copy-Item (Join-Path $repository '50_settings/templates') -Destination $settings -Recurse
        $a = '{"paths":{"daily":"DailyA","quicknotes":"NotesA"},"daily":{"template":"50_settings/templates/DailyTemplate.md"},"todo":{"file":"{quicknotes}/TODO.md"}}'
        $b = '{"paths":{"daily":"DailyB","quicknotes":"NotesB"},"todo":{"file":"{quicknotes}/TODO.md"}}'
        [IO.File]::WriteAllText($config, $a)
        $null = [IO.Directory]::CreateDirectory((Join-Path $root 'NotesA'))
        $script:replacementConfig = $b
        Mock Get-MdhDailyAppointments {
            [IO.File]::WriteAllText($Context.ConfigPath, $script:replacementConfig)
            [pscustomobject]@{ Status = 'Available'; Appointments = @() }
        }
        mdstart -NoOpen -SkipDb
        Test-Path -LiteralPath (Join-Path $root 'NotesA/TODO.md') -PathType Leaf | Should Be $true
        Test-Path -LiteralPath (Join-Path $root 'NotesB') | Should Be $false
        (Get-MdhConfigContext).Config.paths.quicknotes | Should Be (Join-Path $root 'NotesB')
    }

    It 'blocks export to a changed Daily root without needing to reload MDH' -Skip:(-not $env:MDH_TEST_PYTHON_EXECUTABLE) {
        Copy-Item (Join-Path $repository '40_scripts/py_scripts') -Destination (Join-Path $root '40_scripts') -Recurse
        $configuration = @{
            paths = @{ daily = 'DailyB' }
            categories = @{ '未分類' = @{ concepts = @{} } }
            db = @{ python = $env:MDH_TEST_PYTHON_EXECUTABLE }
        }
        $configuration | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $config -Encoding utf8
        $folder = Join-Path $root 'DailyB/2026/2026-11'
        $null = [IO.Directory]::CreateDirectory($folder)
        $source = Join-Path $folder '2026-11-23.md'
        [IO.File]::WriteAllLines($source, @('# ✅ やったこと', '', '## Sample'))
        $before = (Get-FileHash $source).Hash
        $destination = Join-Path $root 'DailyB/export.md'
        mdrun Sample -OutputPath $destination -ErrorAction SilentlyContinue
        $LASTEXITCODE | Should Be 4
        (Test-Path -LiteralPath $destination) | Should Be $false
        (Get-FileHash $source).Hash | Should Be $before
    }


    It 'uses the initial aggregate root for TODO Quick Links after a mid-command edit' {
        $a = '{"paths":{"daily":"DailyA","quicknotes":"NotesA","aggregate":"AggregateA"},"todo":{"file":"{quicknotes}/TODO.md"}}'
        [IO.File]::WriteAllText($config, $a)
        foreach ($directory in 'NotesA', 'AggregateA/Concept', 'AggregateB/Concept') {
            $null = [IO.Directory]::CreateDirectory((Join-Path $root $directory))
        }
        [IO.File]::WriteAllText((Join-Path $root 'AggregateA/Concept/index.md'), '# Concepts A')
        [IO.File]::WriteAllText((Join-Path $root 'AggregateB/Concept/index.md'), '# Concepts B')
        $script:replacementConfig = $a.Replace('AggregateA', 'AggregateB')
        Mock Get-MdhTodoRoutineTasks { [IO.File]::WriteAllText($Context.ConfigPath, $script:replacementConfig) }
        Mock Open-IfExist {}
        todo
        [IO.File]::ReadAllText((Join-Path $root 'NotesA/TODO.md')) | Should Match 'AggregateA/Concept/index\.md'
        (Get-MdhConfigContext).Config.paths.aggregate | Should Be (Join-Path $root 'AggregateB')
    }

}
