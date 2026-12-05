#requires -Version 7.6
param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('Manga','Magazine','Split')]
    [string]$Mode,
    [Parameter(Position=0,ValueFromRemainingArguments=$true)]
    [string[]]$DroppedPaths
)
$ErrorActionPreference='Stop'
try {
    . (Join-Path $PSScriptRoot 'BookConverter-Runtime.ps1')
    Assert-BookConverterRuntime
    $terminal=Get-Command wt.exe -CommandType Application -ErrorAction SilentlyContinue
    if($null -eq $terminal){
        throw 'Windows Terminal（wt.exe）が見つかりません。Windows Terminalをインストールし、Windowsの設定でwt.exeのアプリ実行エイリアスを有効にしてください。'
    }
    $scriptFile=if($Mode -eq 'Split'){'MangaSplit.ps1'}else{'Convert-Manga.ps1'}
    $main=Join-Path $PSScriptRoot $scriptFile
    if(-not (Test-Path -LiteralPath $main -PathType Leaf)){
        throw "実行スクリプトがありません: $main"
    }
    . (Join-Path $PSScriptRoot 'BookConverter-TerminalLaunch.ps1')

    # Resolve even when this launcher is invoked directly.
    # WT must receive the exact executable, independent of its default profile.
    $runtime=Resolve-BookConverterPowerShell
    $launch=New-BookConverterTerminalLaunch -MainScript $main -PowerShellPath $runtime.Path `
        -Mode $Mode -DroppedPaths $DroppedPaths
    $info=[Diagnostics.ProcessStartInfo]::new()
    $info.FileName=$terminal.Source
    $info.UseShellExecute=$false
    $info.WorkingDirectory=(Split-Path $PSScriptRoot -Parent)
    foreach($argument in $launch.Arguments){[void]$info.ArgumentList.Add($argument)}
    $process=[Diagnostics.Process]::Start($info)
    if($null -eq $process){throw 'Windows Terminalを起動できませんでした。'}
    $process.Dispose()
}
catch {
    [Console]::Error.WriteLine(('BookConverter Windows Terminal起動エラー: {0}' -f $_.Exception.Message))
    exit 1
}
