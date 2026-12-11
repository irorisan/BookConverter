$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $repo 'scripts\GPU-Functions.ps1')

if ((Convert-GpuQualityToCq -Quality 30) -ne 50) { throw 'GPU quality low endpoint changed' }
if ((Convert-GpuQualityToCq -Quality 95) -ne 15) { throw 'GPU quality high endpoint changed' }
$previous = 100
foreach ($quality in 30..95) {
    $cq = Convert-GpuQualityToCq -Quality $quality
    if ($cq -gt $previous) { throw 'NVENC CQ mapping is non-monotonic' }
    $previous = $cq
}
$args = Get-GpuEncodeArguments -Quality 75 -InputPath 'C:\image.png' -OutputPath 'C:\image.avif'
foreach ($token in @('av1_nvenc', '-preset p7', '-f avif', '-pix_fmt yuv420p', '-frames:v 1', '-tune hq', '-rc vbr', '-nostdin')) {
    if (-not $args.Contains($token)) { throw "GPU encoder argument missing: $token" }
}
if ($args.Contains('-preset p4')) { throw 'Old GPU p4 preset must not be used' }

# iOS regression: all GPU jobs share an explicit even-sized canvas and square pixels.
if (-not $args.Contains('-vf "pad=ceil(iw/2)*2:ceil(ih/2)*2:0:0:white,setsar=1"')) {
    throw 'GPU encoder must pad odd dimensions and normalize SAR before NVENC'
}
# Minimal synthetic ISO BMFF containers: no real comic pages or encoder dependency.
function New-TestBox([string]$Type, [byte[]]$Payload) {
    $size=[BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder([int](8+$Payload.Length)))
    return ,([byte[]]($size + [Text.Encoding]::ASCII.GetBytes($Type) + $Payload))
}
function New-TestGpuAvif([int]$Width,[int]$Height,[switch]$Missing) {
    $dims=[byte[]](@(0,0,0,0) + [BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder($Width)) +
        [BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder($Height)))
    $props=if ($Missing) { New-TestBox 'free' ([byte[]]@()) } else { New-TestBox 'ispe' $dims }
    $ipco=New-TestBox 'ipco' $props
    $iprp=New-TestBox 'iprp' $ipco
    $meta=New-TestBox 'meta' ([byte[]](@(0,0,0,0)+$iprp))
    return ,([byte[]]((New-TestBox 'ftyp' ([Text.Encoding]::ASCII.GetBytes('avif0000'))) + $meta))
}
$temp=Join-Path ([IO.Path]::GetTempPath()) ('BookConverterGpuGeometry_'+[Guid]::NewGuid().ToString('N')+'.avif')
try {
    foreach ($case in @(@(950,1500,$false,$true),@(949,1500,$false,$false),@(950,1499,$false,$false),@(0,1500,$false,$false),@(950,1500,$true,$false))) {
        [IO.File]::WriteAllBytes($temp,(New-TestGpuAvif -Width $case[0] -Height $case[1] -Missing:$case[2]))
        if ((Test-GpuAvifEvenDimensions -Path $temp) -ne $case[3]) { throw "Unexpected AVIF geometry result: $case" }
    }
    [IO.File]::WriteAllBytes($temp,[byte[]]@(0,0,0,100,109,101,116,97))
    if (Test-GpuAvifEvenDimensions -Path $temp) { throw 'Truncated box accepted' }
} finally { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }

# The temporary benchmark selector and multi-output generator must be gone.
foreach ($oldName in @('Get-GpuBenchmarkPreset', 'Get-GpuBatchProcessLimit', 'Get-GpuBatchEncodeArguments')) {
    if (Get-Command $oldName -CommandType Function -ErrorAction SilentlyContinue) {
        throw "Unused GPU benchmark function remains: $oldName"
    }
}
if (Get-Command Invoke-GpuEncodeBatch -CommandType Function -ErrorAction SilentlyContinue) {
    throw 'The obsolete multi-output GPU encoder still exists'
}
foreach ($path in @((Join-Path $repo 'scripts\GPU-Functions.ps1'), (Join-Path $repo 'scripts\Convert-Manga.ps1'))) {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) { throw "PowerShell parse error in $path : $($errors[0])" }
}
foreach ($batch in @('Convert-Manga.bat', 'Convert-Manga-Magazine.bat')) {
    if (-not (Test-Path -LiteralPath (Join-Path $repo $batch) -PathType Leaf)) {
        throw "Missing Hybrid BAT: $batch"
    }
}
# AVIF sample verification is independent of FFmpeg; CPU avifdec creates PNG.
$decodeArgs=Get-AvifDecodeArguments -InputPath 'C:\画像 漫画\01.avif' -OutputPath 'C:\tmp dir\01.png'
if ($decodeArgs -ne '"C:\画像 漫画\01.avif" "C:\tmp dir\01.png"') {
    throw 'CPU AVIF decoder must preserve spaces and Japanese paths'
}
$blocked=$false
try { Get-AvifDecodeArguments -InputPath 'C:\bad"quote.avif' -OutputPath 'C:\out.png' | Out-Null }
catch { $blocked=$true }
if (-not $blocked) { throw 'AVIF verification must reject quote injection' }
foreach ($oldName in @('Get-GpuVerifyArguments','Invoke-GpuVerifyAvifBatch','Invoke-FFmpegSingleAvifProbe')) {
    if (Get-Command $oldName -CommandType Function -ErrorAction SilentlyContinue) {
        throw "FFmpeg decode function must be removed: $oldName"
    }
}

# GPU must use one AVIF output and one input per FFmpeg process.
$singleArgs = Get-GpuEncodeArguments -Quality 75 -InputPath 'C:\imgs\001.png' -OutputPath 'C:\out\001.avif'
foreach ($token in @('-i ', '-preset p7', '-frames:v 1', '-f avif', '-nostdin')) {
    if (-not $singleArgs.Contains($token)) { throw "Missing single-image AVIF option: $token" }
}
if ($singleArgs.Contains(' -map 1:v:0')) { throw 'Single-image encoder must not map a second stream' }

$sourceText = Get-Content -LiteralPath (Join-Path $repo 'scripts\Convert-Manga.ps1') -Raw -Encoding UTF8
if ($sourceText.Contains('GPUプリセット [1-4]') -or
    $sourceText.Contains('Get-GpuBenchmarkPreset -Choice') -or
    $sourceText.Contains('-GpuBatchSize')) {
    throw 'Temporary GPU benchmark selection still exists'
}
if (-not $sourceText.Contains('$workers = $GpuWorkers') -or
    -not $sourceText.Contains('Invoke-ParallelAvif')) {
    throw 'GPU encoder must use fixed twelve-process single-image path'
}
$sampleStart = $sourceText.IndexOf('function Get-AvifSampleEstimate')
$sampleEnd = $sourceText.IndexOf('function Find-AvifQuality')
if ($sampleStart -lt 0 -or $sampleEnd -le $sampleStart -or
    -not $sourceText.Substring($sampleStart,$sampleEnd-$sampleStart).Contains('Invoke-ParallelAvif')) {
    throw 'GPU quality samples must use the same fixed GPU encoder'
}

Write-Host 'Hybrid GPU quality mapping, command arguments, PowerShell syntax and BATs: OK'
