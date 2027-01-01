# Playlist Maker

[![Windows smoke tests](https://github.com/Zyrox2800/playlist-maker/actions/workflows/smoke-test.yml/badge.svg)](https://github.com/Zyrox2800/playlist-maker/actions/workflows/smoke-test.yml)

A lightweight Windows PowerShell utility that generates **M3U8 playlists from plain-text song lists** using music files already stored on your computer. No iTunes, subscriptions, third-party modules or online services are required.

## Features

- Create a separate playlist for each `.txt` song list.
- Automatically detect the current user's Windows Music folder, or specify a different library.
- Search for audio files recursively, including artist and album subfolders.
- Prioritise exact, case-insensitive filename matches, then try partial matches.
- Report missing songs and partial matches so you can check the results.
- Cache resolved song paths, skip unchanged playlists and append new entries where possible.
- Preserve existing `#EXTINF` metadata, including durations already present in a playlist.
- Run large partial-match searches in parallel, with sequential matching available as a fallback.

## Requirements

- Windows with Windows PowerShell 5.1 or PowerShell 7.
- A local collection of audio files.
- A media player that supports M3U8, such as VLC or foobar2000.

The script uses built-in PowerShell and .NET functionality. No additional packages are needed.

## Quick start

1. Download or clone this repository and extract it to a folder such as `C:\Playlists`.
2. Create a `.txt` file **in the same folder as the script**. Its filename becomes the playlist name.
3. Enter one song name per line. Blank lines and lines beginning with `#` are ignored.

   Example: `roadtrip.txt`

   ```text
   # Road trip playlist
   Night Drive
   Summer Days
   Ocean View
   ```

4. Open PowerShell in that folder and run:

   ```powershell
   Unblock-File -Path .\playlist_maker.ps1
   .\playlist_maker.ps1
   ```

   `Unblock-File` is needed only if Windows marked the downloaded script as blocked. Review scripts you download before running them.

5. Open the generated playlist in your preferred media player:

   ```text
   playlists\roadtrip.m3u8
   ```

You can copy the sample list from [examples/roadtrip.txt](examples/roadtrip.txt) next to the script to try the format. Replace the sample titles with names of files you own.

### Use a different music folder

By default, the script looks up the signed-in user's Windows Music folder. You can override it without editing the script:

```powershell
.\playlist_maker.ps1 -MusicFolder "D:\Music"
```

You can choose a custom output folder too:

```powershell
.\playlist_maker.ps1 -MusicFolder "D:\Music" -PlaylistFolder "D:\MyPlaylists"
```

Relative output paths are resolved from the script's folder.

## How matching works

Matching is case-insensitive and uses the **filename**, not the song's embedded ID3 or other audio metadata.

| Priority | Example input | Example result |
| --- | --- | --- |
| Exact | `Night Drive` | `Night Drive.mp3` |
| Partial | `Summer Days` | `Summer Days - Live.flac` |
| Missing | `Unknown Track` | No entry generated; reported as missing |

If multiple candidates match, the first one in sorted full-path order is used. Providing the complete filename without its extension gives the most reliable result. You can include a supported audio extension in a song-list entry.

Supported extensions: `.mp3`, `.m4a`, `.flac`, `.ogg`, `.opus`, `.wav`, `.wma`, `.aac`, `.aiff`, `.alac`.

## Incremental updates

The script maintains `_state.json` alongside itself to remember song-to-file mappings and the source playlist hashes.

| Change | Behaviour |
| --- | --- |
| Song list, library paths and output contents unchanged | Skip the existing playlist. |
| New tracks appended to the list | Append the new resolved entries when the existing playlist is a matching prefix. |
| Tracks reordered or removed | Rewrite the playlist in the new order. |
| Audio paths change (including same-count renames) | Retry unresolved songs and invalidate missing cached paths. |
| Music library folder changes | Reset the cached state and match again. |
| Empty list | Leave existing output untouched. |
| All songs missing | Write a header-only playlist rather than retain stale paths. |
| Source list deleted | Leave the corresponding output playlist in place; remove it manually if desired. |

**Important:** Existing valid matches are kept for stability. Moved or deleted files are detected from the library path fingerprint. Use `-Rebuild` if a better match has been added or you want to discard all cached mappings. Modified output files are checked against the source on the next run.

All generated entries use absolute file paths. Simply copying an M3U8 file to another device does not copy the music or guarantee that the paths will work there.

## Command-line options

| Option | Description |
| --- | --- |
| `-MusicFolder <path>` | Override the default Windows Music folder. |
| `-PlaylistFolder <path>` | Override the default output folder (`playlists`). |
| `-Rebuild` | Clear the cache and rematch all song lists. |
| `-NoState` | Ignore the cache without reading or writing it. |
| `-NoParallel` | Force sequential partial matching. |

```powershell
.\playlist_maker.ps1
.\playlist_maker.ps1 -Rebuild
.\playlist_maker.ps1 -NoState
.\playlist_maker.ps1 -NoParallel
```

Parallel matching is used automatically when at least 20 queries need partial matching and the estimated candidate comparisons reach 500,000. The exact-match index is used regardless.

## Output and summary

The script generates UTF-8 M3U8 files with an `#EXTM3U` header, one metadata line and one audio-file path per matched entry. Newly matched songs use `#EXTINF:-1` because the script does not read audio durations.

After each run, a summary shows each playlist's requested songs, newly added entries, missing songs, partial matches and status.

Common status values include `created`, `appended (N)`, `rebuilt`, `reordered`, `unchanged`, `skipped`, `empty` and `all-missing`. Partial matches are listed below the summary.

## Troubleshooting

| Issue | Solution |
| --- | --- |
| Music folder not found | Supply the correct path with `-MusicFolder "D:\Music"`. |
| No audio files found | Check that supported audio files exist in that folder or its subfolders. |
| Script blocked by Windows | Review the file, then run `Unblock-File -Path .\playlist_maker.ps1`. |
| Script execution disabled | Check `Get-ExecutionPolicy -List`. If permitted, use `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`. Do not change an organisation-managed policy. |
| Wrong partial match | Use the exact audio filename and run with `-Rebuild`. |
| Playlist points to moved files | Run the script again; use `-Rebuild` to force rematching. |
| Old or invalid cached state | Run with `-Rebuild` to regenerate the cache. |
| Parallel matching causes problems | Run with `-NoParallel`. |
| Playlist is empty or contains fewer songs than expected | Check the missing-song count in the run summary and confirm the requested filenames exist in your music library. |
| Playlist works on this PC but not another device | The generated entries are absolute paths. Run the script on the destination PC with its local music folder to regenerate the playlist. |

## Repository structure

```text
playlist-maker/
├── playlist_maker.ps1
├── README.md
├── .gitignore
├── examples/
│   └── roadtrip.txt
├── tests/
│   └── smoke-test.ps1
└── .github/
    └── workflows/
        └── smoke-test.yml
```

## Development and testing

Run the smoke test from the repository root:

```powershell
.\tests\smoke-test.ps1
```

The test creates an isolated temporary library of placeholder audio filenames, exercises matching, missing-song handling, incremental appends, reordered playlists, cache rebuilds, same-count file moves and no-state mode, then cleans up its temporary files. It does not read your own music folder. GitHub Actions is configured to run it on Windows with both PowerShell 5.1 and 7 after a push or pull request.

## Privacy and publishing

The script works locally and does not download songs, upload your library or communicate with online services. Generated playlists and `_state.json` can contain absolute paths and personal song lists. They are excluded by the included `.gitignore`, along with root-level personal song lists and audio files. Keep these files out of public commits and manual uploads.

## License

- MIT License
- Made by Zyrox2800
- Thank you!
