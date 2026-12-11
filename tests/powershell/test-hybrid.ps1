param([string]$Avifenc, [string]$Avifdec)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
. (Join-Path $repo 'scripts/GPU-Functions.ps1')
. (Join-Path $repo 'scripts/Hybrid-Functions.ps1')
# Preserve the color path and ICC; only the gray ICC incompatibility can select YUV400.
$colorArgs = Get-HybridCpuArguments -Quality 70 -InputPath 'C:\input.jpg' -OutputPath 'C:\output.avif'
$grayArgs = Get-HybridCpuArguments -Quality 70 -InputPath 'C:\input.jpg' -OutputPath 'C:\output.avif' -Yuv 400
if ($colorArgs -notmatch '--yuv 420' -or $grayArgs -ne $colorArgs.Replace('--yuv 420','--yuv 400') -or $grayArgs -match 'ignore-icc') { throw 'CPU YUV selection must preserve existing options and ICC' }
$grayError = 'The image contains a gray ICC profile which is incompatible with the requested output format YUV (color). Pass --ignore-icc to discard the ICC profile.'
if ((Get-HybridCpuRetryYuv -Yuv 420 -ExitCode 1 -Diagnostic $grayError) -ne 400) { throw 'Gray ICC mismatch must select YUV400' }
foreach ($case in @(@(420,1,'Invalid JPEG'),@(420,0,$grayError),@(400,1,$grayError),@(420,1,''))) {
    if ((Get-HybridCpuRetryYuv -Yuv $case[0] -ExitCode $case[1] -Diagnostic $case[2]) -ne $case[0]) { throw 'Unrelated failure or current YUV400 must retain its format' }
}

# Synthetic metadata-only fixtures; no image decoding or external binaries required.
$metadataTemp=Join-Path ([IO.Path]::GetTempPath()) ('BookConverterMetadata_'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($metadataTemp)
try {
    foreach ($space in @('GRAY','RGB ')) {
        $profile=[byte[]]::new(128)
        [Array]::Copy([Text.Encoding]::ASCII.GetBytes($space),0,$profile,16,4)
        [Array]::Copy([Text.Encoding]::ASCII.GetBytes('acsp'),0,$profile,36,4)
        $profile[3]=128
        $jpeg=Join-Path $metadataTemp "$($space.Trim()).jpg"
        $app2=[byte[]](@(255,226,0,144)+[Text.Encoding]::ASCII.GetBytes("ICC_PROFILE`0")+@(1,1)+$profile)
        [IO.File]::WriteAllBytes($jpeg,[byte[]](@(255,216)+$app2+@(255,217)))
        $want=if ($space -eq 'GRAY') { 400 } else { 420 }
        if ((Get-HybridInitialCpuYuv -Path $jpeg) -ne $want) { throw "Incorrect JPEG ICC selection: $space" }

        $compressed=[IO.MemoryStream]::new()
        $zlib=[IO.Compression.ZLibStream]::new($compressed,[IO.Compression.CompressionMode]::Compress,$true)
        try { $zlib.Write($profile,0,$profile.Length) } finally { $zlib.Dispose() }
        $body=[byte[]](@(112,0,0)+$compressed.ToArray())
        $compressed.Dispose()
        $png=Join-Path $metadataTemp "$($space.Trim()).png"
        $length=[BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder([int]$body.Length))
        # PNG signature + IHDR + ICC chunk; the metadata classifier does not decode pixels.
        $ihdr=[byte[]](@(0,0,0,13)+[Text.Encoding]::ASCII.GetBytes('IHDR')+@(0,0,0,16,0,0,0,16,8,0,0,0,0,0,0,0,0))
        [IO.File]::WriteAllBytes($png,[byte[]](@(137,80,78,71,13,10,26,10)+$ihdr+$length+[Text.Encoding]::ASCII.GetBytes('iCCP')+$body+@(0,0,0,0)))
        if ((Get-HybridInitialCpuYuv -Path $png) -ne $want) { throw "Incorrect PNG ICC selection: $space" }
    }
    foreach ($sample in @(
        @{Name='no-icc.jpg'; Data=[byte[]](255,216,255,217)},
        @{Name='truncated.jpg'; Data=[byte[]](255,216,255,226,0,144)},
        @{Name='no-icc.png'; Data=[byte[]](137,80,78,71,13,10,26,10)},
        @{Name='unknown.bin'; Data=[Text.Encoding]::ASCII.GetBytes('GRAYacsp')}
    )) {
        $path=Join-Path $metadataTemp $sample.Name
        [IO.File]::WriteAllBytes($path,$sample.Data)
        if ((Get-HybridInitialCpuYuv -Path $path) -ne 420) { throw "Unrecognized metadata must retain YUV420: $($sample.Name)" }
    }
} finally { Remove-Item -LiteralPath $metadataTemp -Recurse -Force }

# A deterministic approximately 10% final decode sample, with both encoder backends.
$verifyEntries = [System.Collections.Generic.List[object]]::new()
for ($i = 0; $i -lt 243; $i++) {
    $verifyEntries.Add([pscustomobject]@{
        SourcePath = ('page{0:D3}.avif' -f $i)
        EncodedBy = $(if ($i -eq 7) { 'Cpu' } else { 'Gpu' })
    })
}
$samplePaths = [string[]]@(Select-AvifVerificationSamples -Entries $verifyEntries.ToArray())
if ($samplePaths.Count -ne 27 -or @($samplePaths | Select-Object -Unique).Count -ne 27) { throw 'Incorrect sampling rate or duplicate pages' }
foreach ($i in (0..24 | ForEach-Object { $_ * 10 }) + @(242,7)) {
    if ($samplePaths -cnotcontains ('page{0:D3}.avif' -f $i)) { throw "Required sample missing: $i" }
}
if ((@($samplePaths | Where-Object { $_ -eq 'page007.avif' })).Count -ne 1) { throw 'CPU representative was not included exactly once' }
foreach ($count in @(1,2,9,10,11,20)) {
    $short = @($verifyEntries | Select-Object -First $count)
    $paths = [string[]]@(Select-AvifVerificationSamples -Entries $short)
    if ($paths[0] -cne $short[0].SourcePath -or $paths[-1] -cne $short[-1].SourcePath) { throw "Missing first/last for $count pages" }
    if (@($paths | Select-Object -Unique).Count -ne $paths.Count) { throw "Duplicate short sample for $count" }
}
$mixed = @([pscustomobject]@{SourcePath='first.jpg'; EncodedBy=''},
    [pscustomobject]@{SourcePath='already.avif'; EncodedBy=''},
    [pscustomobject]@{SourcePath='last.avif'; EncodedBy='Cpu'})
$mixedPaths = [string[]]@(Select-AvifVerificationSamples -Entries $mixed)
if ($mixedPaths.Count -ne 2 -or $mixedPaths[0] -ne 'already.avif' -or $mixedPaths[1] -ne 'last.avif') { throw 'Existing AVIF and non-AVIF filtering failed' }

# Check the real quality-search/final-validation connection without process mocks.
$tokens=$null; $errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'scripts/Convert-Manga.ps1'),[ref]$tokens,[ref]$errors)
if ($errors) { throw $errors[0] }
$batchNode=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-MangaBatch'},$true)
$finalVerify=@($batchNode.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-CpuVerifyAvifSamples'},$true))
if ($finalVerify.Count -eq 0) { throw 'Final per-volume CPU libavif validation must be retained' }
$sampleCommands=@($batchNode.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Select-AvifVerificationSamples'},$true))
if ($sampleCommands.Count -ne 1) { throw 'Final validation must use sample selection' }
$parallelNode=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ParallelAvif'},$true)
$hybridCalls=@($parallelNode.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-HybridEncode'},$true))
if ($hybridCalls.Count -ne 1) { throw 'Experimental encoding must retain the hybrid scheduler' }

# Optional real libavif regression; no third-party binaries or real book pages in the repo.
if ($Avifenc -and $Avifdec) {
    $validator=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-AvifOutput'},$true)
    . ([scriptblock]::Create($validator.Extent.Text))
    Add-Type -AssemblyName System.Drawing
    $temp=Join-Path ([IO.Path]::GetTempPath()) ('BookConverterIcc_'+[guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($temp)
    try {
        $gray=Join-Path $temp 'gray.jpg'; $color=Join-Path $temp 'color.jpg'
        $graySeed=Join-Path $temp 'gray-seed.png'; $grayAvif=Join-Path $temp 'gray-seed.avif'
        $bitmap=[Drawing.Bitmap]::new(16,16)
        try {
            $bitmap.SetPixel(0,0,[Drawing.Color]::Gray)
            $bitmap.Save($graySeed,[Drawing.Imaging.ImageFormat]::Png)
            $bitmap.SetPixel(0,0,[Drawing.Color]::Red)
            $bitmap.Save($color,[Drawing.Imaging.ImageFormat]::Jpeg)
        } finally { $bitmap.Dispose() }
        # Produce an actual one-component JPEG, not RGB pixels with a gray profile.
        & $Avifenc --yuv 400 $graySeed $grayAvif | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not generate grayscale AVIF fixture' }
        & $Avifdec $grayAvif $gray | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not generate grayscale JPEG fixture' }
        # Synthetic minimal gray monitor ICC with D50 white point and gamma 2.2.
        $icc=[byte[]]::new(192)
        function Set-IccBytes([int]$Offset,[byte[]]$Bytes) { [Array]::Copy($Bytes,0,$icc,$Offset,$Bytes.Length) }
        function Set-IccText([int]$Offset,[string]$Value) { Set-IccBytes $Offset ([Text.Encoding]::ASCII.GetBytes($Value)) }
        function Set-IccInt([int]$Offset,[int]$Value) { Set-IccBytes $Offset ([BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder($Value))) }
        Set-IccInt 0 $icc.Length; Set-IccInt 8 0x02100000
        Set-IccText 12 'mntrGRAYXYZ '; Set-IccText 36 'acsp'; Set-IccInt 68 63190; Set-IccInt 72 65536; Set-IccInt 76 54061
        Set-IccInt 128 2; Set-IccText 132 'wtpt'; Set-IccInt 136 156; Set-IccInt 140 20
        Set-IccText 144 'kTRC'; Set-IccInt 148 176; Set-IccInt 152 14
        Set-IccText 156 'XYZ '; Set-IccInt 164 63190; Set-IccInt 168 65536; Set-IccInt 172 54061
        Set-IccText 176 'curv'; Set-IccInt 184 1; Set-IccBytes 188 ([byte[]](2,51))
        $jpg=[IO.File]::ReadAllBytes($gray)
        $app2=[byte[]](@(255,226,0,($icc.Length+16)) + [Text.Encoding]::ASCII.GetBytes("ICC_PROFILE`0") + @(1,1) + $icc)
        [IO.File]::WriteAllBytes($gray,[byte[]]($jpg[0..1]+$app2+$jpg[2..($jpg.Length-1)]))
        $entries=@(foreach ($path in @($gray,$color)) { [pscustomobject]@{SourcePath=$path; EntryName=([IO.Path]::GetFileNameWithoutExtension($path)+'.avif'); Extension='.jpg'; Length=(Get-Item $path).Length; EncodedBy=''} })
        $result=Invoke-HybridEncode -Entries $entries -Avifenc $Avifenc -GpuQuality 70 -CpuQuality 70 -GpuWorkers 0 -CpuWorkers 2 -TempDir (Join-Path $temp 'work')
        if ($result.CpuPages -ne 2 -or $result.Retries -ne 0 -or $result.CpuAttempts -ne 2) { throw 'Gray and color ICC fixtures must succeed on their first CPU attempt' }
        $grayInfo=(& $Avifdec --info $entries[0].SourcePath | Out-String)
        if ($LASTEXITCODE -ne 0 -or $grayInfo -notmatch 'YUV400' -or $grayInfo -notmatch 'ICC Profile\s*:\s*Present') { throw 'Gray AVIF must decode with ICC retained' }
        $colorInfo=(& $Avifdec --info $entries[1].SourcePath | Out-String)
        if ($LASTEXITCODE -ne 0 -or $colorInfo -notmatch 'YUV420') { throw 'Color AVIF must retain YUV420' }
        Write-Host 'PASS: real libavif gray ICC first-pass selection and color YUV420'
    } finally { Remove-Item -LiteralPath $temp -Recurse -Force }
}
Write-Host 'PASS: deterministic AVIF samples, encoder coverage, quality/final verification integration'
