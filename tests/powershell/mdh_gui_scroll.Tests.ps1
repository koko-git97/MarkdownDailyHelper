$repository = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
Add-Type -AssemblyName PresentationFramework
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repository '40_scripts/gui/GuiMain.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw $errors[0] }
$initializer = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Initialize-MdhGuiWheelInput' }, $true)
Invoke-Expression $initializer.Extent.Text
Initialize-MdhGuiWheelInput
Initialize-MdhGuiWheelInput # Registration must be idempotent.

function New-WheelViewer {
    $viewer = [Windows.Controls.ScrollViewer]::new()
    $viewer.VerticalScrollBarVisibility = 'Auto'
    $content = [Windows.Controls.Border]::new(); $content.Height = 5000; $content.Width = 200
    $viewer.Content = $content
    $viewer.Measure([Windows.Size]::new(300,300)); $viewer.Arrange([Windows.Rect]::new(0,0,300,300)); $viewer.UpdateLayout()
    return $viewer
}
function Send-Wheel($Target, [int]$Delta, $Layout) {
    $e = [Windows.Input.MouseWheelEventArgs]::new([Windows.Input.Mouse]::PrimaryDevice, 0, $Delta)
    $e.RoutedEvent = [Windows.UIElement]::PreviewMouseWheelEvent
    $Target.RaiseEvent($e)
    if (-not $e.Handled) { $e.RoutedEvent = [Windows.UIElement]::MouseWheelEvent; $Target.RaiseEvent($e) }
    $Layout.UpdateLayout()
}
function Find-WheelViewer($Node) {
    if ($Node -is [Windows.Controls.ScrollViewer]) { return $Node }
    for ($i=0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Node); $i++) {
        $found = Find-WheelViewer ([Windows.Media.VisualTreeHelper]::GetChild($Node,$i))
        if ($null -ne $found) { return $found }
    }
}
Describe 'MDH GUI fine wheel input' {
    It 'keeps ordinary wheel movement and suppresses sub-step amplification' {
        $v = New-WheelViewer
        Send-Wheel $v.Content -120 $v; $standard = $v.VerticalOffset
        $standard | Should BeGreaterThan 0
        $v.ScrollToVerticalOffset(0); $v.UpdateLayout()
        1..9 | ForEach-Object { Send-Wheel $v.Content -12 $v }
        $v.VerticalOffset | Should Be 0
        Send-Wheel $v.Content -12 $v
        $v.VerticalOffset | Should Be $standard
        1..120 | ForEach-Object { Send-Wheel $v.Content -1 $v }
        $v.VerticalOffset | Should Be ($standard*2)
    }
    It 'retains remainders and resets on direction changes and ordinary input' {
        $v = New-WheelViewer
        Send-Wheel $v -120 $v; $step = $v.VerticalOffset
        Send-Wheel $v -80 $v; Send-Wheel $v -80 $v
        $v.VerticalOffset | Should Be ($step*2)
        Send-Wheel $v -80 $v
        $v.VerticalOffset | Should Be ($step*3)
        Send-Wheel $v -60 $v; Send-Wheel $v 60 $v
        $v.VerticalOffset | Should Be ($step*3)
        Send-Wheel $v 60 $v
        $v.VerticalOffset | Should Be ($step*2)
        Send-Wheel $v -60 $v; Send-Wheel $v -120 $v; Send-Wheel $v -60 $v
        $v.VerticalOffset | Should Be ($step*3)
    }
    It 'does not share residual input between viewers or scroll beyond boundaries' {
        $a = New-WheelViewer; $b = New-WheelViewer
        Send-Wheel $a -60 $a; Send-Wheel $b -60 $b
        $a.VerticalOffset | Should Be 0; $b.VerticalOffset | Should Be 0
        Send-Wheel $a -60 $a
        $a.VerticalOffset | Should BeGreaterThan 0; $b.VerticalOffset | Should Be 0
        Send-Wheel $b 60 $b; Send-Wheel $b 60 $b
        $b.VerticalOffset | Should Be 0
        Send-Wheel $b -60 $b
        $b.VerticalOffset | Should Be 0
    }
    It 'normalizes only the innermost viewer without moving its parent' {
        $inner = New-WheelViewer; $inner.Height = 150
        $panel = [Windows.Controls.StackPanel]::new(); $panel.Children.Add($inner) | Out-Null
        $space = [Windows.Controls.Border]::new(); $space.Height = 5000; $panel.Children.Add($space) | Out-Null
        $outer = New-WheelViewer; $outer.Content = $panel
        $outer.UpdateLayout()
        1..10 | ForEach-Object { Send-Wheel $inner.Content -12 $outer }
        $inner.VerticalOffset | Should BeGreaterThan 0
        $outer.VerticalOffset | Should Be 0
        $inner.ScrollToBottom(); $outer.UpdateLayout()
        1..10 | ForEach-Object { Send-Wheel $inner.Content -12 $outer }
        $outer.VerticalOffset | Should Be 0
    }
    It 'preserves the native item-scroll unit and current Windows settings' {
        $list = [Windows.Controls.ListBox]::new()
        # Supply a template explicitly: this isolated tree has no application/theme host.
        $list.Template = [Windows.Markup.XamlReader]::Parse('<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="ListBox"><ScrollViewer CanContentScroll="True"><ItemsPresenter /></ScrollViewer></ControlTemplate>')
        [void]$list.ApplyTemplate()
        1..100 | ForEach-Object { $list.Items.Add("Synthetic item $_") | Out-Null }
        $list.Measure([Windows.Size]::new(300,200)); $list.Arrange([Windows.Rect]::new(0,0,300,200)); $list.UpdateLayout()
        $v = Find-WheelViewer $list
        $v.CanContentScroll | Should Be $true
        Send-Wheel $v -120 $list; $standard = $v.VerticalOffset
        $standard | Should BeGreaterThan 0
        $v.ScrollToVerticalOffset(0); $list.UpdateLayout()
        1..10 | ForEach-Object { Send-Wheel $v -12 $list }
        $v.VerticalOffset | Should Be $standard
    }
    It 'preserves child bubble handlers instead of moving an ancestor' {
        $v = New-WheelViewer
        $child = [Windows.Controls.TextBlock]::new(); $child.Text = 'Synthetic control'
        $hostPanel = [Windows.Controls.StackPanel]::new(); [void]$hostPanel.Children.Add($child)
        $space = [Windows.Controls.Border]::new(); $space.Height = 5000; [void]$hostPanel.Children.Add($space)
        $v.Content = $hostPanel; $v.UpdateLayout()
        $script:wheelCount = 0
        $child.Add_MouseWheel({ param($s,$e) $script:wheelCount++; $e.Handled = $true })
        1..10 | ForEach-Object { Send-Wheel $child -12 $v }
        $script:wheelCount | Should Be 10
        $v.VerticalOffset | Should Be 0
    }
    It 'respects child preview handlers without re-raising preview input' {
        $v = New-WheelViewer
        $script:previewCount = 0
        $v.Content.Add_PreviewMouseWheel({ param($s,$e) $script:previewCount++; $e.Handled = $true })
        1..10 | ForEach-Object { Send-Wheel $v.Content -12 $v }
        $script:previewCount | Should Be 10
        $v.VerticalOffset | Should Be 0
    }
    It 'keeps scrolling in the actual Full and Compact layouts' {
        foreach ($name in 'Update-MdhGuiHomeLayout','Get-MdhGuiWorkArea','Set-MdhGuiMode') {
            $definition = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
            Invoke-Expression $definition.Extent.Text
        }
        $window = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $repository '40_scripts/gui/MainWindow.xaml')))
        $styles = [Windows.Markup.XamlReader]::Parse([IO.File]::ReadAllText((Join-Path $repository '40_scripts/gui/Styles.xaml')))
        $window.Resources.MergedDictionaries.Add($styles)
        $ui = @{}
        foreach ($name in 'Compact','HomeLinkPanel','HomeFilePanel','LinkButtons','Sidebar','HomeHeading','CompactSearch','CompactKnowledge','CompactFiles') { $ui[$name] = $window.FindName($name) }
        $space = [Windows.Controls.Border]::new(); $space.Height = 5000
        [void]$window.FindName('Home').Children.Add($space)
        $window.ShowInTaskbar = $false; $window.ShowActivated = $false; $window.Opacity = 0
        try {
            $window.Show(); $window.UpdateLayout()
            foreach ($compact in $false,$true,$false) {
                if ($compact -or $null -ne $script:fullPlacement) { $ui.Compact.IsChecked = $compact; Set-MdhGuiMode }
                $window.UpdateLayout()
                $v = $window.FindName('Home')
                while ($v -isnot [Windows.Controls.ScrollViewer]) { $v = [Windows.Media.VisualTreeHelper]::GetParent($v) }
                Send-Wheel $v -120 $window; $standard = $v.VerticalOffset
                $standard | Should BeGreaterThan 0
                $v.ScrollToVerticalOffset(0); $window.UpdateLayout()
                1..10 | ForEach-Object { Send-Wheel $v -12 $window }
                $v.VerticalOffset | Should Be $standard
                $v.ScrollToVerticalOffset(0); $window.UpdateLayout()
            }
        } finally { $window.Close() }
    }
    It 'keeps larger ordinary deltas on the existing single-event WPF path' {
        $a = New-WheelViewer; $b = New-WheelViewer
        Send-Wheel $a -120 $a; Send-Wheel $b -240 $b
        $a.VerticalOffset | Should Be $b.VerticalOffset
    }
}
