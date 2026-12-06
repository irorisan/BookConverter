# The hard size cap is distinct from encoder/cancellation failures.
function New-MangaCapacityException {
    param([string]$Message)
    $exception=[InvalidOperationException]::new($Message)
    $exception.Data['MangaCapacityExceeded']=$true
    return $exception
}

function Get-MangaResizeFilter {
    param([int]$ShortEdge,[int]$LongEdge)
    # Position the bounds by orientation and never enlarge an input.
    return "scale=w='min(iw,if(gte(iw,ih),$LongEdge,$ShortEdge))':h='min(ih,if(gte(iw,ih),$ShortEdge,$LongEdge))':force_original_aspect_ratio=decrease:flags=lanczos,setsar=1"
}

function New-MangaResizedEntries {
    param(
        [Collections.Generic.List[object]]$Entries,[string]$Encoder,[string]$TempDir,
        [int]$ShortEdge,[int]$LongEdge,[int]$Workers=4,[string]$CancelFile,[int]$TimeoutSeconds=300
    )
    $copies=Copy-VolumeEntries -Entries $Entries
    $pending=@($copies | Where-Object {$_.NeedsConversion})
    if ($pending.Count -eq 0) { throw (New-MangaCapacityException '70MiB exceeded; no convertible images to resize') }
    [void][IO.Directory]::CreateDirectory($TempDir)
    $filter=Get-MangaResizeFilter -ShortEdge $ShortEdge -LongEdge $LongEdge
    $running=[Collections.Generic.List[object]]::new()
    $next=0;$finished=0
    try {
        while ($finished -lt $pending.Count) {
            if ($CancelFile -and (Test-Path -LiteralPath $CancelFile)) {throw 'Resize cancelled'}
            while ($next -lt $pending.Count -and $running.Count -lt $Workers) {
                $entry=$pending[$next]
                $dest=Join-Path $TempDir ('resize_{0:D6}.png' -f $next)
                $info=[Diagnostics.ProcessStartInfo]::new()
                $info.FileName=$Encoder
                $info.UseShellExecute=$false
                $info.CreateNoWindow=$true
                $info.RedirectStandardError=$true
                foreach ($arg in @('-hide_banner','-loglevel','error','-nostdin','-xerror','-threads','1','-i',[string]$entry.SourcePath,
                    '-map','0:v:0','-filter_threads','1','-vf',$filter,'-frames:v','1','-c:v','png','-threads','1','-compression_level','1','-f','image2','-update','1',$dest)) {
                    $info.ArgumentList.Add($arg)
                }
                $process=[Diagnostics.Process]::new()
                $process.StartInfo=$info
                try {
                    if (-not $process.Start()) {throw 'FFmpeg resize could not start'}
                    $diagnostic=$process.StandardError.ReadToEndAsync()
                    $running.Add([pscustomobject]@{Process=$process;Diagnostic=$diagnostic;Entry=$entry;Destination=$dest;Timer=[Diagnostics.Stopwatch]::StartNew()})
                } catch {
                    try {if (-not $process.HasExited) {$process.Kill($true);$process.WaitForExit()}} catch {}
                    $process.Dispose()
                    throw
                }
                $next++
            }
            for ($i=$running.Count-1;$i -ge 0;$i--) {
                $job=$running[$i]
                if (-not $job.Process.HasExited) {
                    if ($job.Timer.Elapsed.TotalSeconds -gt $TimeoutSeconds) {throw "Resize timeout: $($job.Entry.EntryName)"}
                    continue
                }
                $diagnostic=$job.Diagnostic.GetAwaiter().GetResult()
                if ($job.Process.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $job.Destination -PathType Leaf)) {
                    throw "Resize failed: $($job.Entry.EntryName) / $diagnostic"
                }
                $job.Entry.SourcePath=$job.Destination
                $job.Entry.Extension='.png'
                $job.Entry.Length=[long](Get-Item -LiteralPath $job.Destination).Length
                if ($job.Entry.Length -le 0) {throw "Empty resized image: $($job.Entry.EntryName)"}
                $job.Process.Dispose()
                $running.RemoveAt($i)
                $finished++
                Write-MangaPageProgress -Completed $finished -Total $pending.Count -Activity '画像縮小'
            }
            if ($finished -lt $pending.Count) {Start-Sleep -Milliseconds 20}
        }
    } finally {
        foreach ($job in $running) {
            try {if (-not $job.Process.HasExited) {$job.Process.Kill($true);$job.Process.WaitForExit()}}
            finally {$job.Process.Dispose()}
        }
        Write-MangaPageProgress -Activity '画像縮小' -Done
    }
    return ,$copies
}

function Invoke-MangaSizeFallback {
    param(
        [Collections.Generic.List[object]]$Entries,[string]$Encoder,[string]$ScratchDir,[string]$OutputName,
        [int]$ResizeWorkers=4,[string]$CancelFile,[int]$TimeoutSeconds=300,[scriptblock]$Convert
    )
    foreach ($short in @(0,2000,1600)) {
        $sources=$Entries
        $passDir=$ScratchDir
        if ($short -gt 0) {
            $long=[int]($short*1.5)
            Write-Warning "容量超過: 短辺$short / 長辺 $long px を上限に縮小して再探索します。"
            Write-MangaStage -Name $OutputName -Stage "画像縮小 ($short x $long px)"
            $sources=New-MangaResizedEntries -Entries $Entries -Encoder $Encoder -TempDir (Join-Path $ScratchDir "resize_$short") -ShortEdge $short -LongEdge $long -Workers $ResizeWorkers -CancelFile $CancelFile -TimeoutSeconds $TimeoutSeconds
            $passDir=Join-Path $ScratchDir "autotune_$short"
        }
        try {
            $result=& $Convert $sources $passDir
            $result | Add-Member -NotePropertyName RecoveryEntries -NotePropertyValue $sources -Force
            return $result
        } catch {
            if (-not $_.Exception.Data.Contains('MangaCapacityExceeded') -or $short -eq 1600) {throw}
            Write-Warning $_.Exception.Message
        }
    }
}
