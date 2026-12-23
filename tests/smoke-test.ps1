$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
    $music = New-Item -ItemType Directory -Path (Join-Path $root 'music') -Force
    $work = New-Item -ItemType Directory -Path (Join-Path $root 'work') -Force
    Copy-Item (Join-Path $PSScriptRoot '../playlist_maker.ps1') $work.FullName
    $script = Join-Path $work.FullName 'playlist_maker.ps1'
    $list = Join-Path $work.FullName 'roadtrip.txt'
    $output = Join-Path $work.FullName 'playlists/roadtrip.m3u8'
    $a = Join-Path $music.FullName 'Night Drive.mp3'
    $b = Join-Path $music.FullName 'Summer Days - Live.flac'
    New-Item -ItemType File -Path $a,$b | Out-Null
    function Run { & $script -MusicFolder $music.FullName -NoParallel @args }
    function Assert-Paths([string[]]$expected) {
        $actual = @(Get-Content -LiteralPath $output | Where-Object { $_ -and -not $_.StartsWith('#') })
        if (($actual -join '|') -cne ($expected -join '|')) { throw "Expected $expected; got $actual" }
    }
    Set-Content -LiteralPath $list -Value @('Night Drive','Missing Track')
    Run
    Assert-Paths @($a)
    Set-Content -LiteralPath $list -Value @('Night Drive','Summer Days')
    Run
    Assert-Paths @($a,$b)
    Set-Content -LiteralPath $list -Value @('Summer Days','Night Drive')
    Run
    Assert-Paths @($b,$a)
    $sub = New-Item -ItemType Directory -Path (Join-Path $music.FullName 'moved')
    $moved = Join-Path $sub.FullName 'Night Drive.mp3'
    Move-Item -LiteralPath $a -Destination $moved
    Run
    Assert-Paths @($b,$moved)
    Set-Content -LiteralPath $output -Value '#EXTM3U'
    Run
    Assert-Paths @($b,$moved)
    Run -Rebuild
    Assert-Paths @($b,$moved)
    Run -NoState
    Assert-Paths @($b,$moved)
    Set-Content -LiteralPath $list -Value 'Missing Track'
    Run
    Assert-Paths @()
    Write-Host 'Smoke tests passed.'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
