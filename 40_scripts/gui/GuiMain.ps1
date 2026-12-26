param([switch]$VerboseMode, [switch]$ProfileMode, [switch]$RunStartup,
      [switch]$NoOpen, [switch]$SkipDb, [switch]$StartupProfile, [switch]$ProfileDetail)

$ErrorActionPreference = 'Stop'
$startup = [Diagnostics.Stopwatch]::StartNew()
$mutex = $null
$owned = $false
$wpfLoaded = $false
$timer = $null
$copySuccessTimer = $null
$script:job = $null
$script:busy = $false
$script:pendingFiles = $false
$script:pendingLinks = $false
$script:selecting = $false
$script:filesStale = $false
$script:linksStale = $false

$script:linkExpansion = [Collections.Generic.Dictionary[string,bool]]::new([StringComparer]::Ordinal)
$script:displayCache = @{}
$script:displayConfigPath = Join-Path $PSScriptRoot '../../50_settings/config.json'
if ($IsWindows) {
    try {
        if (-not ('Mdh.Native.Taskbar' -as [type])) {
            Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;

namespace Mdh.Native {
    public static class Taskbar {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        public static extern int SetCurrentProcessExplicitAppUserModelID(
            string appID);
    }
}
'@
        }

        $result = [Mdh.Native.Taskbar]::SetCurrentProcessExplicitAppUserModelID(
            'MarkdownDailyHelper.Gui'
        )

        if ($result -ne 0) {
            Write-Verbose "AppUserModelID設定失敗: $result"
        }
    }
    catch {
        Write-Verbose "AppUserModelID設定失敗: $_"
    }
}
function Sync-MdhGuiDisplayCache {
    if (-not $script:displayCache.Count) { return }
    try {
        $hash = (Get-FileHash -LiteralPath $script:displayConfigPath -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -and $hash -eq $script:displayCache.configHash) { return }
    }
    catch { Write-Verbose '表示設定を確認できないため再取得します。' }
    $script:displayCache.Clear()
}

function Save-MdhGuiDisplayResult($Result) {
    $cache = $script:displayCache
    if (-not $Result.configHash -or $Result.status -ne 'success') { return }
    if ($cache.configHash -ne $Result.configHash) { $cache.Clear() }
    $cache.configHash = $Result.configHash
    $sections = if ($Result.operation -eq 'lists') { $Result.data.files; $Result.data.links } else { $Result }
    foreach ($section in $sections) {
        if ($section.status -ne 'success') { continue }
        switch ($section.operation) {
            files {
                $cache[$section.data.month] = $section.data.dates
                $cache.notes = $section.data.notes
            }
            links { $cache.links = $section }
            searchOptions { if ($section.dbStamp) { $cache.options = $section } }
        }
    }
}

function Show-MdhGuiResult($State, $SummaryText, $Detail) {
    $label, $brush = switch ($State) {
        success { '成功', 'success' }
        warning { '警告', 'warning' }
        failure { '失敗', 'error' }
        partial { '部分失敗', 'warning' }
        skipped { 'スキップ', 'skipped' }
        unknown { '結果不明', 'warning' }
    }
    $ui.Status.Text = $label
    $ui.Status.Foreground = $window.Resources[$brush]
    $ui.Summary.Text = $SummaryText
    $ui.DetailText.Text = [string]$Detail
    $ui.Details.IsEnabled = -not [string]::IsNullOrEmpty($Detail)
    if ($ui.CopyDetails) { $ui.CopyDetails.IsEnabled = -not $script:busy -and $ui.Details.IsEnabled }
    $ui.CopyFeedback.Text = ''
}

function Set-MdhGuiBusy([bool]$Value) {
    $script:busy = $Value
    foreach ($name in $operationButtons) { $ui[$name].IsEnabled = -not $Value }
    if ($ui.Knowledge) { $ui.Knowledge.IsEnabled = -not $Value }
    if ($ui.CopyDetails) { $ui.CopyDetails.IsEnabled = -not $Value -and $ui.Details.IsEnabled }
    $ui.HomeNotes.IsEnabled = $ui.FileNotes.IsEnabled = -not ($Value -or $script:filesStale)
    if ($ui.SearchResults) { $ui.SearchResults.IsEnabled = -not $Value }
    $ui.LinkButtons.IsEnabled = -not ($Value -or $script:linksStale)
    if (-not $Value) {
        foreach ($name in 'OpenSelected','SelectedDate','MonthCalendar','DailyList') {
            $ui[$name].IsEnabled = -not $script:filesStale
        }
    }
    else {
        foreach ($name in 'OpenSelected','SelectedDate','MonthCalendar','DailyList') {
            $ui[$name].IsEnabled = $false
        }
    }
    $ui.Progress.Visibility = if ($Value) { 'Visible' } else { 'Collapsed' }
    if (-not $Value) { $ui.Activity.Text = '' }
}

function Invoke-MdhGuiOperation([string]$Operation, [hashtable]$InputData) {
    if ($script:busy) { return }
    Set-MdhGuiBusy $true
    try {
        $timer.Start()
        # Invalidate even when the outcome of a write cannot be established.
        if ($Operation -in 'daily','todo','updateLinks','start','editLinks' -and $script:displayCache) {
            $script:displayCache.Clear()
        }
        $ui.Activity.Text = "実行中: $Operation"
        $script:job = Start-MdhGuiWorker $Operation -InputData $InputData -VerboseMode:$VerboseMode -ProfileMode:$ProfileMode
        if ($Operation -in 'files','lists') { $script:job.Month = $InputData.date.Substring(0,7) }
        if ($Operation -eq 'start') { $ui.NoOpen.IsChecked = $ui.SkipDb.IsChecked = $false }
    }
    catch {
        $detail = $_.Exception.Message
        try { $timer.Stop() } catch { Write-Verbose $_.Exception.Message -Verbose:$VerboseMode }
        Set-MdhGuiBusy $false
        if ($Operation -in 'files','links','lists') { Show-MdhGuiListFailure $Operation $detail }
        if ($Operation -eq 'search') { Show-MdhGuiSearchNotice '検索を起動できませんでした。' }
        if ($Operation -eq 'searchOptions') { Set-MdhGuiSearchOptions $null '候補を取得できません。手入力できます。' }
        Show-MdhGuiResult failure '処理を起動できませんでした。' $detail
    }
}

function Get-MdhGuiDateText([datetime]$Date) {
    $Date.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
}

function Open-MdhGuiListedDaily([string]$Date) {
    if ($script:busy -or $script:filesStale -or -not $Date -or -not $ui.DailyList.Items.Contains($Date)) { return }
    Invoke-MdhGuiOperation openDaily @{ date = $Date }
}

function Request-MdhGuiLists {
    if ($script:busy -or (-not $script:pendingFiles -and -not $script:pendingLinks)) { return }
    Sync-MdhGuiDisplayCache
    $cache = $script:displayCache
    $month = (Get-MdhGuiDateText $ui.MonthCalendar.DisplayDate).Substring(0,7)
    if ($script:pendingFiles -and $cache.ContainsKey($month) -and -not $script:filesStale) {
        $script:pendingFiles = $false
        if ($script:displayedMonth -ne $month) {
            Set-MdhGuiListResult @{ operation = 'files'; status = 'success'; data = @{
                month = $month; dates = $cache[$month]; notes = $cache.notes
            } }
        }
    }
    if ($script:pendingLinks -and $cache.links -and -not $script:linksStale) {
        # Home keeps its buttons when hidden.
        $script:pendingLinks = $false
    }
    if (-not $script:pendingFiles -and -not $script:pendingLinks) { return }
    $operation = if ($script:pendingFiles -and $script:pendingLinks) { 'lists' }
        elseif ($script:pendingFiles) { 'files' } else { 'links' }
    $arguments = if ($script:pendingFiles) { @{ date = Get-MdhGuiDateText $ui.MonthCalendar.DisplayDate } } else { @{} }
    $script:pendingFiles = $script:pendingLinks = $false
    Invoke-MdhGuiOperation $operation $arguments
}

function Queue-MdhGuiLists([bool]$Files, [bool]$Links) {
    $month = (Get-MdhGuiDateText $ui.MonthCalendar.DisplayDate).Substring(0,7)
    if ($Files) {
        $script:pendingFiles = -not ($null -ne $script:job -and
            $script:job.Operation -in 'files','lists' -and $script:job.Month -eq $month)
    }
    if ($Links -and ($null -eq $script:job -or $script:job.Operation -notin 'links','lists')) {
        $script:pendingLinks = $true
    }
    Request-MdhGuiLists
}

function Show-MdhGuiListFailure([string]$Operation, [string]$Message) {
    $notice = if ($Message) { "一覧を更新できませんでした。表示済みの情報は古い可能性があります。 $Message" }
        else { '一覧を更新できませんでした。表示済みの情報は古い可能性があります。' }
    if ($Operation -in 'files','lists') {
        $script:filesStale = $true
        $ui.HomeNotes.IsEnabled = $ui.FileNotes.IsEnabled = $false
        $ui.HomeFilesMessage.Text = $notice
        $ui.FilesMessage.Text = $notice
        if ($ui.ContainsKey('DailyListEmpty')) {
            $ui.DailyListEmpty.Visibility = 'Collapsed'
            $ui.DailyListHeading.Text = "$script:observedMonth の日報（再取得が必要）"
        }
        if ($ui.ContainsKey('MonthCalendar')) { Mark-MdhGuiCalendarDays $ui.MonthCalendar @() }
        if ($ui.ContainsKey('OpenSelected')) { $ui.OpenSelected.IsEnabled = $false }
        if ($ui.ContainsKey('SelectedDate')) { $ui.SelectedDate.IsEnabled = $false }
        if ($ui.ContainsKey('MonthCalendar')) { $ui.MonthCalendar.IsEnabled = $false }
        if ($ui.ContainsKey('DailyList')) { $ui.DailyList.IsEnabled = $false }
    }
    if ($Operation -in 'links','lists') {
        $script:linksStale = $true
        $ui.LinkButtons.IsEnabled = $false
        $ui.LinksMessage.Text = $notice
    }
}

function Test-MdhGuiDailyCreated($Result) {
    ($Result.operation -eq 'daily' -and $Result.data.SaveState -eq 'Created') -or
        ($Result.operation -eq 'start' -and $Result.data.Daily.Save -eq 'Created')
}

function Add-MdhGuiNoteButtons($Panel, $Names) {
    $Panel.Children.Clear()
    foreach ($name in $Names) {
        $button = [Windows.Controls.Button]::new()
        $button.Content = $name
        $button.Tag = $name
        $button.Add_Click({ param($sender,$eventArgs) Invoke-MdhGuiOperation openNote @{ name = $sender.Tag } })
        [void]$Panel.Children.Add($button)
    }
}

function Mark-MdhGuiCalendarDays($Element, [string[]]$Dates) {
    if ($Element -is [Windows.Controls.Primitives.CalendarDayButton]) {
        if ($Element.DataContext -is [datetime] -and (Get-MdhGuiDateText $Element.DataContext) -cin $Dates) {
            $Element.Tag = 'DailyExists'
            $Element.ToolTip = '日報あり'
        }
        else {
            $Element.ClearValue([Windows.FrameworkElement]::TagProperty)
            $Element.ClearValue([Windows.FrameworkElement]::ToolTipProperty)
        }
        return
    }
    for ($index = 0; $index -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Element); $index++) {
        Mark-MdhGuiCalendarDays ([Windows.Media.VisualTreeHelper]::GetChild($Element, $index)) $Dates
    }
}

function Set-MdhGuiListResult($Result) {
    if ($Result.operation -eq 'files') {
        if ($Result.status -ne 'success') {
            Show-MdhGuiListFailure files $Result.detail
            return
        }
        if ($Result.data.month -cne (Get-MdhGuiDateText $ui.MonthCalendar.DisplayDate).Substring(0,7)) { return }
        $script:filesStale = $false
        $script:displayedMonth = $Result.data.month
        $ui.HomeFilesMessage.Text = $ui.FilesMessage.Text = ''
        $script:selecting = $true
        try {
            $ui.DailyList.ItemsSource = [string[]]$Result.data.dates
            $count = $ui.DailyList.Items.Count
            $ui.DailyListHeading.Text = "$($Result.data.month) の日報 ($count 件)"
            $ui.DailyList.Visibility = if ($count) { 'Visible' } else { 'Collapsed' }
            $ui.DailyListEmpty.Visibility = if ($count) { 'Collapsed' } else { 'Visible' }
            Mark-MdhGuiCalendarDays $ui.MonthCalendar $Result.data.dates
            if ($ui.SelectedDate.SelectedDate) {
                $ui.DailyList.SelectedItem = Get-MdhGuiDateText $ui.SelectedDate.SelectedDate
            }
            Add-MdhGuiNoteButtons $ui.HomeNotes $Result.data.notes
            Add-MdhGuiNoteButtons $ui.FileNotes $Result.data.notes
        }
        finally { $script:selecting = $false }
        return
    }

    if ($Result.status -eq 'warning') {
        $script:linksStale = $false
        $ui.LinkButtons.Children.Clear()
        $ui.LinksMessage.Text = $Result.summary
        return
    }
    if ($Result.status -ne 'success') { Show-MdhGuiListFailure links $Result.detail; return }
    $script:linksStale = $false
    $ui.LinkButtons.Children.Clear()
    $ui.LinksMessage.Text = ''
    if (-not $Result.data.Count) { $ui.LinksMessage.Text = '登録リンクはありません。'; return }
    $ui.LinkButtons.Tag = $Result
    $panels = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    for ($index = 0; $index -lt $Result.data.Count; $index++) {
        $entry = $Result.data[$index]
        $category = [string]$entry.Category
        if (-not $panels.ContainsKey($category)) {
            $panel = [Windows.Controls.StackPanel]::new()
            $panels[$category] = $panel
            $heading = [Windows.Controls.TextBlock]::new()
            $heading.Text = $category
            $heading.FontWeight = 'SemiBold'
            $section = [Windows.Controls.Expander]::new()
            $section.Tag = $category
            $section.Header = $heading
            $section.Content = $panel
            $section.IsExpanded = $script:linkExpansion.ContainsKey($category) -and $script:linkExpansion[$category]
            $section.Add_Expanded({ param($sender) $script:linkExpansion[$sender.Tag] = $true })
            $section.Add_Collapsed({ param($sender) $script:linkExpansion[$sender.Tag] = $false })
            [void]$ui.LinkButtons.Children.Add($section)
        }
        $button = [Windows.Controls.Button]::new()
        $button.Content = $entry.Name
        $button.ToolTip = if ($entry.Issue) { $entry.Issue } else { $entry.Target }
        $button.IsEnabled = -not $entry.Issue
        [Windows.Controls.ToolTipService]::SetShowOnDisabled($button, $true)
        $button.Tag = @{ index = $index; name = $entry.Name; target = $entry.Target }
        $button.Add_Click({ param($sender,$eventArgs) Invoke-MdhGuiOperation launchLink $sender.Tag })
        [void]$panels[$category].Children.Add($button)
    }
}

function Invoke-MdhGuiAggregate($Target, [switch]$OpenFile) {
    if ($script:busy -or -not $script:knowledge) { return }
    $request = @{kind=$Target.kind}
    foreach ($key in 'name','period') { if ($Target[$key]) { $request[$key] = $Target[$key] } }
    $request.configHash = $script:knowledge.configHash
    if ($OpenFile) { Invoke-MdhGuiOperation openAggregate $request }
    else { Invoke-MdhGuiOperation aggregate $request }
}

function Invoke-MdhGuiPeriod([switch]$OpenFile) {
    if (-not $ui.PeriodDate.SelectedDate) {
        Show-MdhGuiResult warning '対象日を選択してください。' ''
        return
    }
    $day = Get-MdhGuiDateText $ui.PeriodDate.SelectedDate
    $target = if ($ui.PeriodKind.SelectedIndex -eq 0) { @{kind='monthly';period=$day.Substring(0,7)} }
        else { @{kind='weekly';period=$day} }
    Invoke-MdhGuiAggregate $target -OpenFile:$OpenFile
}

function Edit-MdhGuiKnowledge($Target) {
    if ($script:busy -or -not $script:knowledge) { return }
    $isConcept = $Target.kind -eq 'concept'
    $existing = $null -ne $Target.name
    $dialog = [Windows.Markup.XamlReader]::Parse(@"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Width="440" MinWidth="340" SizeToContent="Height"
        WindowStartupLocation="CenterOwner" Background="#1F1F1F" Foreground="#D4D4D4" FontSize="14">
    <StackPanel Margin="18">
        <TextBlock Text="名前" Margin="0,0,0,6"/>
        <TextBox x:Name="EntryName" Style="{DynamicResource SearchTextInput}"/>
        <StackPanel x:Name="ConceptFields">
            <TextBlock Text="Category" Margin="0,12,0,6"/>
            <ComboBox x:Name="Category" Style="{DynamicResource SearchCombo}"/>
            <TextBlock Text="Keywords（1行に1件）" Margin="0,12,0,6"/>
            <TextBox x:Name="Keywords" AcceptsReturn="True" Height="150" Padding="8" VerticalContentAlignment="Top"
                     Background="#2D2D2D" Foreground="#D4D4D4" CaretBrush="#D4D4D4" VerticalScrollBarVisibility="Auto"/>
        </StackPanel>
        <TextBlock x:Name="Validation" TextWrapping="Wrap" Foreground="#F2C6A0" Margin="0,8"/>
        <DockPanel LastChildFill="False">
            <Button x:Name="Delete" Content="削除" Foreground="#FF8A80"/>
            <Button x:Name="Save" Content="保存" DockPanel.Dock="Right"/>
            <Button Content="キャンセル" IsCancel="True" DockPanel.Dock="Right"/>
        </DockPanel>
    </StackPanel>
</Window>
"@)
    $dialog.Owner = $window
    $dialog.Resources.MergedDictionaries.Add($styles)
    $dialog.Title = if ($isConcept) { 'Concept' } else { 'Category' }
    $nameBox = $dialog.FindName('EntryName')
    $nameBox.Text = $Target.name
    $categoryBox = $dialog.FindName('Category')
    $keywordBox = $dialog.FindName('Keywords')
    $deleteButton = $dialog.FindName('Delete')
    if (-not $existing) { $deleteButton.Visibility = 'Collapsed' }
    if ($isConcept) {
        $categoryBox.ItemsSource = [string[]]$script:knowledge.groups.name
        $categoryBox.SelectedItem = if ($existing) { $Target.category } else { '未分類' }
        $keywordBox.Text = $Target.keywords -join [Environment]::NewLine
    } else { $dialog.FindName('ConceptFields').Visibility = 'Collapsed' }
    $originalKeywords = $keywordBox.Text
    $dialog.FindName('Save').Add_Click({
        if ([string]::IsNullOrWhiteSpace($nameBox.Text)) {
            $dialog.FindName('Validation').Text = '名前を入力してください。'
            return
        }
        $dialog.Tag = if ($existing) { 'edit' } else { 'add' }
        $dialog.DialogResult = $true
    })
    $deleteButton.Add_Click({
        if ([Windows.MessageBox]::Show($dialog, "「$($Target.name)」を設定から削除しますか？ 生成済みファイルは残ります。",
                '削除の確認','YesNo','Warning','No') -eq 'Yes') {
            $dialog.Tag = 'delete'
            $dialog.DialogResult = $true
        }
    })
    if ($dialog.ShowDialog() -ne $true) { return }
    $change = @{kind=$Target.kind; action=$dialog.Tag; name=$nameBox.Text}
    if ($existing) { $change.old = $Target.name }
    if ($isConcept) {
        if ($existing) { $change.origin = $Target.category }
        $change.category = $categoryBox.SelectedItem
        if ($keywordBox.Text -cne $originalKeywords) {
            $change.keywords = @()
            if ($keywordBox.Text.Length) { $change.keywords = @($keywordBox.Text -split '\r\n|\r|\n') }
        }
    }
    Invoke-MdhGuiOperation saveKnowledge @{configHash=$script:knowledge.configHash;edit=(ConvertTo-Json $change -Compress)}
}

function New-MdhGuiKnowledgeRow($Target) {
    $row = [Windows.Controls.DockPanel]::new()
    $row.Margin = '0,3,0,0'
    foreach ($action in '集約','開く') {
        if ($action -eq '開く' -and $Target.kind -eq 'category') { continue }
        $button = [Windows.Controls.Button]::new()
        $button.Tag = $Target
        $button.ToolTip = "$($Target.name) を$action"
        if ($action -eq '集約') {
            $button.Content = '↻'
            $button.Add_Click({ param($sender) Invoke-MdhGuiAggregate $sender.Tag })
        } else {
            $button.Content = '↗'
            $button.Add_Click({ param($sender) Invoke-MdhGuiAggregate $sender.Tag -OpenFile })
        }
        [Windows.Controls.DockPanel]::SetDock($button,'Right')
        [void]$row.Children.Add($button)
    }
    if ($Target.kind -ne 'category' -or $Target.name -cne '未分類') {
        $editButton = [Windows.Controls.Button]::new()
        $editButton.Content = '編集'
        $editButton.Tag = $Target
        $editButton.Add_Click({ param($sender) Edit-MdhGuiKnowledge $sender.Tag })
        [Windows.Controls.DockPanel]::SetDock($editButton,'Right')
        [void]$row.Children.Add($editButton)
    }
    $label = [Windows.Controls.TextBlock]::new()
    $label.Text = $Target.name
    $label.TextWrapping = 'Wrap'
    $label.VerticalAlignment = 'Center'
    $label.Tag = $Target
    if ($Target.kind -eq 'concept') {
        $label.Add_MouseLeftButtonDown({
            param($sender,$eventArgs)
            if ($eventArgs.ClickCount -eq 2) { Invoke-MdhGuiAggregate $sender.Tag -OpenFile }
        })
    } else { $label.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#BADDC9') }
    [void]$row.Children.Add($label)
    return $row
}

function Show-MdhGuiKnowledge {
    $ui.KnowledgeTree.Children.Clear()
    $ui.KnowledgeBody.IsEnabled = $null -ne $script:knowledge
    $filter = $ui.ConceptFilter.Text.Trim()
    foreach ($group in $script:knowledge.groups) {
        $items = [Windows.Controls.StackPanel]::new()
        $items.Margin = '22,0,0,6'
        foreach ($item in $group.items) {
            if ($filter -and -not $item.name.Contains($filter,[StringComparison]::OrdinalIgnoreCase)) { continue }
            $row = New-MdhGuiKnowledgeRow @{kind='concept'; name=$item.name; category=$group.name; keywords=$item.keywords}
            [void]$items.Children.Add($row)
        }
        if ($filter -and -not $items.Children.Count) { continue }
        $section = [Windows.Controls.Expander]::new()
        $section.Header = New-MdhGuiKnowledgeRow @{kind='category'; name=$group.name}
        $section.Content = $items
        $section.IsExpanded = $true
        [void]$ui.KnowledgeTree.Children.Add($section)
    }
}

function Update-MdhGuiKnowledge([switch]$Reload) {
    if ($script:busy) { return }
    Sync-MdhGuiDisplayCache
    if ($Reload) { $script:displayCache.Remove('knowledge') }
    $script:knowledge = $script:displayCache.knowledge
    Show-MdhGuiKnowledge
    if (-not $script:knowledge) { Invoke-MdhGuiOperation knowledge }
}

function Set-MdhGuiPage([string]$Page) {
    if ($Page -ne 'Home' -and $ui.Compact.IsChecked) {
        $ui.Compact.IsChecked = $false
        Set-MdhGuiMode
    }
    if ($script:currentPage -eq $Page) { return }
    $script:currentPage = $Page
    foreach ($name in 'Home','Files','SearchPage','Knowledge') {
        $ui[$name].Visibility = if ($name -eq $Page) { 'Visible' } else { 'Collapsed' }
    }
    if ($Page -eq 'Knowledge') { Update-MdhGuiKnowledge }
    elseif ($Page -ne 'SearchPage') { Queue-MdhGuiLists $true ($Page -eq 'Home') }
}

function Expand-MdhGuiSelectedConcept {
    $picker = $ui.SearchConcept
    if (-not $picker.IsDropDownOpen -or -not $picker.Text) { return }
    $popup = $picker.Template.FindName('PART_Popup', $picker)
    if (-not $popup.Child) { return }
    $popup.Child.UpdateLayout()
    # Group containers live in the popup's separate visual tree.
    $nodes = [Collections.Generic.Stack[Windows.DependencyObject]]::new()
    $nodes.Push($popup.Child)
    while ($nodes.Count) {
        $node = $nodes.Pop()
        if ($node -is [Windows.Controls.GroupItem]) {
            if ($node.DataContext.Items.Value -contains $picker.Text) {
                $section = $node.Template.FindName('ConceptCategory', $node)
                if ($section) { $section.IsExpanded = $true; $section.BringIntoView() }
                return
            }
            continue
        }
        for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($node); $i++) {
            $nodes.Push([Windows.Media.VisualTreeHelper]::GetChild($node,$i))
        }
    }
}

function Update-MdhGuiSearchOptions {
    if ($script:busy) { return }
    Sync-MdhGuiDisplayCache
    $options = $script:displayCache.options
    if ($options -and $options.dbStamp -ceq (Get-MdhGuiDbStamp $options.store)) {
        Expand-MdhGuiSelectedConcept
        return
    }
    $script:displayCache.Remove('options')
    Set-MdhGuiSearchOptions $null '候補を取得中…'
    Invoke-MdhGuiOperation searchOptions
}

function Set-MdhGuiSearchOptions($Options, [string]$Message) {
    foreach ($key in 'types','concepts') {
        if ($Options -and ($Options[$key] -isnot [array] -or
            @($Options[$key] | Where-Object { $_ -isnot [string] }).Count)) {
            throw '検索条件の候補形式が正しくありません。'
        }
    }
    foreach ($key in 'types','concepts') {
        $control = if ($key -eq 'types') { $ui.SearchType } else { $ui.SearchConcept }
        $text = $control.Text
        if (-not $Options) { $control.ItemsSource = $null }
        elseif ($key -eq 'types') { $control.ItemsSource = $Options.types }
        else {
            $entries = [Collections.ArrayList]::new()
            $groups = $Options.groups
            if ($script:displayCache.knowledge -and $script:displayCache.configHash -eq $Options.configHash) {
                $groups = foreach ($category in $script:displayCache.knowledge.groups) {
                    @{ name=$category.name; names=@($category.items | ForEach-Object { $_.name }) }
                }
            }
            foreach ($group in $groups) {
                foreach ($name in $group.names) {
                    if ($Options.concepts -cnotcontains $name) { continue }
                    [void]$entries.Add([Collections.Generic.KeyValuePair[string,string]]::new($group.name,$name))
                }
            }
            $view = [Windows.Data.ListCollectionView]::new($entries)
            [void]$view.GroupDescriptions.Add([Windows.Data.PropertyGroupDescription]::new('Key'))
            $control.ItemsSource = $view
        }
        $control.Text = $text
    }
    $ui.SearchOptionsNotice.Text = $Message
    if ($Options) { Expand-MdhGuiSelectedConcept }
}

function Update-MdhGuiSearchKind {
    $active = $ui.SearchImage.IsChecked -or $ui.SearchUrl.IsChecked
    if ($active) { $ui.SearchRelated.IsChecked = $false }
    $ui.SearchRelated.IsEnabled = -not $active
    $ui.SearchKindNotice.Visibility = if ($active) { 'Visible' } else { 'Collapsed' }
}

function Invoke-MdhGuiSearch {
    $criteria = @{ scope = [string]$ui.SearchScope.SelectedItem.Content }
    foreach ($entry in @{ query='SearchQuery'; type='SearchType'; concept='SearchConcept' }.GetEnumerator()) {
        if ($ui[$entry.Value].Text.Length) { $criteria[$entry.Key] = $ui[$entry.Value].Text }
    }
    foreach ($entry in @{ from='SearchFrom'; to='SearchTo' }.GetEnumerator()) {
        if ($ui[$entry.Value].SelectedDate) { $criteria[$entry.Key] = Get-MdhGuiDateText $ui[$entry.Value].SelectedDate }
    }
    if ($ui.SearchStale.IsChecked) { $criteria.includeStale = $true }
    $selected = @()
    if ($ui.SearchImage.IsChecked) { $selected += 'Image' }
    if ($ui.SearchUrl.IsChecked) { $selected += 'Url' }
    if ($selected.Count) { $criteria.kind = $selected }
    elseif ($ui.SearchRelated.IsChecked) { $criteria.related = $true }
    Invoke-MdhGuiOperation search $criteria
}

function Add-MdhGuiSearchText($Panel, [string]$Text, [string]$Color, [hashtable]$Open) {
    $element = [Windows.Controls.TextBlock]::new()
    $element.Text = $Text
    $element.TextWrapping = 'Wrap'
    $element.Margin = [Windows.Thickness]::new(4)
    if ($Color) { $element.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString($Color) }
    if ($Open) {
        $element.Tag = $Open
        $element.Add_MouseLeftButtonDown({
            param($sender,$eventArgs)
            if ($eventArgs.ClickCount -eq 2) {
                $eventArgs.Handled = $true
                Invoke-MdhGuiOperation openSearchResult $sender.Tag
            }
        })
    }
    [void]$Panel.Children.Add($element)
    return $element
}

function Add-MdhGuiSearchCard($Panel, $Hit, [string]$Source, [string]$SearchRoot, [string]$RootId, [switch]$Related) {
    $card = [Windows.Controls.StackPanel]::new()
    $card.Margin = [Windows.Thickness]::new(0,4,0,8)
    $card.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#252526')
    [void]$Panel.Children.Add($card)
    $rowGroups = @($Hit.matches | Group-Object line | Sort-Object { [long]$_.Name })
    $line = if ($Hit.kind -eq 'topic' -and -not $Related) { $Hit.topic_start_line }
        elseif ($Hit.start_line) { $Hit.start_line } elseif ($rowGroups.Count) { [long]$rowGroups[0].Name }
    $open = @{ source=$Source; searchRoot=$SearchRoot; rootId=$RootId; path=$Hit.path; hash=$Hit.snapshot_hash; line=[long]$line }
    $header = [Windows.Controls.DockPanel]::new()
    [void]$card.Children.Add($header)
    $button = [Windows.Controls.Button]::new()
    $button.Content = '↗'
    $button.ToolTip = if ($line) { '原文を開く' } else { '開始行がないためファイルを開く' }
    $button.Tag = $open
    [Windows.Controls.DockPanel]::SetDock($button,'Right')
    $button.Add_Click({ param($sender) Invoke-MdhGuiOperation openSearchResult $sender.Tag })
    [void]$header.Children.Add($button)
    $title = if ($Hit.title) { $Hit.title } else { $Hit.kind }
    $heading = [Windows.Controls.StackPanel]::new()
    [void]$header.Children.Add($heading)
    $sourceLabel = if ($Source -eq 'daily') { 'Daily' } else { 'QuickNotes' }
    $metadata = @($Hit.day, $sourceLabel) | Where-Object { $_ }
    $info = Add-MdhGuiSearchText $heading ($metadata -join ' · ') '#B0BEC5'
    $info.FontSize = 12
    $name = Add-MdhGuiSearchText $heading $title '#BAE1FF' $open
    $name.FontSize = 18
    $name.FontWeight = [Windows.FontWeights]::SemiBold
    if ($Hit.status -eq 'STALE') { $null = Add-MdhGuiSearchText $card 'STALE · 索引時点' '#F2C6A0' }
    if ($Related) {
        foreach ($reason in $Hit.reasons) {
            $evidence = @($reason.trigger_terms) + @($reason.title_terms) + @($reason.body_terms)
            $null = Add-MdhGuiSearchText $card "$($reason.concept) · $($evidence -join ' / ')" '#BADDC9'
        }
        return
    }
    if ($Hit.links) {
        foreach ($resource in $Hit.links) {
            if ($resource.section_title) { $null = Add-MdhGuiSearchText $card $resource.section_title '#BADDC9' }
            $linkButton = [Windows.Controls.Button]::new()
            $icon = if ($resource.resource_kind -eq 'image') { '▧ 画像' } else { '↗ URL' }
            $label = [Windows.Controls.TextBlock]::new()
            $displayName = [string]$resource.label
            if ([string]::IsNullOrWhiteSpace($displayName)) {
                $displayName = [string]$resource.target
                if ($resource.resource_kind -eq 'image' -and $displayName -notmatch '^https?://') {
                    $local = [uri]::UnescapeDataString(($displayName -split '[?#]',2)[0])
                    $displayName = [IO.Path]::GetFileName($local)
                }
            }
            $label.Text = "$icon · $displayName"
            $label.TextWrapping = 'Wrap'
            $linkButton.Content = $label
            $linkButton.Add_SizeChanged({ param($sender) $sender.Content.Width = [Math]::Max(1, $sender.ActualWidth - 24) })
            $linkButton.ToolTip = [string]$resource.target
            $linkButton.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#78A8F0')
            $linkButton.HorizontalContentAlignment = 'Left'
            $linkButton.Margin = [Windows.Thickness]::new(4)
            $payload = $open.Clone()
            $payload.start = [long]$resource.start
            $payload.stop = [long]$resource.stop
            $payload.target = $resource.target
            $payload.resourceKind = $resource.resource_kind
            $linkButton.Tag = $payload
            $linkButton.Add_Click({ param($sender) Invoke-MdhGuiOperation openSearchLink $sender.Tag })
            [void]$card.Children.Add($linkButton)
        }
        if ($Hit.omitted_link_spans) { $null = Add-MdhGuiSearchText $card '構文境界を確認できない断片のリンクを省略しました。' '#F2C6A0' }
        return
    }
    $null = Add-MdhGuiSearchText $card "$($rowGroups.Count)行・$(@($Hit.matches | Where-Object { $_ }).Count)箇所一致"
    $bySection = @($rowGroups | Group-Object { $_.Group[0].section_start })
    $rowText = @{}
    foreach ($indexed in $Hit.lines) { $rowText[[long]$indexed.line] = $indexed.text }
    foreach ($section in $bySection) {
        $sectionTitle = $section.Group[0].Group[0].section_title
        if ($sectionTitle) { $null = Add-MdhGuiSearchText $card $sectionTitle '#BADDC9' }
        foreach ($row in $section.Group) {
            $rowLine = [long]$row.Name
            $target = $open.Clone()
            $target.line = $rowLine
            $text = if ($rowText.ContainsKey($rowLine)) { $rowText[$rowLine] }
                else { '一致語句のみ · ' + ($row.Group.excerpt -join ' / ') }
            $label = Add-MdhGuiSearchText $card $text $null $target
            if ($rowText.ContainsKey($rowLine)) {
                $chars = [regex]::Matches($text, '[\uD800-\uDBFF][\uDC00-\uDFFF]|.')
                $cursor = 0
                $label.Inlines.Clear()
                foreach ($match in ($row.Group | Sort-Object column)) {
                    $offset = [int]$match.column - 1
                    if ($offset -lt 0 -or $offset -ge $chars.Count) { continue }
                    $start = $chars[$offset].Index
                    $word = [string]$match.excerpt
                    if ($start -lt $cursor -or $start + $word.Length -gt $text.Length -or
                        $text.Substring($start,$word.Length) -cne $word) { continue }
                    [void]$label.Inlines.Add($text.Substring($cursor,$start-$cursor))
                    $highlight = [Windows.Documents.Run]::new($word)
                    $highlight.FontWeight = [Windows.FontWeights]::Bold
                    $highlight.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#F3D093')
                    [void]$label.Inlines.Add($highlight)
                    $cursor = $start + $word.Length
                }
                [void]$label.Inlines.Add($text.Substring($cursor))
            }
        }
    }
}

function Show-MdhGuiSearchNotice([string]$Message) {
    if ($script:hasSearchResult) { $Message += ' 前回の結果と適用条件を表示しています。' }
    $ui.SearchNotice.Text = $Message
}

function Format-MdhGuiSearchConditions($Conditions) {
    $parts = @(
        "対象 $($Conditions.scope)"
        if ($Conditions.query) { "キーワード「$($Conditions.query)」" }
        if ($Conditions.from) { "$($Conditions.from) 以降" }
        if ($Conditions.to) { "$($Conditions.to) 以前" }
        if ($Conditions.type) { "Type $($Conditions.type)" }
        if ($Conditions.concept) { "Concept $($Conditions.concept)" }
        if ($Conditions.includeStale) { 'STALEを含む' }
        if ($Conditions.related) { '関連候補あり' }
        if ($Conditions.kind.Count) { '絞り込み ' + ($Conditions.kind -join ' / ') }
    )
    '適用条件　' + ($parts -join ' / ')
}

function Set-MdhGuiSearchResult($Result) {
    if ($Result.status -eq 'failure') {
        Show-MdhGuiSearchNotice '検索に失敗しました。'
        $detail = @(
            $Result.detail
            $Result.data.response.diagnostics.message
            $Result.data.response.sources.daily.response.diagnostics.message
            $Result.data.response.sources.quicknotes.diagnostics.message
        ) | Where-Object { $_ } | Select-Object -Unique
        Show-MdhGuiResult failure '検索に失敗しました。' ($detail -join [Environment]::NewLine)
        return
    }
    $response = $Result.data.response
    if ($response -isnot [Collections.IDictionary] -or $response.exit_code -isnot [long] -or
        $response.diagnostics -isnot [array]) { throw '検索結果の形式が正しくありません。' }
    $conditions = Format-MdhGuiSearchConditions $Result.data.conditions
    # Build the view off-screen so a failed conversion leaves the old view intact.
    $view = [Windows.Controls.StackPanel]::new()
    $returned = 0
    $related = @()
    $status = [Collections.Generic.List[string]]::new()
    foreach ($diagnostic in $response.diagnostics) {
        if ($diagnostic.message) { $status.Add("$($diagnostic.code) · $($diagnostic.message)") }
    }
    foreach ($excluded in $response.excluded_sources) { $status.Add("$($excluded.source) · 対象外 ($($excluded.reason))") }
    foreach ($source in 'daily','quicknotes') {
        if ($response.sources) {
            $part = $response.sources[$source]
            if (-not $part) { continue }
            $data = if ($source -eq 'daily') { $part.response.result } else { $part.result }
            $diagnostics = if ($source -eq 'daily') { $part.response.diagnostics } else { $part.diagnostics }
        } elseif ($source -eq 'daily') { $data = $response.result; $diagnostics = $response.diagnostics }
        else { continue }
        foreach ($diagnostic in $diagnostics) {
            if ($response.sources -and $diagnostic.message) { $status.Add("$source · $($diagnostic.code) · $($diagnostic.message)") }
        }
        if (-not $data) { continue }
        if ($data.incomplete) { $status.Add("$source · 不完全") }
        if ($data.stale_in_scope) { $status.Add("$source · STALE $($data.stale_in_scope)件") }
        foreach ($hit in $data.hits) {
            Add-MdhGuiSearchCard $view $hit $source $Result.data.roots[$source] $Result.data.rootIds[$source]
            $returned++
        }
        if ($data.related) { $related = @($data.related.hits) }
    }
    if ($related.Count) {
        $box = [Windows.Controls.Expander]::new()
        $box.Header = "関連候補 ($($related.Count))"
        $items = [Windows.Controls.StackPanel]::new()
        $box.Content = $items
        foreach ($hit in $related) { Add-MdhGuiSearchCard $items $hit daily $Result.data.roots.daily $Result.data.rootIds.daily -Related }
        [void]$view.Children.Add($box)
    }
    $count = if ($response.search_window) {
        "直接一致 $($response.search_window.total_groups)件 / 表示 $returned 件 / 省略 $($response.search_window.omitted_groups)件 / $($response.search_window.total_matching_lines)一致行"
    } else { "直接一致 $returned 件" }
    if ($response.search_window.resources) {
        $c = $response.search_window.resources
        $count += " / $($c.topics) Topic / 画像 $($c.image)（表示 $($c.returned_image)・省略 $($c.image-$c.returned_image)） / URL $($c.url)（表示 $($c.returned_url)・省略 $($c.url-$c.returned_url)）"
    }
    $summary = (@($conditions,$count) + $status.ToArray()) -join [Environment]::NewLine
    Show-MdhGuiResult $Result.status $Result.summary ($status -join [Environment]::NewLine)
    $ui.SearchResults.Content = $view
    $ui.SearchSummary.Text = $summary
    $ui.SearchNotice.Text = if ($Result.status -eq 'partial') { '一部の検索元から結果を取得できませんでした。' } else { '' }
    $script:hasSearchResult = $true
}

function Update-MdhGuiHomeLayout {
    $compact = $ui.Compact.IsChecked
    $stack = $compact -or $window.ActualWidth -lt 640
    [Windows.Controls.Grid]::SetColumn($ui.HomeLinkPanel, [int](-not $stack))
    [Windows.Controls.Grid]::SetRow($ui.HomeLinkPanel, [int]($stack -and -not $compact))
    [Windows.Controls.Grid]::SetRow($ui.HomeFilePanel, [int]$compact)
    foreach ($panel in $ui.HomeLinkPanel,$ui.HomeFilePanel) {
        [Windows.Controls.Grid]::SetColumnSpan($panel, 1 + [int]$stack)
    }
}

function Get-MdhGuiWorkArea($Saved) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $screen = [Windows.Forms.Screen]::FromHandle([Windows.Interop.WindowInteropHelper]::new($window).Handle)
        $scale = [Windows.Media.VisualTreeHelper]::GetDpi($window)
        if ($Saved -and $screen.DeviceName -ne $Saved.monitor) {
            $original = [Windows.Forms.Screen]::AllScreens | Where-Object DeviceName -eq $Saved.monitor
            if ($original) { $screen = $original; $scale = $Saved.scale }
        }
        $area = $screen.WorkingArea
        return @{ monitor=$screen.DeviceName; scale=$scale; bounds=[Windows.Rect]::new(
            $area.Left/$scale.DpiScaleX, $area.Top/$scale.DpiScaleY,
            $area.Width/$scale.DpiScaleX, $area.Height/$scale.DpiScaleY) }
    }
    catch { return @{ bounds=[Windows.SystemParameters]::WorkArea } }
}

function Set-MdhGuiMode {
    $compactMode = $ui.Compact.IsChecked
    if ($compactMode) {
        $display = Get-MdhGuiWorkArea
        $area = $display.bounds
        $bounds = $window.RestoreBounds
        $script:fullPlacement = @{ rect=$bounds; state=$window.WindowState; monitor=$display.monitor; scale=$display.scale }
        $window.WindowState = 'Normal'
        $width = 420
        $window.MaxHeight = $area.Height
        $left = if ($bounds.Left + $bounds.Width/2 -le $area.Left + $area.Width/2) { $area.Left } else { $area.Right - $width }
        $top = $bounds.Top
    } else {
        $saved = $script:fullPlacement
        $area = (Get-MdhGuiWorkArea $saved).bounds
        $width = $saved.rect.Width
        $window.SizeToContent = 'Manual'
        $window.MaxHeight = [double]::PositiveInfinity
        $window.Height = [math]::Min($saved.rect.Height,$area.Height)
        $left = $saved.rect.Left
        $top = $saved.rect.Top
        $window.WindowState = 'Normal'
    }
    $window.Width = [math]::Min([double]$width,$area.Width)
    $window.Left = [math]::Max($area.Left,[math]::Min([double]$left,$area.Right-$window.Width))
    if ($compactMode) {
        $window.SizeToContent = 'Height'
        $window.UpdateLayout()
    }
    $height = if ($compactMode) { $window.ActualHeight } else { $window.Height }
    $window.Top = [math]::Max($area.Top,[math]::Min([double]$top,$area.Bottom-$height))
    if (-not $compactMode) { $window.WindowState = $saved.state }
    Update-MdhGuiHomeLayout
    if (-not $script:linksStale -and $ui.LinkButtons.Children.Count -and $ui.LinkButtons.Tag) {
        Set-MdhGuiListResult $ui.LinkButtons.Tag
    }
    $ui.Sidebar.Visibility = if ($compactMode) { 'Collapsed' } else { 'Visible' }
    $ui.HomeHeading.Visibility = if ($compactMode) { 'Collapsed' } else { 'Visible' }
    $ui.CompactSearch.Visibility = if ($compactMode) { 'Visible' } else { 'Collapsed' }
    $ui.CompactKnowledge.Visibility = if ($compactMode) { 'Visible' } else { 'Collapsed' }
    $ui.CompactFiles.Visibility = if ($compactMode) { 'Visible' } else { 'Collapsed' }
    $ui.Compact.Content = if ($compactMode) { 'Full' } else { 'Compact' }
}

function Update-MdhGuiOperation {
    if ($null -eq $script:job) {
        try { $timer.Stop() } catch { Write-Verbose $_.Exception.Message -Verbose:$VerboseMode }
        return
    }
    $completed = $false
    try {
        $completed = Test-MdhGuiWorkerComplete $script:job
        if (-not $completed) { return }
        $render = [Diagnostics.Stopwatch]::StartNew()
        $timer.Stop()
        $result = Receive-MdhGuiWorker $script:job -VerboseMode:$VerboseMode -ProfileMode:$ProfileMode
        if ($result.operation -eq 'lists') {
            if ($result.status -eq 'success') {
                Set-MdhGuiListResult $result.data.files
                Set-MdhGuiListResult $result.data.links
            }
            else { Show-MdhGuiListFailure lists $result.detail }
        }
        elseif ($result.operation -in 'knowledge','saveKnowledge') {
            if ($result.status -eq 'success') {
                if ($result.operation -eq 'saveKnowledge') {
                    $script:displayCache.Clear()
                    Set-MdhGuiSearchOptions $null '設定を保存しました。候補を開くと更新します。'
                    Show-MdhGuiResult success $result.summary ''
                }
                $script:knowledge = $result.data
                if ($script:displayCache.configHash -ne $result.data.configHash) { $script:displayCache.Clear() }
                $script:displayCache.configHash = $result.data.configHash
                $script:displayCache.knowledge = $result.data
                Show-MdhGuiKnowledge
            } else { Show-MdhGuiResult failure $result.summary $result.detail }
        }
        elseif ($result.operation -eq 'searchOptions') { Set-MdhGuiSearchOptions $result.data $result.summary }
        elseif ($result.operation -eq 'search') { Set-MdhGuiSearchResult $result }
        elseif ($result.operation -in 'files','links') { Set-MdhGuiListResult $result }
        else {
            Show-MdhGuiResult $result.status $result.summary $result.detail
            if ($result.operation -eq 'mdcopy' -and $result.status -eq 'success') {
                $ui.MarkdownCopy.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#BADDC9')
                $copySuccessTimer.Start()
            }
            if (Test-MdhGuiDailyCreated $result) {
                $script:pendingFiles = $true
            }
        }
        if ($result.operation -in 'lists','files','links','searchOptions') {
            Save-MdhGuiDisplayResult $result
        }
    }
    catch {
        $message = if (-not $completed) {
            if ($script:job.Operation -in 'daily','start','todo','updateLinks') {
                '日報が更新済みの場合があります。処理の終了を確認するまで操作を保留します。'
            } else { '処理の終了を確認するまで操作を保留します。' }
        } elseif ($script:job.Operation -in 'daily','start','todo','updateLinks') {
            '日報が更新済みの場合があります。再実行の前に確認してください。'
        } else { '処理結果を確認できませんでした。' }
        if ($script:job.Operation -in 'files','links','lists') {
            Show-MdhGuiListFailure $script:job.Operation $_.Exception.Message
        }
        elseif ($completed -and $script:job.Operation -in 'daily','start') {
            $script:filesStale = $true
            $script:pendingFiles = $true
            $notice = '書込結果の回収に失敗しました。日報一覧はSTALEです。安全な再取得後に再確認してください。'
            try {
                $ui.HomeFilesMessage.Text = $notice
                $ui.FilesMessage.Text = $notice
                if ($ui.ContainsKey('DailyListEmpty')) {
                    $ui.DailyListEmpty.Visibility = 'Collapsed'
                    $ui.DailyListHeading.Text = "$script:observedMonth の日報（再取得が必要）"
                }
                if ($ui.ContainsKey('MonthCalendar')) { Mark-MdhGuiCalendarDays $ui.MonthCalendar @() }
                $ui.OpenSelected.IsEnabled = $false
                $ui.SelectedDate.IsEnabled = $false
                $ui.MonthCalendar.IsEnabled = $false
                $ui.DailyList.IsEnabled = $false
                $ui.HomeNotes.IsEnabled = $ui.FileNotes.IsEnabled = $false
            }
            catch {
                Write-Verbose $_.Exception.Message -Verbose:$VerboseMode
            }
        }
        if ($script:job.Operation -eq 'saveKnowledge') {
            $script:displayCache.Clear()
            $script:knowledge = $null
            Show-MdhGuiKnowledge
            $message = '保存結果が不明です。再読み込みして設定を確認してください。'
        }
        if ($script:job.Operation -eq 'search') { Show-MdhGuiSearchNotice '検索結果を確認できませんでした。' }
        if ($script:job.Operation -eq 'searchOptions') { Set-MdhGuiSearchOptions $null '候補を取得できません。手入力できます。' }
        if ($script:job.Operation -eq 'mdcopy') {
            $message = if ($completed) { 'コピー結果を確認できませんでした。クリップボードの内容を確認してください。' }
                else { '処理の終了を確認するまで操作を保留します。クリップボードの内容を確認してください。' }
            Show-MdhGuiResult unknown $message ''
        } else {
            Show-MdhGuiResult unknown $message $_.Exception.Message
        }
    }
    finally {
        if ($completed) {
            try { $script:job.Process.Dispose() }
            finally {
                $script:job = $null
                Set-MdhGuiBusy $false
            }
        }
    }
    if ($completed -and ($script:pendingFiles -or $script:pendingLinks)) { Request-MdhGuiLists }
    if ($completed -and $ProfileMode) {
        Write-Host ('[MDH GUI] 結果表示の反映処理 {0:F0} ms' -f $render.Elapsed.TotalMilliseconds)
    }
}

# WPF treats every nonzero wheel delta as one wheel step. Accumulate only
# sub-step input; WPF retains ownership of distances, units and OS settings.
function Initialize-MdhGuiWheelInput {
    if ($script:mdhGuiWheelRegistered) { return }
    $remainders = [Runtime.CompilerServices.ConditionalWeakTable[Windows.Controls.ScrollViewer, object]]::new()
    $handler = [Windows.Input.MouseWheelEventHandler]({
        param($sender, $eventArgs)
        if ($eventArgs.Handled -or $eventArgs.Delta -eq 0) { return }
        # Bubble handlers in child controls have already had their normal chance
        # to handle the event. WPF stops it at the first viewer that handles it.
        $state = $null
        [void]$remainders.TryGetValue($sender, [ref]$state)
        if ($null -ne $state -and $state.Dispatching) { return }
        $step = [Windows.Input.Mouse]::MouseWheelDeltaForOneLine
        if ([math]::Abs($eventArgs.Delta) -ge $step) {
            [void]$remainders.Remove($sender)
            return # Ordinary wheel input follows the original WPF route.
        }
        if ($null -eq $state) {
            $state = [pscustomobject]@{ Delta = 0; Dispatching = $false }
            $remainders.Add($sender, $state)
        }
        if ($state.Delta * $eventArgs.Delta -lt 0) { $state.Delta = 0 }
        $state.Delta += $eventArgs.Delta
        $eventArgs.Handled = $true
        if ([math]::Abs($state.Delta) -ge $step) {
            $delta = [math]::Sign($state.Delta) * $step
            $state.Delta -= $delta
            $wheel = [Windows.Input.MouseWheelEventArgs]::new($eventArgs.MouseDevice, $eventArgs.Timestamp, $delta)
            $wheel.RoutedEvent = [Windows.UIElement]::MouseWheelEvent
            # Children have already received the original input. Resume at this
            # viewer once, keeping the remainder during this normalized dispatch.
            $state.Dispatching = $true
            try { $sender.RaiseEvent($wheel) }
            finally { $state.Dispatching = $false }
        }
    }.GetNewClosure())
    [Windows.EventManager]::RegisterClassHandler([Windows.Controls.ScrollViewer],
        [Windows.UIElement]::MouseWheelEvent, $handler)
    $script:mdhGuiWheelRegistered = $true
}

try {
    if (-not $IsWindows -or $PSVersionTable.PSVersion -lt [version]'7.1' -or
        [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
        throw 'Windows の PowerShell 7.1 以上と STA が必要です。'
    }
    Add-Type -AssemblyName PresentationFramework
    $wpfLoaded = $true
    Initialize-MdhGuiWheelInput
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $mutex = [Threading.Mutex]::new($false, "Local\MarkdownDailyHelper.Gui.$sid")
    try { $owned = $mutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { throw 'MDH GUIは既に起動しています。' }

    . (Join-Path $PSScriptRoot 'GuiRunner.ps1')
    $window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'MainWindow.xaml')))
    $window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create([uri](Join-Path $PSScriptRoot 'mdh.ico'))
    $styles = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Styles.xaml')))
    $window.Resources.MergedDictionaries.Add($styles)
    $ui = @{}
    $operationButtons = @('MarkdownCopy','Start','UpdateDaily','UpdateTodo','UpdateSelected','UpdatePrevious','OpenToday',
        'OpenPrevious','OpenTodo','OpenFilesTodo','ReloadLinks','EditLinks','UpdateLinks','OpenSelected','ReloadFiles','RunSearch','GoKnowledge','CompactKnowledge')
    foreach ($name in $operationButtons + @('Compact','OnTop','Unpinned','Sidebar','CollapseNav','GoHome','GoFiles','GoSearch','CompactSearch','SearchPage','SearchScope','SearchAdvanced','SearchOptionsNotice','SearchQuery','SearchFrom','SearchTo','SearchType','SearchConcept','SearchStale','SearchRelated','SearchImage','SearchUrl','SearchKindNotice','ClearSearch','SearchSummary','SearchNotice','SearchResults','Home','HomeHeading','Files',
        'AddCategory','AddConcept','Knowledge','KnowledgeTree','KnowledgeBody','ConceptFilter','ReloadKnowledge','RunAll','OpenIndex','PeriodKind','PeriodDate','RunPeriod','OpenPeriod',
        'HomePanels','HomeLinkPanel','HomeFilePanel','DailyLayout','CalendarPanel','CompactFiles','HomeNotes','FileNotes','HomeFilesMessage','FilesMessage','LinkButtons','LinksMessage','SkipDb','NoOpen',
        'UpdateDate','SelectedDate','MonthCalendar','DailyList','DailyListHeading','DailyListEmpty','Progress','Activity','Status','Summary','Details','DetailText',
        'CopyDetails','CopyFeedback','VersionLabel')) {
        $ui[$name] = $window.FindName($name)
    }
    $version = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../../VERSION')).Trim()
    $ui.VersionLabel.Text = "MDH $version"

    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(50)
    $tick = [EventHandler]{ Update-MdhGuiOperation }
    $timer.Add_Tick($tick)
    $ui.UpdateDate.SelectedDate = $ui.SelectedDate.SelectedDate = $ui.MonthCalendar.SelectedDate = [datetime]::Today
    $ui.Start.Add_Click({
        Invoke-MdhGuiOperation start @{ noOpen = [bool]$ui.NoOpen.IsChecked; skipDb = [bool]$ui.SkipDb.IsChecked }
    })
    $ui.UpdateDaily.Add_Click({ Invoke-MdhGuiOperation daily })
    $ui.UpdateTodo.Add_Click({ Invoke-MdhGuiOperation todo })
    $ui.UpdateSelected.Add_Click({
        if ($ui.UpdateDate.SelectedDate) { Invoke-MdhGuiOperation daily @{ date = Get-MdhGuiDateText $ui.UpdateDate.SelectedDate } }
    })
    $ui.UpdatePrevious.Add_Click({
        if ($ui.UpdateDate.SelectedDate) {
            Invoke-MdhGuiOperation daily @{ date = Get-MdhGuiDateText $ui.UpdateDate.SelectedDate; previous = $true }
        }
    })
    $ui.OpenToday.Add_Click({ Invoke-MdhGuiOperation openDaily })
    $ui.OpenPrevious.Add_Click({ Invoke-MdhGuiOperation openPrevious })
    $ui.OpenTodo.Add_Click({ Invoke-MdhGuiOperation openTodo })
    $ui.OpenFilesTodo.Add_Click({ Invoke-MdhGuiOperation openTodo })
    $ui.OpenSelected.Add_Click({
        if ($ui.SelectedDate.SelectedDate) {
            Invoke-MdhGuiOperation openDaily @{ date = Get-MdhGuiDateText $ui.SelectedDate.SelectedDate }
        }
    })
    $ui.ReloadFiles.Add_Click({ $script:displayCache.Clear(); Queue-MdhGuiLists $true $false })
    $ui.ReloadLinks.Add_Click({ $script:displayCache.Remove('links'); Queue-MdhGuiLists $false $true })
    $ui.EditLinks.Add_Click({ Invoke-MdhGuiOperation editLinks })
    $ui.UpdateLinks.Add_Click({ Invoke-MdhGuiOperation updateLinks })
    $ui.GoKnowledge.Add_Click({ Set-MdhGuiPage Knowledge })
    $ui.CompactKnowledge.Add_Click({ Set-MdhGuiPage Knowledge })
    $ui.ReloadKnowledge.Add_Click({ Update-MdhGuiKnowledge -Reload })
    $ui.ConceptFilter.Add_TextChanged({ Show-MdhGuiKnowledge })
    $ui.AddCategory.Add_Click({ Edit-MdhGuiKnowledge @{kind='category'} })
    $ui.AddConcept.Add_Click({ Edit-MdhGuiKnowledge @{kind='concept'} })
    $ui.RunAll.Add_Click({ Invoke-MdhGuiAggregate @{kind='all'} })
    $ui.OpenIndex.Add_Click({ Invoke-MdhGuiAggregate @{kind='all'} -OpenFile })
    $ui.PeriodDate.SelectedDate = [datetime]::Today
    $ui.RunPeriod.Add_Click({ Invoke-MdhGuiPeriod })
    $ui.OpenPeriod.Add_Click({ Invoke-MdhGuiPeriod -OpenFile })
    $ui.GoHome.Add_Click({ Set-MdhGuiPage Home })
    $ui.GoFiles.Add_Click({ Set-MdhGuiPage Files })
    $ui.CompactFiles.Add_Click({ Set-MdhGuiPage Files })
    $ui.GoSearch.Add_Click({ Set-MdhGuiPage SearchPage })
    $ui.CompactSearch.Add_Click({ Set-MdhGuiPage SearchPage })
    $ui.RunSearch.Add_Click({ Invoke-MdhGuiSearch })
    $ui.SearchPage.Add_KeyDown({
        param($sender,$eventArgs)
        if ($eventArgs.Key -eq 'Enter' -and $eventArgs.OriginalSource -is [Windows.Controls.TextBox] -and
            -not ($ui.SearchType.IsDropDownOpen -or $ui.SearchConcept.IsDropDownOpen)) {
            $eventArgs.Handled = $true
            Invoke-MdhGuiSearch
        }
    })
    foreach ($fieldGroup in 'SearchDateFields','SearchClassFields') {
        $window.FindName($fieldGroup).Add_SizeChanged({
            param($sender, $eventArgs)
            if (-not $eventArgs.WidthChanged) { return }
            $wide = $eventArgs.NewSize.Width -ge 332
            $sender.Columns = if ($wide) { 2 } else { 1 }
            $gap = if ($wide) { 6 } else { 0 }
            $sender.Children[0].Margin = [Windows.Thickness]::new(0,0,$gap,8)
            $sender.Children[1].Margin = [Windows.Thickness]::new($gap,0,0,8)
        })
    }
    $ui.SearchPage.Add_PreviewKeyDown({
        param($sender,$eventArgs)
        if ($eventArgs.Key -eq 'F5' -and -not $script:busy) {
            $eventArgs.Handled = $true
            $script:displayCache.Remove('options')
            Update-MdhGuiSearchOptions
        }
    })
    # Expanding the initially open panel does not request a Worker. Pickers load on demand.
    foreach ($check in $ui.SearchImage,$ui.SearchUrl) {
        $check.Add_Checked({ Update-MdhGuiSearchKind })
        $check.Add_Unchecked({ Update-MdhGuiSearchKind })
    }
    foreach ($picker in $ui.SearchType,$ui.SearchConcept) {
        $picker.Add_DropDownOpened({ Update-MdhGuiSearchOptions })
    }
    $ui.ClearSearch.Add_Click({
        $ui.SearchScope.SelectedIndex = 1
        $ui.SearchQuery.Clear()
        $ui.SearchType.SelectedIndex = $ui.SearchConcept.SelectedIndex = -1
        $ui.SearchType.Text = $ui.SearchConcept.Text = ''
        $ui.SearchFrom.SelectedDate = $ui.SearchTo.SelectedDate = $null
        $ui.SearchStale.IsChecked = $ui.SearchRelated.IsChecked = $false
        $ui.SearchImage.IsChecked = $ui.SearchUrl.IsChecked = $false
    })
    $ui.CollapseNav.Add_Click({
        $collapsed = $ui.GoHome.Content -ne '⌂'
        $ui.Sidebar.Width = if ($collapsed) { 49 } else { 114 }
        $ui.GoHome.Content = if ($collapsed) { '⌂' } else { '⌂ Home' }
        $ui.GoSearch.Content = if ($collapsed) { '⌕' } else { '⌕ Search' }
        $ui.GoKnowledge.Content = if ($collapsed) { '◇' } else { '◇ Knowledge' }
        $ui.GoFiles.Content = if ($collapsed) { '▱' } else { '▱ MDH Files' }
    })
    $ui.Compact.Add_Click({
        Set-MdhGuiMode
        if ($ui.Compact.IsChecked) { Set-MdhGuiPage Home }
    })
    $ui.OnTop.Add_Click({
        $window.Topmost = [bool]$ui.OnTop.IsChecked
        $ui.Unpinned.Visibility = if ($window.Topmost) { 'Collapsed' } else { 'Visible' }
        $ui.OnTop.ToolTip = if ($window.Topmost) { '最前面表示 ON' } else { '最前面表示 OFF' }
    })
    $window.Add_SizeChanged({
        param($sender,$eventArgs)
        if ($ui.Compact.IsChecked -and $eventArgs.HeightChanged -and $window.SizeToContent -eq 'Height') {
            $area = (Get-MdhGuiWorkArea).bounds
            $window.Top = [math]::Max($area.Top,[math]::Min($window.Top,$area.Bottom-$eventArgs.NewSize.Height))
        }
        Update-MdhGuiHomeLayout
    })
    $ui.DailyLayout.Add_SizeChanged({
        param($sender, $eventArgs)
        if (-not $eventArgs.WidthChanged) { return }
        $contentWidth = $eventArgs.NewSize.Width
        if ($contentWidth -le 0) { return }
        $ui.MonthCalendar.Width = [math]::Min(336, $contentWidth)
        if ($contentWidth -lt 490) {
            [Windows.Controls.DockPanel]::SetDock($ui.CalendarPanel, 'Top')
            $ui.CalendarPanel.Margin = [Windows.Thickness]::new(0,0,0,12)
        }
        else {
            [Windows.Controls.DockPanel]::SetDock($ui.CalendarPanel, 'Left')
            $ui.CalendarPanel.Margin = [Windows.Thickness]::new(0,0,12,0)
        }
    })
    $ui.SelectedDate.Add_SelectedDateChanged({
        if ($script:selecting -or -not $ui.SelectedDate.SelectedDate) { return }
        $script:selecting = $true
        try {
            $ui.MonthCalendar.SelectedDate = $ui.SelectedDate.SelectedDate
            $ui.MonthCalendar.DisplayDate = $ui.SelectedDate.SelectedDate
            if ($ui.SelectedDate.SelectedDate) {
                $ui.DailyList.SelectedItem = Get-MdhGuiDateText $ui.SelectedDate.SelectedDate
            }
        }
        finally { $script:selecting = $false }
    })
    $ui.MonthCalendar.Add_SelectedDatesChanged({
        if (-not $script:selecting -and $ui.MonthCalendar.SelectedDate) {
            $ui.SelectedDate.SelectedDate = $ui.MonthCalendar.SelectedDate
        }
    })
    $script:observedMonth = (Get-MdhGuiDateText $ui.MonthCalendar.DisplayDate).Substring(0,7)
    $ui.MonthCalendar.Add_DisplayDateChanged({
        $month = (Get-MdhGuiDateText $ui.MonthCalendar.DisplayDate).Substring(0,7)
        if ($month -eq $script:observedMonth) { return }
        $script:observedMonth = $month
        $ui.DailyListHeading.Text = "$month の日報"
        $ui.DailyListEmpty.Visibility = 'Collapsed'
        if ($script:displayedMonth -ne $month) {
            $script:displayedMonth = $null
            Mark-MdhGuiCalendarDays $ui.MonthCalendar @()
            $wasSelecting = $script:selecting
            $script:selecting = $true
            try {
                $ui.DailyList.ItemsSource = $null
                $ui.DailyList.Visibility = 'Collapsed'
            }
            finally { $script:selecting = $wasSelecting }
        }
        Queue-MdhGuiLists $true $false
    })
    $ui.DailyList.Add_PreviewMouseLeftButtonDown({
        param($sender, $eventArgs)
        if ($eventArgs.ClickCount -ne 2 -or $eventArgs.OriginalSource -isnot [Windows.DependencyObject]) { return }
        $row = [Windows.Controls.ItemsControl]::ContainerFromElement($sender, $eventArgs.OriginalSource)
        if ($row -is [Windows.Controls.ListBoxItem]) {
            $eventArgs.Handled = $true
            Open-MdhGuiListedDaily $row.Content
        }
    })
    $ui.DailyList.Add_PreviewKeyDown({
        param($sender, $eventArgs)
        if ($eventArgs.Key -ne 'Enter') { return }
        $eventArgs.Handled = $true
        if (-not $eventArgs.IsRepeat) { Open-MdhGuiListedDaily $sender.SelectedItem }
    })
    $ui.DailyList.Add_SelectionChanged({
        if (-not $script:selecting -and $ui.DailyList.SelectedItem) {
            $ui.SelectedDate.SelectedDate = [datetime]::ParseExact($ui.DailyList.SelectedItem, 'yyyy-MM-dd',
                [Globalization.CultureInfo]::InvariantCulture)
        }
    })
    # Hold input and list requests until the first render. Consume the request
    # before dispatch so a repeated render or launch failure cannot retry writes.
    $script:listsInitialized = $false
    if ($RunStartup) {
        $window.IsEnabled = $false
        $script:busy = $true
    }
    $window.Add_ContentRendered({
        if ($script:listsInitialized) { return }
        $script:listsInitialized = $true
        if ($RunStartup) {
            $script:busy = $false
            Invoke-MdhGuiOperation start @{
                noOpen = [bool]$NoOpen; skipDb = [bool]$SkipDb
                profile = [bool]$StartupProfile; profileDetail = [bool]$ProfileDetail
            }
            $window.IsEnabled = $true
        }
        Set-MdhGuiPage Home
    })
    $copySuccessTimer = [Windows.Threading.DispatcherTimer]::new()
    $copySuccessTimer.Interval = [TimeSpan]::FromSeconds(1.5)
    $copySuccessTick = [EventHandler]{
        $copySuccessTimer.Stop()
        $ui.MarkdownCopy.ClearValue([Windows.Controls.Control]::ForegroundProperty)
    }
    $copySuccessTimer.Add_Tick($copySuccessTick)
    $ui.MarkdownCopy.Add_Click({
        if ($script:busy) { return }
        $copySuccessTimer.Stop()
        $ui.MarkdownCopy.ClearValue([Windows.Controls.Control]::ForegroundProperty)
        Invoke-MdhGuiOperation mdcopy
    })
    $ui.CopyDetails.Add_Click({
        if ($script:busy -or -not $ui.Details.IsEnabled) { return }
        try {
            [Windows.Clipboard]::SetText($ui.DetailText.Text)
            $ui.CopyFeedback.Text = 'コピーしました。'
        }
        catch { $ui.CopyFeedback.Text = 'コピーできませんでした。' }
    })
    $window.Add_Closing({
        param($sender, $eventArgs)
        if ($script:busy) {
            $eventArgs.Cancel = $true
            $ui.Activity.Text = '処理が完了してから閉じてください。'
        }
    })
    if ($ProfileMode) {
        $window.Add_ContentRendered({
            if ($startup.IsRunning) {
                $startup.Stop()
                Write-Host ('[MDH GUI] 起動から初回描画 {0:F0} ms' -f $startup.Elapsed.TotalMilliseconds)
            }
        })
    }
    [void]$window.ShowDialog()
}
catch {
    $message = "MDH GUIを起動できません。`n$($_.Exception.Message)"
    if ($VerboseMode -or $ProfileMode) { Write-Warning $message }
    elseif ($wpfLoaded) { [void][Windows.MessageBox]::Show($message, 'Markdown Daily Helper') }
    else {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [void][Windows.Forms.MessageBox]::Show($message, 'Markdown Daily Helper')
        }
        catch { [Console]::Error.WriteLine($message) }
    }
    exit 1
}
finally {
    if ($copySuccessTimer) {
        $copySuccessTimer.Stop()
        $copySuccessTimer.Remove_Tick($copySuccessTick)
    }
    if ($timer) {
        try { $timer.Stop() } catch { Write-Verbose $_.Exception.Message -Verbose:$VerboseMode }
        if ($tick) { $timer.Remove_Tick($tick) }
    }
    if ($script:job) { $script:job.Process.Dispose() }
    if ($owned) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
