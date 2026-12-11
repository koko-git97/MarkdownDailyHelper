Describe 'MDH formatted Markdown copy' {
    . (Join-Path $PSScriptRoot '../../40_scripts/pwsh_scripts/mdh_clipboard.ps1')

    BeforeEach {
        Mock Test-Path { $true } -ParameterFilter { $LiteralPath -like '*python.exe' }
        Mock Get-Command {
            [pscustomobject]@{ Source = 'C:\Example\Microsoft\WindowsApps\python.exe' }
            [pscustomobject]@{ Source = 'C:\Example\Python\python.exe' }
        }
    }

    It 'reports success and invokes the Python entry point without input arguments' {
        Mock Invoke-MdhClipboardPython { 0 }
        mdcopy
        $LASTEXITCODE | Should Be 0
        Assert-MockCalled Invoke-MdhClipboardPython -Exactly 1 -Scope It -ParameterFilter {
            $Python -like '*python.exe' -and $ScriptPath -like '*mdh_clipboard.py'
        }
    }

    It 'does not retry after a Clipboard failure' {
        Mock Invoke-MdhClipboardPython { 4 }
        mdcopy -WarningAction SilentlyContinue
        $LASTEXITCODE | Should Be 4
        Assert-MockCalled Invoke-MdhClipboardPython -Exactly 1 -Scope It
    }

    It 'falls back only when the environment is missing and skips the Store stub' {
        Mock Invoke-MdhClipboardPython { 3 }
        Mock Invoke-MdhClipboardPython { 1 } -ParameterFilter { $Python -eq 'C:\Example\Python\python.exe' }
        mdcopy -WarningAction SilentlyContinue
        $LASTEXITCODE | Should Be 1
        Assert-MockCalled Invoke-MdhClipboardPython -Exactly 1 -Scope It -ParameterFilter {
            $Python -eq 'C:\Example\Python\python.exe'
        }
        Assert-MockCalled Invoke-MdhClipboardPython -Exactly 0 -Scope It -ParameterFilter {
            $Python -like '*WindowsApps*'
        }
    }
}

Describe 'MDH formatted copy Python status transport' {
    . (Join-Path $PSScriptRoot '../../40_scripts/pwsh_scripts/mdh_clipboard.ps1')

    It 'distinguishes Python startup errors from an intentional partial result' -Skip:(!$env:MDH_TEST_PYTHON_EXECUTABLE) {
        $worker = Join-Path $TestDrive "artificial worker.py"
        [IO.File]::WriteAllText($worker, 'import sys; sys.exit(11)')
        (Invoke-MdhClipboardPython -Python $env:MDH_TEST_PYTHON_EXECUTABLE -ScriptPath $worker) | Should Be 1
        [IO.File]::WriteAllText($worker, 'raise RuntimeError("synthetic")')
        (Invoke-MdhClipboardPython -Python $env:MDH_TEST_PYTHON_EXECUTABLE -ScriptPath $worker) | Should Be 4
    }
}
