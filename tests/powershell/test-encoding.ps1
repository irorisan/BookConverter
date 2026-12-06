param([string]$FFmpeg)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
. (Join-Path $repo 'scripts/Convert-Manga-Input.ps1')
$script:responses = [Collections.Generic.Queue[object]]::new()
function Read-MangaResponse { param($Prompt) return $script:responses.Dequeue() }
foreach ($case in @(
    @{ Inputs=@(''); Expected='AVIF' },
    @{ Inputs=@('1'); Expected='AVIF' },
    @{ Inputs=@('2'); Expected='WebP' },
    @{ Inputs=@('bad','3',' 2 '); Expected='WebP' },
    @{ Inputs=@($null); Expected='AVIF' }
)) {
    foreach ($response in $case.Inputs) { $script:responses.Enqueue($response) }
    if ((Read-MangaEncodingFormat) -cne $case.Expected) { throw 'Wrong format selection' }
    if ($script:responses.Count -ne 0) { throw 'Invalid input was not retried' }
}
. (Join-Path $repo 'scripts/WebP-Functions.ps1')
$argsText = Get-WebPEncodeArguments -Quality 80 -InputPath 'C:\日本語\in.avif' -OutputPath 'C:\日本語\out.webp'
foreach ($required in @('-c:v libwebp','-quality 80','-threads 1','-hwaccel none','-frames:v 1')) {
    if (-not $argsText.Contains($required)) { throw "Missing CPU WebP option: $required" }
}
if ($argsText -match 'nvenc|cuda|avifenc') { throw 'GPU/AVIF leaked into WebP arguments' }
# Shared sample cache and final conversion must remain wired to the same scheduler.
$tokens=$null; $errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'scripts/Convert-Manga.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) { throw $errors[0] }
Write-Host 'PASS: format selection, invalid/EOF input, CPU-only WebP arguments and syntax'

# Only explicit capacity failures may trigger a resize retry.
. (Join-Path $repo 'scripts/Convert-Manga-Resize.ps1')
if ($FFmpeg) {
    # Test actual FFmpeg outputs without shipping copyrighted images.
    $copyAst=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Copy-VolumeEntries'},$true)
    . ([scriptblock]::Create($copyAst.Extent.Text))
    function Write-MangaPageProgress {param($Completed,$Total,$Activity,[switch]$Done)}
    function Get-PngSize($Path) {
        $stream=[IO.File]::OpenRead($Path)
        try {
            $header=[byte[]]::new(24);$stream.ReadExactly($header)
            $w=[Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($header,16))
            $h=[Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($header,20))
            return "$($w)x$h"
        } finally {$stream.Dispose()}
    }
    $temp=Join-Path ([IO.Path]::GetTempPath()) ('BookResizeTest_'+[guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($temp)
    try {
        $inputs=[Collections.Generic.List[object]]::new()
        $dimensions=@('3000x4500','4500x3000','3100x3100','640x960','600x3900')
        foreach($dim in $dimensions) {
            $path=Join-Path $temp "$dim.png"
            & $FFmpeg -hide_banner -loglevel error -f lavfi -i "color=c=white:s=$dim" -frames:v 1 -threads 1 -c:v png $path
            if ($LASTEXITCODE -ne 0) {throw "Could not create $dim fixture"}
            $inputs.Add([pscustomobject]@{SourcePath=$path;EntryName="$dim.avif";NeedsConversion=$true;Extension='.png';Length=(Get-Item $path).Length;EncodedBy=''})
        }
        $inputs.Add([pscustomobject]@{SourcePath='already.avif';EntryName='already.avif';NeedsConversion=$false;Extension='.avif';Length=12L;EncodedBy=''})
        $hashes=@($inputs | Where-Object NeedsConversion | ForEach-Object {(Get-FileHash -LiteralPath $_.SourcePath).Hash})
        $output=New-MangaResizedEntries -Entries $inputs -Encoder $FFmpeg -TempDir (Join-Path $temp 'resize') -ShortEdge 2000 -LongEdge 3000 -Workers 2
        $expected=@('2000x3000','3000x2000','2000x2000','640x960','462x3000')
        for($i=0;$i -lt $expected.Count;$i++){
            if ((Get-PngSize $output[$i].SourcePath) -ne $expected[$i]) {throw "Incorrect dimensions: $($dimensions[$i]) -> $(Get-PngSize $output[$i].SourcePath)"}
            if ($output[$i].EntryName -ne $inputs[$i].EntryName -or (Get-FileHash -LiteralPath $inputs[$i].SourcePath).Hash -ne $hashes[$i]) {throw 'Page order/name or original changed'}
        }
        if ($output[-1].SourcePath -ne 'already.avif' -or $output.Count -ne $inputs.Count) {throw 'Unconverted page modified'}
        Write-Host 'PASS: actual FFmpeg portrait, landscape, square, small and narrow images; original hashes and page order'
    } finally {Remove-Item -LiteralPath $temp -Recurse -Force}
}
$original=[Collections.Generic.List[object]]::new()
$original.Add([pscustomobject]@{ SourcePath='original.png'; EntryName='001.avif'; NeedsConversion=$true; Extension='.png'; Length=123L })
$script:resizeCalls=[Collections.Generic.List[int]]::new()
$script:conversionCalls=[Collections.Generic.List[string]]::new()
$script:failAttempts=1
function New-MangaResizedEntries {
    param($Entries,$Encoder,$TempDir,$ShortEdge,$LongEdge,$Workers,$CancelFile,$TimeoutSeconds)
    $script:resizeCalls.Add($ShortEdge)
    if ($Entries[0].SourcePath -ne 'original.png' -or $LongEdge -ne $ShortEdge*1.5) {throw 'Resize must use the original and maintain bounds'}
    $r=[Collections.Generic.List[object]]::new()
    $r.Add([pscustomobject]@{SourcePath="resized-$ShortEdge.png";EntryName='001.avif';NeedsConversion=$true;Extension='.png';Length=12L})
    return ,$r
}
function Write-MangaStage { param($Name,$Stage) }
$convert={
    param($Entries,$ScratchDir)
    $script:conversionCalls.Add($Entries[0].SourcePath)
    if ($script:conversionCalls.Count -le $script:failAttempts) {throw (New-MangaCapacityException -Message '70MiB exceeded')}
    [pscustomobject]@{UnderLimit=$true;Entries=$Entries}
}
foreach ($attempts in 0..2) {
    $script:resizeCalls.Clear();$script:conversionCalls.Clear();$script:failAttempts=$attempts
    $result=Invoke-MangaSizeFallback -Entries $original -Encoder 'unused' -ScratchDir 'scratch' -OutputName 'test' -ResizeWorkers 4 -TimeoutSeconds 30 -Convert $convert
    if ($script:resizeCalls.Count -ne $attempts -or $script:conversionCalls.Count -ne ($attempts+1) -or
        $result.RecoveryEntries[0].SourcePath -ne $script:conversionCalls[-1] -or $original[0].SourcePath -ne 'original.png') {throw 'Incorrect resize fallback or recovery source'}
    if ($attempts -gt 0 -and $script:resizeCalls[0] -ne 2000) {throw 'First resize must be 2000/3000'}
    if ($attempts -eq 2 -and $script:resizeCalls[1] -ne 1600) {throw 'Second resize must be 1600/2400'}
}
$script:resizeCalls.Clear()
try {
    Invoke-MangaSizeFallback -Entries $original -Encoder 'unused' -ScratchDir 'scratch' -OutputName 'test' -ResizeWorkers 4 -TimeoutSeconds 30 -Convert {throw 'Encoder failure'} | Out-Null
    throw 'Unrelated failure was swallowed'
} catch { if ($_.Exception.Message -ne 'Encoder failure' -or $script:resizeCalls.Count -ne 0) {throw} }
$script:failAttempts=3;$script:conversionCalls.Clear();$script:resizeCalls.Clear()
try {
    Invoke-MangaSizeFallback -Entries $original -Encoder 'unused' -ScratchDir 'scratch' -OutputName 'test' -ResizeWorkers 4 -TimeoutSeconds 30 -Convert $convert | Out-Null
    throw 'Final capacity failure was swallowed'
} catch {if (-not $_.Exception.Data.Contains('MangaCapacityExceeded') -or $script:resizeCalls.Count -ne 2) {throw}}
Write-Host 'PASS: bounded capacity-only resize retries, original/recovery paths, unrelated errors'
