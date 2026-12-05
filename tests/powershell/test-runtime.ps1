#requires -Version 7.6
$ErrorActionPreference='Stop'
$repo=(Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
. (Join-Path $repo 'scripts/BookConverter-Runtime.ps1')
function Assert([bool]$ok,[string]$why){if(-not $ok){throw $why}}
Assert-BookConverterRuntime
foreach($version in @('7.6.0','7.6.10','7.7.0','7.99.3')){
    Assert (Test-BookConverterRuntime -Version $version -Edition Core -Platform Win32NT) "Rejected $version"
}
foreach($version in @('5.1.0','7.0.0','7.5.99','8.0.0','7.7.0-preview.1','7.6.0-rc.1','invalid')){
    Assert (-not (Test-BookConverterRuntime -Version $version -Edition Core -Platform Win32NT)) "Accepted $version"
}
Assert (-not (Test-BookConverterRuntime -Version '7.7.0' -Edition Desktop -Platform Win32NT)) 'Desktop accepted'
Assert (-not (Test-BookConverterRuntime -Version '7.7.0' -Edition Core -Platform Unix)) 'Unix accepted'
function Candidate($path,$version){
    [pscustomobject]@{Path=$path; Version=$version; Edition='Core'; Platform='Win32NT'}
}
$candidates=@(
    (Candidate 'C:\old\pwsh.exe' '7.5.99'),
    (Candidate 'C:\lts\pwsh.exe' '7.6.10'),
    (Candidate 'C:\preview\pwsh.exe' '7.8.0-preview.1'),
    (Candidate 'C:\stable\pwsh.exe' '7.7.0'),
    (Candidate 'C:\future\pwsh.exe' '8.0.0')
)
Assert ((Select-BookConverterPowerShell $candidates).Path -eq 'C:\stable\pwsh.exe') 'Latest stable not selected'
Assert ($null -eq (Select-BookConverterPowerShell @($candidates[0],$candidates[2],$candidates[4]))) 'Unsupported fallback selected'
Assert ((Select-BookConverterPowerShell @((Candidate 'C:\b\pwsh.exe' '7.7.0'),(Candidate 'C:\a\pwsh.exe' '7.7.0'))).Path -eq 'C:\a\pwsh.exe') 'Tie not deterministic'
$current=Join-Path $PSHOME 'pwsh.exe'
$info=Get-BookConverterPowerShellInfo $current
Assert ($info.Version -eq $PSVersionTable.PSVersion.ToString()) 'Probe version mismatch'
Assert ($null -eq (Get-BookConverterPowerShellInfo (Join-Path $repo 'missing.exe'))) 'Missing executable accepted'
Assert ($null -eq (Get-BookConverterPowerShellInfo $current -TimeoutMilliseconds 1)) 'Timed-out probe was accepted'
$oldOverride=$env:BOOKCONVERTER_PWSH
$oldPath=$env:PATH
try{
    $env:BOOKCONVERTER_PWSH=$null
    $found=Resolve-BookConverterPowerShell -CandidatePaths @('C:\missing\pwsh.exe',$current,$current)
    Assert ($found.Path -eq $current) 'Broken/duplicate candidates affected selection'
    # Probe an actual unsupported executable ahead of a supported one.
    $legacy=Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'
    $found=Resolve-BookConverterPowerShell -CandidatePaths @($legacy,$current)
    Assert ($found.Path -eq $current) 'Unsupported first candidate hid supported pwsh'
    $env:PATH='C:\missing\old-pwsh;'+$PSHOME+';'+$oldPath
    Assert (@(Get-BookConverterPowerShellPaths) -contains $current) 'PATH/PSHOME discovery lost current executable'
    $env:BOOKCONVERTER_PWSH=$current
    Assert ((Resolve-BookConverterPowerShell).Path -eq $current) 'Explicit path ignored'
    # Detection must work in the system 5.1 host, without running product code in it.
    $legacy=Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'
    $helper=(Join-Path $repo 'scripts/BookConverter-Runtime.ps1').Replace("'","''")
    $code="`$ProgressPreference='SilentlyContinue'; . '$helper'; (Resolve-BookConverterPowerShell).Path"
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    $actual=& $legacy -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
    Assert ($LASTEXITCODE -eq 0 -and $actual -eq $current) '5.1 bootstrap discovery failed'
    $env:BOOKCONVERTER_PWSH=$legacy
    $failed=$false
    try{Resolve-BookConverterPowerShell | Out-Null}catch{$failed=$true}
    Assert $failed 'Windows PowerShell 5.1 explicitly accepted'
    $env:BOOKCONVERTER_PWSH='C:\missing\pwsh.exe'
    $failed=$false
    try{Resolve-BookConverterPowerShell | Out-Null}catch{$failed=$true}
    Assert $failed 'Invalid explicit path silently fell back'
}finally{$env:BOOKCONVERTER_PWSH=$oldOverride;$env:PATH=$oldPath}
foreach($bat in Get-ChildItem -LiteralPath $repo -Filter '*.bat'){
    $text=[IO.File]::ReadAllText($bat.FullName)
    Assert ($text.Contains('%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe')) "BAT must use system detection host: $bat"
    Assert ($text.Contains('Start-BookConverter.ps1')) "BAT bypasses discovery: $bat"
    Assert (-not ($text -match '(?im)^pwsh\.exe')) "BAT uses PATH shell: $bat"
}
foreach($entry in @('Convert-Manga.ps1','MangaSplit.ps1','Benchmark-Hybrid.ps1','Update-BookConverter.ps1','Start-BookConverter-Terminal.ps1')){
    $text=[IO.File]::ReadAllText((Join-Path $repo "scripts/$entry"))
    Assert ($text.Contains('Assert-BookConverterRuntime')) "Missing runtime guard: $entry"
    Assert (-not $text.Contains('Minor -ne 6')) "7.6-only guard remains: $entry"
}
$launcher=Get-Content (Join-Path $repo 'scripts/Start-BookConverter-Terminal.ps1') -Raw
Assert ($launcher.Contains('Resolve-BookConverterPowerShell')) 'Direct Terminal launcher bypasses discovery'
Assert ($launcher.Contains('-PowerShellPath $runtime.Path')) 'Terminal not using selected exact exe'
foreach($file in @('Start-BookConverter.ps1','BookConverter-Runtime.ps1')){
    $bytes=[IO.File]::ReadAllBytes((Join-Path $repo "scripts/$file"))
    Assert (@($bytes | Where-Object {$_ -gt 127}).Count -eq 0) "5.1 bootstrap must be ASCII: $file"
}
# JSON defaults changed from 5.1: verify both bytes and Japanese text on .NET 10.
$work = Join-Path ([IO.Path]::GetTempPath()) ('BookConvRuntime_' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $work | Out-Null
    $path = Join-Path $work '日本語.json'
    @{Name='漫画 空白'; Pages=243} | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) { throw 'JSON unexpectedly has a BOM' }
    $json = [Text.UTF8Encoding]::new($false,$true).GetString($bytes) | ConvertFrom-Json
    if ($json.Name -cne '漫画 空白' -or $json.Pages -ne 243) { throw 'UTF-8 JSON roundtrip failed' }
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
Write-Host "PASS: Windows PowerShell $($PSVersionTable.PSVersion) / .NET $([Environment]::Version), BATs, benchmark, UTF-8 JSON"

