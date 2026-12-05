# Shared runtime policy. ASCII and PowerShell 5.1 syntax: detection only on 5.1.
function Test-BookConverterRuntime {
    param([string]$Version,[string]$Edition,[string]$Platform)
    $parsed=$null
    return ($Edition -eq 'Core' -and $Platform -eq 'Win32NT' -and
        [version]::TryParse($Version,[ref]$parsed) -and
        $parsed.Major -eq 7 -and $parsed.Minor -ge 6)
}

function Assert-BookConverterRuntime {
    if (-not (Test-BookConverterRuntime -Version $PSVersionTable.PSVersion.ToString() -Edition $PSVersionTable.PSEdition -Platform ([Environment]::OSVersion.Platform.ToString()))) {
        throw 'BookConverter requires Windows and stable PowerShell 7.6+ (7.x). 5.x, <=7.5, 8.x and Preview/RC are unsupported.'
    }
}

function Select-BookConverterPowerShell {
    param([object[]]$Candidates)
    $Candidates | Where-Object {
        Test-BookConverterRuntime -Version $_.Version -Edition $_.Edition -Platform $_.Platform
    } | Sort-Object @{Expression={[version]$_.Version};Descending=$true},Path | Select-Object -First 1
}

function Get-BookConverterPowerShellPaths {
    $paths=New-Object 'System.Collections.Generic.List[string]'
    $paths.Add((Join-Path $PSHOME 'pwsh.exe'))
    foreach($base in @($env:ProgramFiles,[Environment]::GetEnvironmentVariable('ProgramFiles(x86)'),$env:ProgramW6432)){
        if([string]::IsNullOrWhiteSpace($base)){continue}
        $directory=Join-Path $base 'PowerShell'
        foreach($folder in @(Get-ChildItem -LiteralPath $directory -Directory -ErrorAction SilentlyContinue)){
            $paths.Add((Join-Path $folder.FullName 'pwsh.exe'))
        }
    }
    foreach($registry in @(
        'HKLM:\SOFTWARE\Microsoft\PowerShellCore\InstalledVersions',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\PowerShellCore\InstalledVersions',
        'HKCU:\SOFTWARE\Microsoft\PowerShellCore\InstalledVersions'
    )){
        foreach($key in @(Get-ChildItem -LiteralPath $registry -ErrorAction SilentlyContinue)){
            $location=(Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue).InstallLocation
            if($location){$paths.Add((Join-Path $location 'pwsh.exe'))}
        }
    }
    foreach($directory in @($env:PATH -split ';')){
        $directory=$directory.Trim().Trim('"')
        if($directory){$paths.Add((Join-Path $directory 'pwsh.exe'))}
    }
    $paths | Sort-Object -Unique
}

function Get-BookConverterPowerShellInfo {
    param([Parameter(Mandatory=$true)][string]$Path,[int]$TimeoutMilliseconds=10000)
    $process=$null
    try {
        if(-not [IO.Path]::IsPathRooted($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)){return}
        $path=(Get-Item -LiteralPath $Path -ErrorAction Stop).FullName
        # Constant code: no candidate path or external string is evaluated.
        $probe='[pscustomobject]@{Version=$PSVersionTable.PSVersion.ToString();Edition=$PSVersionTable.PSEdition;Platform=[Environment]::OSVersion.Platform.ToString()} | ConvertTo-Json -Compress'
        $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probe))
        $info=New-Object Diagnostics.ProcessStartInfo
        $info.FileName=$path
        $info.Arguments='-NoLogo -NoProfile -NonInteractive -EncodedCommand '+$encoded
        $info.UseShellExecute=$false
        $info.CreateNoWindow=$true
        $info.RedirectStandardOutput=$true
        $info.RedirectStandardError=$true
        $process=[Diagnostics.Process]::Start($info)
        $stdout=$process.StandardOutput.ReadToEndAsync()
        $stderr=$process.StandardError.ReadToEndAsync()
        if(-not $process.WaitForExit($TimeoutMilliseconds)){
            $process.Kill()
            return
        }
        if($process.ExitCode -ne 0){return}
        $data=$stdout.GetAwaiter().GetResult() | ConvertFrom-Json -ErrorAction Stop
        [pscustomobject]@{Path=$path;Version=[string]$data.Version;Edition=[string]$data.Edition;Platform=[string]$data.Platform}
    } catch {
        # Stale PATH entries, broken installs and disabled Store aliases are skipped.
        return
    } finally {
        if($null -ne $process){$process.Dispose()}
    }
}

function Resolve-BookConverterPowerShell {
    param([string[]]$CandidatePaths)
    if(-not [string]::IsNullOrWhiteSpace($env:BOOKCONVERTER_PWSH)){
        $explicit=Get-BookConverterPowerShellInfo -Path $env:BOOKCONVERTER_PWSH
        $selected=Select-BookConverterPowerShell @($explicit | Where-Object {$null -ne $_})
        if($null -eq $selected){throw 'BOOKCONVERTER_PWSH must be an absolute path to a working stable Windows PowerShell 7.6+ (7.x) pwsh.exe.'}
        return $selected
    }
    if(-not $PSBoundParameters.ContainsKey('CandidatePaths')){$CandidatePaths=@(Get-BookConverterPowerShellPaths)}
    $candidates=@(foreach($path in @($CandidatePaths | Sort-Object -Unique)){
        Get-BookConverterPowerShellInfo -Path $path
    })
    $selected=Select-BookConverterPowerShell $candidates
    if($null -eq $selected){
        throw 'No supported PowerShell found. Install stable PowerShell 7.6 LTS or newer 7.x. Preview/RC, <=7.5 and 8.x are excluded. For a ZIP installation set BOOKCONVERTER_PWSH to the absolute pwsh.exe path.'
    }
    return $selected
}
