$repo = Join-Path $PSScriptRoot '../..'
. (Join-Path $repo '40_scripts/pwsh_scripts/mdh_common.ps1')
. (Join-Path $repo '40_scripts/pwsh_scripts/mdh_open.ps1')

Describe 'mdopen Markdown QuickLinks' {
    BeforeEach {
        function script:Get-MdhConfigContext {
            [pscustomobject]@{ Root = $script:MDHRoot; Config = $script:MDH_CONFIG }
        }
        $script:MDHRoot = $TestDrive
        $notes = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $null = [IO.Directory]::CreateDirectory($notes)
        $script:MDH_CONFIG = [pscustomobject]@{ paths = @{ quicknotes = $notes } }
        $file = Join-Path $notes 'quicklinks.md'
        Mock Start-Process {}
    }

    It 'groups ordered entries and ignores comments, fenced examples and prose notes' {
        $document = ConvertFrom-MdhQuickLinks @'
# QuickLinks

+ __参考資料__
  + `.\参考資料`

## 業務 ##
- **測定結果** [result]

    - 補足 `not a target`
      - `nested note`
    - `.\測定 結果.xlsx` <!-- note -->
    ```text
    - `hidden`
    ```

<!--
- Hidden [hidden]
  - `hidden`
-->
<!-- - Hidden [same-line] -->
  ~~~
- Hidden [fence]
  - `hidden`
~~~

## Web
* Site [site]
  * `https://example.com`
'@
        ($document.Entries.Name -join ',') | Should Be '参考資料,測定結果,Site'
        ($document.Entries.Category -join ',') | Should Be '未分類,業務,Web'
        $document.Entries[1].Targets[0] | Should Be '.\測定 結果.xlsx'
        @($document.Entries | Where-Object Issue).Count | Should Be 0
        $ticks = [string][char]96
        $code = $ticks * 4
        $data = @"
$code
- Hidden [hidden]
  - $($ticks)hidden$ticks
$code
- File [file]
  - $($ticks * 2)prefix$($ticks)suffix.txt$($ticks * 2)
"@
        $extended = ConvertFrom-MdhQuickLinks $data
        $extended.Entries.Count | Should Be 1
        $extended.Entries[0].Targets[0] | Should Be "prefix$($ticks)suffix.txt"
    }

    It 'diagnoses invalid and duplicate registrations and lists healthy aliasless entries' {
        [IO.File]::WriteAllText($file, @'
## A
- First [same]
  - `https://example.com`
- Invalid [bad alias]
  - `https://example.com`
- Missing [missing]
- Multiple [many]
  - `https://example.com`
  - `https://example.org`
## B
- Second [SAME]
- Good [good]
  - `https://example.com`
- Reference
  - `.\ref`
'@)
        $list = mdopen 3>&1 6>&1 | Out-String
        $list | Should Match '2 links / 1 aliases'
        $list | Should Match '-  Reference'
        $list | Should Match '不正な Alias'
        $list | Should Match '重複'
        $list | Should Match '0 件'
        $list | Should Match '2 件'
        { mdopen same } | Should Throw '重複'
        { mdopen goo } | Should Throw '未登録'
        { mdopen 'bad alias' } | Should Throw '不正'
        Assert-MockCalled Start-Process -Scope It -Times 0 -Exactly
        mdopen GOOD
        Assert-MockCalled Start-Process -Scope It -Times 1 -Exactly -ParameterFilter { $FilePath -eq 'https://example.com' }
    }

    It 'opens literal absolute paths and paths relative to the document from another directory' {
        $target = Join-Path $notes '測定 結果 [1].txt'
        $exe = Join-Path $notes 'sample.exe'
        $shortcut = Join-Path $notes 'sample.lnk'
        foreach ($path in $target, $exe, $shortcut) { [IO.File]::WriteAllText($path, '') }
        [IO.File]::WriteAllText($file, (@'
- File [file]
  - `.\測定 結果 [1].txt`
- Folder [folder]
  - `{0}`
- Executable [app]
  - `.\sample.exe`
- Shortcut [shortcut]
  - `.\sample.lnk`
- HTTP [http]
  - `http://example.com`
- Missing [missing]
  - `.\missing.txt`
- Command [command]
  - `python script.py --input data.csv`
- Expression [expression]
  - `Get-Process | Stop-Process`
'@ -f $notes))
        Push-Location $TestDrive
        try {
            foreach ($alias in 'FILE', 'folder', 'app', 'shortcut', 'http') { mdopen $alias }
            foreach ($alias in 'missing', 'command', 'expression') {
                { mdopen $alias } | Should Throw '起動できません'
            }
            { mdopen file folder } | Should Throw 'folder'
        }
        finally { Pop-Location }
        Assert-MockCalled Start-Process -Scope It -Times 5 -Exactly
        $folderLauncher = if ($IsWindows) { Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe' } else { $notes }
        foreach ($expected in $target, $exe, $shortcut, 'http://example.com') {
            Assert-MockCalled Start-Process -Scope It -Times 1 -Exactly -ParameterFilter { $FilePath -eq $expected }
        }
        Assert-MockCalled Start-Process -Scope It -Times 1 -Exactly -ParameterFilter { $FilePath -eq $folderLauncher }
    }

    It 'passes literal folder names as one quoted Explorer argument' -Skip:(-not $IsWindows) {
        $explorer = Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe'
        foreach ($name in 'ordinary', 'with spaces', '日本語', '記号 [1], (A) & 100%') {
            $expected = Join-Path $notes $name
            $null = [IO.Directory]::CreateDirectory($expected)
            Invoke-MdhQuickLinkTarget -Target ('.\' + $name) -Directory $notes
            $quoted = '"{0}"' -f $expected
            Assert-MockCalled Start-Process -Scope It -Times 1 -Exactly -ParameterFilter {
                $FilePath -eq $explorer -and $ArgumentList.Count -eq 1 -and $ArgumentList[0] -ceq $quoted
            }
        }
        $missingError = try {
            Invoke-MdhQuickLinkTarget -Target '.\missing-folder' -Directory $notes
        }
        catch { $_ }
        $missingError.FullyQualifiedErrorId | Should Match 'PathNotFound'
        Assert-MockCalled Start-Process -Scope It -Times 4 -Exactly
    }

    It 'passes UNC paths and quotes a trailing separator without contacting a share' -Skip:(-not $IsWindows) {
        $explorer = Join-Path ([Environment]::GetFolderPath('Windows')) 'explorer.exe'
        $unc = '\\qa.invalid\Share\日本語 [1], &'
        $root = '\\qa.invalid\Share\'
        Mock Get-Item {
            [pscustomobject]@{
                FullName = [string]$LiteralPath[0]
                PSProvider = @{ Name = 'FileSystem' }
                PSIsContainer = $true
            }
        } -ParameterFilter { $LiteralPath[0] -in $unc, $root }
        Invoke-MdhQuickLinkTarget -Target $unc -Directory $notes
        Invoke-MdhQuickLinkTarget -Target $root -Directory $notes
        Assert-MockCalled Get-Item -Scope It -Times 2 -Exactly -ParameterFilter { $LiteralPath[0] -in $unc, $root }
        $quotedUnc = '"\\qa.invalid\Share\日本語 [1], &"'
        $quotedRoot = '"\\qa.invalid\Share\\"'
        foreach ($expectedArgument in $quotedUnc, $quotedRoot) {
            Assert-MockCalled Start-Process -Scope It -Times 1 -Exactly -ParameterFilter {
                $FilePath -eq $explorer -and $ArgumentList.Count -eq 1 -and $ArgumentList[0] -ceq $expectedArgument
            }
        }
    }

    It 'resolves a PowerShell filesystem drive to its native path before launch' {
        $native = Join-Path $notes 'sample.txt'
        [IO.File]::WriteAllText($native, '')
        $null = New-PSDrive -Name QuickLinksDemo -PSProvider FileSystem -Root $notes
        Invoke-MdhQuickLinkTarget -Target 'QuickLinksDemo:\sample.txt' -Directory $notes
        Assert-MockCalled Start-Process -Scope It -Times 1 -Exactly -ParameterFilter { $FilePath -eq $native }
    }

    It 'uses the shared create-only writer without replacing an existing file' {
        [IO.File]::WriteAllText($file, 'original')
        $failed = $false
        try { Write-MdhTextFile -Path $file -Content 'template' -CreateNew -RequireExistingDirectory }
        catch { $failed = $true }
        $failed | Should Be $true
        [IO.File]::ReadAllText($file) | Should Be 'original'
    }

    It 'reports a shell launch failure with the alias' {
        [IO.File]::WriteAllText($file, '- Site [site]' + "`n" + '  - `https://example.com`')
        Mock Start-Process { throw 'launch failed' }
        { mdopen site } | Should Throw 'launch failed'
    }

    It 'generates a template on first alias invocation and leaves it unchanged afterwards' {
        { mdopen absent } | Should Throw '未登録'
        $original = [IO.File]::ReadAllText($file)
        $original | Should Match '<!--'
        (mdopen 6>&1 | Out-String) | Should Match '0 links / 0 aliases'
        [IO.File]::ReadAllText($file) | Should Be $original
        Assert-MockCalled Start-Process -Scope It -Times 0 -Exactly
    }

    It 'initializes on first listing and uses an explicit QuickLinks path' {
        $script:MDH_CONFIG | Add-Member -NotePropertyName quicklinks -NotePropertyValue @{ file = '{quicknotes}/custom.md' }
        $custom = Join-Path $notes 'custom.md'
        (mdopen 6>&1 | Out-String) | Should Match '作成しました'
        [IO.File]::Exists($custom) | Should Be $true
        [IO.File]::Exists($file) | Should Be $false
        $script:MDH_CONFIG.quicklinks.file = 'relative.md'
        Get-MdhQuickLinksPath -Context (Get-MdhConfigContext) | Should Be (Join-Path $TestDrive 'relative.md')
        $script:MDH_CONFIG.quicklinks.file = $custom
        Get-MdhQuickLinksPath -Context (Get-MdhConfigContext) | Should Be $custom
        $script:MDH_CONFIG.quicklinks.file = 42
        { mdopen } | Should Throw 'quicklinks.file'
    }

    It 'preserves empty, malformed and unreadable files' {
        foreach ($content in '', '- Missing [missing]') {
            [IO.File]::WriteAllText($file, $content)
            $null = mdopen 3>&1 6>&1
            [IO.File]::ReadAllText($file) | Should Be $content
        }
        [IO.File]::WriteAllBytes($file, [byte[]]@(0xff))
        { mdopen } | Should Throw '読み取れません'
        [IO.File]::ReadAllBytes($file)[0] | Should Be 255
    }

    It 'reports a missing parent without creating it' {
        $script:MDH_CONFIG.paths.quicknotes = Join-Path $notes 'missing'
        { mdopen } | Should Throw '読み取れません'
        [IO.Directory]::Exists($script:MDH_CONFIG.paths.quicknotes) | Should Be $false
    }

    It 'preserves a file created concurrently during template generation' {
        Mock Write-MdhTextFile {
            [IO.File]::WriteAllText($Path, 'concurrent edit')
            throw ([IO.IOException]::new('destination exists'))
        }
        { mdopen } | Should Throw '作成できません'
        [IO.File]::ReadAllText($file) | Should Be 'concurrent edit'
    }

    It 'completes from current Markdown without generating a file or launching links' {
        $complete = {
            $inputText = 'mdopen SC'
            [Management.Automation.CommandCompletion]::CompleteInput($inputText, $inputText.Length, $null).CompletionMatches.CompletionText
        }
        [IO.File]::WriteAllText((Join-Path $notes 'SCHint.txt'), '')
        Push-Location $notes
        try { @(& $complete | Where-Object { $_ }).Count | Should Be 0 }
        finally { Pop-Location }
        [IO.File]::Exists($file) | Should Be $false
        [IO.File]::WriteAllText($file, @'
- Scholar [scholar]
  - `https://example.com`
- Duplicate [scan]
  - `https://example.com`
- Duplicate [SCAN]
  - `https://example.org`
- Invalid [sc bad]
  - `https://example.org`
- Invalid [scmissing]
'@)
        (& $complete) | Should Be 'scholar'
        $updated = [IO.File]::ReadAllText($file).Replace('scholar', 'science')
        [IO.File]::WriteAllText($file, $updated)
        (& $complete) | Should Be 'science'
        [IO.File]::ReadAllText($file) | Should Be $updated
        Assert-MockCalled Start-Process -Scope It -Times 0 -Exactly
    }
}
