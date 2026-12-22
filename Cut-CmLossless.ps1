<#
.SYNOPSIS
    Removes CM chapters from an MKV file without re-encoding.

.DESCRIPTION
    Chapters whose title matches CmTitlePattern are treated as CM and removed.
    To avoid losing the head of the program, each remaining chapter starts
    at the last video keyframe at or before the chapter start. That means a
    few seconds of the tail of the preceding CM may remain, but the program
    itself is not cut.

    The work is split between two tools, both with stream copy only:
    1. mkvmerge --split parts extracts each segment starting exactly at
       that keyframe. Its end point can only fall on a keyframe, so a few
       seconds of the following CM are included at this stage.
    2. ffmpeg -t truncates each segment at the chapter end, removing that
       CM head. No seeking is involved here, only a duration limit.
    3. mkvmerge appends the truncated segments into one file.

    This script is intentionally ASCII-only so that Windows PowerShell 5.1
    reads it correctly regardless of the file encoding.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Cut-CmLossless.ps1 `
        -InputPath "Z:\library\movie.mkv" `
        -OutputPath "E:\work\movie_nocm_ffmpeg.mkv" -DryRun

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Cut-CmLossless.ps1 `
        -InputPath "Z:\library\movie.mkv" `
        -OutputPath "E:\work\movie_nocm_ffmpeg.mkv"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$InputPath,

    [string]$OutputPath,

    [string]$CmTitlePattern = '^CM$',

    [switch]$DryRun,

    [switch]$Force,

    [switch]$KeepTempSegments
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Resolve-ToolPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ToolName
    )

    $command = Get-Command $ToolName -ErrorAction SilentlyContinue
    if ($null -eq $command) {
        throw "$ToolName was not found in PATH."
    }
    return $command.Source
}

function Resolve-MkvMergePath {
    $command = Get-Command 'mkvmerge' -ErrorAction SilentlyContinue
    if ($null -ne $command) {
        return $command.Source
    }
    $defaultPath = 'C:\Program Files\MKVToolNix\mkvmerge.exe'
    if (Test-Path -LiteralPath $defaultPath) {
        return $defaultPath
    }
    throw 'mkvmerge was not found in PATH or in C:\Program Files\MKVToolNix.'
}

function Format-MkvMergeTimestamp {
    param(
        [Parameter(Mandatory = $true)]
        [double]$Seconds
    )

    $totalMilliseconds = [long][Math]::Round($Seconds * 1000)
    $hours = [long][Math]::Floor($totalMilliseconds / 3600000)
    $totalMilliseconds -= $hours * 3600000
    $minutes = [long][Math]::Floor($totalMilliseconds / 60000)
    $totalMilliseconds -= $minutes * 60000
    $wholeSeconds = [long][Math]::Floor($totalMilliseconds / 1000)
    $milliseconds = $totalMilliseconds - $wholeSeconds * 1000
    return ('{0:D2}:{1:D2}:{2:D2}.{3:D3}' -f $hours, $minutes, $wholeSeconds, $milliseconds)
}

function Format-SecondsInvariant {
    param(
        [Parameter(Mandatory = $true)]
        [double]$Seconds
    )

    return $Seconds.ToString('F6', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Format-TimeSpanText {
    param(
        [Parameter(Mandatory = $true)]
        [double]$Seconds
    )

    return [System.TimeSpan]::FromSeconds($Seconds).ToString('hh\:mm\:ss\.fff')
}

function Get-ChapterTitle {
    param(
        [Parameter(Mandatory = $true)]
        $Chapter
    )

    $tagsProperty = $Chapter.PSObject.Properties['tags']
    if ($null -eq $tagsProperty -or $null -eq $tagsProperty.Value) {
        return ''
    }
    $titleProperty = $tagsProperty.Value.PSObject.Properties['title']
    if ($null -eq $titleProperty -or $null -eq $titleProperty.Value) {
        return ''
    }
    return [string]$titleProperty.Value
}

function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ToolPath,

        [Parameter(Mandatory = $true)]
        [string[]]$ArgumentList,

        [Parameter(Mandatory = $true)]
        [string]$Description,

        # mkvmerge exits with 1 when it finished with warnings and 2 on error.
        [switch]$AllowWarningExitCode
    )

    & $ToolPath @ArgumentList
    if ($AllowWarningExitCode -and $LASTEXITCODE -eq 1) {
        Write-Warning "$Description finished with mkvmerge warnings (exit code 1). Check the output above."
        return
    }
    if ($LASTEXITCODE -ne 0) {
        throw "$Description failed with exit code $LASTEXITCODE."
    }
}

$originalOutputEncoding = [Console]::OutputEncoding
$tempDirectory = $null

try {
    # ffprobe writes UTF-8. Without this, Japanese chapter titles are
    # decoded as CP932 by Windows PowerShell 5.1.
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8

    $ffmpegPath = Resolve-ToolPath -ToolName 'ffmpeg'
    $ffprobePath = Resolve-ToolPath -ToolName 'ffprobe'
    $mkvMergePath = Resolve-MkvMergePath

    $resolvedInputPath = (Resolve-Path -LiteralPath $InputPath).Path

    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        $inputDirectory = [System.IO.Path]::GetDirectoryName($resolvedInputPath)
        $inputBaseName = [System.IO.Path]::GetFileNameWithoutExtension($resolvedInputPath)
        $OutputPath = [System.IO.Path]::Combine($inputDirectory, $inputBaseName + '_nocm_ffmpeg.mkv')
    }
    $resolvedOutputPath = [System.IO.Path]::GetFullPath($OutputPath)

    if (-not $DryRun -and (Test-Path -LiteralPath $resolvedOutputPath) -and -not $Force) {
        throw "Output file already exists: $resolvedOutputPath (use -Force to overwrite)"
    }

    Write-Host "Input : $resolvedInputPath"
    Write-Host "Output: $resolvedOutputPath"
    Write-Host 'Reading chapters...'

    $chapterArguments = @(
        '-v', 'error',
        '-show_chapters',
        '-of', 'json',
        $resolvedInputPath
    )
    $chapterJsonText = (& $ffprobePath @chapterArguments | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "ffprobe failed to read chapters with exit code $LASTEXITCODE."
    }

    $chapterData = $chapterJsonText | ConvertFrom-Json
    $allChapters = @($chapterData.chapters)
    if ($allChapters.Count -eq 0) {
        throw 'No chapters were found in the input file.'
    }

    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $programChapters = @()
    $cmChapterCount = 0
    foreach ($chapter in $allChapters) {
        $chapterTitle = Get-ChapterTitle -Chapter $chapter
        if ($chapterTitle -match $CmTitlePattern) {
            $cmChapterCount++
        }
        else {
            $programChapters += [PSCustomObject]@{
                Title     = $chapterTitle
                StartTime = [double]::Parse([string]$chapter.start_time, $culture)
                EndTime   = [double]::Parse([string]$chapter.end_time, $culture)
            }
        }
    }

    if ($cmChapterCount -eq 0) {
        throw "No chapter title matched CmTitlePattern '$CmTitlePattern'. Nothing was changed."
    }
    if ($programChapters.Count -eq 0) {
        throw 'Every chapter matched the CM pattern. Nothing would remain.'
    }

    Write-Host "Chapters: $($allChapters.Count) total, $cmChapterCount CM, $($programChapters.Count) program"
    Write-Host 'Scanning video keyframes (this reads packet headers once)...'

    $keyframeArguments = @(
        '-v', 'error',
        '-select_streams', 'v:0',
        '-show_entries', 'packet=pts_time,flags',
        '-of', 'csv=p=0',
        $resolvedInputPath
    )
    $keyframeTimes = [System.Collections.Generic.List[double]]::new()
    & $ffprobePath @keyframeArguments | ForEach-Object {
        if ($_ -match '^([0-9]+(?:\.[0-9]+)?),K') {
            $keyframeTimes.Add([double]::Parse($Matches[1], $culture))
        }
    }
    if ($LASTEXITCODE -ne 0) {
        throw "ffprobe failed to scan keyframes with exit code $LASTEXITCODE."
    }
    if ($keyframeTimes.Count -eq 0) {
        throw 'No video keyframes were found.'
    }

    $segments = @()
    $segmentNumber = 0
    $previousChapterEnd = $null
    foreach ($programChapter in $programChapters) {
        $segmentNumber++

        # Last keyframe at or before the chapter start. The small tolerance
        # absorbs timestamp rounding when a keyframe sits on the boundary.
        $actualStartTime = $null
        foreach ($keyframeTime in $keyframeTimes) {
            if ($keyframeTime -le ($programChapter.StartTime + 0.001)) {
                $actualStartTime = $keyframeTime
            }
            else {
                break
            }
        }
        if ($null -eq $actualStartTime) {
            Write-Warning "Segment $segmentNumber has no keyframe before the chapter start; using the chapter start as-is."
            $actualStartTime = $programChapter.StartTime
        }

        if ($null -ne $previousChapterEnd -and $actualStartTime -le $previousChapterEnd) {
            throw "Segment $segmentNumber would start at or before the previous program chapter ends. The CM between them is shorter than the keyframe interval, so it cannot be removed this way."
        }
        $previousChapterEnd = $programChapter.EndTime

        $cmTailSeconds = $programChapter.StartTime - $actualStartTime
        if ($cmTailSeconds -gt 15) {
            Write-Warning ("Segment {0} starts {1:F3} seconds before the chapter. Keyframes are very sparse here." -f $segmentNumber, $cmTailSeconds)
        }

        $segments += [PSCustomObject]@{
            Number          = $segmentNumber
            Title           = $programChapter.Title
            ChapterStart    = $programChapter.StartTime
            ActualStart     = $actualStartTime
            CmTailSeconds   = $cmTailSeconds
            ChapterEnd      = $programChapter.EndTime
            SegmentSeconds  = $programChapter.EndTime - $actualStartTime
        }
    }

    $segments |
        Select-Object Number,
            @{ Name = 'ChapterStart'; Expression = { Format-TimeSpanText $_.ChapterStart } },
            @{ Name = 'ActualStart'; Expression = { Format-TimeSpanText $_.ActualStart } },
            @{ Name = 'CmTailSec'; Expression = { [Math]::Round($_.CmTailSeconds, 3) } },
            @{ Name = 'ChapterEnd'; Expression = { Format-TimeSpanText $_.ChapterEnd } },
            @{ Name = 'SegmentSec'; Expression = { [Math]::Round($_.SegmentSeconds, 3) } } |
        Format-Table -AutoSize

    $expectedTotalSeconds = ($segments | Measure-Object -Property SegmentSeconds -Sum).Sum
    Write-Host ("Expected output duration: {0} ({1:F3} seconds, including CM tails)" -f (Format-TimeSpanText $expectedTotalSeconds), $expectedTotalSeconds)

    if ($DryRun) {
        Write-Host 'DryRun: no files were written.'
        return
    }

    $tempDirectory = [System.IO.Path]::Combine(
        [System.IO.Path]::GetTempPath(),
        'cmcut-' + [System.Guid]::NewGuid().ToString('N')
    )
    [System.IO.Directory]::CreateDirectory($tempDirectory) | Out-Null
    Write-Host "Temporary segments: $tempDirectory"

    # Step 1: mkvmerge extracts every segment in one pass. The requested
    # start is nudged 10 ms before the chosen keyframe so that mkvmerge's
    # "first keyframe at or after the requested start" decision lands on
    # exactly that keyframe. The requested end is the chapter end; the
    # segment will run on to the next keyframe, which step 2 removes.
    $rangeTexts = foreach ($segment in $segments) {
        $requestedStart = [Math]::Max(0.0, $segment.ActualStart - 0.01)
        '{0}-{1}' -f (Format-MkvMergeTimestamp $requestedStart), (Format-MkvMergeTimestamp $segment.ChapterEnd)
    }
    $splitSpecification = 'parts:' + ($rangeTexts -join ',')
    $rawSegmentPattern = [System.IO.Path]::Combine($tempDirectory, 'raw-segment-%02d.mkv')

    Write-Host 'Extracting segments with mkvmerge (stream copy)...'
    $splitArguments = @(
        '-o', $rawSegmentPattern,
        '--split', $splitSpecification,
        '--no-chapters',
        $resolvedInputPath
    )
    Invoke-NativeCommand -ToolPath $mkvMergePath -ArgumentList $splitArguments -Description 'Extracting segments with mkvmerge' -AllowWarningExitCode

    # Step 2: ffmpeg truncates each segment at the chapter end. The segment
    # starts at ActualStart, so the chapter end is SegmentSeconds into it.
    $trimmedSegmentPaths = @()
    foreach ($segment in $segments) {
        $rawSegmentPath = [System.IO.Path]::Combine($tempDirectory, ('raw-segment-{0:D2}.mkv' -f $segment.Number))
        if (-not (Test-Path -LiteralPath $rawSegmentPath) -or (Get-Item -LiteralPath $rawSegmentPath).Length -eq 0) {
            throw "Raw segment $($segment.Number) was not created: $rawSegmentPath"
        }

        $trimmedSegmentPath = [System.IO.Path]::Combine($tempDirectory, ('trimmed-segment-{0:D2}.mkv' -f $segment.Number))
        Write-Host ("Trimming segment {0}/{1} to {2:F3} seconds..." -f $segment.Number, $segments.Count, $segment.SegmentSeconds)

        $trimArguments = @(
            '-hide_banner',
            '-loglevel', 'warning',
            '-y',
            '-i', $rawSegmentPath,
            '-t', (Format-SecondsInvariant $segment.SegmentSeconds),
            '-map', '0',
            '-map_chapters', '-1',
            '-c', 'copy',
            $trimmedSegmentPath
        )
        Invoke-NativeCommand -ToolPath $ffmpegPath -ArgumentList $trimArguments -Description "Trimming segment $($segment.Number)"

        if (-not (Test-Path -LiteralPath $trimmedSegmentPath) -or (Get-Item -LiteralPath $trimmedSegmentPath).Length -eq 0) {
            throw "Trimmed segment $($segment.Number) was not created."
        }
        $trimmedSegmentPaths += $trimmedSegmentPath
    }

    $outputDirectory = [System.IO.Path]::GetDirectoryName($resolvedOutputPath)
    if (-not [string]::IsNullOrWhiteSpace($outputDirectory)) {
        [System.IO.Directory]::CreateDirectory($outputDirectory) | Out-Null
    }

    # Step 3: mkvmerge appends the segments. Every file after the first is
    # prefixed with '+' to append it instead of adding it as new tracks.
    Write-Host 'Joining segments with mkvmerge (stream copy)...'
    $joinArguments = [System.Collections.Generic.List[string]]::new()
    $joinArguments.Add('-o')
    $joinArguments.Add($resolvedOutputPath)
    $joinArguments.Add('--no-chapters')
    for ($index = 0; $index -lt $trimmedSegmentPaths.Count; $index++) {
        if ($index -eq 0) {
            $joinArguments.Add($trimmedSegmentPaths[$index])
        }
        else {
            $joinArguments.Add('+' + $trimmedSegmentPaths[$index])
        }
    }
    Invoke-NativeCommand -ToolPath $mkvMergePath -ArgumentList $joinArguments.ToArray() -Description 'Joining segments with mkvmerge' -AllowWarningExitCode

    $durationArguments = @(
        '-v', 'error',
        '-show_entries', 'format=duration',
        '-of', 'default=noprint_wrappers=1:nokey=1',
        $resolvedOutputPath
    )
    $actualDurationText = (& $ffprobePath @durationArguments | Out-String).Trim()
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($actualDurationText)) {
        $actualDurationSeconds = [double]::Parse($actualDurationText, $culture)
        Write-Host ("Actual output duration  : {0} ({1:F3} seconds)" -f (Format-TimeSpanText $actualDurationSeconds), $actualDurationSeconds)
        $durationDifference = [Math]::Abs($actualDurationSeconds - $expectedTotalSeconds)
        if ($durationDifference -gt 1.0) {
            Write-Warning ("Output duration differs from the expected total by {0:F3} seconds. Check the joins before deleting anything." -f $durationDifference)
        }
    }

    Write-Host "Done: $resolvedOutputPath"
}
finally {
    if ($null -ne $tempDirectory -and (Test-Path -LiteralPath $tempDirectory)) {
        if ($KeepTempSegments) {
            Write-Host "Temporary segments kept: $tempDirectory"
        }
        else {
            Remove-Item -LiteralPath $tempDirectory -Recurse -Force
        }
    }
    [Console]::OutputEncoding = $originalOutputEncoding
}
