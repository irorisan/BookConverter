# System Windows PowerShell 5.1 is used only to discover a supported pwsh.
param(
    [Parameter(Mandatory=$true)][ValidateSet('Manga','Magazine','Split','Update')][string]$Mode,
    [Parameter(Position=0,ValueFromRemainingArguments=$true)][string[]]$DroppedPaths
)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
try {
    . (Join-Path $PSScriptRoot 'BookConverter-Runtime.ps1')
    $runtime=Resolve-BookConverterPowerShell
    # Pin the exact validated executable for subsequent Terminal discovery too.
    $env:BOOKCONVERTER_PWSH=$runtime.Path
    Write-Host ('BookConverter: PowerShell {0} / {1}' -f $runtime.Version,$runtime.Path)
    if($Mode -eq 'Update'){
        & $runtime.Path -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Update-BookConverter.ps1') @DroppedPaths
    }else{
        & $runtime.Path -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Start-BookConverter-Terminal.ps1') -Mode $Mode @DroppedPaths
    }
    exit $LASTEXITCODE
}catch{
    [Console]::Error.WriteLine(('BookConverter launch failed: {0}' -f $_.Exception.Message))
    exit 1
}
