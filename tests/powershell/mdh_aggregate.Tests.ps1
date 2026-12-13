Describe 'mdrun from the production loader' {
    It 'uses Daily Markdown directly, persists registration, protects exports and reports aggregate failures' -Skip:(-not $env:MDH_TEST_PYTHON_EXECUTABLE) {
        $root = Join-Path $TestDrive 'MDH aggregate'
        $scripts = Join-Path $root '40_scripts'
        $settings = Join-Path $root '50_settings'
        $package = Join-Path $scripts 'py_scripts/mdh_db'
        $null = New-Item -ItemType Directory -Path $settings, $package -Force
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../../40_scripts/pwsh_scripts') -Destination $scripts -Recurse
        Copy-Item (Join-Path $PSScriptRoot '../../40_scripts/py_scripts/mdh_db/*.*') -Destination $package
        $configuration = Join-Path $settings 'config.json'
        @{
            paths = @{ MDH_root = '' }
            todo = @{ file = 'custom-todo.md' }
            db = @{ python = $env:MDH_TEST_PYTHON_EXECUTABLE; store_dir = 'unused SQLite' }
            categories = @{ '未分類' = @{ concepts = @{} }; '開発' = @{ concepts = @{ '既存' = @{ keywords = @('sample') } } } }
        } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $configuration -Encoding utf8
        . (Join-Path $scripts 'pwsh_scripts/mdh.ps1')
        $month = Join-Path $root '01_Daily/2026/2026-11'
        $null = New-Item -ItemType Directory -Path $month -Force
        $daily = Join-Path $month '2026-11-23.md'
        $source = "# ✅ やったこと`n`n## [Meeting]sample`n`n本文`n"
        [IO.File]::WriteAllText($daily, $source)
        $aggregate = Join-Path $root '10_Aggregate'

        @(Get-Command mdreverse -CommandType Function, Alias -ErrorAction SilentlyContinue).Count | Should Be 0
        (mdrun -Help).Synopsis | Should Match '集約'
        $beforeBinding = (Get-FileHash -LiteralPath $configuration).Hash
        (& { try { mdrun -Register sample -Type Meeting -ErrorAction Stop } catch { $_.FullyQualifiedErrorId } }) | Should Match 'AmbiguousParameterSet'
        (& { try { mdrun -Category 開発 -OutputPath './should-not-exist.md' -ErrorAction Stop } catch { $_.FullyQualifiedErrorId } }) | Should Match 'AmbiguousParameterSet'
        (& { try { mdrun -Help -Concept sample -ErrorAction Stop } catch { $_.FullyQualifiedErrorId } }) | Should Match 'AmbiguousParameterSet'
        (& { try { mdrun -Concept sample -Register other -ErrorAction Stop } catch { $_.FullyQualifiedErrorId } }) | Should Match 'AmbiguousParameterSet'
        (Get-FileHash -LiteralPath $configuration).Hash | Should Be $beforeBinding
        $preview = mdrun sample -Type ' meeting '
        $LASTEXITCODE | Should Be 0
        $preview | Should Match '(?m)^## 2026-11-23｜Meeting｜sample\r?$'
        $preview | Should Not Match '(?m)^## Meeting\r?$'
        @($preview).Count | Should Be 1
        $preview.Contains([string][char]27) | Should Be $false
        @(Get-ChildItem -LiteralPath $aggregate -File -Recurse).Count | Should Be 0

        mdrun -Concept sample
        $LASTEXITCODE | Should Be 0
        $standard = Join-Path $aggregate 'Concept/未分類/sample.md'
        (Test-Path -LiteralPath $standard -PathType Leaf) | Should Be $true
        [IO.File]::ReadAllText($standard) | Should Match '(?m)^## 2026-11-23｜Meeting｜sample\r?$'
        (Test-Path -LiteralPath (Join-Path $aggregate 'Concept/index.md')) | Should Be $false

        Push-Location -LiteralPath $root
        try {
            mdrun sample -Type Meeting -OutputPath './report.md'
            $LASTEXITCODE | Should Be 0
            $export = Join-Path $root 'report.md'
            [IO.File]::ReadAllText($export) | Should Match '"kind":"export"'
            $originalExport = [IO.File]::ReadAllText($export)
            foreach ($protectedPath in '00_QuickNotes/protected.md', 'custom-todo.md') {
                [IO.File]::WriteAllText((Join-Path $root $protectedPath), $originalExport)
                mdrun sample -Type Meeting -OutputPath $protectedPath -ErrorAction SilentlyContinue
                $LASTEXITCODE | Should Be 4
                [IO.File]::ReadAllText((Join-Path $root $protectedPath)) | Should Be $originalExport
            }
            mdrun sample -Type Review -OutputPath './report.md'
            $LASTEXITCODE | Should Be 0
            [IO.File]::ReadAllText($export) | Should Match '"type":"Meeting"'
            mdrun sample -OutputPath './report.md' -ErrorAction SilentlyContinue
            $LASTEXITCODE | Should Be 4
        }
        finally { Pop-Location }

        mdrun -Register sample
        $LASTEXITCODE | Should Be 0
        $savedConfig = [IO.File]::ReadAllText($configuration) | ConvertFrom-Json
        $savedConfig.categories.未分類.concepts.sample.keywords.Count | Should Be 0
        $savedConfig.categories.開発.concepts.'既存'.keywords[0] | Should Be 'sample'
        $allOutput = @(mdrun 6>&1)
        $LASTEXITCODE | Should Be 0
        ($allOutput -join ' ') | Should Match '全Concept.*更新.*index.md'
        ($allOutput -join ' ') | Should Match '開発'
        ($allOutput -join ' ') | Should Match ([regex]::Escape((Join-Path $aggregate 'Concept/開発/既存.md')))
        if ($IsWindows) { ($allOutput -join ' ') | Should Not Match 'Volume\{' }
        $unmappedPath = Join-Path $root 'not-an-aggregate-output.md'
        (Format-MdhAggregateDisplayPath -Path $unmappedPath -Root $root -AggregateRoot '10_Aggregate' -OutputKind Concept) |
            Should Be $unmappedPath
        $outsideConcept = Join-Path $root 'outside/Concept/未分類/outside.md'
        Ensure-Directory -Path (Split-Path -Parent $outsideConcept)
        [IO.File]::WriteAllText($outsideConcept, '# Outside')
        (Format-MdhAggregateDisplayPath -Path $outsideConcept -Root $root -AggregateRoot '10_Aggregate' -OutputKind Concept) |
            Should Be $outsideConcept
        $outsideMonthly = Join-Path $root 'outside/Monthly/2026-11.md'
        Ensure-Directory -Path (Split-Path -Parent $outsideMonthly)
        [IO.File]::WriteAllText($outsideMonthly, '# Outside')
        (Format-MdhAggregateDisplayPath -Path $outsideMonthly -Root $root -AggregateRoot '10_Aggregate' -OutputKind Monthly -PeriodKey '2026-11') |
            Should Be $outsideMonthly
        @($allOutput | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }).Count | Should Be 0
        $again = @(mdrun 6>&1)
        $LASTEXITCODE | Should Be 0
        ($again -join ' ') | Should Match '更新 0 / 変更なし 2'
        $index = Join-Path $aggregate 'Concept/index.md'
        [IO.File]::ReadAllText($index) | Should Match '\[既存\]\('
        if ($IsWindows) {
            $physical = Join-Path $root '物理 集約'
            $exportDirectory = Join-Path $root '物理 export'
            $exportAlias = Join-Path $root '論理 export'
            [IO.Directory]::Move($aggregate, $physical)
            try {
                $null = New-Item -ItemType Junction -Path $aggregate -Target $physical
                $null = New-Item -ItemType Directory -Path $exportDirectory
                $null = New-Item -ItemType Junction -Path $exportAlias -Target $exportDirectory
                $display = @(mdrun sample 6>&1)
                $LASTEXITCODE | Should Be 0
                ($display -join ' ') | Should Match ([regex]::Escape((Join-Path $aggregate 'Concept/未分類/sample.md')))
                ($display -join ' ') | Should Not Match 'Volume\{'
                mdrun
                $LASTEXITCODE | Should Be 0
                $display = @(mdrun -Monthly 2026-11 6>&1)
                $LASTEXITCODE | Should Be 0
                ($display -join ' ') | Should Match ([regex]::Escape((Join-Path $aggregate 'Monthly/2026-11.md')))
                ($display -join ' ') | Should Not Match 'Volume\{'
                [IO.File]::ReadAllText((Join-Path $physical 'Concept/index.md')) | Should Match '\[sample\]\(未分類/sample\.md\)'
                mdrun sample -OutputPath (Join-Path $exportAlias '報告 書.md')
                $LASTEXITCODE | Should Be 0
                [IO.File]::ReadAllText((Join-Path $exportDirectory '報告 書.md')) | Should Match '"kind":"export"'

                [IO.Directory]::Delete($aggregate)
                $guidJunction = @'
import os, subprocess, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from test_aggregate import volume_alias
subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", sys.argv[2], str(volume_alias(Path(sys.argv[3])))],
               check=True, capture_output=True)
assert "Volume{" in os.readlink(sys.argv[2])
'@
                & $env:MDH_TEST_PYTHON_EXECUTABLE -B -c $guidJunction (Join-Path $PSScriptRoot '../python/mdh_db') $aggregate $physical
                $LASTEXITCODE | Should Be 0
                mdrun sample
                $LASTEXITCODE | Should Be 0
                mdrun
                $LASTEXITCODE | Should Be 0
                [IO.File]::ReadAllText((Join-Path $physical 'Concept/index.md')) | Should Match '\[sample\]\(未分類/sample\.md\)'
            }
            finally {
                if ([IO.Directory]::Exists($exportAlias)) { [IO.Directory]::Delete($exportAlias) }
                if ([IO.Directory]::Exists($aggregate)) { [IO.Directory]::Delete($aggregate) }
                [IO.Directory]::Move($physical, $aggregate)
            }
        }
        $today = (Get-Date).Date
        $culture = [Globalization.CultureInfo]::InvariantCulture
        $monday = $today.AddDays(-(([int]$today.DayOfWeek + 6) % 7))
        $cases = @(
            @{ Run = { mdrun -Monthly }; Kind = 'Monthly'; Key = $today.ToString('yyyy-MM', $culture) }
            @{ Run = { mdrun -Monthly 2026-11 }; Kind = 'Monthly'; Key = '2026-11' }
            @{ Run = { mdrun -Monthly -Previous }; Kind = 'Monthly'; Key = $today.AddMonths(-1).ToString('yyyy-MM', $culture) }
            @{ Run = { mdrun -Weekly }; Kind = 'Weekly'; Key = $monday.ToString('yyyy-MM-dd', $culture) }
            @{ Run = { mdrun -Weekly 2026-11-25 }; Kind = 'Weekly'; Key = '2026-11-23' }
            @{ Run = { mdrun -Weekly -Period 2026-11-25 }; Kind = 'Weekly'; Key = '2026-11-23' }
            @{ Run = { mdrun -Weekly -Previous }; Kind = 'Weekly'; Key = $monday.AddDays(-7).ToString('yyyy-MM-dd', $culture) }
            @{ Run = { mdrun -Monthly 2026-11 -Previous:$false }; Kind = 'Monthly'; Key = '2026-11' }
        )
        foreach ($case in $cases) {
            $display = @(& $case.Run 6>&1)
            $LASTEXITCODE | Should Be 0
            ($display -join ' ') | Should Match '記録.*Topic.*完了TODO'
            ($display -join ' ') | Should Match ([regex]::Escape((Join-Path $aggregate "$($case.Kind)/$($case.Key).md")))
            if ($IsWindows) { ($display -join ' ') | Should Not Match 'Volume\{' }
            @($display | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }).Count | Should Be 0
            (Test-Path -LiteralPath (Join-Path $aggregate "$($case.Kind)/$($case.Key).md") -PathType Leaf) | Should Be $true
        }
        [IO.File]::ReadAllText((Join-Path $aggregate 'Weekly/2026-11-23.md')) | Should Match '2026-11-23〜2026-11-29 週次レポート'
        $beforePeriodErrors = (Get-FileHash -LiteralPath $index).Hash
        mdrun 2026-11
        $LASTEXITCODE | Should Be 0
        mdrun -Concept 2026-11
        $LASTEXITCODE | Should Be 0
        @(mdrun 2026-11 -Type Meeting 6>$null).Count | Should Be 0
        $LASTEXITCODE | Should Be 0
        foreach ($invalid in @(
            { mdrun -Weekly:$false -ErrorAction Stop }
            { mdrun -Monthly 2026-11 -Previous -ErrorAction Stop }
        )) {
            (& { try { & $invalid } catch { $_.Exception.Message } }) | Should Match 'Period と Previous'
            $LASTEXITCODE | Should Be 2
        }
        foreach ($invalid in @(
            { mdrun -Monthly -Weekly -ErrorAction Stop }
            { mdrun -Monthly -Concept sample -ErrorAction Stop }
            { mdrun -Period 2026-11 -ErrorAction Stop }
        )) {
            (& { try { & $invalid } catch { $_.FullyQualifiedErrorId } }) | Should Match 'AmbiguousParameterSet'
        }
        (& { try { mdrun -Monthly -Foo test -ErrorAction Stop } catch { $_.FullyQualifiedErrorId } }) | Should Match 'NamedParameterNotFound'
        (Get-FileHash -LiteralPath $index).Hash | Should Be $beforePeriodErrors
        (Get-Command mdrun).Parameters.ContainsKey('Period') | Should Be $true
        @(mdhelp mdrun -Examples | Out-String) -join ' ' | Should Match 'mdrun -Monthly'
        $indexHash = (Get-FileHash -LiteralPath $index).Hash
        [IO.File]::WriteAllText($standard, 'personal text')
        mdrun -ErrorAction SilentlyContinue
        $LASTEXITCODE | Should Be 1
        (Get-FileHash -LiteralPath $index).Hash | Should Be $indexHash
        [IO.File]::ReadAllText($standard) | Should Be 'personal text'

        (& { try { mdrun -Concept sample -Category '開発' -ErrorAction Stop } catch { $_.FullyQualifiedErrorId } }) | Should Match 'AmbiguousParameterSet'
        $beforeCategory = (Get-FileHash -LiteralPath $configuration).Hash
        mdrun -Register 'ＳＡＭＰＬＥ' -Category '開発' -ErrorAction SilentlyContinue
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $configuration).Hash | Should Be $beforeCategory
        mdrun -Register '新規' -Category '開発'
        $LASTEXITCODE | Should Be 0
        $savedConfig = [IO.File]::ReadAllText($configuration) | ConvertFrom-Json
        $savedConfig.categories.開発.concepts.新規.keywords.Count | Should Be 0

        $categoryConfig = [IO.File]::ReadAllText($configuration) | ConvertFrom-Json -AsHashtable
        $categoryConfig.categories['空 の分類'] = @{ concepts = @{} }
        $categoryConfig.categories['開発'].concepts["日本語 ' 資料"] = @{}
        $categoryConfig | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $configuration -Encoding utf8
        $categoryConfigHash = (Get-FileHash -LiteralPath $configuration).Hash
        foreach ($pair in @(
            @{ Line = 'mdrun 日'; Name = "日本語 ' 資料"; Quoted = "'日本語 '' 資料'" }
            @{ Line = 'mdrun -Concept 日'; Name = "日本語 ' 資料"; Quoted = "'日本語 '' 資料'" }
            @{ Line = 'mdrun -Register ＳＡ'; Name = 'sample'; Quoted = "'sample'" }
            @{ Line = "mdrun -Category '空 "; Name = '空 の分類'; Quoted = "'空 の分類'" }
            @{ Line = 'mdrun -Register Other -Category 開'; Name = '開発'; Quoted = "'開発'" }
        )) {
            $matches = [Management.Automation.CommandCompletion]::CompleteInput($pair.Line, $pair.Line.Length, $null).CompletionMatches
            $matches.Count | Should Be 1
            $matches[0].ListItemText | Should BeExactly $pair.Name
            $matches[0].CompletionText | Should BeExactly $pair.Quoted
        }
        $empty = @(mdrun -Category '空 の分類' 6>&1)
        $LASTEXITCODE | Should Be 0
        ($empty -join ' ') | Should Match '空 の分類.*0 Concept'
        ($empty -join ' ') | Should Not Match 'Concept/index.md'
        mdrun -Category '存在しない分類' -ErrorAction SilentlyContinue
        $LASTEXITCODE | Should Be 2
        mdrun -Category '開発'
        $LASTEXITCODE | Should Be 0
        (Get-FileHash -LiteralPath $index).Hash | Should Be $indexHash
        [IO.File]::ReadAllText($standard) | Should Be 'personal text'
        (Get-FileHash -LiteralPath $configuration).Hash | Should Be $categoryConfigHash

        $caseConfig = [IO.File]::ReadAllText($configuration) | ConvertFrom-Json -AsHashtable
        $caseConfig.categories.未分類.concepts['SAMPLE'] = @{}
        $caseConfig | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $configuration -Encoding utf8
        . (Join-Path $scripts 'pwsh_scripts/mdh.ps1')
        mdrun -ErrorAction SilentlyContinue -ErrorVariable collision
        $LASTEXITCODE | Should Be 2
        ($collision -join ' ') | Should Match 'duplicates'
        $invalidConfigHash = (Get-FileHash -LiteralPath $configuration).Hash
        $line = 'mdrun -Concept samp'
        $matches = [Management.Automation.CommandCompletion]::CompleteInput($line, $line.Length, $null).CompletionMatches
        @($matches | Where-Object ListItemText -eq 'sample').Count | Should Be 0
        (Get-FileHash -LiteralPath $configuration).Hash | Should Be $invalidConfigHash
        (Get-FileHash -LiteralPath $index).Hash | Should Be $indexHash

        $caseConfig.categories.未分類.concepts.Remove('SAMPLE')
        $caseConfig | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $configuration -Encoding utf8

        $validConfig = [IO.File]::ReadAllText($configuration)
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot "../../50_settings/templates") -Destination $settings -Recurse
        $invalidSettingsCases = @(
            '"concepts":{"A":{},"a":{}}'
            '"categories":{"":{"concepts":{}}}'
            '"categories":{"未分類":{"concepts":{}},"Work":{"concepts":{}},"work":{"concepts":{}}}'
            '"categories":{"未分類":{"concepts":{"Sample":{},"sample":{}}}}'
            '"categories":{"未分類":{"concepts":{"":{}}}}'
            '"categories":{"未分類":{"concepts":{"Sample":{"keywords":"wrong"}}}}'
        )
        foreach ($invalidSettings in $invalidSettingsCases) {
            $invalidConfig = '{"paths":{},"db":{"store_dir":"independent-db"},"daily":{"template":"50_settings/templates/DailyTemplate.md","update_links":false},"todo":{"file":"00_QuickNotes/test-todo.md"},' + $invalidSettings + '}'
            [IO.File]::WriteAllText($configuration, $invalidConfig)
            $configHash = (Get-FileHash -LiteralPath $configuration).Hash
            . (Join-Path $scripts 'pwsh_scripts/mdh.ps1')
            (mdlist config -Raw).status | Should Be 'success'
            (mdlist concept -Raw).status | Should Be 'error'
            mdrun -ErrorAction SilentlyContinue
            $LASTEXITCODE | Should Be 2
            function Open-IfExist { param([string]$Path) }
            daily '2026-11-25'
            (Test-Path -LiteralPath (Join-Path $month '2026-11-25.md')) | Should Be $true
            todo
            $todoFile = Get-MdhTodoPath -Context (Get-MdhConfigContext)
            (Test-Path -LiteralPath $todoFile) | Should Be $true
            quicklinks -DateText '2026-11-25'
            [IO.File]::ReadAllText($todoFile) | Should Match 'MDH:QUICKLINKS:START'
            md-db -Rebuild -Confirm:$false
            $LASTEXITCODE | Should Be 0
            md-db -Sync -Confirm:$false
            $LASTEXITCODE | Should Be 0
            (mdsearch sample -Raw).exit_code | Should Be 0
            (Get-FileHash -LiteralPath $configuration).Hash | Should Be $configHash
        }
        [IO.File]::WriteAllText($configuration, $validConfig)
        . (Join-Path $scripts "pwsh_scripts/mdh.ps1")

        [IO.File]::WriteAllText((Join-Path $month '2026-11-24.md'), '# Invalid Daily')
        mdrun -Register '追加入力' -ErrorAction SilentlyContinue
        $LASTEXITCODE | Should Be 4
        ([IO.File]::ReadAllText($configuration) | ConvertFrom-Json -AsHashtable).categories.未分類.concepts.'追加入力'.keywords.Count | Should Be 0
        (Get-FileHash -LiteralPath $index).Hash | Should Be $indexHash
        [IO.File]::ReadAllText($daily) | Should BeExactly $source
        (Test-Path -LiteralPath (Join-Path $root 'unused SQLite')) | Should Be $false
    }
}

Describe 'Aggregate display file identity' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '../../40_scripts/pwsh_scripts/mdh_common.ps1')
        . (Join-Path $PSScriptRoot '../../40_scripts/pwsh_scripts/mdh_init.ps1')
        . (Join-Path $PSScriptRoot '../../40_scripts/pwsh_scripts/mdh_db.ps1')
        . (Join-Path $PSScriptRoot '../../40_scripts/pwsh_scripts/mdh_management.ps1')
        . (Join-Path $PSScriptRoot '../../40_scripts/pwsh_scripts/mdh_aggregate.ps1')
    }

    It 'converts existing drive and GUID aliases for Concept, Monthly and Weekly without writing any file' -Skip:(-not ($IsWindows -and $env:MDH_TEST_PYTHON_EXECUTABLE)) {
        $physical = Join-Path $TestDrive 'physical'
        $logical = Join-Path $TestDrive 'logical'
        $outside = Join-Path $TestDrive 'outside'
        $null = [IO.Directory]::CreateDirectory($physical)
        $null = New-Item -ItemType Junction -Path $logical -Target $physical
        $guidCode = @'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from test_aggregate import volume_alias
print(volume_alias(Path(sys.argv[2])))
'@
        $guid = & $env:MDH_TEST_PYTHON_EXECUTABLE -B -c $guidCode (Join-Path $PSScriptRoot '../python/mdh_db') $physical
        $LASTEXITCODE | Should Be 0
        $guid | Should Match 'Volume\{'
        $config = Join-Path $TestDrive 'config.json'
        $daily = Join-Path $TestDrive 'qa-daily.md'
        '{}' | Set-Content -LiteralPath $config
        '# 人工日報' | Set-Content -LiteralPath $daily
        $cases = @(
            @{ Kind = 'Concept'; Key = ''; Relative = 'Concept/Team/Sample.md' }
            @{ Kind = 'Monthly'; Key = '2026-11'; Relative = 'Monthly/2026-11.md' }
            @{ Kind = 'Weekly'; Key = '2026-11-23'; Relative = 'Weekly/2026-11-23.md' }
        )
        try {
            foreach ($case in $cases) {
                $actual = Join-Path $physical $case.Relative
                $other = Join-Path $outside $case.Relative
                $alias = Join-Path $logical $case.Relative
                $viaGuid = $guid.TrimEnd('\') + '\' + $case.Relative.Replace('/', '\')
                $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $actual))
                $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $other))
                [IO.File]::WriteAllText($actual, 'synthetic identical content')
                [IO.File]::WriteAllText($other, 'synthetic identical content')
                $protected = @($actual, $other, $config, $daily)
                $hashes = (Get-FileHash -LiteralPath $protected).Hash -join ','
                $options = @{ Root = $TestDrive; AggregateRoot = $logical; OutputKind = $case.Kind; PeriodKey = $case.Key }
                (Format-MdhAggregateDisplayPath -Path $actual @options) | Should Be $alias
                (Format-MdhAggregateDisplayPath -Path $viaGuid @options) | Should Be $alias
                (Format-MdhAggregateDisplayPath -Path $alias @options) | Should Be $alias
                (Format-MdhAggregateDisplayPath -Path $other @options) | Should Be $other
                $unknownGuid = '\\?\Volume{79071a94-621a-4438-a15d-134acaa67f60}' + $viaGuid.Substring($viaGuid.IndexOf('}') + 1)
                (Format-MdhAggregateDisplayPath -Path $unknownGuid @options) | Should Be $unknownGuid
                ((Get-FileHash -LiteralPath $protected).Hash -join ',') | Should Be $hashes
            }
        }
        finally { [IO.Directory]::Delete($logical) }
    }

    It 'retains the supplied structured result and physical path while formatting the displayed path' -Skip:(-not $IsWindows) {
        $physical = Join-Path $TestDrive 'raw-physical'
        $logical = Join-Path $TestDrive 'raw-logical'
        $null = [IO.Directory]::CreateDirectory((Join-Path $physical 'Concept/Team'))
        $null = New-Item -ItemType Junction -Path $logical -Target $physical
        $actual = Join-Path $physical 'Concept/Team/Sample.md'
        [IO.File]::WriteAllText($actual, 'synthetic generated file')
        $structuredResponse = [pscustomobject]@{
            exit_code = 0
            result = [pscustomobject]@{
                concepts = @([pscustomobject]@{ name = 'Sample'; category = 'Team'; topics = 1; path = $actual; changed = $false })
            }
        }
        $before = $structuredResponse | ConvertTo-Json -Depth 8 -Compress
        $outputHash = (Get-FileHash -LiteralPath $actual).Hash
        Mock Get-MdhConfigContext {
            @{ Root = $TestDrive; Config = @{ paths = @{ daily = $TestDrive; aggregate = $logical } } }
        }
        Mock Resolve-MdhDbPython { 'synthetic Python' }
        Mock Invoke-MdhDbProcess { $structuredResponse }
        try {
            $display = @(Invoke-MdhAggregate -Operation run -WorkingDirectory $TestDrive -ScopeLabel 'Sample' 6>&1)
            ($display -join ' ') | Should Match ([regex]::Escape((Join-Path $logical 'Concept/Team/Sample.md')))
            ($structuredResponse | ConvertTo-Json -Depth 8 -Compress) | Should BeExactly $before
            $structuredResponse.result.concepts[0].path | Should BeExactly $actual
            (Get-FileHash -LiteralPath $actual).Hash | Should Be $outputHash
        }
        finally { [IO.Directory]::Delete($logical) }
    }
}
