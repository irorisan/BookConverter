# Experimental single-page process scheduler. Parent owns both queues and all entry mutations.
function Get-HybridCpuArguments {
    param([int]$Quality, [string]$InputPath, [string]$OutputPath, [ValidateSet(420,400)][int]$Yuv=420)
    foreach ($path in @($InputPath,$OutputPath)) {
        if ($path.Contains('"')) { throw 'Invalid encoder path' }
    }
    return ('--codec aom --yuv {0} --depth 8 -q {1} -s 6 -j 1 "{2}" "{3}"' -f $Yuv,$Quality,$InputPath,$OutputPath)
}


# Read only the ICC header. Do not decode pixels or guess from a filename/color count.
function Test-HybridGrayIccHeader {
    param([byte[]]$Bytes, [int]$Offset=0)
    return ($Bytes.Length -ge ($Offset+40) -and
        [Text.Encoding]::ASCII.GetString($Bytes,$Offset+16,4) -ceq 'GRAY' -and
        [Text.Encoding]::ASCII.GetString($Bytes,$Offset+36,4) -ceq 'acsp')
}

function Get-HybridInitialCpuYuv {
    param([string]$Path)
    $reader=$null
    try {
        $reader=[IO.BinaryReader]::new([IO.File]::OpenRead($Path))
        $stream=$reader.BaseStream
        $first=$reader.ReadBytes(2)
        if ($first.Length -ne 2) { return 420 }
        if ($first[0] -eq 255 -and $first[1] -eq 216) {
            # JPEG ICC_PROFILE is stored in APP2; sequence 1 contains the ICC header.
            while ($stream.Position -lt $stream.Length) {
                if ($reader.ReadByte() -ne 255) { break }
                do { $marker=$reader.ReadByte() } while ($marker -eq 255)
                if ($marker -in @(0,217,218)) { break }
                if ($marker -eq 1 -or ($marker -ge 208 -and $marker -le 215)) { continue }
                $length=256*[int]$reader.ReadByte()+[int]$reader.ReadByte()
                if ($length -lt 2 -or ($stream.Position+$length-2) -gt $stream.Length) { break }
                $end=$stream.Position+$length-2
                if ($marker -eq 226 -and $length -ge 56) {
                    $header=$reader.ReadBytes(54)
                    if ([Text.Encoding]::ASCII.GetString($header,0,12) -ceq "ICC_PROFILE`0" -and $header[12] -eq 1 -and $header[13] -ge 1) {
                        if (Test-HybridGrayIccHeader -Bytes $header -Offset 14) { return 400 }
                        return 420
                    }
                }
                $stream.Position=$end
            }
        } elseif ($first[0] -eq 137 -and $first[1] -eq 80 -and
            [BitConverter]::ToString($reader.ReadBytes(6)) -ceq '4E-47-0D-0A-1A-0A') {
            # PNG iCCP precedes IDAT. Bound metadata reads and inflate just the ICC header.
            while (($stream.Length-$stream.Position) -ge 12) {
                $raw=$reader.ReadBytes(4)
                $length=[long]$raw[0]*16777216+[long]$raw[1]*65536+[long]$raw[2]*256+$raw[3]
                $type=[Text.Encoding]::ASCII.GetString($reader.ReadBytes(4))
                if ($length -gt ($stream.Length-$stream.Position-4)) { break }
                if ($type -ceq 'IDAT' -or $type -ceq 'IEND') { break }
                if ($type -ceq 'iCCP') {
                    if ($length -lt 4 -or $length -gt 1MB) { break }
                    $body=$reader.ReadBytes([int]$length)
                    $nul=[Array]::IndexOf($body,[byte]0)
                    if ($nul -lt 1 -or $nul -gt 79 -or ($nul+2) -ge $body.Length -or $body[$nul+1] -ne 0) { break }
                    $compressed=[IO.MemoryStream]::new($body,$nul+2,$body.Length-$nul-2)
                    try {
                        $zlib=[IO.Compression.ZLibStream]::new($compressed,[IO.Compression.CompressionMode]::Decompress)
                        try {
                            $profile=[byte[]]::new(40)
                            $zlib.ReadExactly($profile,0,$profile.Length)
                            if (Test-HybridGrayIccHeader -Bytes $profile) { return 400 }
                        } finally { $zlib.Dispose() }
                    } finally { $compressed.Dispose() }
                    break
                }
                $stream.Position += $length+4
            }
        }
    } catch {
        # Unrecognized or damaged metadata falls back to the existing encoder diagnostics.
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
    }
    return 420
}

function Get-HybridCpuRetryYuv {
    param([int]$Yuv, [int]$ExitCode, [string]$Diagnostic)
    if ($Yuv -eq 420 -and $ExitCode -ne 0 -and
        $Diagnostic -match 'gray ICC profile which is incompatible with the requested output format YUV \(color\)') {
        return 400
    }
    return $Yuv
}

function Test-HybridAvifenc {
    param([string]$Path)
    $help = & $Path --help 2>&1 | Out-String
    if ($help -notmatch '(?i)aom' -or $help -notmatch '--codec' -or $help -notmatch '--yuv' -or
        $help -notmatch '--depth' -or $help -notmatch '(?m)\s-q[, ]' -or $help -notmatch '(?m)\s-j[, ]') {
        throw 'avifenc must support AOM, --codec, --yuv, --depth, -q quality and -j jobs. Check --help.'
    }
    return $help
}

function Invoke-HybridEncode {
    param(
        [Parameter(Mandatory=$true)][object[]]$Entries,
        [string]$FFmpeg, [string]$Avifenc, [string]$Decoder,
        [ValidateRange(30,95)][int]$GpuQuality,
        [ValidateRange(0,100)][int]$CpuQuality,
        [ValidateRange(0,12)][int]$GpuWorkers=12,
        [ValidateRange(0,8)][int]$CpuWorkers=4,
        [Parameter(Mandatory=$true)][string]$TempDir,
        [string]$CancelFile,
        [ValidateRange(1,86400)][int]$TimeoutSeconds=300,
        [switch]$TrackProgress
    )
    if ($GpuWorkers + $CpuWorkers -eq 0) { throw 'No workers configured' }
    # Never remove a caller-owned directory during error cleanup.
    if (Test-Path -LiteralPath $TempDir) { throw "Work directory already exists: $TempDir" }
    New-Item -ItemType Directory -Path $TempDir | Out-Null
    $pending = [System.Collections.Generic.Queue[object]]::new()
    $fallback = [System.Collections.Generic.Queue[object]]::new()
    $ready=@{Gpu=[System.Collections.Generic.Queue[object]]::new(); Cpu=[System.Collections.Generic.Queue[object]]::new()}
    $running = [System.Collections.Generic.List[object]]::new()
    $stats = [ordered]@{ GpuPages=0; CpuPages=0; GpuAttempts=0; CpuAttempts=0;
        GpuSeconds=0.0; CpuSeconds=0.0; Errors=0; Retries=0;
        PeakGpu=0; PeakCpu=0; PeakTotal=0; GpuQuality=$GpuQuality; GpuCq=(Convert-GpuQualityToCq $GpuQuality); CpuQuality=$CpuQuality }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $success = $false
    $cpuLimit = $CpuWorkers
    $progressActivity = 'AVIF本変換（GPU/CPU）'
    $lastProgressMilliseconds = -1000.0
    try {
        if ($TrackProgress) { Write-MangaPageProgress -Completed 0 -Total $Entries.Count -Activity $progressActivity -Workers ($GpuWorkers + $CpuWorkers) }
        for ($i=0; $i -lt $Entries.Count; $i++) {
            $pending.Enqueue([pscustomobject]@{Entry=$Entries[$i]; Index=$i; Backend=''; Attempts=0; InputPath=$null; OutputPath=(Join-Path $TempDir ('page_{0:D6}.avif' -f $i)); Staged=$null; Process=$null; Started=0.0; Preparing=$false; CpuYuv=420; CpuYuvChecked=$false; DiagnosticTask=$null})
        }
        while ($pending.Count + $fallback.Count + $ready.Gpu.Count + $ready.Cpu.Count + $running.Count -gt 0) {
            if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) { throw 'Conversion cancelled' }
            # Reap before dispatch: retry and fallback always respect the same process caps.
            for ($i=$running.Count-1; $i -ge 0; $i--) {
                $job = $running[$i]
                $elapsed = $timer.Elapsed.TotalSeconds - $job.Started
                $timedOut = $elapsed -gt $TimeoutSeconds
                if (-not $job.Process.HasExited -and -not $timedOut) { continue }
                if ($timedOut -and -not $job.Process.HasExited) { $job.Process.Kill(); $job.Process.WaitForExit() }
                $code = $job.Process.ExitCode
                $diagnostic = if ($null -ne $job.DiagnosticTask) { $job.DiagnosticTask.GetAwaiter().GetResult().Trim() } else { '' }
                $job.DiagnosticTask=$null
                $job.Process.Dispose(); $job.Process=$null
                $running.RemoveAt($i)
                $stats[$job.Backend+'Seconds'] += $elapsed
                if ($job.Preparing) {
                    if ($timedOut -or $code -ne 0 -or -not (Test-Path -LiteralPath $job.InputPath)) {
                        $stats.Errors++
                        throw "WebP decode failed: $($job.Entry.EntryName)"
                    }
                    $job.Preparing=$false; $job.Attempts--
                    $stats[$job.Backend+'Attempts']--
                    $ready[$job.Backend].Enqueue($job)
                    continue
                }
                $valid = $false
                if (-not $timedOut -and $code -eq 0) {
                    try {
                        Test-AvifOutput -Path $job.OutputPath
                        if ($job.Backend -eq 'Gpu' -and -not (Test-GpuAvifEvenDimensions -Path $job.OutputPath)) {
                            throw 'GPU AVIF spatial extents must have positive even dimensions'
                        }
                        $valid=$true
                    } catch {
                        $diagnostic=$_.Exception.Message
                        $valid=$false
                    }
                }
                if ($valid) {
                    $job.Entry.SourcePath=$job.OutputPath
                    $job.Entry.Length=[long](Get-Item -LiteralPath $job.OutputPath).Length
                    $job.Entry | Add-Member -NotePropertyName EncodedBy -NotePropertyValue $job.Backend -Force
                    $stats[$job.Backend+'Pages']++
                    if ($TrackProgress) {
                        $completedPages = $stats.GpuPages + $stats.CpuPages
                        $nowMilliseconds = $timer.Elapsed.TotalMilliseconds
                        if (($nowMilliseconds - $lastProgressMilliseconds) -ge 150 -or $completedPages -eq $Entries.Count) {
                            Write-MangaPageProgress -Completed $completedPages -Total $Entries.Count -Activity $progressActivity -Workers ($GpuWorkers + $CpuWorkers)
                            $lastProgressMilliseconds = $nowMilliseconds
                        }
                    }
                    Remove-Item -LiteralPath $job.Staged -Force -ErrorAction SilentlyContinue
                    if ($job.InputPath -ne $job.Staged) { Remove-Item -LiteralPath $job.InputPath -Force -ErrorAction SilentlyContinue }
                } else {
                    $stats.Errors++
                    Remove-Item -LiteralPath $job.OutputPath -Force -ErrorAction SilentlyContinue
                    if ($job.Backend -eq 'Gpu') {
                        Write-Warning "GPU failed; CPU fallback: $($job.Entry.EntryName) (code $code, timeout $timedOut) $diagnostic"
                        $job.Attempts=0
                        $fallback.Enqueue($job)
                        $cpuLimit=[Math]::Max(1,$CpuWorkers)
                        $stats.Retries++
                    } else {
                        $retryYuv = Get-HybridCpuRetryYuv -Yuv $job.CpuYuv -ExitCode $code -Diagnostic $diagnostic
                        if (-not $timedOut -and $retryYuv -ne $job.CpuYuv) {
                            $job.CpuYuv=$retryYuv
                            $fallback.Enqueue($job); $stats.Retries++
                            Write-Warning "CPU retry (gray ICC, YUV400): $($job.Entry.EntryName)"
                        } elseif ($job.Attempts -lt 2) {
                            $fallback.Enqueue($job); $stats.Retries++
                            Write-Warning "CPU retry: $($job.Entry.EntryName)"
                        } else { throw "CPU encode failed after retry: $($job.Entry.EntryName) (code $code, timeout $timedOut) $diagnostic" }
                    }
                }
            }
            # GPU gets the shared FIFO first. CPU cannot reserve a fixed proportion of pages.
            foreach ($backend in @('Gpu','Cpu')) {
                $limit = if ($backend -eq 'Gpu') { $GpuWorkers } else { $cpuLimit }
                $active = @($running | Where-Object { $_.Backend -eq $backend }).Count
                while ($active -lt $limit) {
                    $job=$null
                    if ($ready[$backend].Count -gt 0) { $job=$ready[$backend].Dequeue() }
                    elseif ($backend -eq 'Cpu' -and $fallback.Count -gt 0) { $job=$fallback.Dequeue() }
                    elseif ($pending.Count -gt 0 -and ($backend -eq 'Gpu' -or $GpuWorkers -eq 0 -or $pending.Count -gt $GpuWorkers)) {
                        $job=$pending.Dequeue()
                    }
                    if ($null -eq $job) { break }
                    $job.Backend=$backend; $job.Attempts++
                    $stats[$backend+'Attempts']++
                    $job.Started=$timer.Elapsed.TotalSeconds
                    $p=$null
                    try {
                        if (-not $job.InputPath) {
                            $job.Staged=Join-Path $TempDir ('page_{0:D6}{1}' -f $job.Index,$job.Entry.Extension)
                            Copy-Item -LiteralPath $job.Entry.SourcePath -Destination $job.Staged
                            $job.InputPath=$job.Staged
                            if ($job.Entry.Extension -eq '.webp') {
                                if (-not $Decoder) { throw 'WebP requires dwebp' }
                                $job.InputPath=[IO.Path]::ChangeExtension($job.Staged,'.png')
                                $job.Preparing=$true
                            }
                        }
                        if ($backend -eq 'Cpu' -and -not $job.Preparing -and -not $job.CpuYuvChecked) {
                            $job.CpuYuv=Get-HybridInitialCpuYuv -Path $job.InputPath
                            $job.CpuYuvChecked=$true
                        }
                        $info=New-Object Diagnostics.ProcessStartInfo
                        $info.FileName=if ($backend -eq 'Gpu') { $FFmpeg } else { $Avifenc }
                        $info.Arguments=if ($backend -eq 'Gpu') {
                            Get-GpuEncodeArguments -Quality $GpuQuality -InputPath $job.InputPath -OutputPath $job.OutputPath
                        } else { Get-HybridCpuArguments -Quality $CpuQuality -InputPath $job.InputPath -OutputPath $job.OutputPath -Yuv $job.CpuYuv }
                        if ($job.Preparing) {
                            $info.FileName=$Decoder
                            $info.Arguments='-quiet "{0}" -o "{1}"' -f $job.Staged,$job.InputPath
                        }
                        $info.UseShellExecute=$false; $info.CreateNoWindow=$true
                        $info.RedirectStandardError=($backend -eq 'Cpu' -and -not $job.Preparing)
                        $p=New-Object Diagnostics.Process; $p.StartInfo=$info
                        if (-not $p.Start()) { throw 'Encoder start failed' }
                        if ($info.RedirectStandardError) { $job.DiagnosticTask=$p.StandardError.ReadToEndAsync() }
                        $job.Process=$p; $running.Add($job); $p=$null
                        $active++
                        $stats['Peak'+$backend]=[Math]::Max($stats['Peak'+$backend],$active)
                        $stats.PeakTotal=[Math]::Max($stats.PeakTotal,$running.Count)
                    } catch {
                        if ($p) { $p.Dispose() }
                        $stats.Errors++
                        if ($backend -eq 'Gpu') {
                            Write-Warning "GPU launch failed; CPU fallback: $($job.Entry.EntryName) / $_"
                            $job.Attempts=0; $fallback.Enqueue($job); $cpuLimit=[Math]::Max(1,$CpuWorkers); $stats.Retries++
                        } elseif ($job.Attempts -lt 2) { $fallback.Enqueue($job); $stats.Retries++ }
                        else { throw }
                    }
                }
            }
            if ($running.Count -gt 0) { Start-Sleep -Milliseconds 10 }
        }
        $success=$true
    } catch {
        $_.Exception.Data['HybridMetrics']=$stats
        throw
    } finally {
        foreach ($job in $running) {
            $stats[$job.Backend+'Seconds'] += $timer.Elapsed.TotalSeconds-$job.Started
            try { if (-not $job.Process.HasExited) { $job.Process.Kill(); $job.Process.WaitForExit() } }
            catch { Write-Warning "Encoder cleanup: $_" }
            finally { $job.Process.Dispose() }
        }
        $timer.Stop()
        $stats.Seconds=$timer.Elapsed.TotalSeconds
        $stats.GpuIdleSlotSeconds=[Math]::Max(0.0,$GpuWorkers*$stats.Seconds-$stats.GpuSeconds)
        $stats.CpuIdleSlotSeconds=[Math]::Max(0.0,$cpuLimit*$stats.Seconds-$stats.CpuSeconds)
        $stats.GpuAverageSeconds=if ($stats.GpuAttempts) { $stats.GpuSeconds/$stats.GpuAttempts } else { 0 }
        $stats.CpuAverageSeconds=if ($stats.CpuAttempts) { $stats.CpuSeconds/$stats.CpuAttempts } else { 0 }
        $stats.PagesPerSecond=($stats.GpuPages+$stats.CpuPages)/[Math]::Max(0.000001,$stats.Seconds)
        if (-not $success) { Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue }
        if ($TrackProgress) { Write-MangaPageProgress -Activity $progressActivity -Done }
    }
    return [pscustomobject]$stats
}
