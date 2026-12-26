$repository = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path

Describe 'Knowledge GUI' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $null = [IO.Directory]::CreateDirectory("$root/50_settings")
        foreach ($dir in '01_Daily/2026/2026-12','00_QuickNotes','10_Aggregate') {
            $null = [IO.Directory]::CreateDirectory("$root/$dir")
        }
        Copy-Item -LiteralPath "$repository/40_scripts" -Destination $root -Recurse
        Copy-Item -LiteralPath "$repository/VERSION" -Destination $root
        $config = "$root/50_settings/config.json"
        $daily = "$root/01_Daily/2026/2026-12/2026-12-14.md"
        [IO.File]::WriteAllText($daily,"# ✅ やったこと`n## Sample`n本文`n")
        $settings = @{ paths=@{MDH_root=''}; db=@{python=$env:MDH_TEST_PYTHON_EXECUTABLE;store_dir='index'}
            categories=@{'未分類'=@{concepts=@{}}; Group=@{concepts=@{Sample=@{keywords=@('token')}; Other=@{keywords=@()}}}} }
        $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $config
        $hash = (Get-FileHash $config).Hash.ToLowerInvariant()
        . "$root/40_scripts/gui/GuiRunner.ps1"
    }
    function Invoke-KnowledgeTest($Operation,$Data) {
        $job = Start-MdhGuiWorker $Operation -InputData $Data
        try {
            if (-not $job.Process.WaitForExit(60000)) { $job.Process.Kill($true); throw 'Timeout' }
            $reply = Receive-MdhGuiWorker $job
            if ($reply.status -eq 'failure') { throw $reply.detail }
            $reply
        } finally { $job.Process.Dispose() }
    }
    It 'uses exact warning text and preserves distinct messages and locations' {
        $a = 'C:\a.md:10: Link target is missing: abc'
        $notice = Format-MdhGuiAggregateWarnings @($a,$a,$a.Replace('10','11'),$a.Replace('abc','ABC'),'a.md:1: HTML link kept unchanged')
        $notice.details.Count | Should Be 4
        $notice.summary | Should Match 'missing × 3'
    }
    It 'renders the filtered tree and keeps the full catalog' {
        Add-Type -AssemblyName PresentationFramework
        $gui = "$root/40_scripts/gui"
        $window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$gui/MainWindow.xaml"))
        $window.Resources.MergedDictionaries.Add([Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$gui/Styles.xaml")))
        $ui = @{}
        foreach ($n in 'ConceptFilter','KnowledgeTree','KnowledgeBody') { $ui[$n]=$window.FindName($n) }
        $ast = [Management.Automation.Language.Parser]::ParseFile("$gui/GuiMain.ps1",[ref]$null,[ref]$null)
        foreach ($fn in $ast.FindAll({param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
        $script:knowledge = @{groups=@(@{name='Group';items=@(@{name='Sample'},@{name='Other'})})}
        $ui.ConceptFilter.Text='amp'
        Show-MdhGuiKnowledge
        $ui.KnowledgeTree.Children[0].Content.Children.Count | Should Be 1
        $script:knowledge.groups[0].items.Count | Should Be 2
    }
    It 'groups Concept choices and submits the name only or no filter' {
        Add-Type -AssemblyName PresentationFramework
        $gui = "$root/40_scripts/gui"
        $window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$gui/MainWindow.xaml"))
        $window.Resources.MergedDictionaries.Add([Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$gui/Styles.xaml")))
        $ui = @{}
        foreach ($n in 'SearchConcept','SearchType','SearchOptionsNotice','SearchScope','SearchQuery','SearchFrom','SearchTo','SearchStale','SearchRelated') {
            $ui[$n]=$window.FindName($n)
        }
        $ast = [Management.Automation.Language.Parser]::ParseFile("$gui/GuiMain.ps1",[ref]$null,[ref]$null)
        foreach ($fn in $ast.FindAll({param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }
        function Invoke-MdhGuiOperation($Operation,$Data) { $script:criteria = $Data }
        $script:busy=$false
        $ui.SearchAdvanced = $window.FindName('SearchAdvanced')
        $oldContent = $ui.SearchAdvanced.Content
        $ui.SearchAdvanced.IsExpanded | Should Be $true

        $subscription = $ast.Find({param($node)
            $node -is [Management.Automation.Language.ForEachStatementAst] -and
            $node.Extent.Text -match '\$picker\.Add_DropDownOpened'
        },$true)

        ($null -ne $subscription) | Should Be $true

        $script:loads = 0
        function Update-MdhGuiSearchOptions { $script:loads++ }
        . ([scriptblock]::Create($subscription.Extent.Text))

        $ui.SearchAdvanced.IsExpanded = $false
        $ui.SearchAdvanced.IsExpanded = $true
        $script:loads | Should Be 0

        $window.FindName('Home').Visibility = 'Collapsed'
        $window.FindName('SearchPage').Visibility = 'Visible'
        $window.ShowInTaskbar = $false
        $window.Opacity = 0

        try {
            $window.Show()
            $window.UpdateLayout()

            $ui.SearchType.IsDropDownOpen = $true
            $script:loads | Should Be 1
            $ui.SearchType.IsDropDownOpen = $false

            $ui.SearchConcept.IsDropDownOpen = $true
            $script:loads | Should Be 2
            $ui.SearchConcept.IsDropDownOpen = $false
        }
        finally {
            $window.Hide()
        }
        $data=@{types=@();concepts=@('Apple','Tea');groups=@(@{name='Fruit';names=@('Apple')},@{name='Drink';names=@('Tea')})}
        Set-MdhGuiSearchOptions $data ''
        $control=$ui.SearchConcept
        $control.ItemsSource.Groups.Count | Should Be 2
        $control.ItemsSource.Groups[1].Name | Should Be Drink
        $control.SelectedIndex | Should Be -1
        $control.SelectedIndex=0
        $control.Text | Should Be Apple
        $control.SelectedIndex=1
        Invoke-MdhGuiSearch
        $script:criteria.concept | Should Be Tea
        $control.SelectedIndex=-1
        $control.Text=''
        Invoke-MdhGuiSearch
        $script:criteria.ContainsKey('concept') | Should Be $false

        # Exercise real popup containers after the selection and after a reload.
        $window.FindName('Home').Visibility = 'Collapsed'
        $window.FindName('SearchPage').Visibility = 'Visible'
        $ui.SearchAdvanced.Content = $oldContent
        $window.ShowInTaskbar = $false
        $window.Opacity = 0
        try {
            $window.Show()
            $control.IsDropDownOpen = $true
            $popup = $control.Template.FindName('PART_Popup',$control)
            $popup.Child.UpdateLayout()
            function Get-TestSections($Node) {
                if ($Node -is [Windows.Controls.Expander]) { $Node; return }
                for ($j=0; $j -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Node); $j++) {
                    Get-TestSections ([Windows.Media.VisualTreeHelper]::GetChild($Node,$j))
                }
            }
            $sections = @(Get-TestSections $popup.Child)
            $sections.Count | Should Be 2
            $sections[0].IsExpanded | Should Be $false
            $sections[1].IsExpanded | Should Be $false
            $control.SelectedIndex=1
            Expand-MdhGuiSelectedConcept
            $sections[1].IsExpanded | Should Be $true
            $sections[0].IsExpanded | Should Be $false
            $script:displayCache = @{configHash='abc';knowledge=@{groups=@(@{name='Drinks';items=@(@{name='Tea'})})}}
            $data.configHash='abc'
            Set-MdhGuiSearchOptions $data ''
            $control.ItemsSource.Groups[0].Name | Should Be Drinks
            $control.Text | Should Be Tea
            @(Get-TestSections $popup.Child)[0].IsExpanded | Should Be $true
        } finally { $control.IsDropDownOpen=$false; $window.Close(); $script:displayCache=@{} }
    }
    It 'cancels without dispatch and submits multiline keywords from the dialog' {
        Add-Type -AssemblyName PresentationFramework
        $gui = "$root/40_scripts/gui"
        $styles = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText("$gui/Styles.xaml"))
        $window = [Windows.Window]::new()
        $null = [Windows.Interop.WindowInteropHelper]::new($window).EnsureHandle()
        $ast = [Management.Automation.Language.Parser]::ParseFile("$gui/GuiMain.ps1",[ref]$null,[ref]$null)
        $fn = $ast.Find({param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Edit-MdhGuiKnowledge'},$false)
        . ([scriptblock]::Create($fn.Extent.Text))
        $script:busy = $false
        $script:knowledge = @{groups=@(@{name='未分類'},@{name='Group'});configHash=$hash}
        $script:submitted = $null
        function Invoke-MdhGuiOperation($Operation,$Data) { $script:submitted = $Data }
        try {
            foreach ($confirm in $false,$true) {
                $null = $window.Dispatcher.BeginInvoke([Action]{
                    $modal = $window.OwnedWindows[0]
                    try {
                        $modal.FindName('EntryName').Text = 'Example'
                        $modal.FindName('Keywords').Text = "first`r`nsecond"
                        if ($confirm) {
                            $modal.FindName('Save').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Button]::ClickEvent))
                        }
                    } finally { if ($modal.IsVisible) { $modal.Close() } }
                })
                Edit-MdhGuiKnowledge @{kind='concept'}
                if (-not $confirm) { ($null -eq $script:submitted) | Should Be $true }
            }
            $payload = $script:submitted.edit | ConvertFrom-Json
            $payload.category | Should Be '未分類'
            ($payload.keywords -join ',') | Should Be 'first,second'
            (Get-FileHash $config).Hash | Should Be $hash
        } finally { $window.Close() }
    }
    It 'applies only confirmed edits, detects conflicts and refreshes search and aggregation' -Skip:(-not $env:MDH_TEST_PYTHON_EXECUTABLE) {
        $saved = "$root/10_Aggregate/previous.md"
        [IO.File]::WriteAllText($saved,'keep')
        $before = (Get-FileHash $daily).Hash
        $edit = @{action='edit';kind='concept';origin='Group';old='Sample';name='Renamed';category='未分類';keywords=@('Sample','sample','')}
        $request = @{configHash=$hash; edit=($edit | ConvertTo-Json -Compress)}
        $answer = Invoke-KnowledgeTest saveKnowledge $request
        $answer.data.configHash | Should Be (Get-FileHash $config).Hash
        $answer.data.groups.name | Should Not BeNullOrEmpty
        { Invoke-KnowledgeTest saveKnowledge $request } | Should Throw '変更'
        $options = Invoke-KnowledgeTest searchOptions
        ($options.data.concepts -contains 'Renamed') | Should Be $true
        ($options.data.groups | Where-Object name -eq '未分類').names[0] | Should Be 'Renamed'
        $response = Invoke-KnowledgeTest aggregate @{kind='concept';name='Renamed';configHash=$answer.data.configHash}
        $response.data.concepts[0].topics | Should Be 1
        (Get-FileHash $daily).Hash | Should Be $before
        [IO.File]::ReadAllText($saved) | Should Be keep
        (Get-FileHash $config).Hash | Should Be $answer.data.configHash
    }
    It 'runs standard scopes with CLI-equivalent output and protects the source' -Skip:(-not $env:MDH_TEST_PYTHON_EXECUTABLE) {
        $before = (Get-FileHash $daily).Hash
        $catalog = Invoke-KnowledgeTest knowledge
        $catalog.data.groups.Count | Should Be 2
        $catalog.data.configHash | Should Be $hash
        . "$root/40_scripts/pwsh_scripts/mdh.ps1" -RequireExisting
        $concept = @{kind='concept';name='Sample';configHash=$hash}
        { Invoke-KnowledgeTest openAggregate $concept } | Should Throw '生成済み'
        foreach ($request in $concept,@{kind='category';name='Group'},@{kind='all'},@{kind='monthly';period='2026-12'},@{kind='weekly';period='2026-12-14'}) {
            $request.configHash=$hash
            $answer=Invoke-KnowledgeTest aggregate $request
            $answer.status | Should Be success
            $files=@(Get-ChildItem "$root/10_Aggregate" -Filter '*.md' -Recurse)
            $files.Count | Should BeGreaterThan 0
            $original = (Get-FileHash -LiteralPath $files.FullName).Hash -join ','
            switch ($request.kind) {
                concept { mdrun -Concept Sample }
                category { mdrun -Category Group }
                all { mdrun }
                monthly { mdrun -Monthly -Period '2026-12' }
                weekly { mdrun -Weekly -Period '2026-12-14' }
            }
            $LASTEXITCODE | Should Be 0
            (Get-FileHash -LiteralPath $files.FullName).Hash -join ',' | Should Be $original
        }
        Add-Content -LiteralPath "$root/40_scripts/pwsh_scripts/mdh.ps1" -Value '`nfunction Open-IfExist($Path,[switch]$RequireCode) { if (-not (Test-Path -LiteralPath $Path)) { throw "Missing" } }'.Replace('`n',[Environment]::NewLine)
        (Invoke-KnowledgeTest openAggregate $concept).status | Should Be success
        $output = "$root/10_Aggregate/Concept/Group/Sample.md"
        [IO.File]::WriteAllText($output,'manual')
        { Invoke-KnowledgeTest openAggregate $concept } | Should Throw 'metadata'
        (Invoke-KnowledgeTest aggregate @{kind='all';configHash=$hash}).status | Should Be partial
        [IO.File]::ReadAllText($output) | Should Be manual
        (Get-FileHash $daily).Hash | Should Be $before
        (Get-FileHash $config).Hash | Should Be $hash
    }
}
