<#
.SYNOPSIS
    playlist_maker.ps1 - build .m3u8 playlists from every .txt file in this folder.

.DESCRIPTION
    Each *.txt file next to this script (except README.txt) is one playlist. Filename (without
    extension) = playlist name. Songs = one per line; '#' = comment.

    Matching per song (in order):
      1. Exact filename match  ("90210" -> "90210.mp3", or .flac/.m4a/...)
      2. Any audio file whose name CONTAINS the query  -> reported as "not exact"
      3. Otherwise                                          -> reported as missing

    Incremental updates:
      - Songs already resolved keep their path (state file) - never re-matched.
      - New songs are appended if the existing .m3u8 is an unchanged prefix of
        the new playlist; otherwise the playlist is rebuilt.
      - Unchanged playlists are skipped in milliseconds via _state.json.

.PARAMETER Rebuild
    Delete _state.json first and force a full rescan of everything.

.PARAMETER NoState
    Ignore/don't write _state.json (full rescan every run).

.PARAMETER NoParallel
    Disable the parallel contains-scan.

.PARAMETER MusicFolder
    Music library path. Defaults to the current Windows user's Music folder.

.PARAMETER PlaylistFolder
    Output directory. Defaults to the playlists subfolder beside the script.
#>
param(
    [switch]$Rebuild,
    [switch]$NoState,
    [switch]$NoParallel,
    [string]$MusicFolder = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyMusic),
    [string]$PlaylistFolder = "playlists"
)

$ErrorActionPreference = 'Stop'

# Defaults to the signed-in user's Music folder; use -MusicFolder to override.
if ([string]::IsNullOrWhiteSpace($MusicFolder)) {
    $MusicFolder = Join-Path $env:USERPROFILE "Music"
}

$StateFile = "_state.json"

$AudioExts = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@('.mp3','.m4a','.flac','.ogg','.opus','.wav','.wma','.aac','.aiff','.alac'),
    [System.StringComparer]::OrdinalIgnoreCase
)

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not [IO.Path]::IsPathRooted($PlaylistFolder)) { $PlaylistFolder = Join-Path $scriptDir $PlaylistFolder }
if (-not [IO.Path]::IsPathRooted($StateFile))      { $StateFile      = Join-Path $scriptDir $StateFile }

# ---------- helpers ----------

function Get-StringHash {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-','').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-SongSearchName {
    param([string]$Song)
    # Strip only a supported audio extension; keep dots in song titles.
    $name = $Song.Trim()
    $lastDot = $name.LastIndexOf('.')
    if ($lastDot -gt 0 -and $AudioExts.Contains($name.Substring($lastDot))) {
        $name = $name.Substring(0, $lastDot).Trim()
    }
    return $name
}

function Get-ExtinfForPath {
    param([string]$Path)
    "#EXTINF:-1,$([IO.Path]::GetFileNameWithoutExtension($Path))"
}

function Read-PlaylistEntries {
    param([string]$Path)
    $list = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $Path)) { return ,$list }
    $lines = [IO.File]::ReadAllLines($Path)
    $extinf = $null
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.StartsWith('#EXTINF')) { $extinf = $line; continue }
        if ($line.StartsWith('#')) { continue }
        $list.Add([pscustomobject]@{ Extinf = $extinf; Path = $line })
        $extinf = $null
    }
    return ,$list
}

function Write-PlaylistFull {
    param([string]$Path, [System.Collections.Generic.List[object]]$Entries)
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('#EXTM3U')
    foreach ($e in $Entries) {
        [void]$sb.AppendLine($e.Extinf)
        [void]$sb.AppendLine($e.Path)
    }
    [IO.File]::WriteAllText($Path, $sb.ToString(), [Text.UTF8Encoding]::new($false))
}

function Add-PlaylistEntries {
    param([string]$Path, [System.Collections.Generic.List[object]]$Entries)
    $sb = [System.Text.StringBuilder]::new()
    foreach ($e in $Entries) {
        [void]$sb.AppendLine($e.Extinf)
        [void]$sb.AppendLine($e.Path)
    }
    [IO.File]::AppendAllText($Path, $sb.ToString(), [Text.UTF8Encoding]::new($false))
}

function Test-PlaylistPrefix {
    param([System.Collections.Generic.List[object]]$Existing,
          [System.Collections.Generic.List[object]]$Target)
    if ($Existing.Count -gt $Target.Count) { return $false }
    for ($i = 0; $i -lt $Existing.Count; $i++) {
        if ($Existing[$i].Path   -ne $Target[$i].Path)   { return $false }
        if ($Existing[$i].Extinf -ne $Target[$i].Extinf) { return $false }
    }
    return $true
}

function Split-IntoChunks {
    param([System.Collections.Generic.List[string]]$Items, [int]$N)
    $result = [System.Collections.Generic.List[object]]::new()
    if ($Items.Count -eq 0) { return ,$result }
    $perChunk = [Math]::Max(1, [int][Math]::Ceiling($Items.Count / $N))
    for ($i = 0; $i -lt $Items.Count; $i += $perChunk) {
        $chunk = [System.Collections.Generic.List[string]]::new()
        $end = [Math]::Min($i + $perChunk, $Items.Count)
        for ($j = $i; $j -lt $end; $j++) { $chunk.Add($Items[$j]) }
        $result.Add($chunk)
    }
    return ,$result
}

function Find-ContainsMatchesParallel {
    param(
        [System.Collections.Generic.List[string]]$Needles,
        [string[]]$NamesLow,
        [string[]]$Paths,
        [hashtable]$SearchNames
    )
    $results = @{}
    $maxThreads = [Math]::Max(1, [Math]::Min([Environment]::ProcessorCount, $Needles.Count))
    $chunks = Split-IntoChunks -Items $Needles -N $maxThreads

    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new('__NamesLow', $NamesLow, ''))
    $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new('__Paths',    $Paths,    ''))
    $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new('__SearchNames', $SearchNames, ''))

    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $maxThreads, $iss, $Host)
    $pool.Open()

    try {
        $jobs = [System.Collections.Generic.List[object]]::new()
        foreach ($chunk in $chunks) {
            $ps = [System.Management.Automation.PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript({
                param($chunk)
                $out = [System.Collections.Generic.List[object]]::new()
                foreach ($needle in $chunk) {
                    $lower = $__SearchNames[$needle]
                    $foundPath = $null
                    for ($i = 0; $i -lt $__NamesLow.Length; $i++) {
                        if ($lower -and $__NamesLow[$i].Contains($lower)) {
                            $foundPath = $__Paths[$i]
                            break
                        }
                    }
                    $out.Add([pscustomobject]@{ Song = $needle; Path = $foundPath })
                }
                return $out
            }).AddArgument($chunk)
            $jobs.Add([pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() })
        }

        foreach ($job in $jobs) {
            try {
                $r = $job.PS.EndInvoke($job.Handle)
                foreach ($item in $r) {
                    if ($null -ne $item -and $null -ne $item.Song) {
                        $results[[string]$item.Song] = $item.Path
                    }
                }
            } catch {
                Write-Host "    parallel match error: $($_.Exception.Message)" -ForegroundColor Yellow
            } finally {
                $job.PS.Dispose()
            }
        }
    } finally {
        $pool.Close()
        $pool.Dispose()
    }
    return $results
}

# ---------- sanity checks ----------

if (-not (Test-Path -LiteralPath $MusicFolder -PathType Container)) {
    Write-Host "Music folder not found: $MusicFolder" -ForegroundColor Red
    Write-Host "Run with -MusicFolder followed by the correct folder path." -ForegroundColor Yellow
    exit 1
}
$MusicFolder = (Get-Item -LiteralPath $MusicFolder).FullName
if (-not (Test-Path -LiteralPath $PlaylistFolder)) {
    New-Item -ItemType Directory -Path $PlaylistFolder | Out-Null
}

# ---------- state ----------

$state = $null
if ($Rebuild -and -not $NoState -and (Test-Path -LiteralPath $StateFile)) {
    Remove-Item -LiteralPath $StateFile -Force
}
if (-not $NoState -and (Test-Path -LiteralPath $StateFile)) {
    try {
        $state = Get-Content -LiteralPath $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Host "State file unreadable, starting fresh: $($_.Exception.Message)" -ForegroundColor Yellow
        $state = $null
    }
}
if ($state -and ($null -eq $state.musicScan -or $null -eq $state.playlists -or $state.version -ne 2)) {
    Write-Host "Invalid or incompatible state file; starting fresh." -ForegroundColor Yellow
    $state = $null
}
if ($state -and $state.musicScan -and $state.musicScan.folder -ne $MusicFolder) {
    Write-Host "Music folder changed since last run - clearing state." -ForegroundColor Yellow
    $state = $null
}

# ---------- scan music folder once ----------

Write-Host "Scanning $MusicFolder ..." -NoNewline
$files = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
# Always initialize and populate the filename index, even when cached
# state says the library has not changed. Store paths directly.
$audioByName = @{}
foreach ($f in (Get-ChildItem -LiteralPath $MusicFolder -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $AudioExts.Contains($_.Extension) } | Sort-Object FullName)) {
    $files.Add($f)
    if (-not $audioByName.ContainsKey($f.BaseName)) {
        $audioByName[$f.BaseName] = $f.FullName
    }
}
Write-Host (" found {0} audio file(s)." -f $files.Count)
if ($files.Count -eq 0) { Write-Host "No audio files." -ForegroundColor Red; exit 1 }

$n = $files.Count
$namesLow = [string[]]::new($n)
$paths    = [string[]]::new($n)
for ($i = 0; $i -lt $n; $i++) {
    $namesLow[$i] = $files[$i].BaseName.ToLowerInvariant()
    $paths[$i]    = $files[$i].FullName
}

# Fingerprint sorted full paths, not just the file count.
$libraryHash = Get-StringHash ($paths -join "`n")
$validPaths = [System.Collections.Generic.HashSet[string]]::new([string[]]$paths, [System.StringComparer]::OrdinalIgnoreCase)
$musicChanged = $true
if ($state -and $state.musicScan -and $state.musicScan.hash -eq $libraryHash) {
    $musicChanged = $false
}

if (-not $state) {
    $state = [pscustomobject]@{
        version   = 2
        musicScan = [pscustomobject]@{ folder = $MusicFolder; count = $n; hash = $libraryHash }
        playlists = [pscustomobject]@{}
    }
} elseif ($musicChanged) {
    $state.musicScan = [pscustomobject]@{ folder = $MusicFolder; count = $n; hash = $libraryHash }
    # Music set changed - drop "previously not found" nulls so they retry.
    foreach ($plProp in @($state.playlists.PSObject.Properties)) {
        $mapping = $plProp.Value.mapping
        if (-not $mapping) { continue }
        foreach ($mProp in @($mapping.PSObject.Properties)) {
            if ($null -eq $mProp.Value -or -not $mProp.Value.path -or -not $validPaths.Contains([string]$mProp.Value.path)) {
                $mapping.PSObject.Properties.Remove($mProp.Name)
            }
        }
    }
}

Write-Host ("State: music {0}." -f $(if ($musicChanged) {'changed'} else {'unchanged'}))

# ---------- process each .txt ----------

$txtFiles = @(Get-ChildItem -LiteralPath $scriptDir -File -Filter '*.txt' | Where-Object { $_.Name -ine 'README.txt' } | Sort-Object Name)
if ($txtFiles.Count -eq 0) {
    Write-Host "No .txt files found in $scriptDir" -ForegroundColor Red; exit 1
}
Write-Host ("Found {0} playlist file(s).`n" -f $txtFiles.Count)

$summary = [System.Collections.Generic.List[object]]::new()

foreach ($txt in $txtFiles) {
    $playlistName = [IO.Path]::GetFileNameWithoutExtension($txt.Name)
    $safeName     = ($playlistName -replace '[<>:"/\\|?*\x00-\x1f]', '_').Trim(' ', '.')
    if (-not $safeName) { $safeName = 'Playlist' }
    $playlistPath = Join-Path $PlaylistFolder "$safeName.m3u8"
    $playlistKey  = $playlistName.ToLowerInvariant()

    $txtContent = [IO.File]::ReadAllText($txt.FullName)
    $txtHash    = Get-StringHash $txtContent

    $songs = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($txtContent -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -and -not $t.StartsWith('#')) { $songs.Add($t) }
    }

    if ($songs.Count -eq 0) {
        $state.playlists.PSObject.Properties.Remove($playlistKey)
        Write-Host "  [$playlistName] empty - skipped (existing playlist untouched)" -ForegroundColor Yellow
        $summary.Add([pscustomobject]@{ Playlist=$playlistName; Songs=0; Added=0; Missing=0; NotExact=@(); Status='empty' })
        continue
    }

    # ---- state lookup ----
    $psState = $null
    if ($state.playlists.PSObject.Properties[$playlistKey]) {
        $psState = $state.playlists.PSObject.Properties[$playlistKey].Value
    }

    # Invalidate cached paths that are no longer in the scanned library.
    if ($psState -and $psState.mapping) {
        foreach ($mp in @($psState.mapping.PSObject.Properties)) {
            if ($mp.Value -and $mp.Value.path -and -not $validPaths.Contains([string]$mp.Value.path)) {
                $psState.mapping.PSObject.Properties.Remove($mp.Name)
                $psState.txtHash = ''
            }
        }
    }

    # ---- skip unchanged ----
    if (-not $musicChanged -and $psState -and $null -ne $psState.mapping -and $psState.txtHash -eq $txtHash -and $psState.outputHash -and (Test-Path -LiteralPath $playlistPath -PathType Leaf) -and $psState.outputHash -eq (Get-FileHash -LiteralPath $playlistPath -Algorithm SHA256).Hash) {
        $ne = @()
        $missingCount = 0
        if ($psState.mapping) {
            foreach ($song in $songs) {
                $mp = $psState.mapping.PSObject.Properties[$song]
                if (-not $mp -or -not $mp.Value -or -not $mp.Value.path) {
                    $missingCount++
                } elseif (-not $mp.Value.exact) {
                    $ne += "$song -> $([IO.Path]::GetFileName($mp.Value.path))"
                }
            }
        }
        Write-Host "  [$playlistName] unchanged - skipped" -ForegroundColor DarkGray
        $summary.Add([pscustomobject]@{ Playlist=$playlistName; Songs=$songs.Count; Added=0; Missing=$missingCount; NotExact=$ne; Status='skipped' })
        continue
    }

    # ---- build mapping from state (trusted) ----
    $mapping = @{}
    if ($psState -and $psState.mapping) {
        # Drop songs removed from the source list so re-adding them later
        # allows them to be matched again.
        $wantedSongs = @{}
        foreach ($song in $songs) { $wantedSongs[$song] = $true }
        foreach ($mp in $psState.mapping.PSObject.Properties) {
            if (-not $wantedSongs.ContainsKey($mp.Name)) { continue }
            if ($mp.Value) {
                $mapping[$mp.Name] = [pscustomobject]@{ path=$mp.Value.path; exact=$mp.Value.exact }
            } else {
                $mapping[$mp.Name] = $null
            }
        }
    }

    # ---- which songs need matching ----
    $toMatch = [System.Collections.Generic.List[string]]::new()
    foreach ($song in $songs) {
        if (-not $mapping.ContainsKey($song)) { $toMatch.Add($song) }
        elseif ($null -eq $mapping[$song] -and $musicChanged) { $toMatch.Add($song) }
    }

    # ---- match new songs (exact via dictionary, contains via loop or parallel) ----
    if ($toMatch.Count -gt 0) {
        $exactHits    = @{}
        $needContains = [System.Collections.Generic.List[string]]::new()
        $searchNames  = @{}
        foreach ($song in $toMatch) {
            $bare = Get-SongSearchName $song
            if (-not $bare) { continue }
            if ($audioByName.ContainsKey($bare)) {
                $exactHits[$song] = [pscustomobject]@{ path=$audioByName[$bare]; exact=$true }
            } else {
                $needContains.Add($song)
                $searchNames[$song] = $bare.ToLowerInvariant()
            }
        }

        if ($needContains.Count -gt 0) {
            $workEstimate = $needContains.Count * $n
            $useParallel  = -not $NoParallel -and $needContains.Count -ge 20 -and $workEstimate -ge 500000

            $containsResult = @{}
            if ($useParallel) {
                Write-Host "  [$playlistName] parallel contains-scan ($($needContains.Count) songs x $n files)..." -ForegroundColor DarkCyan
                try {
                    $containsResult = Find-ContainsMatchesParallel -Needles $needContains -NamesLow $namesLow -Paths $paths -SearchNames $searchNames
                } catch {
                    Write-Host "    Parallel scan failed; using sequential matching." -ForegroundColor Yellow
                    $containsResult = @{}
                }
            }
            # Sequential path, also used to recover any incomplete parallel jobs.
            foreach ($song in $needContains) {
                if ($containsResult.ContainsKey($song)) { continue }
                $bare = $searchNames[$song]
                $found = $null
                for ($i = 0; $i -lt $n; $i++) {
                    if ($namesLow[$i].Contains($bare)) { $found = $paths[$i]; break }
                }
                $containsResult[$song] = $found
            }

            foreach ($kv in $containsResult.GetEnumerator()) {
                if ($kv.Value) {
                    $exactHits[$kv.Key] = [pscustomobject]@{ path=$kv.Value; exact=$false }
                }
            }
        }

        foreach ($song in $toMatch) {
            $mapping[$song] = if ($exactHits.ContainsKey($song)) { $exactHits[$song] } else { $null }
        }
    }

    # ---- read existing playlist, index its EXTINF by path ----
    $existingEntries = Read-PlaylistEntries -Path $playlistPath
    $existingExtinfByPath = @{}
    $existingPathSet = @{}
    foreach ($e in $existingEntries) {
        if (-not $existingExtinfByPath.ContainsKey($e.Path)) { $existingExtinfByPath[$e.Path] = $e.Extinf }
        $existingPathSet[$e.Path] = $true
    }

    # ---- build target in .txt order ----
    $targetEntries  = [System.Collections.Generic.List[object]]::new()
    $missingSongs   = [System.Collections.Generic.List[string]]::new()
    $notExact       = [System.Collections.Generic.List[string]]::new()
    $addedCount     = 0

    foreach ($song in $songs) {
        $m = $mapping[$song]
        if (-not $m -or -not $m.path) { $missingSongs.Add($song); continue }

        $extinf = if ($existingExtinfByPath.ContainsKey($m.path)) {
            $existingExtinfByPath[$m.path]
        } else {
            Get-ExtinfForPath $m.path
        }
        $targetEntries.Add([pscustomobject]@{ Extinf = $extinf; Path = $m.path })
        if (-not $m.exact) {
            $notExact.Add("$song -> $([IO.Path]::GetFileName($m.path))")
        }
        if (-not $existingPathSet.ContainsKey($m.path)) { $addedCount++ }
    }

    # ---- write ----
    $status = 'unchanged'
    if ($targetEntries.Count -eq 0) {
        # Do not silently retain stale audio paths when nothing resolves.
        Write-PlaylistFull -Path $playlistPath -Entries $targetEntries
        $status = 'all-missing'
    } elseif ($existingEntries.Count -eq 0) {
        Write-PlaylistFull -Path $playlistPath -Entries $targetEntries
        $status = 'created'
    } elseif (Test-PlaylistPrefix -Existing $existingEntries -Target $targetEntries) {
        if ($existingEntries.Count -eq $targetEntries.Count) {
            $status = 'unchanged'
        } else {
            $tail = $targetEntries.GetRange($existingEntries.Count, $targetEntries.Count - $existingEntries.Count)
            Add-PlaylistEntries -Path $playlistPath -Entries $tail
            $status = "appended ($($tail.Count))"
        }
    } else {
        Write-PlaylistFull -Path $playlistPath -Entries $targetEntries
        $status = if ($addedCount -eq 0) { 'reordered' } else { 'rebuilt' }
    }

    # ---- save state entry ----
    $newMappingPs = [pscustomobject]@{}
    foreach ($kv in $mapping.GetEnumerator()) {
        $val = if ($kv.Value) { [pscustomobject]@{ path=$kv.Value.path; exact=$kv.Value.exact } } else { $null }
        $newMappingPs | Add-Member -NotePropertyName $kv.Key -NotePropertyValue $val -Force
    }
    $state.playlists | Add-Member -NotePropertyName $playlistKey -NotePropertyValue ([pscustomobject]@{
        txtHash = $txtHash
        outputHash = if (Test-Path -LiteralPath $playlistPath -PathType Leaf) { (Get-FileHash -LiteralPath $playlistPath -Algorithm SHA256).Hash } else { $null }
        mapping = $newMappingPs
    }) -Force

    # ---- report ----
    Write-Host ("  [{0}] {1}" -f $playlistName, $status) -ForegroundColor Green
    foreach ($s in $missingSongs) { Write-Host "      missing:   $s" -ForegroundColor DarkYellow }
    foreach ($s in $notExact)     { Write-Host "      not exact: $s" -ForegroundColor DarkCyan }

    $summary.Add([pscustomobject]@{
        Playlist = $playlistName
        Songs    = $songs.Count
        Added    = $addedCount
        Missing  = $missingSongs.Count
        NotExact = $notExact.ToArray()
        Status   = $status
    })
}

# ---------- save state ----------

if (-not $NoState) {
    try {
        $json = $state | ConvertTo-Json -Depth 10
        [IO.File]::WriteAllText($StateFile, $json, [Text.UTF8Encoding]::new($false))
    } catch {
        Write-Host "Could not save state: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# ---------- final summary ----------

Write-Host ""
Write-Host "================= Summary =================" -ForegroundColor Cyan
Write-Host ("  {0,-28} {1,6} {2,7} {3,8} {4,9}  {5}" -f 'Playlist','Songs','Added','Missing','NotExact','Status') -ForegroundColor Cyan
Write-Host ("  {0,-28} {1,6} {2,7} {3,8} {4,9}  {5}" -f ('-'*28),('-'*6),('-'*7),('-'*8),('-'*9),('-'*9)) -ForegroundColor DarkGray
foreach ($s in $summary) {
    $color = switch -Wildcard ($s.Status) {
        'created'   {'Green'}
        'appended*' {'Green'}
        'rebuilt'   {'Green'}
        'reordered' {'Green'}
        'skipped'   {'DarkGray'}
        'empty'     {'Yellow'}
        'all-missing'{'Red'}
        default     {'Gray'}
    }
    Write-Host ("  {0,-28} {1,6} {2,7} {3,8} {4,9}  {5}" -f `
        $s.Playlist, $s.Songs, $s.Added, $s.Missing, $s.NotExact.Count, $s.Status) -ForegroundColor $color
}

$anyNotExact = $summary | Where-Object { $_.NotExact.Count -gt 0 }
if ($anyNotExact) {
    Write-Host ""
    Write-Host "Not-exact matches (substituted via 'contains'):" -ForegroundColor DarkCyan
    foreach ($p in $anyNotExact) {
        foreach ($m in $p.NotExact) { Write-Host "  [$($p.Playlist)] $m" }
    }
}