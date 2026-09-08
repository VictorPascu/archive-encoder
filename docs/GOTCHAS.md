# Hard-won gotchas

Each of these cost real hours during development against real footage. They are
encoded into the pipeline; this ledger exists so they never get re-discovered.

1. **libvmaf pairs frames by TIMESTAMP, not index - the big one.** On VFR
   phone footage the encode's timestamps drift sub-frame vs the source until
   framesync slips one frame, and every later comparison is against the wrong
   reference. Symptom: VMAF collapses partway through (a perfect file scored
   mean 40 / 1%-low 8), N+1 frame pairs from N-frame inputs, bitrate-independent
   "quality floors". Fix (in `Invoke-Vmaf`): rewrite both sides' PTS to the frame
   ordinal - `settb=1/1000,setpts=N`. Control: source-vs-itself must score 100.00.
2. **PowerShell 5.1 + `$ErrorActionPreference='Stop'` kills scripts when a native
   exe writes to stderr** - and x265/NVENC print banners to stderr on success.
   All native calls must go through `Invoke-FFmpegCapture` / `Invoke-FFprobeJson`.
   (Related: `Out-String` wraps at console width, silently splitting long log
   lines mid-regex - capture with an explicit large `-Width`.)
3. **The null muxer emits a benign "non monotonically increasing dts" warning on
   VFR input** (`-f null -` timebase conversion collides two timestamps). It is not
   a file defect. Never treat "stderr non-empty" as decode failure; judge exit code
   + serious-error patterns. Sources, excerpts, and encodes can all audit clean
   on actual DTS while still triggering it.
4. **ffprobe CSV field order ignores your `-show_entries` order** (`pts` comes
   before `dts` regardless), and values can carry a **trailing comma** when side
   data is present. Query ONE field at a time; parse forgivingly. Misreading this
   manufactured a phantom "520 backward DTS" defect during development.
5. **Windows filter-graph paths need a DOUBLE backslash before the drive colon**
   (`L\\:/dir/file.json`) - single-escape truncates the option value silently and
   VMAF just returns nothing.
6. **`-noautorotate` is NOT a rotation defect** - it keeps the matrix, so the file
   still displays correctly. The real defect is a stripped matrix without
   transposition (`-display_rotation 0`). Verify orientation by comparing effective
   DISPLAY dimensions, which accepts both valid representations.
7. **exFAT mtimes look frozen while a file handle is open** - a `.part` file can
   show "last written 19 minutes ago" while actively growing. Liveness = size
   growth, never mtime. (exFAT also rounds timestamps to 2 s - robocopy re-runs
   may claim files are "modified" that are byte-identical; hashes settle it.)
8. **A filter without an extension matches photos** (a `foo_1*` filter pulls in
   JPGs, which ffprobe happily reports as 1-frame MJPEG "videos").
   `encode_batch.ps1` screens by codec + frame count; still, write filters with
   extensions.
9. **`nb_frames` is container metadata, not truth** - fine on phone mp4s, absent or
   wrong elsewhere. Concrete case: **OBS recordings claim one more frame than the
   stream decodes** (the final packet, cut mid-GOP when recording stops, yields no
   displayable frame - the container says 154, the decoder produces 153, zero
   errors). The frame gates therefore use `nb_frames` as the fast path and, on any
   disagreement, decode the source for real (`Get-DecodedFrameCount`) and judge
   the encode against that count - an encode holding every decodable frame is
   complete. Only mismatching files pay the decode cost.
10. **VMAF's 4K and 1080p models differ by 3–4 points on identical content.**
    Gates only mean something relative to a fixed model (this pipeline: the 4K
    model, everywhere). Changing models silently re-defines your threshold.
11. **WebP cannot carry an ICC profile**, and phones tag photos Display-P3 -
    stripping the profile visibly desaturates in color-managed viewers while
    SSIM stays ~0.99. Caught by human eyes, not metrics. The image flow probes
    every file and gamut-maps P3 → sRGB in the lossy tier (copying instead of
    converting in the lossless tier); see `images/README.md`.
12. **VMAF is luma-dominant** - a 30% desaturation scored VMAF 97.99, passing
    both gates. The verifier therefore also computes per-plane chroma SSIM
    (same index pairing as #1), with the desaturation planted as a permanent
    negative-control case.
13. **A frame count from a Matroska container is an ESTIMATE, and exact
    comparisons against it never hold.** MKV stores no `nb_frames`, so
    `Get-VideoInfo` derives one from `duration x avg_frame_rate` (flagged as
    `FramesEstimated`). A 2h18m capture estimated 353,702 against a stream that
    decodes 353,700 - close enough for a survey, fatal to `-eq`. The resume
    check used to demand equality and therefore re-encoded that complete file
    from scratch on every restart: about six hours burned on one file. Compare
    through `Test-FrameParity`, which falls back to a real decode when, and only
    when, the gap is small enough to be metadata noise.
14. **`Get-ChildItem` without `-Force` silently omits hidden and system files**,
    while 7-Zip archives them - so any count-based comparison between a tree and
    an archive of that tree disagrees for a reason nothing in the output
    explains. Cost five failed re-pack gates (`95010 != 76731`) before the cause
    was found, and hidden `.git` directories had survived a "strip caches" pass
    that enumerated without `-Force`. Related: a 7-Zip `-slt` listing marks a
    directory with `D` anywhere in the attribute string (`D`, `HD`, ...), so
    testing only its first character counts hidden directories as files.
15. **Schedule the largest files first.** In one 878-file batch a single 2h18m
    1440p60 capture held more frames than the other 877 combined. Encoded last,
    it turned every phase into a multi-hour tail behind an ETA computed from
    file counts - meaningless when file sizes span four orders of magnitude.
    `encode_batch.ps1 -Order Size` (the default) puts the heavy, failure-prone
    work at the front, and progress is measured in frames.
16. **An encode BIGGER than its source is a valid encode and a bad trade.**
    Already-efficient sources (24 `.webm` files in one run, one at 0.87x) grow
    under re-encoding: quality spent, no space saved. Reporting plain "OK"
    invites a caller to swap the larger file in, so `encode_batch` reports
    `OK_NOT_SMALLER` and the verifier raises `not_smaller_than_source` - a
    warning, never a failure, because the file itself is faithful. Keep the
    original.
17. **A verification pass that only writes its results at the end is not
    resumable, however resumable the encode was.** `confirm_deep` held every
    result in memory for hours; an interrupt at hour two lost all of it, with
    nothing on disk to restart from. It now appends each verdict to
    `encoded_outputs/confirm-ledger.csv` as it goes, so the unit of lost work is
    one file. Judge any long pass here by the same question: *if the machine
    dies right now, what does the next run have to redo?*

18. **Only the first audio track was ever mapped** - `encode_batch` hardcoded
   `-map 0:v:0 -map 0:a:0`, and `verify_encoded` hashed only `0:a:0`, so a
   multi-track source (a DVD rip with music+cues / cues-only / commentary, or
   anything with subtitles) came out with one audio track and *passed
   verification*. Found 2026-09-08 on Focus T25 (3 x AAC + DVD subtitles per
   file). Now `Get-VideoInfo` enumerates every audio/subtitle stream,
   `Get-StreamMaps` maps and streamcopies all of them (data streams dropped
   with `-dn`), and the verifier fails on `audio_track_count` /
   `subtitle_track_count` and hashes each track (`audio_not_identical(a:N)`).
   Bitmap subtitles (dvd_subtitle, PGS, DVB) cannot be muxed into MP4, so such
   sources are written as `.mkv` (`Get-OutputExtension`); `Get-EncodedPath`
   resolves either container. Negative control #6 pins the regression.

19. **An output's frame count can be an estimate too** - Test-FrameParity and
    verify_encoded decoded the SOURCE when counts disagreed, then compared
    that real count against the output's container number. Fine while every
    output was MP4 (exact nb_frames). The first `.mkv` output (gotcha #18)
    stores no nb_frames, so its count is duration x fps - and a Matroska
    duration is the LONGEST stream's. DVD audio runs ~50 ms past the video,
    the estimate came out 2 frames high, and a complete 12-minute encode was
    held aside as FRAME MISMATCH (Focus T25, 2026-09-08). Now an output
    whose `FramesEstimated` is set is decoded for real before it is judged;
    the smoke test pins it with audio that outruns the video. Rule: an
    estimate is never compared against a count, on either side.

20. **Cover art and attachments need three things ffmpeg does not tell you** -
    (1) `-c:v:1 copy` for an attached picture must come AFTER `-c:v libx265`:
    a later generic `-c:v` overrides an earlier stream-specific one, the PNG
    gets re-encoded as HEVC and the MP4 mux fails. (2) `-tag:v hvc1` must be
    `-tag:v:0 hvc1`: the generic form also hits the copied PNG ("Tag hvc1
    incompatible with mp4v") and the mux fails. (3) `-movflags
    +use_metadata_tags` makes the MP4 muxer DISCARD a copied cover-art stream
    with exit 0 - ffmpeg reports "1 packet muxed", the file has no such
    stream. So cover-art sources drop that flag (`Get-CommonTailArgs
    -NoMetadataTags`); creation_time and location survive without it. And
    `-map 0:t` is a hard error on a source with no attachments, so it is added
    only when `AttachmentCount > 0`. Verified per stream: cover art by packet
    MD5 (`cover_art_count` / `cover_art_not_identical`), attachments dumped and
    SHA-256 compared (`attachment_count` / `attachment_missing` /
    `attachment_not_identical`), a second REAL video stream refused in the
    survey. Negative controls #7 and #8 pin the two silent-drop cases.
    All measured on ffmpeg 8.0.1, 2026-09-08.

21. **A "data stream" can be the chapters** - an MP4/MOV chapter track shows
    in ffprobe as `Data: bin_data (text)`, and `-dn` drops it. That looked
    like a harmless DVD-navigation discard on Focus T25 (15 packets per
    file) until the packets were read: they are the chapter titles. ffmpeg
    folds such a track into container chapters and `-map_chapters` (default
    0) writes them into the output, so nothing was lost - but nothing was
    checking either. `Get-VideoInfo` now probes `-show_chapters`; the
    verifier fails `chapter_count` / `chapter_mismatch` (start, end, title,
    2 ms tolerance across timebases; MP4 may start chapter 1 before 0 and
    Matroska clamps it) and reports every remaining data stream by its tag
    (`dvd_nav_packet`, `tmcd`) instead of a bare count. Negative control #9.
