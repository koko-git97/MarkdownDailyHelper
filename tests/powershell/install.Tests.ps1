$repository = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path

Describe 'MDH installer' {
    BeforeEach {
        $root = Join-Path $TestDrive ("MDH 日本語 ' " + [guid]::NewGuid())
        $null = [IO.Directory]::CreateDirectory($root)
        Copy-Item -LiteralPath (Join-Path $repository 'install.ps1'), (Join-Path $repository 'VERSION') -Destination $root
        foreach ($folder in '40_scripts', '50_settings') {
            $destination = Join-Path $root $folder
            $null = [IO.Directory]::CreateDirectory($destination)
            $contents = Get-ChildItem -LiteralPath (Join-Path $repository $folder) |
                Where-Object Name -ne 'config.json'
            Copy-Item -LiteralPath $contents.FullName -Destination $destination -Recurse
        }
        $installer = Join-Path $root 'install.ps1'
        $config = Join-Path $root '50_settings/config.json'
        $loader = Join-Path $root '40_scripts/pwsh_scripts/mdh.ps1'
        $profileFile = Join-Path $root 'profile.ps1'
        $hostFile = Join-Path $root 'host.ps1'
        $PROFILE = [pscustomobject]@{ CurrentUserAllHosts = $profileFile; CurrentUserCurrentHost = $hostFile }
        $registration = ". '" + $loader.Replace("'", "''") + "'"
        $template = Join-Path $root '50_settings/config.template.json'
    }

    function Get-InstallerSnapshot($Path) {
        Get-ChildItem -LiteralPath $Path -Force -Recurse | ForEach-Object {
            $hash = if (-not $_.PSIsContainer) { (Get-FileHash -LiteralPath $_.FullName).Hash }
            "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)|$hash"
        }
    }

    It 'INS-AC-01/02/08/11 installs, loads and repeats without writes' {
        & $installer
        Test-Path -LiteralPath $config | Should Be $true
        $created = Get-Content -LiteralPath $config -Raw | ConvertFrom-Json -AsHashtable
        $created.categories.Contains("未分類") | Should Be $true
        $created.categories.未分類.concepts.Count | Should Be 0
        $created.Contains("concepts") | Should Be $false
        $original = Get-Item -LiteralPath $profileFile
        $hash = (Get-FileHash -LiteralPath $profileFile).Hash
        & $installer
        (Get-FileHash -LiteralPath $profileFile).Hash | Should Be $hash
        (Get-Item -LiteralPath $profileFile).LastWriteTimeUtc | Should Be $original.LastWriteTimeUtc
        . $profileFile
        (Get-Command daily, mdtoday, todo, quicklinks, mdopen, mdstart, md-db, mdsearch, mdrun, mdversion, mdlist, mdhelp, mdcopy, mdgui, mddoctor).Count | Should Be 15
        (mdversion -Raw).version | Should Be ([IO.File]::ReadAllText((Join-Path $repository 'VERSION')).Trim())
        (mdlist -Raw).status | Should Be 'success'
        (mdhelp mdversion).Synopsis | Should Match 'バージョン'
        @(Get-ChildItem -LiteralPath (Join-Path $root '01_Daily') -Recurse).Count | Should Be 0
        Test-Path -LiteralPath (Join-Path $root '00_QuickNotes/00_TODO.md') | Should Be $false
    }

    It 'BL-14 retains a profile beneath the confirmed MDH ancestor junction' {
        $physical = Join-Path $TestDrive ('physical-' + [guid]::NewGuid())
        $alias = Join-Path $TestDrive ('view-' + [guid]::NewGuid())
        $null = New-Item -ItemType Directory $physical
        Copy-Item -LiteralPath $root -Destination (Join-Path $physical 'product') -Recurse
        $null = New-Item -ItemType Junction -Path $alias -Target $physical
        $product = Join-Path $alias 'product'
        $PROFILE = [pscustomobject]@{
            CurrentUserAllHosts = (Join-Path $product 'qa-profile.ps1')
            CurrentUserCurrentHost = (Join-Path $product 'qa-host.ps1')
        }
        & (Join-Path $product 'install.ps1') -WhatIf
        Test-Path -LiteralPath $PROFILE.CurrentUserAllHosts | Should Be $false
        & (Join-Path $product 'install.ps1')
        (Get-Content -LiteralPath $PROFILE.CurrentUserAllHosts -Raw).Contains('# >>> MDH managed >>>') | Should Be $true
        $before = Get-FileHash -LiteralPath $PROFILE.CurrentUserAllHosts
        & (Join-Path $product 'install.ps1')
        (Get-FileHash -LiteralPath $PROFILE.CurrentUserAllHosts).Hash | Should Be $before.Hash
    }

    It 'INS-AC-03 plans without changes' {
        $fixedTime = [datetime]::new(2024, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        Get-ChildItem -LiteralPath $root -Directory -Recurse | ForEach-Object {
            [IO.Directory]::SetLastWriteTimeUtc($_.FullName, $fixedTime)
        }
        $initialTree = @(Get-InstallerSnapshot $root)
        & $installer -WhatIf
        $finalTree = @(Get-InstallerSnapshot $root)
        $differences = @(Compare-Object $initialTree $finalTree)
        $differences | ForEach-Object { Write-Host $_.InputObject }
        $differences.Count | Should Be 0
        Test-Path -LiteralPath $config | Should Be $false
    }

    It 'INS-AC-04/07 preserves configuration and UTF-16 profile bytes with backup' {
        Copy-Item -LiteralPath $template -Destination $config
        $configFile = Get-Item -LiteralPath $config
        $configHash = (Get-FileHash -LiteralPath $config).Hash
        $null = [IO.Directory]::CreateDirectory((Join-Path $root '00_QuickNotes'))
        $todo = Join-Path $root '00_QuickNotes/00_TODO.md'
        [IO.File]::WriteAllText($todo, '手入力')
        $todoHash = (Get-FileHash -LiteralPath $todo).Hash
        [IO.File]::WriteAllText($profileFile, "# 設定`n", [Text.Encoding]::Unicode)
        $original = [IO.File]::ReadAllBytes($profileFile)
        & $installer
        (Get-FileHash -LiteralPath $config).Hash | Should Be $configHash
        (Get-Item -LiteralPath $config).LastWriteTimeUtc | Should Be $configFile.LastWriteTimeUtc
        (Get-FileHash -LiteralPath $todo).Hash | Should Be $todoHash
        $backup = Get-ChildItem -LiteralPath $root -Filter '*.bak'
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($backup.FullName)) | Should Be ([Convert]::ToBase64String($original))
        $new = [IO.File]::ReadAllBytes($profileFile)
        [Convert]::ToBase64String($new, 0, $original.Length) | Should Be ([Convert]::ToBase64String($original))
        [Text.Encoding]::Unicode.GetString($new).Contains("`r") | Should Be $false
    }

    It 'INS-AC-05/06 respects a hand-written host profile registration' {
        [IO.File]::WriteAllText($hostFile, $registration)
        & $installer
        Test-Path -LiteralPath $profileFile | Should Be $false
        [IO.File]::ReadAllText($hostFile) | Should Be $registration
    }

    It 'INS-AC-05 stops for broken markers, foreign registrations and duplicates' {
        foreach ($text in @('# >>> MDH managed >>>', ". 'C:\other\mdh.ps1'", "$registration`n$registration", '. $unknown')) {
            [IO.File]::WriteAllText($profileFile, $text)
            $failure = try { & $installer; '' } catch { $_.Exception.Message }
            $failure | Should Match '要修正で停止|一部適用'
            [IO.File]::ReadAllText($profileFile) | Should Be $text
            Test-Path -LiteralPath $config | Should Be $false
        }
    }

    It 'requires the GUI icon before creating config or registering the profile' {
        [IO.File]::Move((Join-Path $root '40_scripts/gui/mdh.ico'), (Join-Path $root 'missing.ico'))
        $failure = try { & $installer; '' } catch { $_.Exception.Message }
        $failure | Should Match 'mdh.ico'
        Test-Path -LiteralPath $config | Should Be $false
        Test-Path -LiteralPath $profileFile | Should Be $false
    }

    It 'stops before writes for invalid configuration and missing scripts' {
        [IO.File]::WriteAllText($config, '{broken')
        $failure = try { & $installer; '' } catch { $_.Exception.Message }
        $failure | Should Match '要修正で停止|一部適用'
        [IO.File]::ReadAllText($config) | Should Be '{broken'
        [IO.File]::Delete($loader)
        $failure = try { & $installer; '' } catch { $_.Exception.Message }
        $failure | Should Match '要修正で停止|一部適用'
        Test-Path -LiteralPath $profileFile | Should Be $false
    }

    It 'INS-AC-07/10 preserves a locked profile and resumes after the lock is released' {
        [IO.File]::WriteAllText($profileFile, '# existing')
        $lock = [IO.File]::Open($profileFile, 'Open', 'Read', 'Read')
        try {
            $failure = try { & $installer; '' } catch { $_.Exception.Message }
            $failure | Should Match '要修正で停止|一部適用'
            Test-Path -LiteralPath $config | Should Be $true
            [IO.File]::ReadAllText($profileFile) | Should Be '# existing'
        }
        finally { $lock.Dispose() }
        & $installer
        [IO.File]::ReadAllText($profileFile) | Should Match 'MDH managed'
    }

    It 'INS-AC-07 restores the original after a partial append fails' {
        [IO.File]::WriteAllText($profileFile, '# original')
        $originalHash = (Get-FileHash -LiteralPath $profileFile).Hash
        $originalScript = [IO.File]::ReadAllText($installer)
        $fault = '$stream.WriteByte(65); throw "simulated partial append failure"'
        $instrumented = $originalScript.Replace('$stream.Write($bytes, $length, $bytes.Length - $length)', $fault)
        $instrumented | Should Not Be $originalScript
        [IO.File]::WriteAllText($installer, $instrumented)
        $failure = try { & $installer; '' } catch { $_.Exception.Message }
        $failure | Should Match '一部適用.*復元'
        (Get-FileHash -LiteralPath $profileFile).Hash | Should Be $originalHash
        @(Get-ChildItem -LiteralPath $root -Filter '*.bak').Count | Should Be 1
        @(Get-ChildItem -LiteralPath $root -Filter '*.tmp').Count | Should Be 0
    }

    It 'INS-AC-07 detects a profile edit between plan and apply' {
        [IO.File]::WriteAllText($profileFile, '# original')
        $literal = "'" + $profileFile.Replace("'", "''") + "'"
        [IO.File]::AppendAllText($loader, "`n[IO.File]::WriteAllText($literal, '# concurrent edit')`n")
        $failure = try { & $installer; '' } catch { $_.Exception.Message }
        $failure | Should Match '一部適用.*診断後'
        [IO.File]::ReadAllText($profileFile) | Should Be '# concurrent edit'
        @(Get-ChildItem -LiteralPath $root -Filter '*.bak').Count | Should Be 0
    }

    It 'INS-AC-07 keeps an edit made immediately before the write lock' {
        [IO.File]::WriteAllText($profileFile, '# original')
        $source = [IO.File]::ReadAllText($installer)
        $point = '$stream = [IO.File]::Open($Path, ''Open'', ''ReadWrite'', ''None'')'
        $source.Contains($point) | Should Be $true
        $edit = '[IO.File]::WriteAllText($Path, "# external edit"); '
        [IO.File]::WriteAllText($installer, $source.Replace($point, $edit + $point))
        $failure = try { & $installer; '' } catch { $_.Exception.Message }
        [IO.File]::ReadAllText($profileFile) | Should Be '# external edit'
        $failure | Should Match '変更'
    }

    It 'blocks a profile and a data destination behind a parent junction' {
        $destination = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $nested = Join-Path $destination 'nested'
        $null = [IO.Directory]::CreateDirectory($nested)
        $junction = Join-Path $root 'redirect'
        $null = New-Item -ItemType Junction -Path $junction -Target $destination
        try {
            $outsideProfile = Join-Path $nested 'profile.ps1'
            [IO.File]::WriteAllText($outsideProfile, '# original')
            $hash = (Get-FileHash -LiteralPath $outsideProfile).Hash
            $PROFILE.CurrentUserAllHosts = Join-Path $junction 'nested/profile.ps1'
            $failure = try { & $installer; '' } catch { $_.Exception.Message }
            (Get-FileHash -LiteralPath $outsideProfile).Hash | Should Be $hash
            $failure | Should Match 'ReparsePoint'
            Test-Path -LiteralPath $config | Should Be $false

            $PROFILE.CurrentUserAllHosts = $profileFile
            $settings = Get-Content -LiteralPath $template -Raw | ConvertFrom-Json
            $settings.paths | Add-Member -NotePropertyName daily -NotePropertyValue 'redirect/nested/new-daily'
            $settings | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $config
            $failure = try { & $installer; '' } catch { $_.Exception.Message }
            Test-Path -LiteralPath (Join-Path $nested 'new-daily') | Should Be $false
            $failure | Should Match 'ReparsePoint'
        }
        finally { [IO.Directory]::Delete($junction) }
    }

    It 'INS-AC-05 defers registration when a wrapper may already load MDH' {
        $wrapper = Join-Path $root 'wrapper.ps1'
        [IO.File]::WriteAllText($wrapper, $registration)
        $source = ". '" + $wrapper.Replace("'", "''") + "'"
        [IO.File]::WriteAllText($profileFile, $source)
        $failure = try { & $installer; '' } catch { $_.Exception.Message }
        [IO.File]::ReadAllText($profileFile) | Should Be $source
        $failure | Should Match '別スクリプト'
    }

    It 'preserves the other name of a hard-linked profile' {
        [IO.File]::WriteAllText($profileFile, '# original')
        $otherFile = Join-Path $root 'other.md'
        $null = New-Item -ItemType HardLink -Path $otherFile -Target $profileFile
        $failure = try { & $installer; '' } catch { $_.Exception.Message }
        $failure | Should Match 'ハードリンク'
        [IO.File]::ReadAllText($otherFile) | Should Be '# original'
        Test-Path -LiteralPath $config | Should Be $false
    }

    It 'INS-AC-03 never invokes the external Python probe in WhatIf' {
        $dbScript = Join-Path $root '40_scripts/pwsh_scripts/mdh_db.ps1'
        $sentinel = Join-Path $root 'python-started'
        $literal = "'" + $sentinel.Replace("'", "''") + "'"
        Add-Content -LiteralPath $dbScript -Value (
            "function Invoke-MdhDbProcess { [IO.File]::WriteAllText($literal, 'started'); throw 'probe invoked' }")
        $settings = Get-Content -LiteralPath $template -Raw | ConvertFrom-Json
        $settings.db.python = 'fixture-python.exe'
        $settings | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $config
        & $installer -WhatIf
        Test-Path -LiteralPath $sentinel | Should Be $false
    }

    It 'INS-AC-09 continues with an unavailable explicitly configured Python' {
        $settings = Get-Content -LiteralPath $template -Raw | ConvertFrom-Json
        $settings.db.python = 'missing.exe'
        $settings | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $config
        $originalPath = $env:PATH
        try {
            $env:PATH = $PSHOME
            $warnings = & $installer 3>&1
        }
        finally { $env:PATH = $originalPath }
        ($warnings -join ' ') | Should Match 'code CLI'
        ($warnings -join ' ') | Should Match 'requirements.txt'
        Test-Path -LiteralPath $profileFile | Should Be $true
    }

    It 'INS-AC-09 reports missing pinned dependencies without blocking installation' {
        $settings = Get-Content -LiteralPath $template -Raw | ConvertFrom-Json
        $settings.db.python = 'fixture-python.exe'
        $settings | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $config
        $dbScript = Join-Path $root '40_scripts/pwsh_scripts/mdh_db.ps1'
        @'

function Invoke-MdhDbProcess {
    param($Python, $Operation, $Timeout, $Module)
    [pscustomobject]@{ exit_code = 3; diagnostics = @([pscustomobject]@{
        message = 'markdown-it-py==4.3.0 is required; see mdh_db/requirements.txt'
    }) }
}
'@ | Add-Content -LiteralPath $dbScript
        $warnings = & $installer 3>&1
        ($warnings -join ' ') | Should Match 'markdown-it-py==4.3.0'
        ($warnings -join ' ') | Should Match 'fixture-python.exe.+-m pip install -r'
        Test-Path -LiteralPath $profileFile | Should Be $true
    }
    It 'DQA-02/08 continues installation with unavailable WPF' {
        $diagnosticScript = Join-Path $root '40_scripts/pwsh_scripts/mdh_diagnostics.ps1'
        Add-Content -LiteralPath $diagnosticScript -Value "`nfunction Get-MdhWpfDiagnostic { [pscustomobject]@{ State='利用不可'; Detail='WPF fixture unavailable' } }"
        $warnings = & $installer 3>&1
        ($warnings -join ' ') | Should Match 'WPF fixture unavailable'
        Test-Path -LiteralPath $profileFile | Should Be $true
    }

}

Describe 'Setup backup paths beyond MAX_PATH' {
    It 'holds and rechecks an existing long directory without changing it' {
        . (Join-Path $repository '40_scripts/pwsh_scripts/mdh_setup_path.ps1')
        $long = Join-Path $TestDrive 'long-backup'
        while ($long.Length -lt 270) { $long = Join-Path $long ('segment-' + ('x' * 24)) }
        $null = [IO.Directory]::CreateDirectory($long)
        $marker = Join-Path $long 'marker.txt'
        [IO.File]::WriteAllText($marker, 'synthetic backup')
        $before = (Get-FileHash -LiteralPath $marker).Hash
        $check = [MdhSetupPaths]::new()
        try {
            $resolved = $check.Resolve($long, $true)
            $resolved | Should Not BeNullOrEmpty
            $check.Resolve($long, $true) | Should Be $resolved
        } finally { $check.Dispose() }
        (Get-FileHash -LiteralPath $marker).Hash | Should Be $before
    }
}


Describe 'BL-14 profile path policy' {
    It 'recognizes exactly the sixteen Microsoft Cloud directory tags' {
        . (Join-Path $repository '40_scripts/pwsh_scripts/mdh_setup_path.ps1')
        foreach ($i in 0..15) {
            $tag=[uint32](0x9000001AL + ($i * 0x1000))
            [MdhSetupPaths]::IsCloudDirectory(0x411,$tag) | Should Be $true
            [MdhSetupPaths]::IsCloudDirectory(0x400,$tag) | Should Be $false
            [MdhSetupPaths]::IsCloudDirectory(0x10,$tag) | Should Be $false
            foreach ($delta in -1,1,0x100,0x10000) {
                [MdhSetupPaths]::IsCloudDirectory(0x410,[uint32]($tag+$delta)) | Should Be $false
            }
        }
        foreach ($tag in 0xa0000003L,0xa000000cL,0x80000015L,0x9000001cL) {
            [MdhSetupPaths]::IsCloudDirectory(0x410,[uint32]$tag) | Should Be $false
        }
    }
    It 'keeps both policies strict for a terminal junction' {
        . (Join-Path $repository '40_scripts/pwsh_scripts/mdh_setup_path.ps1')
        $physical=Join-Path $TestDrive 'physical'
        $link=Join-Path $TestDrive 'junction'
        $null=New-Item -ItemType Directory $physical
        $null=New-Item -ItemType Junction -Path $link -Target $physical
        foreach ($profilePolicy in $false,$true) {
            $paths=[MdhSetupPaths]::new($profilePolicy)
            try {
                $denied=$false
                try { $null=$paths.Resolve($link) } catch { $denied=$true }
                $denied | Should Be $true
            }
            finally { $paths.Dispose() }
        }
    }
}
