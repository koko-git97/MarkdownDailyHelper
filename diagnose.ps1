[CmdletBinding()]
param([switch]$Raw)

$ErrorActionPreference = 'Stop'
# Do not load mdh.ps1: diagnostics must work before Config generation.
. "$PSScriptRoot/40_scripts/pwsh_scripts/mdh_init.ps1"
. "$PSScriptRoot/40_scripts/pwsh_scripts/mdh_db.ps1"
. "$PSScriptRoot/40_scripts/pwsh_scripts/mdh_diagnostics.ps1"
mddoctor -Root $PSScriptRoot -Raw:$Raw
exit $LASTEXITCODE
