$repository = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path

Describe 'MDH GUI worker' {
    BeforeEach {
        $root = Join-Path $TestDrive ("GUI 日本語 ' " + [guid]::NewGuid())
        $scripts = Join-Path $root '40_scripts'
        $settings = Join-Path $root '50_settings'
        foreach ($folder in $scripts, $settings, (Join-Path $root '01_Daily'), (Join-Path $root '00_QuickNotes'),
            (Join-Path $root '02_Aggregate')) {
            $null = [IO.Directory]::CreateDirectory($folder)
        }
        Copy-Item -LiteralPath (Join-Path $repository '40_scripts/gui'), (Join-Path $repository '40_scripts/pwsh_scripts') -Destination $scripts -Recurse
        Copy-Item -LiteralPath (Join-Path $repository '50_settings/templates') -Destination $settings -Recurse
        Copy-Item -LiteralPath (Join-Path $repository 'VERSION') -Destination $root
        $config = Join-Path $settings 'config.json'
        $fixture = @{
            paths = @{ daily = '01_Daily'; quicknotes = '00_QuickNotes'; aggregate = '02_Aggregate' }
            daily = @{ template = '50_settings/templates/DailyTemplate.md'; update_links = $false; outlook_enabled = $false }
        }
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config -Encoding utf8
        $worker = Join-Path $scripts 'gui/GuiWorker.ps1'
        . (Join-Path $scripts 'gui/GuiRunner.ps1')
    }

    function Wait-TestGuiWorker($Job) {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-MdhGuiWorkerComplete $Job)) {
            if ($watch.Elapsed.TotalSeconds -ge 30) {
                if (-not $Job.Process.HasExited) { $Job.Process.Kill($true) }
                throw 'GUI Workerが試験の制限時間内に終了しませんでした。'
            }
            Start-Sleep -Milliseconds 30
        }
    }

    function Invoke-TestGuiWorker([string]$Operation, [hashtable]$InputData) {
        $job = Start-MdhGuiWorker $Operation -InputData $InputData
        try {
            Wait-TestGuiWorker $job
            Receive-MdhGuiWorker $job
        }
        finally { $job.Process.Dispose() }
    }

    It 'maps each mdcopy exit code without Config access or publishing Clipboard content' {
        Remove-Item -LiteralPath $config
        $clipboardModule = Join-Path $scripts 'pwsh_scripts/mdh_clipboard.ps1'
        $states = 'success','warning','warning','failure','failure'
        $meanings = '書式付きコピーが完了','Markdown原文','変換できるテキストがありません','Pythonと依存関係','変換またはクリップボード操作'
        $stub = 'function mdcopy { Write-Host "synthetic clipboard payload"; Write-Warning "synthetic clipboard payload"; Write-Output "<html>synthetic clipboard payload</html>"; $global:LASTEXITCODE = EXIT_CODE }'
        foreach ($code in 0..4) {
            $stub.Replace('EXIT_CODE', [string]$code) | Set-Content -LiteralPath $clipboardModule -Encoding utf8
            $job = Start-MdhGuiWorker mdcopy -VerboseMode
            try {
                Wait-TestGuiWorker $job
                $result = Receive-MdhGuiWorker $job
                $result.status | Should Be $states[$code]
                $result.summary | Should Match $meanings[$code]
                $job.Output.Result | Should Not Match 'synthetic clipboard payload|<html>'
                $job.Diagnostics.Result | Should Not Match 'synthetic clipboard payload|<html>'
            } finally { $job.Process.Dispose() }
        }
        $extra = Start-MdhGuiWorker mdcopy -InputData @{ source='synthetic text' }
        try {
            Wait-TestGuiWorker $extra
            $rejected = $false
            try { $null = Receive-MdhGuiWorker $extra }
            catch { $rejected = $_.Exception.Message -match '異常終了' }
            $rejected | Should Be $true
        } finally { $extra.Process.Dispose() }
    }

    It 'searches QuickNotes through Raw without modifying Markdown or the configuration' {
        if (-not $env:MDH_TEST_PYTHON_EXECUTABLE) { Set-TestInconclusive 'MDH_TEST_PYTHON_EXECUTABLE 未設定'; return }
        Copy-Item -LiteralPath (Join-Path $repository '40_scripts/py_scripts') -Destination $scripts -Recurse
        $fixture.db = @{ python = $env:MDH_TEST_PYTHON_EXECUTABLE }
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config -Encoding utf8
        $note = Join-Path $root '00_QuickNotes/Search.md'
        [IO.File]::WriteAllText($note, "文字 needle 本文")
        $before = @(Get-FileHash -LiteralPath $config,$note | ForEach-Object Hash)
        $result = Invoke-TestGuiWorker search @{ scope = 'QuickNotes'; query = 'needle' }
        $result.status | Should Be 'success'
        $result.data.rootIds.quicknotes | Should Be (Get-MdhGuiRootIdentity (Join-Path $root '00_QuickNotes'))
        $result.data.response.sources.quicknotes.result.hits[0].lines[0].text | Should Be '文字 needle 本文'
        $after = @(Get-FileHash -LiteralPath $config,$note | ForEach-Object Hash)
        ($after -join '|') | Should Be ($before -join '|')
    }

    It 'prefers resource labels and keeps target tooltips and launch identity' {
        Add-Type -AssemblyName PresentationFramework
        $syntax=[Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'gui/GuiMain.ps1'),[ref]$null,[ref]$null)
        foreach ($name in 'Add-MdhGuiSearchText','Add-MdhGuiSearchCard') {
            $definition=$syntax.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$false)
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        $script:clicked=$null
        function Invoke-MdhGuiOperation($Operation,$InputData) { $script:clicked=@{operation=$Operation;input=$InputData} }
        $links=@(
            @{resource_kind='url';label='設計メモ';target='https://example.invalid/design';start=1;stop=10},
            @{resource_kind='image';label='構成図';target='assets/pic.png';start=11;stop=20},
            @{resource_kind='image';label='';target='assets/名前%20空白.png';start=21;stop=30},
            @{resource_kind='url';label='';target='https://example.invalid/empty';start=31;stop=40},
            @{resource_kind='image';label='';target='https://example.invalid/web.png';start=41;stop=50})
        $hit=@{kind='topic';title='Synthetic';day='2026-12-25';status='CURRENT';path='sample.md';snapshot_hash=('a'*64);topic_start_line=1;matches=@();links=$links}
        $panel=[Windows.Controls.StackPanel]::new()
        Add-MdhGuiSearchCard $panel $hit daily 'C:\Synthetic' 'root-id'
        $script:clicked | Should Be $null
        $buttons=@($panel.Children[0].Children | Where-Object { $_ -is [Windows.Controls.Button] })
        $expected=@('↗ URL · 設計メモ','▧ 画像 · 構成図','▧ 画像 · 名前 空白.png','↗ URL · https://example.invalid/empty','▧ 画像 · https://example.invalid/web.png')
        $buttons.Count | Should Be 5
        for ($i=0;$i -lt 5;$i++) {
            $buttons[$i].Content.Text | Should Be $expected[$i]
            $buttons[$i].ToolTip | Should Be $links[$i].target
            $buttons[$i].Tag.target | Should Be $links[$i].target
            $buttons[$i].Tag.hash | Should Be $hit.snapshot_hash
            $buttons[$i].Tag.start | Should Be $links[$i].start
            $buttons[$i].Tag.stop | Should Be $links[$i].stop
            $buttons[$i].RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
            $script:clicked.operation | Should Be 'openSearchLink'
            $script:clicked.input.target | Should Be $links[$i].target
        }
    }

    It 'shares Kind CLI and GUI search and validates explicit link launches without external apps' {
        Copy-Item -LiteralPath (Join-Path $repository '40_scripts/py_scripts') -Destination $scripts -Recurse
        $fixture.db = @{ python=$env:MDH_TEST_PYTHON_EXECUTABLE; store_dir='isolated-index' }
        $fixture.categories = @{ '未分類'=@{concepts=@{Alpha=@{}}} }
        $fixture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $config -Encoding utf8
        $folder=Join-Path $root '01_Daily/2026/2026-11'
        $null=[IO.Directory]::CreateDirectory($folder)
        $dailyFile=Join-Path $folder '2026-11-22.md'
        [IO.File]::WriteAllText($dailyFile, "# ✅ やったこと`n`n## [review] Alpha needle`n`n### Other`n`n![pic](pic.png)`n`nhttps://example.invalid/resource`n`n## Beta`n`n![other](other.png)`n")
        [IO.File]::WriteAllBytes((Join-Path $folder 'pic.png'),[byte[]]@(1,2,3))
        [IO.File]::WriteAllText((Join-Path $root '00_QuickNotes/note.md'), "needle`n`n![n](note.png)`n")
        $marker=Join-Path $root 'launch.txt'
        $quoted=$marker.Replace("'","''")
        Add-Content -LiteralPath (Join-Path $scripts 'pwsh_scripts/mdh_db.ps1') -Value "`nfunction Open-MdhSearchResource { param([string]`$Target) [IO.File]::WriteAllText('$quoted',`$Target) }"
        . (Join-Path $scripts 'pwsh_scripts/mdh.ps1') -RequireExisting
        (md-db -Rebuild -Confirm:$false).exit_code | Should Be 0
        $protected=@($config,$dailyFile)+@((Get-ChildItem -LiteralPath (Join-Path $root 'isolated-index') -File).FullName)
        $before=(Get-FileHash -LiteralPath $protected).Hash -join '|'
        $ordinary=mdsearch needle -Raw
        $ordinary.result.hits[0].PSObject.Properties.Name -contains 'links' | Should Be $false
        $raw=mdsearch needle -Kind Image,Url -Raw -Limit 1
        $raw.exit_code | Should Be 0
        $raw.result.hits.Count | Should Be 1
        $raw.result.hits[0].links.Count | Should Be 2
        $raw.search_window.resources.image | Should Be 1
        $raw.search_window.resources.url | Should Be 1
        $all=mdsearch -Kind Image -Scope All -Raw -Limit 1
        $all.search_window.total_groups | Should Be 3
        $all.search_window.resources.image | Should Be 3
        $all.search_window.resources.returned_image | Should Be 1
        $notes=mdsearch -Kind Image -Scope QuickNotes -Raw
        $notes.sources.quicknotes.result.hits.Count | Should Be 1
        $display=(mdsearch needle -Kind Image 6>&1 | ForEach-Object { $_.ToString() }) -join "`n"
        $display | Should Match '画像 1'
        $display | Should Match 'pic.png'
        $originalConfig=[IO.File]::ReadAllBytes($config)
        $fixture.db.store_dir='uninitialized-index'
        $fixture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $config -Encoding utf8
        $partial=mdsearch -Kind Image -Scope All -Raw -ErrorAction SilentlyContinue
        $partial.status | Should Be 'partial'
        $partial.exit_code | Should Be 1
        $partial.sources.quicknotes.result.hits.Count | Should Be 1
        [IO.File]::WriteAllBytes($config,$originalConfig)
        $bad=mdsearch needle -Kind Url -Related -Raw -ErrorAction SilentlyContinue
        $bad.exit_code | Should Be 2
        $gui=Invoke-TestGuiWorker search @{scope='Daily';query='needle';kind=@('Image','Url')}
        $gui.status | Should Be 'success'
        $hit=$gui.data.response.result.hits[0]
        $hit.links.Count | Should Be 2
        $resource=$hit.links[0]
        $payload=@{source='daily';path=$hit.path;hash=$hit.snapshot_hash;line=[long]$resource.line;
            searchRoot=$gui.data.roots.daily;rootId=$gui.data.rootIds.daily;start=[long]$resource.start;
            stop=[long]$resource.stop;target=$resource.target;resourceKind=$resource.resource_kind}
        (Test-Path -LiteralPath $marker) | Should Be $false
        (Invoke-TestGuiWorker openSearchLink $payload).status | Should Be 'success'
        [IO.File]::ReadAllText($marker) | Should Be (Join-Path $folder 'pic.png')
        $resource=$hit.links[1]
        $payload.start=[long]$resource.start; $payload.stop=[long]$resource.stop
        $payload.target=$resource.target; $payload.resourceKind=$resource.resource_kind
        (Invoke-TestGuiWorker openSearchLink $payload).status | Should Be 'success'
        [IO.File]::ReadAllText($marker) | Should Be 'https://example.invalid/resource'
        Add-Content -LiteralPath (Join-Path $scripts 'pwsh_scripts/mdh_db.ps1') -Value "`nfunction Open-MdhSearchResource { param([string]`$Target) throw 'simulated launch failure' }"
        (Invoke-TestGuiWorker openSearchLink $payload).status | Should Be 'failure'
        $payload.target='https://example.invalid/forged'
        (Invoke-TestGuiWorker openSearchLink $payload).status | Should Be 'failure'
        ((Get-FileHash -LiteralPath $protected).Hash -join '|') | Should Be $before
        [IO.File]::AppendAllText($dailyFile,"`nchanged")
        (Invoke-TestGuiWorker openSearchLink $payload).status | Should Be 'failure'
        [IO.File]::ReadAllText($marker) | Should Be 'https://example.invalid/resource'
    }

    It 'refreshes normalized Type and dictionary Concept choices without modifying search data' {
        Copy-Item -LiteralPath (Join-Path $repository '40_scripts/py_scripts') -Destination $scripts -Recurse
        $fixture.db = @{ python = $env:MDH_TEST_PYTHON_EXECUTABLE; store_dir = 'index' }
        $fixture.categories = @{ '未分類' = @{ concepts = @{ '架空技術' = @{ keywords = @('probe') } } } }
        $fixture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $config -Encoding utf8
        . (Join-Path $scripts 'pwsh_scripts/mdh.ps1') -RequireExisting
        $unavailable = Invoke-TestGuiWorker searchOptions
        $unavailable.status | Should Be 'warning'
        $unavailable.data.types.Count | Should Be 0
        $unavailable.data.concepts[0] | Should Be '架空技術'
        (md-db -Rebuild -Confirm:$false).exit_code | Should Be 0
        (Invoke-TestGuiWorker searchOptions).data.types.Count | Should Be 0
        $folder = Join-Path $root '01_Daily/2026/2026-11'
        $null = [IO.Directory]::CreateDirectory($folder)
        $dailyFile = Join-Path $folder '2026-11-22.md'
        [IO.File]::WriteAllText($dailyFile, "# ✅ やったこと`n## [Ｄｅｖ] A`nprobe`n## [dev] B`nprobe`n## [計測＆検証] C`nprobe`n## D`nprobe`n")
        (md-db -Rebuild -Confirm:$false).exit_code | Should Be 0
        $protected = @($dailyFile,$config) + @((Get-ChildItem -LiteralPath (Join-Path $root 'index') -File).FullName)
        $before = (Get-FileHash -LiteralPath $protected).Hash -join ','
        $choices = Invoke-TestGuiWorker searchOptions
        $choices.status | Should Be 'success'
        $choices.configHash | Should Be (Get-FileHash -LiteralPath $config).Hash
        $choices.dbStamp | Should Match 'db-'
        $choices.data.types.Count | Should Be 3
        ($choices.data.types -contains '計測＆検証') | Should Be $true
        ($choices.data.types -contains '未分類') | Should Be $true
        $picked = @($choices.data.types | Where-Object { $_ -eq 'dev' -or $_ -eq 'Ｄｅｖ' })[0]
        $typed = Invoke-TestGuiWorker search @{ scope='Daily'; query='probe'; type='DEV' }
        $selected = Invoke-TestGuiWorker search @{ scope='Daily'; query='probe'; type=$picked }
        $selected.data.rootIds.daily | Should Be (Get-MdhGuiRootIdentity (Join-Path $root '01_Daily'))
        $selected.data.response.result.hits.Count | Should Be 2
        ($typed.data.response.result.hits.title -join '|') | Should Be ($selected.data.response.result.hits.title -join '|')
        ((Get-FileHash -LiteralPath $protected).Hash -join ',') | Should Be $before
        $fixture.db.store_dir = 'other-index'
        $fixture.categories['未分類'].concepts = @{ '新しい辞書' = @{ keywords = @('new') } }
        $fixture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $config -Encoding utf8
        $changed = Invoke-TestGuiWorker searchOptions
        $changed.status | Should Be 'warning'
        $changed.data.types.Count | Should Be 0
        $changed.data.concepts[0] | Should Be '新しい辞書'
        (Test-Path -LiteralPath (Join-Path $root 'other-index')) | Should Be $false
    }

    It 'rejects a search result outside the configured root before trying to open it' {
        $result = Invoke-TestGuiWorker openSearchResult @{
            source = 'daily'; path = '../outside.md'; hash = ('a' * 64); line = 1
        }
        $result.status | Should Be 'failure'
        $result.detail | Should Match 'ルート外'
    }

    It 'passes a line only when the original still matches the search snapshot' {
        $note = Join-Path $root '00_QuickNotes/Example %literal% & test.md'
        [IO.File]::WriteAllText($note, "one`ntwo`n")
        $hash = (Get-FileHash -LiteralPath $note).Hash.ToLowerInvariant()
        $shim = Join-Path $root 'code.cmd'
        [IO.File]::WriteAllText($shim, "@echo off`r`necho %*>>`"%MDH_TEST_GUI_OPEN_LOG%`"`r`n")
        $log = Join-Path $root 'open.log'
        $originalPath = $env:PATH
        $originalLog = $env:MDH_TEST_GUI_OPEN_LOG
        try {
            $env:PATH = $root + [IO.Path]::PathSeparator + $originalPath
            $env:MDH_TEST_GUI_OPEN_LOG = $log
            $options = @{ source = 'quicknotes'; path = [IO.Path]::GetFileName($note); hash = $hash; line = 2; searchRoot = (Join-Path $root '00_QuickNotes'); rootId = Get-MdhGuiRootIdentity (Join-Path $root '00_QuickNotes') }
            (Invoke-TestGuiWorker openSearchResult $options).status | Should Be 'success'
            [IO.File]::AppendAllText($note, 'changed')
            (Invoke-TestGuiWorker openSearchResult $options).status | Should Be 'warning'
            $calls = @(Get-Content -LiteralPath $log)
            $calls.Count | Should Be 2
            $calls[0] | Should Match '--goto .+Example %literal% & test\.md:2'
            $calls[1] | Should Not Match '--goto'
            $calls[1] | Should Match 'Example %literal% & test\.md"'
            $daily = Join-Path $root '01_Daily'
            $month = Join-Path $daily '2026/2026-12'
            $null = [IO.Directory]::CreateDirectory($month)
            $day = Join-Path $month '2026-12-14.md'
            [IO.File]::WriteAllText($day, "one`ntwo`n")
            $options = @{ source='daily'; searchRoot=$daily; rootId=Get-MdhGuiRootIdentity $daily
                path='2026/2026-12/2026-12-14.md'; hash=$hash; line=2 }
            (Invoke-TestGuiWorker openSearchResult $options).status | Should Be 'success'
            [IO.File]::AppendAllText($day, 'changed')
            (Invoke-TestGuiWorker openSearchResult $options).status | Should Be 'warning'
            $calls = @(Get-Content -LiteralPath $log)
            $calls.Count | Should Be 4
            $calls[2] | Should Match '--goto .+2026-12-14\.md:2'
            $calls[3] | Should Not Match '--goto'
        }
        finally {
            $env:PATH = $originalPath
            $env:MDH_TEST_GUI_OPEN_LOG = $originalLog
        }
    }

    It 'checks both sources under a local ancestor junction and refuses stale or unsafe originals' {
        $parent = Join-Path $root 'physical'
        $aliasPath = Join-Path $root 'alias'
        $null = [IO.Directory]::CreateDirectory($parent)
        $null = New-Item -ItemType Junction -Path $aliasPath -Target $parent
        # Replace only the external editor handoff in the isolated worker.
        Add-Content -LiteralPath (Join-Path $scripts 'pwsh_scripts/mdh.ps1') -Value @"
function Open-IfExist(`$Path, [switch]`$RequireCode, `$LineNumber) {
    [IO.File]::AppendAllText((Join-Path `$MDHRoot 'calls.txt'), "`$LineNumber|`$Path" + [Environment]::NewLine)
}
"@
        $log = Join-Path $root 'calls.txt'
        try {
            foreach ($source in 'daily','quicknotes') {
                $real = Join-Path $parent $source
                $logical = Join-Path $aliasPath $source
                $null = [IO.Directory]::CreateDirectory($real)
                $file = Join-Path $real 'sample.md'
                [IO.File]::WriteAllText($file, 'synthetic')
                $fixture.paths[$source] = $logical
                $fixture | ConvertTo-Json | Set-Content -LiteralPath $config
                $options = @{ source=$source; searchRoot=$logical; rootId=Get-MdhGuiRootIdentity $logical
                    path='sample.md'; hash=(Get-FileHash $file).Hash.ToLowerInvariant(); line=1 }
                $ok = Invoke-TestGuiWorker openSearchResult $options
                if ($ok.status -ne 'success') { throw $ok.detail }
                [IO.File]::AppendAllText($file, ' updated')
                (Invoke-TestGuiWorker openSearchResult $options).status | Should Be 'warning'
                $locked = [IO.File]::Open($file,'Open','Read','None')
                try { (Invoke-TestGuiWorker openSearchResult $options).status | Should Be 'failure' }
                finally { $locked.Dispose() }
                $child = Join-Path $real 'escape'
                $null = New-Item -ItemType Junction -Path $child -Target $parent
                try {
                    $bad = $options.Clone()
                    $bad.path = "escape/$source/sample.md"
                    (Invoke-TestGuiWorker openSearchResult $bad).detail | Should Match 'リンク'
                    { Get-MdhGuiRootIdentity $child } | Should Throw '保存先自体'
                }
                finally { [IO.Directory]::Delete($child) }
                [IO.Directory]::Move($real, "$real-old")
                $null = [IO.Directory]::CreateDirectory($real)
                [IO.File]::WriteAllText($file, 'synthetic')
                (Invoke-TestGuiWorker openSearchResult $options).detail | Should Match '再検索'
                $options.rootId = 'unavailable'
                (Invoke-TestGuiWorker openSearchResult $options).status | Should Be 'failure'
            }
            $calls = @(Get-Content -LiteralPath $log)
            $calls.Count | Should Be 4
            $calls[0] | Should Be "1|$aliasPath\daily\sample.md"
            $calls[1] | Should Be "0|$aliasPath\daily\sample.md"
            $calls[2] | Should Be "1|$aliasPath\quicknotes\sample.md"
            $calls[3] | Should Be "0|$aliasPath\quicknotes\sample.md"
        }
        finally { [IO.Directory]::Delete($aliasPath) }
    }

    It 'checks GUID junctions and legacy directory identity for both sources' {
        $parent = Join-Path $root 'physical'
        $aliasPath = Join-Path $root 'volume'
        $null = [IO.Directory]::CreateDirectory($parent)
        $drive = [IO.Path]::GetPathRoot($parent)
        $volume = (& mountvol.exe $drive /L).Trim()
        $target = $volume + $parent.Substring($drive.Length)
        & cmd.exe /d /c mklink /J $aliasPath $target | Out-Null
        if ($LASTEXITCODE) { throw 'GUID junction creation failed' }
        try {
            (Get-Item -LiteralPath $aliasPath).LinkTarget | Should Match 'Volume\{'
            # Simulate ERROR_INVALID_PARAMETER only. Keep real handles, ID lookup and paths.
            $runner = Join-Path $scripts 'gui/GuiRunner.ps1'
            $workerPath = Join-Path $scripts 'gui/GuiWorker.ps1'
            $original = [IO.File]::ReadAllText($runner)
            $legacy = $original.Replace('MdhSearchPath','MdhLegacyPath').Replace(
                'if (GetFileInformationByHandleEx(h, 18, out var id, 24))',
                'FileId id = default; if (h.IsInvalid)').Replace('Marshal.GetLastWin32Error()', '87')
            [IO.File]::WriteAllText($runner,$legacy)
            [IO.File]::WriteAllText($workerPath,[IO.File]::ReadAllText($workerPath).Replace('MdhSearchPath','MdhLegacyPath'))
            Add-Content -LiteralPath (Join-Path $scripts 'pwsh_scripts/mdh.ps1') -Value 'function Open-IfExist($Path,[switch]$RequireCode,$LineNumber) { if ($LineNumber -ne 1) { throw "wrong line" } }'
            foreach ($source in 'daily','quicknotes') {
                $real = Join-Path $parent $source
                $logical = Join-Path $aliasPath $source
                $null = [IO.Directory]::CreateDirectory($real)
                $file = Join-Path $real 'sample.md'
                [IO.File]::WriteAllText($file,'synthetic')
                $fixture.paths[$source] = $logical
                $fixture | ConvertTo-Json | Set-Content -LiteralPath $config
                . ([scriptblock]::Create($original))
                $modern = Get-MdhGuiRootIdentity $logical
                $modern | Should Match '^id128:.*Volume\{'
                . $runner
                $id = Get-MdhGuiRootIdentity $logical
                $id | Should Match '^legacy:.*Volume\{'
                (Get-MdhGuiRootIdentity $logical) | Should Be $id
                $options = @{source=$source;searchRoot=$logical;rootId=$id;path='sample.md';hash=(Get-FileHash $file).Hash.ToLowerInvariant();line=1}
                $result = Invoke-TestGuiWorker openSearchResult $options
                if ($result.status -ne 'success') { throw $result.detail }
                $workerCode = [IO.File]::ReadAllText($workerPath)
                try {
                    [IO.File]::WriteAllText($workerPath,$workerCode.Replace(
                        '[IO.Path]::Combine($resolved, $relative)', '[IO.Path]::Combine($resolved, "other", $relative)'))
                    (Invoke-TestGuiWorker openSearchResult $options).detail | Should Match '実パス'
                }
                finally { [IO.File]::WriteAllText($workerPath,$workerCode) }
                $options.rootId = $modern
                (Invoke-TestGuiWorker openSearchResult $options).detail | Should Match '再検索'
                $options.rootId = $id
                [IO.Directory]::Move($real,"$real-old")
                $null = [IO.Directory]::CreateDirectory($real)
                [IO.File]::WriteAllText($file,'synthetic')
                (Get-MdhGuiRootIdentity $logical) | Should Not Be $id
                (Invoke-TestGuiWorker openSearchResult $options).detail | Should Match '再検索'
            }
            $noLookup = $legacy.Replace('MdhLegacyPath','MdhNoLookupPath').Replace('Index = index','Index = 0')
            . ([scriptblock]::Create($noLookup))
            { Get-MdhGuiRootIdentity $logical } | Should Throw '再確認'
            $failed = $legacy.Replace('MdhLegacyPath','MdhFailedPath').Replace('!GetFileInformationByHandle(h, out var info)', '!GetFileInformationByHandle(h, out var info) || !h.IsInvalid')
            . ([scriptblock]::Create($failed))
            { Get-MdhGuiRootIdentity $logical } | Should Throw '属性'
        }
        finally { [IO.Directory]::Delete($aliasPath) }
    }

    It 'rejects an unknown ancestor tag even when the link resolves locally' {
        $aliasPath = Join-Path $root 'unknown'
        $null = New-Item -ItemType Junction -Path $aliasPath -Target (Join-Path $root '01_Daily')
        try {
            $child = Join-Path $aliasPath 'month'
            $null = [IO.Directory]::CreateDirectory($child)
            Mock Get-Item { [pscustomobject]@{ LinkType = 'Unknown'; LinkTarget = $root } } -ParameterFilter { $LiteralPath -eq $aliasPath }
            { Get-MdhGuiRootIdentity $child } | Should Throw '未対応'
        }
        finally { [IO.Directory]::Delete($aliasPath) }
    }

    It 'rejects an identical file under a changed search root for Daily and QuickNotes' {
        foreach ($source in 'daily','quicknotes') {
            $first = Join-Path $root "first-$source"
            $second = Join-Path $root "second-$source"
            foreach ($folder in $first,$second) {
                $null = [IO.Directory]::CreateDirectory($folder)
                [IO.File]::WriteAllText((Join-Path $folder 'Same.md'), 'synthetic')
            }
            $fixture.paths[$source] = $second
            $fixture | ConvertTo-Json | Set-Content -LiteralPath $config -Encoding utf8
            $hash = (Get-FileHash -LiteralPath (Join-Path $first 'Same.md')).Hash.ToLowerInvariant()
            $result = Invoke-TestGuiWorker openSearchResult @{
                source = $source; searchRoot = $first; path = 'Same.md'; hash = $hash; line = 1
            }
            $result.status | Should Be 'failure'
            $result.detail | Should Match '保存先が変更.*再検索'
        }
    }

    It 'retains old search cards and conditions until new results can be rendered' {
        Add-Type -AssemblyName PresentationFramework
        $syntax = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $scripts 'gui/GuiMain.ps1'), [ref]$null, [ref]$null)
        foreach ($name in 'Set-MdhGuiSearchResult','Format-MdhGuiSearchConditions','Show-MdhGuiSearchNotice') {
            $definition = $syntax.Find({ param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $false)
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        function Show-MdhGuiResult {}
        function Add-MdhGuiSearchCard($Panel, $Hit) {
            if ($Hit.invalid) { throw 'bad card' }
            [void]$Panel.Children.Add([Windows.Controls.TextBlock]::new())
        }
        $ui = @{
            SearchResults = [Windows.Controls.ContentControl]::new()
            SearchSummary = [Windows.Controls.TextBlock]::new()
            SearchNotice = [Windows.Controls.TextBlock]::new()
        }
        $response = @{ exit_code = [long]0; diagnostics = @(); result = @{ hits = @(@{}) } }
        $result = @{ status = 'success'; data = @{ response = $response; conditions = @{ scope='Daily'; query='old' }; roots = @{}; rootIds = @{} } }
        Set-MdhGuiSearchResult $result
        $old = $ui.SearchResults.Content
        Set-MdhGuiSearchResult @{ status='failure'; detail='failure' }
        $ui.SearchResults.Content | Should Be $old
        $ui.SearchNotice.Text | Should Match '前回'
        $result.data.conditions.query = 'new'
        $response.diagnostics = $null
        $rejected = $false
        try { Set-MdhGuiSearchResult $result } catch { $rejected = $true }
        $rejected | Should Be $true
        $ui.SearchResults.Content | Should Be $old
        $ui.SearchSummary.Text | Should Match 'old'
        $response.diagnostics = @()
        $response.result.hits = @()
        Set-MdhGuiSearchResult $result
        $ui.SearchResults.Content.Children.Count | Should Be 0
        $ui.SearchSummary.Text | Should Match 'new'
    }

    It 'loads the CLI without WPF and keeps commands available after a GUI launch failure' {
        $loader = Join-Path $scripts 'pwsh_scripts/mdh.ps1'
        Remove-Item -LiteralPath (Join-Path $scripts 'gui/GuiMain.ps1')
        $probe = Join-Path $root 'CheckCli.ps1'
        @'
param([string]$Loader)
$ErrorActionPreference = 'Stop'
function Measure-WpfAssemblies {
    @([AppDomain]::CurrentDomain.GetAssemblies() | Where-Object {
        $_.GetName().Name -in 'PresentationFramework', 'PresentationCore', 'WindowsBase'
    }).Count
}
$before = Measure-WpfAssemblies
. $Loader -RequireExisting
$afterLoad = Measure-WpfAssemblies
$warning = mdgui 3>&1
$startupWarning = mdstart -Gui -NoOpen -SkipDb 3>&1
@{ before = $before; afterLoad = $afterLoad; afterFailure = (Measure-WpfAssemblies)
   startupWarning = $startupWarning.Message; warning = $warning.Message; version = (mdversion -Raw).version } | ConvertTo-Json -Compress
'@ | Set-Content -LiteralPath $probe -Encoding utf8
        $answer = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $probe -Loader $loader | ConvertFrom-Json
        $LASTEXITCODE | Should Be 0
        $answer.afterLoad | Should Be $answer.before
        $answer.afterFailure | Should Be $answer.before
        $answer.startupWarning | Should Match 'GUIファイルが見つかりません'
        @(Get-ChildItem (Join-Path $root '01_Daily') -Recurse -File).Count | Should Be 0
        $answer.warning | Should Match 'GUIファイルが見つかりません'
        $answer.version | Should Match '^\d+\.\d+\.\d+'
    }

    It 'validates the operation and rejects extra arguments before loading the configuration' {
        Remove-Item -LiteralPath $config
        $answer = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $worker config unexpected | ConvertFrom-Json
        $answer.status | Should Be 'failure'
        $answer.detail | Should Match '許可されていない'
        $unknown = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $worker unknown | ConvertFrom-Json
        $unknown.status | Should Be 'failure'
        $unknown.detail | Should Match '許可されていない'
        Test-Path -LiteralPath $config | Should Be $false
    }

    It 'reloads configuration between operations and rejects invalid configuration' {
        (Invoke-TestGuiWorker config).detail | Should Match '日報リンク更新: 無効'
        $fixture.daily.update_links = $true
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config -Encoding utf8
        (Invoke-TestGuiWorker config).detail | Should Match '日報リンク更新: 有効'
        '{' | Set-Content -LiteralPath $config -Encoding utf8
        $hash = (Get-FileHash -LiteralPath $config).Hash
        (Invoke-TestGuiWorker daily).status | Should Be 'failure'
        (Get-FileHash -LiteralPath $config).Hash | Should Be $hash
        @(Get-ChildItem -LiteralPath (Join-Path $root '01_Daily') -Recurse).Count | Should Be 0
    }

    It 'creates a synthetic Daily once and preserves the configuration and unrelated Markdown' {
        $note = Join-Path $root '00_QuickNotes/人工メモ.md'
        '合成データ' | Set-Content -LiteralPath $note -Encoding utf8
        $protected = @(Get-FileHash -LiteralPath $config, $note).Hash -join ' '
        $result = Invoke-TestGuiWorker daily
        if ($result.status -ne 'success') { throw $result.detail }
        $result.summary | Should Match '作成'
        $daily = @(Get-ChildItem -LiteralPath (Join-Path $root '01_Daily') -Recurse -File)
        $daily.Count | Should Be 1
        $hash = (Get-FileHash -LiteralPath $daily[0].FullName).Hash
        (Invoke-TestGuiWorker daily).summary | Should Match '変更なし'
        (Get-FileHash -LiteralPath $daily[0].FullName).Hash | Should Be $hash
        (@(Get-FileHash -LiteralPath $config, $note).Hash -join ' ') | Should Be $protected
    }

    It 'reuses successful monthly lists and links until Config changes' {
        $syntax = [Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'gui/GuiMain.ps1'), [ref]$null, [ref]$null)
        foreach ($name in 'Save-MdhGuiDisplayResult','Sync-MdhGuiDisplayCache','Request-MdhGuiLists') {
            $fn = $syntax.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $false)
            . ([scriptblock]::Create($fn.Extent.Text))
        }
        function Get-MdhGuiDateText($Date) { '2026-11-01' }
        function Invoke-MdhGuiOperation($Operation) { $script:requested = $Operation }
        function Set-MdhGuiListResult($Result) { $script:shown = $Result.data }
        $script:displayCache = @{}
        $script:displayConfigPath = $config
        $script:busy = $script:filesStale = $script:linksStale = $false
        $script:requested = $script:displayedMonth = $null
        $ui = @{ MonthCalendar = @{ DisplayDate = [datetime]'2026-11-01' } }
        $hash = (Get-FileHash -LiteralPath $config).Hash
        Save-MdhGuiDisplayResult @{ operation='lists'; status='success'; configHash=$hash; data=@{
            files=@{ operation='files'; status='success'; data=@{ month='2026-11'; dates=@('2026-11-02'); notes=@('a.md') } }
            links=@{ operation='links'; status='success'; data=@() }
        } }
        $script:pendingFiles = $script:pendingLinks = $true
        Request-MdhGuiLists
        $script:shown.dates[0] | Should Be '2026-11-02'
        $script:shown.notes[0] | Should Be 'a.md'
        ($null -eq $script:requested) | Should Be $true
        $fixture.paths.daily = 'Other'
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config
        $script:pendingFiles = $script:pendingLinks = $true
        Request-MdhGuiLists
        $script:requested | Should Be lists
        $script:displayCache.Count | Should Be 0
        Save-MdhGuiDisplayResult @{ operation='files'; status='failure'; configHash=$hash }
        $script:displayCache.Count | Should Be 0
    }

    It 'detects same-generation changes, rebuild and invalid pointers for search options' {
        $name = 'db-' + ('a' * 32) + '.sqlite'
        $pointer = Join-Path $root 'active'
        $file = Join-Path $root $name
        [IO.File]::WriteAllText($pointer, "$name`n")
        [IO.File]::WriteAllText($file, 'old')
        $before = Get-MdhGuiDbStamp $root
        $before | Should Match 'db-'
        [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddMinutes(-1))
        $after = Get-MdhGuiDbStamp $root
        ($after -ne $before) | Should Be $true
        $next = 'db-' + ('b' * 32) + '.sqlite'
        Copy-Item -LiteralPath $file -Destination (Join-Path $root $next)
        [IO.File]::WriteAllText($pointer, "$next`n")
        (Get-MdhGuiDbStamp $root) | Should Match 'db-b'
        [IO.File]::WriteAllText($pointer, '../other')
        ($null -eq (Get-MdhGuiDbStamp $root)) | Should Be $true
    }

    It 'lists one month and direct Markdown notes without creating missing files' {
        $note = Join-Path $root "00_QuickNotes/人工メモ ' [1].md"
        Set-Content -LiteralPath $note -Value '合成データ' -Encoding utf8
        $hash = (Get-FileHash -LiteralPath $note).Hash
        (Invoke-TestGuiWorker daily @{ date = '2026-11-30' }).status | Should Be 'success'
        (Invoke-TestGuiWorker daily @{ date = '2026-12-01' }).status | Should Be 'success'
        $files = Invoke-TestGuiWorker files @{ date = '2026-11-01' }
        $files.status | Should Be 'success'
        ($files.data.dates -join ',') | Should Be '2026-11-30'
        ($files.data.notes -join ',') | Should Be "人工メモ ' [1].md"
        (Invoke-TestGuiWorker links).status | Should Be 'warning'
        (Invoke-TestGuiWorker openDaily @{ date = '2026-11-29' }).status | Should Be 'skipped'
        Test-Path -LiteralPath (Join-Path $root '00_QuickNotes/quicklinks.md') | Should Be $false
        Test-Path -LiteralPath (Join-Path $root '01_Daily/2026/2026-11/2026-11-29.md') | Should Be $false
        (Get-FileHash -LiteralPath $note).Hash | Should Be $hash
    }

    It 'loads both lists and reports a changed QuickLinks setting independently' {
        $path = Join-Path $root '00_QuickNotes/quicklinks.md'
        $tick = [string][char]96
        @('# QuickLinks', '## QA', '- Example', ('    - ' + $tick + 'https://example.com/' + $tick)) |
            Set-Content -LiteralPath $path -Encoding utf8
        $before = (Get-FileHash -LiteralPath $path).Hash
        $batch = Invoke-TestGuiWorker lists @{ date = '2026-12-01' }
        $batch.data.files.status | Should Be 'success'
        $batch.data.links.data[0].Name | Should Be 'Example'
        $fixture.quicklinks = @{ file = 42 }
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config -Encoding utf8
        $changed = Invoke-TestGuiWorker lists @{ date = '2026-12-01' }
        $changed.data.files.status | Should Be 'success'
        $changed.data.links.status | Should Be 'failure'
        (Get-FileHash -LiteralPath $path).Hash | Should Be $before
    }

    It 'rejects malformed list entries independently of the other section' {
        @'
param($Operation)
$result = @{
    version = 1; operation = 'lists'; status = 'success'; summary = 'lists'; detail = ''
    data = @{
        files = @{ operation = 'files'; status = 'success'; summary = 'files'; detail = ''; data = @{
                month = '2026-12'; dates = @('2026-11-30'); notes = @()
        } }
        links = @{ operation = 'links'; status = 'success'; summary = 'links'; detail = ''; data = @() }
    }
}
[Console]::WriteLine(($result | ConvertTo-Json -Depth 6 -Compress))
'@ | Set-Content -LiteralPath $worker -Encoding utf8
        $result = Invoke-TestGuiWorker lists
        $result.data.files.status | Should Be 'failure'
        $result.data.links.status | Should Be 'success'
    }

    It 'only invalidates lists after a new Daily changes file membership' {
        $syntax = [Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'gui/GuiMain.ps1'), [ref]$null, [ref]$null)
        $function = $syntax.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Test-MdhGuiDailyCreated' }, $false)
        . ([scriptblock]::Create($function.Extent.Text))
        (Test-MdhGuiDailyCreated @{operation='daily';data=@{SaveState='Created'}}) | Should Be $true
        (Test-MdhGuiDailyCreated @{operation='start';data=@{Daily=@{Save='Created'}}}) | Should Be $true
        (Test-MdhGuiDailyCreated @{operation='daily';data=@{SaveState='Updated'}}) | Should Be $false
        (Test-MdhGuiDailyCreated @{operation='todo';data=@{SaveState='Created'}}) | Should Be $false
        (Test-MdhGuiDailyCreated @{operation='updateLinks';data='更新'}) | Should Be $false
    }

    It 'recovers from an exited worker whose inherited pipe has not reached EOF' {
        $task = [Threading.Tasks.TaskCompletionSource[string]]::new()
        $stream = [IO.StringReader]::new('')
        $job = @{
            Process = @{ HasExited = $true; StandardOutput = $stream; StandardError = $stream }
            Output = $task.Task; Diagnostics = $null; Watch = [Diagnostics.Stopwatch]::StartNew()
        }
        (Test-MdhGuiWorkerComplete $job) | Should Be $false
        $job.ExitObservedAt = [TimeSpan]::FromSeconds(-6)
        (Test-MdhGuiWorkerComplete $job) | Should Be $true
        { Receive-MdhGuiWorker $job } | Should Throw '出力パイプ'
    }

    It 'creates and launches an isolated shortcut and never overwrites another item' {
        $create = Join-Path $scripts 'gui/New-MdhShortcut.ps1'
        $icon = Join-Path $scripts 'gui/mdh.ico'
        $entry = Join-Path $scripts 'gui/GuiMain.ps1'
        $link = Join-Path $root 'Markdown Daily Helper.lnk'
        [IO.File]::WriteAllText($link,'unrelated')
        { & $create -Destination $root } | Should Throw '上書き'
        [IO.File]::ReadAllText($link) | Should Be 'unrelated'
        [IO.File]::Move($link,"$link.saved")
        (& $create -Destination $root) | Should Be $link
        $shell = New-Object -ComObject WScript.Shell
        $saved = $shell.CreateShortcut($link)
        $folder = (New-Object -ComObject Shell.Application).NameSpace($root)
        $item = $folder.ParseName([IO.Path]::GetFileName($link))
        $item.ExtendedProperty('System.AppUserModel.ID') | Should BeExactly 'MarkdownDailyHelper.Gui'
        $saved.TargetPath | Should Be (Join-Path $PSHOME 'pwsh.exe')
        $saved.WorkingDirectory | Should Be $root
        $saved.IconLocation.Split(',')[0] | Should Be $icon
        $saved.Arguments | Should Be ('-NoLogo -NoProfile -NonInteractive -Sta -WindowStyle Hidden -File "' + $entry + '" -RunStartup')
        $before = (Get-FileHash -LiteralPath $link).Hash
        { & $create -Destination $root } | Should Throw '上書き'
        (Get-FileHash -LiteralPath $link).Hash | Should Be $before
        [IO.File]::Move($link,"$link.previous")
        (& $create -Destination $root) | Should Be $link
        # Verify the shell handoff without opening an editor or synchronizing a database.
        [IO.File]::WriteAllText($entry,@'
param([switch]$RunStartup)
[IO.File]::WriteAllText("$PSScriptRoot/received.txt","$RunStartup|$([Threading.Thread]::CurrentThread.GetApartmentState())")
'@)
        $receipt = Join-Path $scripts 'gui/received.txt'
        Push-Location $TestDrive
        try {
            $shell.Run('"' + $link + '"',0,$true) | Should Be 0
            [IO.File]::ReadAllText($receipt) | Should Be 'True|STA'
        }
        finally { Pop-Location }
        Add-Type -AssemblyName PresentationCore
        $frames = [Windows.Media.Imaging.BitmapDecoder]::Create([uri]$icon,'None','OnLoad').Frames
        ($frames.PixelWidth -join ',') | Should Be '16,24,32,48,64,128,256'
    }

    It 'runs startup once after rendering, serializes lists and rejects a second GUI' {
        $fixture.todo = @{ file = '{quicknotes}\00_TODO.md' }
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config
        $hash = (Get-FileHash -LiteralPath $config).Hash
        $main = Join-Path $scripts 'gui/GuiMain.ps1'
        # Isolate the mutex and instrument only the test copy. Exercise real WPF and Workers.
        $code = [IO.File]::ReadAllText($main).Replace('MarkdownDailyHelper.Gui.',"MDH.Test.$([guid]::NewGuid()).")
        $code = $code.Replace('$timer.Start()', @'
[IO.File]::AppendAllText("$PSScriptRoot/events.txt", "$Operation|$script:listsInitialized|$($window.IsVisible)`n")
        $timer.Start()
'@)
        $code = $code.Replace('[void]$window.ShowDialog()', @'
$window.ShowInTaskbar = $false
$window.Opacity = 0
$window.Add_ContentRendered({
    if ($script:repeated) { return }
    if (-not $window.Icon) { [Environment]::Exit(8) }
    $script:repeated = $true
    if ($ProfileDetail -and $script:busy) {
        & "$PSHOME/pwsh.exe" -NoProfile -Sta -File "$PSScriptRoot/GuiMain.ps1" -RunStartup -VerboseMode -NoOpen -SkipDb
        [IO.File]::AppendAllText("$PSScriptRoot/events.txt","duplicate=$LASTEXITCODE`n")
    }
    $window.GetType().GetMethod('OnContentRendered',[Reflection.BindingFlags]'NonPublic,Instance').Invoke($window,@([EventArgs]::Empty))
})
$observer = [Windows.Threading.DispatcherTimer]::new()
$observer.Interval = [TimeSpan]::FromMilliseconds(100)
$observer.Add_Tick({
    if ($startup.Elapsed.TotalSeconds -gt 90) { [Environment]::Exit(9) }
    if ($script:repeated -and -not $script:busy) {
        $observer.Stop()
        [IO.File]::WriteAllText("$PSScriptRoot/result.txt",$ui.DetailText.Text)
        $window.Close()
    }
})
$observer.Start()
[void]$window.ShowDialog()
'@)
        [IO.File]::WriteAllText($main,$code)
        . (Join-Path $scripts 'pwsh_scripts/mdh_gui.ps1')
        . (Join-Path $scripts 'pwsh_scripts/mdh_start.ps1')
        $events = Join-Path $scripts 'gui/events.txt'
        mdgui -Verbose
        (Get-Content -LiteralPath $events -Raw).Trim() | Should Be 'lists|True|True'
        @(Get-ChildItem (Join-Path $root '01_Daily') -Recurse -File).Count | Should Be 0
        mdstart -Gui -NoOpen -SkipDb -ProfileDetail -Verbose
        (Get-Content -LiteralPath $events) -join ',' | Should Be 'lists|True|True,start|True|True,duplicate=1,lists|True|True'
        $detail = Get-Content -LiteralPath (Join-Path $scripts 'gui/result.txt') -Raw
        $detail | Should Match 'Detailed Performance Profile'
        $detail | Should Match 'VS Code: SKIP'
        $detail | Should Match 'DB: Skip'
        @(Get-ChildItem (Join-Path $root '01_Daily') -Recurse -Filter '*.md').Count | Should Be 1
        (Get-FileHash -LiteralPath $config).Hash | Should Be $hash
    }

    It 'generates automatic outputs through the real startup worker and preserves them when OFF' -Skip:(-not $env:MDH_TEST_PYTHON_EXECUTABLE) {
        Copy-Item -LiteralPath (Join-Path $repository '40_scripts/py_scripts') -Destination $scripts -Recurse
        $fixture.startup = @{ auto_aggregate = $true }
        $fixture.todo = @{ file = '{quicknotes}\00_TODO.md' }
        $fixture.db = @{ python = $env:MDH_TEST_PYTHON_EXECUTABLE; store_dir = 'isolated-db' }
        $fixture.categories = @{ '未分類' = @{ concepts = @{ Synthetic = @{} } } }
        $fixture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $config -Encoding utf8
        $day = (Get-Date).ToString('yyyy-MM-dd')
        $partition = Join-Path $root ('01_Daily/' + $day.Substring(0,4) + '/' + $day.Substring(0,7))
        $null = [IO.Directory]::CreateDirectory($partition)
        $source = Join-Path $partition "$day.md"
        [IO.File]::WriteAllText($source, "# ✅ やったこと`n`n## Synthetic topic`n`nbody`n")
        $result = Invoke-TestGuiWorker start @{ noOpen = $true; profileDetail = $true }
        $result.data.Database.Status | Should Be 'OK'
        $result.data.Aggregate.Status | Should Be 'OK'
        $result.detail | Should Match 'Aggregate process 1 calls'
        $outputs = @(Get-ChildItem -LiteralPath (Join-Path $root '02_Aggregate') -File -Recurse)
        $outputs.Count | Should Be 6
        $before = ($outputs | ForEach-Object { $_.FullName + (Get-FileHash -LiteralPath $_.FullName).Hash + $_.LastWriteTimeUtc.Ticks }) -join '|'
        $fixture.startup.auto_aggregate = $false
        $fixture | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $config -Encoding utf8
        $result = Invoke-TestGuiWorker start @{ noOpen = $true }
        $result.data.Aggregate.Outcome | Should Be 'OFF'
        $after = ($outputs | ForEach-Object { $file = Get-Item -LiteralPath $_.FullName; $file.FullName + (Get-FileHash -LiteralPath $file.FullName).Hash + $file.LastWriteTimeUtc.Ticks }) -join '|'
        $after | Should Be $before
    }

    It 'reports automatic aggregation warnings separately through the shared startup worker' {
        $fixture.startup = @{ auto_aggregate = $true }
        $fixture.todo = @{ file = '{quicknotes}\00_TODO.md' }
        $fixture | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $config -Encoding utf8
        Add-Content -LiteralPath (Join-Path $scripts 'pwsh_scripts/mdh_start.ps1') -Value "`nfunction Invoke-MdhStartupDb { 'sync OK' }"
        Add-Content -LiteralPath (Join-Path $scripts 'pwsh_scripts/mdh_aggregate.ps1') -Value "`nfunction Invoke-MdhAggregate { throw 'synthetic auto aggregate failure' }"
        $result = Invoke-TestGuiWorker start @{ noOpen = $true }
        $result.status | Should Be 'warning'
        $result.data.Database.Status | Should Be 'OK'
        $result.data.Aggregate.Status | Should Be 'WARN'
        $result.detail | Should Match 'Auto Aggregate: WARN'
    }

    It 'reports intentional startup skips and preserves the requested arguments' {
        $fixture.todo = @{ file = '{quicknotes}\00_TODO.md' }
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config -Encoding utf8
        $result = Invoke-TestGuiWorker start @{ noOpen = $true; skipDb = $true }
        $result.data.Daily.Status | Should Be 'OK'
        $result.data.Database.Status | Should Be 'SKIP'
        $result.data.Open.Status | Should Be 'SKIP'
        $profiled = Invoke-TestGuiWorker start @{noOpen=$true;skipDb=$true;profileDetail=$true}
        $profiled.detail | Should Match 'Detailed Performance Profile'
        (Invoke-TestGuiWorker start @{ skipDb = 'true' }).status | Should Be 'failure'
    }

    It 'lists registrations without aliases and flags duplicate aliases' {
        $path = Join-Path $root '00_QuickNotes/quicklinks.md'
        @(
            '# QuickLinks', '## 資料', '- 案内', '    - \x60https://example.com/help\x60',
            '- 項目A [dup]', '    - \x60https://example.com/a\x60',
            '- 項目B [dup]', '    - \x60https://example.com/b\x60'
        ) | ForEach-Object { $_.Replace('\x60', [string][char]96) } | Set-Content -LiteralPath $path -Encoding utf8
        $result = Invoke-TestGuiWorker links
        $result.status | Should Be 'success'
        $result.data[0].Name | Should Be '案内'
        $result.data[0].Target | Should Be 'https://example.com/help'
        $result.data[1].Issue | Should Match '重複'
        (Invoke-TestGuiWorker launchLink @{ index = 0; name = '別の登録'; target = 'https://example.com/help' }).status | Should Be 'failure'
    }

    It 'revalidates a registered target then delegates launch with the registration directory' {
        $path = Join-Path $root '00_QuickNotes/quicklinks.md'
        $fence = [string][char]96
        @('# QuickLinks', '## 資料', '- 人工フォルダー', ('    - ' + $fence + '.\folder [1]' + $fence)) |
            Set-Content -LiteralPath $path -Encoding utf8
        @'

function Invoke-MdhQuickLinkTarget {
    param([string]$Target, [string]$Directory)
    if ($Target -cne '.\folder [1]' -or -not $Directory.EndsWith('00_QuickNotes')) {
        throw 'Unexpected synthetic launch request'
    }
    Set-Content -LiteralPath (Join-Path $Directory 'launch-test.txt') -Value $Target
}
'@ | Add-Content -LiteralPath (Join-Path $scripts 'pwsh_scripts/mdh_open.ps1') -Encoding utf8
        $result = Invoke-TestGuiWorker launchLink @{ index = 0; name = '人工フォルダー'; target = '.\folder [1]' }
        $result.status | Should Be 'success'
        Get-Content -LiteralPath (Join-Path $root '00_QuickNotes/launch-test.txt') | Should Be '.\folder [1]'
    }

    It 'transmits an Outlook warning through the production daily workflow' {
        $fixture.daily.outlook_enabled = $true
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config -Encoding utf8
        @'

function Get-MdhOutlookAppointments {
    [CmdletBinding()]
    param([datetime]$Date)
    throw 'synthetic calendar access failure'
}
'@ | Add-Content -LiteralPath (Join-Path $scripts 'pwsh_scripts/mdh_daily.ps1') -Encoding utf8
        $hash = (Get-FileHash -LiteralPath $config).Hash
        $result = Invoke-TestGuiWorker daily
        $result.status | Should Be 'warning'
        $result.detail | Should Match '予定を取得できませんでした'
        $result.detail | Should Not Match 'synthetic calendar access failure'
        @(Get-ChildItem -LiteralPath (Join-Path $root '01_Daily') -Recurse -File).Count | Should Be 1
        (Get-FileHash -LiteralPath $config).Hash | Should Be $hash
    }

    It 'reports partial failure after saving today while preserving a locked neighboring Daily' {
        $fixture.daily.update_links = $true
        $fixture | ConvertTo-Json | Set-Content -LiteralPath $config -Encoding utf8
        $day = Get-Date
        $folder = Join-Path $root ('01_Daily/' + $day.ToString('yyyy/yyyy-MM'))
        $today = Join-Path $folder ($day.ToString('yyyy-MM-dd') + '.md')
        $previous = $day.AddDays(-1)
        $previousFolder = Join-Path $root ('01_Daily/' + $previous.ToString('yyyy/yyyy-MM'))
        $null = [IO.Directory]::CreateDirectory($previousFolder)
        $neighbor = Join-Path $previousFolder ($previous.ToString('yyyy-MM-dd') + '.md')
        '# 人工の前日' | Set-Content -LiteralPath $neighbor -Encoding utf8
        $hash = (Get-FileHash -LiteralPath $neighbor).Hash
        $lock = [IO.File]::Open($neighbor, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        try { $result = Invoke-TestGuiWorker daily }
        finally { $lock.Dispose() }
        $result.status | Should Be 'partial'
        $result.detail | Should Match '隣接日報.*ナビゲーション更新に失敗'
        Test-Path -LiteralPath $today | Should Be $true
        (Get-FileHash -LiteralPath $neighbor).Hash | Should Be $hash
    }

    It 'does not generate files when Config is missing for an allowed Daily operation' {
        '人工日報' | Set-Content -LiteralPath (Join-Path $root '01_Daily/保全.md') -Encoding utf8
        $protected = Join-Path $root '01_Daily/保全.md'
        $hash = (Get-FileHash -LiteralPath $protected).Hash
        Remove-Item -LiteralPath $config
        (Invoke-TestGuiWorker daily).status | Should Be 'failure'
        Test-Path -LiteralPath $config | Should Be $false
        @(Get-ChildItem -LiteralPath (Join-Path $root '01_Daily') -Recurse -File).Count | Should Be 1
        (Get-FileHash -LiteralPath $protected).Hash | Should Be $hash
    }

    It 'drains both process streams and rejects missing, malformed and abnormal results' {
        @'
param($Operation)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
switch ($Operation) {
    malformed { [Console]::WriteLine('{'); break }
    missing { break }
    abnormal { exit 19 }
    default {
        [Console]::Error.WriteLine(('e' * 262144))
        $result = @{ version = 1; operation = $Operation; status = 'success'; summary = $Operation; detail = ('o' * 262144) }
        [Console]::WriteLine(($result | ConvertTo-Json -Compress))
    }
}
'@ | Set-Content -LiteralPath $worker -Encoding utf8
        $payload = '日本語 " 引用符'
        $result = Invoke-TestGuiWorker $payload
        $result.summary | Should Be $payload
        $result.detail.Length | Should Be 262144
        foreach ($operation in 'malformed', 'missing', 'abnormal') {
            $rejected = $false
            try { $null = Invoke-TestGuiWorker $operation }
            catch { $rejected = $true }
            if (-not $rejected) { throw "不正なWorker結果を受理しました: $operation" }
        }
    }

    It 'distinguishes warnings, skipped work, and failure after the target save decision' {
        $dailyScript = Join-Path $scripts 'pwsh_scripts/mdh_daily.ps1'
        foreach ($case in 'warning', 'skipped', 'partial') {
            $body = switch ($case) {
                warning { '$SaveResultForStartup.Value = @{ SaveState = "Updated" }; Write-Warning "synthetic warning"' }
                partial { '$SaveResultForStartup.Value = @{ SaveState = "Created" }; throw "synthetic neighbor failure"' }
            }
            @"
function Start-MdhDaily {
    [CmdletBinding()]
    param(`$Context, `$DateText, [switch]`$NoOpen, [ref]`$SaveResultForStartup)
    $body
}
"@ | Set-Content -LiteralPath $dailyScript -Encoding utf8
            (Invoke-TestGuiWorker daily).status | Should Be $case
        }
    }

    It 'retains a started process when one stream cannot be initialized' {
        @'
$null = $args
Start-Sleep -Milliseconds 200
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'completed'), 'completed')
[Console]::Error.WriteLine('diagnostic stream drained')
'@ | Set-Content -LiteralPath $worker -Encoding utf8
        $script:readCount = 0
        Mock Start-MdhGuiStreamRead {
            $script:readCount++
            if ($script:readCount -eq 1) { throw 'synthetic stream initialization fault' }
            ,$Reader.ReadToEndAsync()
        }
        $job = Start-MdhGuiWorker daily
        try {
            $job.CaptureError | Should Match 'synthetic stream initialization fault'
            Wait-TestGuiWorker $job
            $job.Process.ExitCode | Should Be 0
            Test-Path -LiteralPath (Join-Path $scripts 'gui/completed') | Should Be $true
            $job.Diagnostics.Result | Should Match 'diagnostic stream drained'
            { Receive-MdhGuiWorker $job } | Should Throw 'synthetic stream initialization fault'
        }
        finally { $job.Process.Dispose() }
    }

    It 'retains Busy while completion cannot be proven and clears it after a stop error' {
        $syntax = [Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'gui/GuiMain.ps1'), [ref]$null, [ref]$null)
        $function = $syntax.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Update-MdhGuiOperation' }, $false)
        . ([scriptblock]::Create($function.Extent.Text))
        function Set-MdhGuiBusy($Value) { $script:busy = $Value }
        function Show-MdhGuiResult($State, $SummaryText, $Detail) {
            $script:observed = @{ State = $State; Summary = $SummaryText; Detail = $Detail }
        }
        function Request-MdhGuiLists { $script:requestedLists = $true }
        $timer = [pscustomobject]@{}
        $timer | Add-Member ScriptMethod Stop { throw 'synthetic timer stop fault' }
        $process = [pscustomobject]@{ Disposed = $false }
        $process | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
        $script:job = @{ Operation = 'daily'; Process = $process }
        $script:busy = $true
        $script:probeCount = 0
        Mock Test-MdhGuiWorkerComplete {
            $script:probeCount++
            if ($script:probeCount -eq 1) { throw 'synthetic completion probe fault' }
            $true
        }
        Update-MdhGuiOperation
        $script:observed.State | Should Be 'unknown'
        $script:observed.Detail | Should Match 'synthetic completion probe fault'
        $script:busy | Should Be $true
        $process.Disposed | Should Be $false
        Update-MdhGuiOperation
        $script:observed.State | Should Be 'unknown'
        $script:observed.Summary | Should Match '日報が更新済み'
        $script:observed.Detail | Should Match 'synthetic timer stop fault'
        $script:busy | Should Be $false
        ($null -eq $script:job) | Should Be $true
        $process.Disposed | Should Be $true
        Update-MdhGuiOperation
        $script:probeCount | Should Be 2
    }

    It 'does not launch a worker when the completion timer cannot start' {
        $syntax = [Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'gui/GuiMain.ps1'), [ref]$null, [ref]$null)
        $function = $syntax.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Invoke-MdhGuiOperation' }, $false)
        . ([scriptblock]::Create($function.Extent.Text))
        function Set-MdhGuiBusy($Value) { $script:busy = $Value }
        function Show-MdhGuiResult($State, $SummaryText, $Detail) { $script:state = $State }
        $timer = [pscustomobject]@{}
        $timer | Add-Member ScriptMethod Start { throw 'synthetic timer start fault' }
        $timer | Add-Member ScriptMethod Stop { }
        $script:busy = $false
        $script:job = $null
        Mock Start-MdhGuiWorker { throw 'unexpected worker launch' }
        Invoke-MdhGuiOperation daily
        Assert-MockCalled Start-MdhGuiWorker -Times 0 -Exactly -Scope It
        $script:state | Should Be 'failure'
        $script:busy | Should Be $false
        ($null -eq $script:job) | Should Be $true
    }

    It 'keeps stale file launches disabled and restores them after a successful list result' {
        $syntax = [Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'gui/GuiMain.ps1'), [ref]$null, [ref]$null)
        foreach ($name in 'Set-MdhGuiBusy','Show-MdhGuiListFailure','Set-MdhGuiListResult') {
            $function = $syntax.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                    $node.Name -eq $name }, $false)
            . ([scriptblock]::Create($function.Extent.Text))
        }
        function Mark-MdhGuiCalendarDays($Element, [string[]]$Dates) { }
        $controlNames = @('Start','OpenSelected','SelectedDate','MonthCalendar','DailyList','HomeNotes','FileNotes','LinkButtons','Progress','Activity')
        $script:ui = @{}
        foreach ($name in $controlNames) {
            $script:ui[$name] = [pscustomobject]@{ IsEnabled = $true; Text = ''; Visibility = 'Visible'; Children = [pscustomobject]@{ Count = 0 } }
        }
        $script:ui['HomeFilesMessage'] = [pscustomobject]@{ Text = '' }
        $script:ui['FilesMessage'] = [pscustomobject]@{ Text = '' }
        $script:ui['LinkButtons'].Children | Add-Member ScriptMethod Clear { }
        $operationButtons = @('Start')
        $script:busy = $false
        $script:filesStale = $true
        $script:linksStale = $false
        Set-MdhGuiBusy $false
        $script:ui.OpenSelected.IsEnabled | Should Be $false
        $script:ui.MonthCalendar.IsEnabled | Should Be $false
        $script:ui.DailyList.IsEnabled | Should Be $false

        Show-MdhGuiListFailure files 'synthetic read failure'
        $script:filesStale | Should Be $true
        $script:ui.HomeFilesMessage.Text | Should Match '古い可能性'
        $script:ui.FilesMessage.Text | Should Match '古い可能性'

        $script:filesStale = $false
        Set-MdhGuiBusy $false
        $script:ui.OpenSelected.IsEnabled | Should Be $true
        $script:ui.MonthCalendar.IsEnabled | Should Be $true
        $script:ui.DailyList.IsEnabled | Should Be $true
    }

    It 'distinguishes QuickLinks missing, failure, success, and stale recovery' {
        $syntax = [Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'gui/GuiMain.ps1'), [ref]$null, [ref]$null)
        foreach ($name in 'Show-MdhGuiListFailure','Set-MdhGuiListResult') {
            $function = $syntax.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                    $node.Name -eq $name }, $false)
            . ([scriptblock]::Create($function.Extent.Text))
        }
        function Mark-MdhGuiCalendarDays($Element, [string[]]$Dates) { }
        $script:ui = @{
            LinkButtons = [pscustomobject]@{ IsEnabled = $true; Children = [pscustomobject]@{ Count = 0 } }
            LinksMessage = [pscustomobject]@{ Text = '' }
            HomeFilesMessage = [pscustomobject]@{ Text = '' }
            FilesMessage = [pscustomobject]@{ Text = '' }
            HomeNotes = [pscustomobject]@{ IsEnabled = $true }
            FileNotes = [pscustomobject]@{ IsEnabled = $true }
            MonthCalendar = [pscustomobject]@{ IsEnabled = $true }
        }
        $script:ui.LinkButtons.Children | Add-Member ScriptMethod Clear { }
        $script:linksStale = $true
        Set-MdhGuiListResult @{ operation = 'links'; status = 'warning'; summary = '登録ファイルがありません。'; detail = '' }
        $script:linksStale | Should Be $false
        $script:ui.LinksMessage.Text | Should Match '登録ファイル'

        Set-MdhGuiListResult @{ operation = 'links'; status = 'failure'; summary = '取得失敗'; detail = 'synthetic failure' }
        $script:linksStale | Should Be $true
        $script:ui.LinkButtons.IsEnabled | Should Be $false

        Set-MdhGuiListResult @{ operation = 'links'; status = 'success'; summary = '取得成功'; detail = ''; data = @() }
        $script:linksStale | Should Be $false
        $script:ui.LinksMessage.Text | Should Match '登録リンクはありません'
    }
    It 'docks to either edge, restores Full and keeps Compact link groups and registration numbers' {
        Add-Type -AssemblyName PresentationFramework
        $window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$scripts/gui/MainWindow.xaml"))
        $window.Opacity = 0
        $window.ShowInTaskbar = $false
        $window.WindowStartupLocation = 'Manual'
        $ui = @{}
        foreach ($n in 'HomeFilePanel','HomeLinkPanel','Compact','CompactSearch','CompactFiles','CompactKnowledge','HomeHeading','Sidebar','LinkButtons','LinksMessage') {
            $ui[$n]=$window.FindName($n)
        }
        $ast = [Management.Automation.Language.Parser]::ParseFile("$scripts/gui/GuiMain.ps1",[ref]$null,[ref]$null)
        foreach ($fn in $ast.FindAll({param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
        $window.Resources.MergedDictionaries.Add([Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$scripts/gui/Styles.xaml")))
        function Invoke-CategoryHeader($section) {
            $window.UpdateLayout()
            $toggle = $section.Template.FindName('HeaderSite',$section)
            $toggle.IsEnabled | Should Be $true
            $peer = [Windows.Automation.Peers.ToggleButtonAutomationPeer]::new($toggle)
            ([Windows.Automation.Provider.IToggleProvider]$peer).Toggle()
            $window.UpdateLayout()
        }
        $script:linkExpansion = [Collections.Generic.Dictionary[string,bool]]::new([StringComparer]::Ordinal)
        $script:linksStale = $false
        $window.Left=30; $window.Top=44; $window.Width=650; $window.Height=510
        try {
            $window.Show()
            $work = Get-MdhGuiWorkArea
            ($work.bounds.Width -gt 0) | Should Be $true
            function Get-MdhGuiWorkArea { @{bounds=[Windows.Rect]::new(0,20,1200,1400)} }
            $result = @{operation='links';status='success';data=@(
                @{Name='a';Category='Group';Target='a.md'},@{Name='b';Category='Group';Target='b.md'},
                @{Name='c';Category='Other';Target='c.md';Issue='invalid'})}
            Set-MdhGuiListResult $result
            $groups = $ui.LinkButtons.Children
            $groups[0].IsExpanded | Should Be $false
            Invoke-CategoryHeader $groups[1]
            $groups[1].IsExpanded | Should Be $true
            $groups[0].IsExpanded | Should Be $false
            Invoke-CategoryHeader $groups[1]
            $ui.Compact.IsChecked=$true
            Set-MdhGuiMode
            $window.Left | Should Be 0
            [Windows.Controls.Grid]::GetRow($ui.HomeFilePanel) | Should Be 1
            [Windows.Controls.Grid]::GetRow($ui.HomeLinkPanel) | Should Be 0
            $ui.LinkButtons.Children.Count | Should Be 2
            $ui.LinkButtons.Children[0].Content.Children[1].Tag.index | Should Be 1
            $ui.LinkButtons.Children[1].Content.Children[0].IsEnabled | Should Be $false
            $ui.LinkButtons.Children[0].IsExpanded | Should Be $false
            $ui.LinkButtons.Children[1].IsExpanded | Should Be $false
            $window.SizeToContent | Should Be 'Height'
            $window.MaxHeight | Should Be 1400
            $window.UpdateLayout()
            $short = $window.ActualHeight
            Invoke-CategoryHeader $groups[0]
            $groups[0].IsExpanded | Should Be $true
            ($window.ActualHeight -gt $short) | Should Be $true
            Invoke-CategoryHeader $groups[0]
            $window.ActualHeight | Should Be $short
            Invoke-CategoryHeader $groups[0]
            Set-MdhGuiListResult $result
            $groups[0].IsExpanded | Should Be $true
            $groups[1].IsExpanded | Should Be $false
            $window.UpdateLayout()
            $groups[0].IsExpanded | Should Be $true
            ($window.ActualHeight -gt $short) | Should Be $true
            $ui.LinkButtons.Children[0].Content.MinHeight = 1700
            $window.UpdateLayout()
            ($window.ActualHeight -le 1400) | Should Be $true
            $ui.Compact.IsChecked=$false
            Set-MdhGuiMode
            $window.Width | Should Be 650
            $window.Height | Should Be 510
            $window.Left | Should Be 30
            $window.Top | Should Be 44
            $window.Left=500
            $ui.Compact.IsChecked=$true
            Set-MdhGuiMode
            $window.Left | Should Be 780
            $ui.LinkButtons.Children[0].IsExpanded | Should Be $true
            $ui.Compact.IsChecked=$false
            Set-MdhGuiMode
            $window.SizeToContent | Should Be 'Manual'
            $window.WindowState='Maximized'
            $ui.Compact.IsChecked=$true
            Set-MdhGuiMode
            $ui.Compact.IsChecked=$false
            Set-MdhGuiMode
            $window.WindowState | Should Be 'Maximized'
        } finally { $window.Close() }
    }
    It 'opens only a listed Daily and guards busy or stale requests' {
        $syntax = [Management.Automation.Language.Parser]::ParseFile((Join-Path $scripts 'gui/GuiMain.ps1'), [ref]$null, [ref]$null)
        $function = $syntax.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Open-MdhGuiListedDaily' }, $false)
        . ([scriptblock]::Create($function.Extent.Text))
        $ui = @{ DailyList = @{ Items = @('2026-12-10') } }
        $script:busy = $script:filesStale = $false
        $script:requests = @()
        function Invoke-MdhGuiOperation($Operation, $InputData) {
            $script:requests += "$Operation $($InputData.date)"
            $script:busy = $true
        }
        Open-MdhGuiListedDaily ''
        Open-MdhGuiListedDaily '2026-12-11'
        $script:filesStale = $true
        Open-MdhGuiListedDaily '2026-12-10'
        $script:filesStale = $false
        Open-MdhGuiListedDaily '2026-12-10'
        Open-MdhGuiListedDaily '2026-12-10'
        ($script:requests -join ',') | Should Be 'openDaily 2026-12-10'
    }
}
