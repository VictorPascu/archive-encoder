<#
  Shared helpers for the concert re-encode job. Dot-source this:
      . "$PSScriptRoot\_common.ps1"

  Nothing in here writes to a video file. Probing and measuring only.
#>

Set-StrictMode -Version Latest

# ---------------------------------------------------------------- paths / tools
$script:FFMPEG  = (Get-Command ffmpeg  -ErrorAction Stop).Source
$script:FFPROBE = (Get-Command ffprobe -ErrorAction Stop).Source

# Declared here because Set-StrictMode makes reading an unset variable fatal.
$script:VmafModelCached = $null

# ------------------------------------------------------- native-call plumbing
# Windows PowerShell 5.1 wraps every stderr line from a native executable in a
# NativeCommandError ErrorRecord. Under $ErrorActionPreference='Stop' that
# ABORTS THE SCRIPT even when the process exited 0 -- and both x265 and NVENC
# write informational banners to stderr as a matter of course. So every native
# invocation goes through these wrappers, which localise the preference and
# hand back stderr as ordinary data.

function Invoke-FFmpegCapture {
  <# Runs ffmpeg, returns exit code plus the merged stdout/stderr text. #>
  param([Parameter(Mandatory)][string[]]$Arguments)
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    # -Width is load-bearing: default Out-String wraps at console width, which
    # SPLITS long log lines (e.g. the ssim summary) and silently breaks regex
    # parsing of them -- a PS 5.1 classic.
    $text = (& $script:FFMPEG @Arguments 2>&1 | Out-String -Width 32767)
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $text }
  } finally { $ErrorActionPreference = $prev }
}

function Invoke-FFprobeJson {
  <# Runs ffprobe and returns stdout only -- stderr must NOT be merged here or
     it would contaminate the JSON payload. #>
  param([Parameter(Mandatory)][string[]]$Arguments)
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    return ((& $script:FFPROBE @Arguments 2>$null) | Out-String)
  } finally { $ErrorActionPreference = $prev }
}

# --------------------------------------------------------------- ffprobe facts
function Get-VideoInfo {
  <# Returns one object describing a media file: dimensions, rotation, real
     frame count, duration, average fps, the phone's claimed capture fps,
     and audio parameters. #>
  param([Parameter(Mandatory)][string]$Path)

  $raw = Invoke-FFprobeJson -Arguments @(
            '-v','error','-print_format','json','-show_format','-show_streams','-show_chapters','--',$Path)
  if ([string]::IsNullOrWhiteSpace($raw)) { throw "ffprobe returned nothing for: $Path" }
  $j = $raw | ConvertFrom-Json

  # Video streams split into REAL video and cover art: an "attached_pic" is a
  # one-frame PNG/JPEG the container presents as a video stream (iTunes-style
  # cover, podcast art). It must never be treated as THE video -- in some files
  # it is stream 0 -- and it must never be re-encoded, only copied.
  $vidsAll = @($j.streams | Where-Object codec_type -eq 'video')
  $isPic = { param($s) ($s.PSObject.Properties.Name -contains 'disposition') -and ($s.disposition.PSObject.Properties.Name -contains 'attached_pic') -and ([int]$s.disposition.attached_pic -eq 1) }
  $realVids = @($vidsAll | Where-Object { -not (& $isPic $_) })
  $v = if ($realVids.Count) { $realVids[0] } else { $vidsAll | Select-Object -First 1 }
  $a = $j.streams | Where-Object codec_type -eq 'audio' | Select-Object -First 1
  if (-not $v) { throw "No video stream in: $Path" }
  $pics = @(); $vi = 0
  foreach ($s in $vidsAll) {
    if (& $isPic $s) { $pics += [pscustomobject]@{ Index = $vi; Codec = $s.codec_name } }   # Index = the N in 0:v:N
    $vi++
  }
  # Matroska attachments (subtitle fonts, cover files): carried with -map 0:t
  $atts = @(); $ti = 0
  foreach ($s in @($j.streams | Where-Object codec_type -eq 'attachment')) {
    $tags = if ($s.PSObject.Properties.Name -contains 'tags') { $s.tags } else { $null }
    $atts += [pscustomobject]@{
      Index    = $ti
      # bare name: ffmpeg stores whatever path was given to -attach, absolute included
      Filename = $(if ($tags -and $tags.PSObject.Properties.Name -contains 'filename') { Split-Path -Leaf ([string]$tags.filename) } else { "attachment_$ti" })
      Mimetype = $(if ($tags -and $tags.PSObject.Properties.Name -contains 'mimetype') { $tags.mimetype } else { '' })
    }
    $ti++
  }

  # EVERY audio and subtitle stream, with its per-type index (the N in 0:a:N /
  # 0:s:N). A DVD rip carries music+cues / cues-only / commentary as three audio
  # tracks plus bitmap subtitles; mapping only 0:a:0 silently discarded the
  # rest (2026-09-08, Focus T25). AudioCodec/AudioCh below stay "first track"
  # for callers that never cared about more than one.
  $audioAll = @(); $ai = 0
  foreach ($s in @($j.streams | Where-Object codec_type -eq 'audio')) {
    $tags = if ($s.PSObject.Properties.Name -contains 'tags') { $s.tags } else { $null }
    $audioAll += [pscustomobject]@{
      Index    = $ai
      Codec    = $s.codec_name
      Channels = $(if ($s.PSObject.Properties.Name -contains 'channels') { [int]$s.channels } else { 0 })
      Language = $(if ($tags -and $tags.PSObject.Properties.Name -contains 'language') { $tags.language } else { '' })
      Title    = $(if ($tags -and $tags.PSObject.Properties.Name -contains 'title')    { $tags.title }    else { '' })
    }
    $ai++
  }
  # bitmap subtitle codecs cannot be muxed into MP4 -- they force a .mkv output
  $bitmapSubCodecs = @('dvd_subtitle','hdmv_pgs_subtitle','dvb_subtitle','xsub')
  $subsAll = @(); $si = 0
  foreach ($s in @($j.streams | Where-Object codec_type -eq 'subtitle')) {
    $tags = if ($s.PSObject.Properties.Name -contains 'tags') { $s.tags } else { $null }
    $subsAll += [pscustomobject]@{
      Index    = $si
      Codec    = $s.codec_name
      Bitmap   = ($bitmapSubCodecs -contains $s.codec_name)
      Language = $(if ($tags -and $tags.PSObject.Properties.Name -contains 'language') { $tags.language } else { '' })
    }
    $si++
  }
  # data streams: kept as a tag list so a caller can tell a chapter track
  # (QuickTime 'text' -- carried as container chapters, see below) from
  # genuine opaque data (DVD nav 'dvd_nav_packet', timecode 'tmcd')
  $dataTags = @($j.streams | Where-Object codec_type -eq 'data' | ForEach-Object {
    if ($_.PSObject.Properties.Name -contains 'codec_tag_string') { $_.codec_tag_string } else { $_.codec_name } })
  $dataCount = $dataTags.Count
  # Chapters: ffmpeg lifts an MP4/MOV chapter track into container chapters and
  # -map_chapters (default 0) writes them into the output. They are verified
  # like any other track (count, start, end, title) -- a T25 DVD rip carried 15
  # of them as a 'text' data stream the encoder was quietly dropping (2026-09-08).
  $chapters = @()
  if ($j.PSObject.Properties.Name -contains 'chapters') {
    foreach ($c in @($j.chapters)) {
      $ctags = if ($c.PSObject.Properties.Name -contains 'tags') { $c.tags } else { $null }
      $chapters += [pscustomobject]@{
        Start = [math]::Max(0.0, [double]$c.start_time)   # MP4 may place chapter 1 before 0; Matroska clamps it
        End   = [double]$c.end_time
        Title = $(if ($ctags -and $ctags.PSObject.Properties.Name -contains 'title') { [string]$ctags.title } else { '' })
      }
    }
  }

  # rotation lives in stream side data as a negative-degree display matrix
  $rot = 0
  if ($v.PSObject.Properties.Name -contains 'side_data_list') {
    foreach ($sd in $v.side_data_list) {
      if ($sd.PSObject.Properties.Name -contains 'rotation') { $rot = [int]$sd.rotation; break }
    }
  }

  $dur    = [double]$j.format.duration
  $frames = 0
  if ($v.PSObject.Properties.Name -contains 'nb_frames' -and $v.nb_frames) { $frames = [int]$v.nb_frames }

  # nb_frames is an MP4/MOV container field; Matroska does not store it, so
  # every OBS-style .mkv probed as frames=0 and was wrongly rejected by the
  # "single frame" gate. When it is absent, estimate from duration x
  # avg_frame_rate. Verification never trusts this value - it counts REAL
  # decoded frames (Count-DecodedFrames) - so the estimate only feeds the
  # survey gate and progress totals.
  # FramesEstimated marks the result as an ESTIMATE, not a count. duration x
  # avg_frame_rate lands within a frame or two of the truth, which is fine for a
  # survey gate but fatal to any exact comparison: a 2h18m .mkv estimated at
  # 353,702 against a stream that decodes 353,700 made encode_batch re-encode
  # the whole file on every resume (~6 h wasted, 2026-08-25). Callers comparing
  # frame counts must consult this flag -- see Test-FrameParity.
  $framesEstimated = $false
  if ($frames -le 1 -and $dur -gt 0 -and
      $v.PSObject.Properties.Name -contains 'avg_frame_rate' -and
      $v.avg_frame_rate -match '^(\d+)/(\d+)$' -and [int]$Matches[2] -ne 0) {
    $rate = [double]$Matches[1] / [double]$Matches[2]
    if ($rate -gt 0) { $frames = [int][math]::Round($dur * $rate); $framesEstimated = $true }
  }

  $avgFps = if ($dur -gt 0 -and $frames -gt 0) { [math]::Round($frames / $dur, 3) } else { 0 }

  $capFps = $null
  if ($j.format.PSObject.Properties.Name -contains 'tags') {
    $t = $j.format.tags
    if ($t.PSObject.Properties.Name -contains 'com.android.capture.fps') {
      $capFps = [double]$t.'com.android.capture.fps'
    }
  }

  # effective on-screen dimensions after the rotation matrix is applied
  $dispW = $v.width; $dispH = $v.height
  if ([math]::Abs($rot) -eq 90 -or [math]::Abs($rot) -eq 270) { $dispW = $v.height; $dispH = $v.width }

  [pscustomobject]@{
    Path         = $Path
    Name         = Split-Path $Path -Leaf
    Bytes        = [int64]$j.format.size
    Codec        = $v.codec_name
    CodecTag     = $v.codec_tag_string
    Width        = [int]$v.width
    Height       = [int]$v.height
    DisplayW     = [int]$dispW
    DisplayH     = [int]$dispH
    Rotation     = $rot
    PixFmt       = $v.pix_fmt
    ColorTransfer= $(if ($v.PSObject.Properties.Name -contains 'color_transfer') { $v.color_transfer } else { '' })
    Frames       = $frames
    FramesEstimated = $framesEstimated
    Duration     = $dur
    AvgFps       = $avgFps
    CaptureFps   = $capFps
    VfrRatio     = $(if ($capFps) { [math]::Round($avgFps / $capFps, 3) } else { $null })
    Mbps         = $(if ($dur -gt 0) { [math]::Round([int64]$j.format.size * 8 / $dur / 1e6, 1) } else { 0 })
    AudioCodec   = $(if ($a) { $a.codec_name } else { '' })
    AudioCh      = $(if ($a) { [int]$a.channels } else { 0 })
    AudioCount   = $audioAll.Count
    AudioStreams = $audioAll
    SubtitleCount   = $subsAll.Count
    SubtitleStreams = $subsAll
    HasBitmapSubs   = [bool](@($subsAll | Where-Object Bitmap).Count)
    DataStreams     = $dataCount
    DataTags        = $dataTags
    ChapterCount    = $chapters.Count
    Chapters        = $chapters
    VideoCount      = $realVids.Count      # REAL video streams (cover art excluded)
    AttachedPics    = $pics
    Attachments     = $atts
    AttachmentCount = $atts.Count
    CreationTime = $(if ($j.format.PSObject.Properties.Name -contains 'tags' -and
                         $j.format.tags.PSObject.Properties.Name -contains 'creation_time')
                     { $j.format.tags.creation_time } else { '' })
    Location     = $(if ($j.format.PSObject.Properties.Name -contains 'tags' -and
                         $j.format.tags.PSObject.Properties.Name -contains 'location')
                     { $j.format.tags.location } else { '' })
    Is4K         = ([int]$v.width -ge 3000)
  }
}

# ------------------------------------------------------ multi-track sources
function Get-OutputExtension {
  <# The container an encode of this source must use. MP4 cannot carry bitmap
     subtitles (dvd_subtitle / PGS / DVB) at all, and text subtitles (subrip,
     ass) only after a re-encode to mov_text -- which is not a streamcopy and
     would not verify by MD5. So ANY subtitle stream sends the output to
     Matroska, which carries every subtitle codec verbatim. Sources without
     subtitles keep the canonical .mp4 (see Get-EncodedPath). #>
  param([Parameter(Mandatory)]$Info)   # from Get-VideoInfo
  $n = $Info.PSObject.Properties.Name
  if ($n -contains 'SubtitleCount'   -and [int]$Info.SubtitleCount   -gt 0) { return '.mkv' }
  if ($n -contains 'AttachmentCount' -and [int]$Info.AttachmentCount -gt 0) { return '.mkv' }   # MP4 has no attachments
  return '.mp4'
}

function Get-StreamMaps {
  <# The -map arguments for a source: the first REAL video stream, EVERY audio
     stream, EVERY subtitle stream, every cover-art picture and (Matroska) every
     attachment. Codec directives for the copied streams live in
     Get-StreamCopyArgs and must be placed AFTER the encoder args -- see there.
     Before 2026-09-08 this was a hardcoded 0:v:0 + 0:a:0, which quietly threw
     away every audio track but the first on multi-track sources. #>
  param([Parameter(Mandatory)]$Info)   # from Get-VideoInfo
  $n = $Info.PSObject.Properties.Name
  # the real video may not be 0:v:0 when cover art comes first in the container
  $realIdx = 0
  if ($n -contains 'AttachedPics' -and $Info.AttachedPics.Count) {
    $picIdx = @($Info.AttachedPics | ForEach-Object { [int]$_.Index })
    while ($picIdx -contains $realIdx) { $realIdx++ }
  }
  $maps = @('-map',"0:v:$realIdx")
  $nA = if ($n -contains 'AudioCount') { [int]$Info.AudioCount } elseif ($Info.AudioCodec) { 1 } else { 0 }
  for ($k = 0; $k -lt $nA; $k++) { $maps += @('-map',"0:a:$k") }
  $nS = if ($n -contains 'SubtitleCount') { [int]$Info.SubtitleCount } else { 0 }
  for ($k = 0; $k -lt $nS; $k++) { $maps += @('-map',"0:s:$k") }
  if ($n -contains 'AttachedPics') { foreach ($p in $Info.AttachedPics) { $maps += @('-map',"0:v:$($p.Index)") } }
  if ($n -contains 'AttachmentCount' -and [int]$Info.AttachmentCount -gt 0) { $maps += @('-map','0:t') }   # 0:t on a source without attachments is a hard error
  return $maps
}

function Get-StreamCopyArgs {
  <# Codec directives for every stream that is carried by copy. These MUST come
     after Get-EncoderArgs / Get-CommonTailArgs on the command line: ffmpeg lets
     a later generic '-c:v libx265' override an earlier '-c:v:1 copy', so a
     cover-art PNG placed before the encoder args got re-encoded as HEVC and
     the MP4 mux failed (measured 2026-09-08).
       -c:s copy                       every subtitle track verbatim
       -c:v:k copy + attached_pic      cover art, k = 1.. in output order
       -dn                             data streams (DVD nav, timecode) dropped #>
  param([Parameter(Mandatory)]$Info)   # from Get-VideoInfo
  $n = $Info.PSObject.Properties.Name; $args = @()
  if ($n -contains 'SubtitleCount' -and [int]$Info.SubtitleCount -gt 0) { $args += @('-c:s','copy') }
  if ($n -contains 'AttachedPics') {
    $k = 1
    foreach ($p in $Info.AttachedPics) { $args += @("-c:v:$k",'copy',"-disposition:v:$k",'attached_pic'); $k++ }
  }
  $args += @('-dn')
  return $args
}

# ------------------------------------------------------------- encoder recipes
function Get-EncoderArgs {
  <# Video-codec arguments only. The preservation tail is added by Get-CommonTailArgs. #>
  param(
    [Parameter(Mandatory)][ValidateSet('x265','hevc_nvenc','av1_nvenc')][string]$Codec,
    [Parameter(Mandatory)][int]$Quality,      # CRF for x265, CQ for NVENC
    [string]$X265Preset = 'slow'
  )

  switch ($Codec) {
    'x265' {
      @('-c:v','libx265','-preset',$X265Preset,'-crf',"$Quality",
        '-pix_fmt','yuv420p',
        '-x265-params','aq-mode=3:aq-strength=0.9:limit-sao=1:bframes=5:rc-lookahead=40',
        '-tag:v:0','hvc1')   # scoped to the encoded stream: a generic -tag:v also hits a COPIED cover-art stream and the mux fails
    }
    'hevc_nvenc' {
      @('-c:v','hevc_nvenc','-preset','p7','-tune','hq',
        '-rc','vbr','-cq',"$Quality",'-b:v','0','-maxrate','80M','-bufsize','160M',
        '-spatial-aq','1','-temporal-aq','1','-rc-lookahead','32',
        '-bf','4','-b_ref_mode','middle',
        '-pix_fmt','yuv420p','-tag:v:0','hvc1')   # scoped to the encoded stream: a generic -tag:v also hits a COPIED cover-art stream and the mux fails
    }
    'av1_nvenc' {
      @('-c:v','av1_nvenc','-preset','p7','-tune','hq',
        '-rc','vbr','-cq',"$Quality",'-b:v','0','-maxrate','80M','-bufsize','160M',
        '-spatial-aq','1','-temporal-aq','1','-rc-lookahead','32','-bf','3',
        '-pix_fmt','yuv420p')
    }
  }
}

function Get-CommonTailArgs {
  <# The preservation contract. Every one of these matters -- see the plan.
       fps_mode passthrough  : keeps the original VFR timestamps exactly
       video_track_timescale : matches the source 1/90000 timebase, no rounding drift
       c:a copy              : audio stays bit-for-bit identical
       map_metadata + movflags: carries creation_time, GPS, com.samsung.* tags
       faststart             : moves the moov atom up front for smooth playback

     -NoMetadataTags drops +use_metadata_tags: with that flag the MP4 muxer
     silently DISCARDS a copied cover-art stream (one packet muxed, nothing in
     the file, exit 0 -- measured 2026-09-08). creation_time and location are
     standard keys and survive without it; only vendor keys (com.samsung.*)
     need it, and phone footage never carries cover art. #>
  param([switch]$NoMetadataTags)
  $movflags = if ($NoMetadataTags) { '+faststart' } else { '+use_metadata_tags+faststart' }
  @('-c:a','copy',
    # copyinkf: 2020-era OBS .mkv writes AAC packets with NO keyframe flag, and
    # ffmpeg streamcopy silently drops every unflagged packet while waiting for
    # a keyframe that never comes -- the output archives were losing their
    # entire audio track (caught by the audio-md5 verify gate, 2026-08-18).
    # For normally-flagged sources every audio packet is a keyframe, so this
    # is a no-op there; it only applies to copied streams, never re-encodes.
    '-copyinkf',
    '-fps_mode','passthrough',
    '-video_track_timescale','90000',
    '-map_metadata','0',
    '-movflags',$movflags)
}

# ------------------------------------------------------------------- VMAF
function Get-VmafModel {
  <# Prefer the 4K-viewing model; fall back to the 1080p default if this
     ffmpeg build does not embed it. Probed once, cached. #>
  if ($script:VmafModelCached) { return $script:VmafModelCached }

  $r = Invoke-FFmpegCapture -Arguments @(
          '-hide_banner','-nostdin',
          '-f','lavfi','-i','testsrc2=size=256x256:rate=1:duration=1',
          '-f','lavfi','-i','testsrc2=size=256x256:rate=1:duration=1',
          '-lavfi','[0:v][1:v]libvmaf=model=version=vmaf_4k_v0.6.1:n_threads=2',
          '-f','null','-')
  $probe = $r.Text

  $script:VmafModelCached = if ($r.ExitCode -ne 0 -or
                                $probe -match 'Could not read model' -or
                                $probe -match 'Unsupported model' -or
                                $probe -match 'could not.*model') {
    'version=vmaf_v0.6.1'
  } else {
    'version=vmaf_4k_v0.6.1'
  }
  return $script:VmafModelCached
}

function ConvertTo-FilterPath {
  <# ffmpeg filter args treat ':' as an option separator and '\' as an escape,
     so a Windows path must be rewritten before it can be embedded in a
     filtergraph. Forward slashes, and the drive colon needs a DOUBLE backslash
     -- it passes through two escaping layers (filtergraph, then option value).
     A single backslash terminates the value early and yields
     "No option name near '/Users/...'". Verified against ffmpeg 8.0.1. #>
  param([Parameter(Mandatory)][string]$Path)
  return ($Path -replace '\\','/') -replace ':','\\:'
}

function Invoke-Vmaf {
  <# Frame-exact VMAF between a distorted file and its reference.

     Alignment: both streams are trimmed by FRAME INDEX (not by input seek),
     because input seeking lands on keyframes that differ between the source
     and the re-encode, which would silently compare mismatched frames.

     Returns mean / min / harmonic mean / 1%-low, or $null on failure. #>
  param(
    [Parameter(Mandatory)][string]$Distorted,
    [Parameter(Mandatory)][string]$Reference,
    [int]$StartFrame = 0,
    [int]$EndFrame   = 0,        # 0 = to the end
    [int]$Threads    = 0,        # 0 = let libvmaf pick
    [switch]$HwDecode,
    [string]$LogPath,
    [string]$Model               # e.g. 'version=vmaf_v0.6.1'; default = best available
  )

  if (-not $LogPath) { $LogPath = Join-Path $env:TEMP ("vmaf_" + [guid]::NewGuid().ToString('N') + ".json") }
  $model   = if ($Model) { $Model } else { Get-VmafModel }
  $logEsc  = ConvertTo-FilterPath $LogPath
  if ($Threads -le 0) {
    # ARCHIVE_ENCODER_VMAF_THREADS caps libvmaf without editing call sites --
    # at the default (cores-2 = 14 of 16 here) a verification sweep visibly
    # chokes the desktop. Set it to 4-6 for a background-mannered sweep.
    $envCap = $env:ARCHIVE_ENCODER_VMAF_THREADS
    if ($envCap -and [int]$envCap -gt 0) { $Threads = [int]$envCap }
    else { $Threads = [Math]::Max(1, [Environment]::ProcessorCount - 2) }
  }

  $trim = if ($EndFrame -gt 0) { "trim=start_frame=$StartFrame`:end_frame=$EndFrame," }
          elseif ($StartFrame -gt 0) { "trim=start_frame=$StartFrame," }
          else { '' }

  # 'settb=1/1000,setpts=N' forces INDEX-BASED frame pairing, and is load-bearing.
  #
  # libvmaf joins its two inputs through ffmpeg's framesync, which matches frames
  # by TIMESTAMP. These sources are VFR -- frame deltas alternate 1499/1500 on a
  # 1/90000 timebase because the phone shoots a shade off 60.000 fps -- and the
  # encode's timestamps, regenerated by -fps_mode passthrough, differ from the
  # source's by sub-frame amounts. That drift accumulates until it passes half a
  # frame interval, whereupon framesync slips one frame and every later comparison
  # is against the WRONG reference.
  #
  # Measured on 20251112_151941 (626 frames): the old 'setpts=PTS-STARTPTS' form
  # emitted 627 pairs and scored mean 60.54 / 1%low 8.25, collapsing from frame
  # ~305 onward, while the file is in fact perfect -- index pairing gives mean
  # 99.52 / 1%low 97.46 over the correct 626 pairs. The same artifact depressed
  # calibration clip B's 1% low from 96.46 to 89.55 and produced the "unexplained
  # tail decline" that survived five other hypotheses.
  #
  # Rewriting PTS to the frame ordinal on BOTH sides makes frame k always meet
  # frame k. A source-vs-itself control returns exactly 100.00 under this form.
  $sync = 'settb=1/1000,setpts=N'

  $lavfi = "[0:v]${trim}${sync}[dist];" +
           "[1:v]${trim}${sync}[ref];" +
           "[dist][ref]libvmaf=model=$model" +
           ":log_path=$logEsc`:log_fmt=json:n_threads=$Threads"

  $pre = @()
  if ($HwDecode) { $pre = @('-hwaccel','cuda') }

  $ffArgs = @('-hide_banner','-nostdin','-v','error') +
            $pre + @('-i', $Distorted) +
            $pre + @('-i', $Reference) +
            @('-lavfi', $lavfi, '-f','null','-')

  $sw = [Diagnostics.Stopwatch]::StartNew()
  $null = Invoke-FFmpegCapture -Arguments $ffArgs
  $sw.Stop()

  if (-not (Test-Path -LiteralPath $LogPath)) { return $null }

  try {
    $vj = Get-Content -LiteralPath $LogPath -Raw | ConvertFrom-Json
  } catch { return $null }

  $scores = @($vj.frames | ForEach-Object { [double]$_.metrics.vmaf })
  if ($scores.Count -eq 0) { return $null }

  $sorted = $scores | Sort-Object
  $idx1   = [Math]::Max(0, [int][Math]::Floor($sorted.Count * 0.01) - 1)

  [pscustomobject]@{
    Mean         = [math]::Round($vj.pooled_metrics.vmaf.mean, 3)
    Min          = [math]::Round($vj.pooled_metrics.vmaf.min, 3)
    HarmonicMean = [math]::Round($vj.pooled_metrics.vmaf.harmonic_mean, 3)
    P1Low        = [math]::Round($sorted[$idx1], 3)
    FrameCount   = $scores.Count
    Model        = $model
    Seconds      = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    LogPath      = $LogPath
  }
}

# ------------------------------------------------------- real decoded frames
function Get-DecodedFrameCount {
  <# Counts frames by ACTUALLY DECODING the stream. nb_frames is container
     metadata and can lie -- OBS recordings routinely claim one more frame than
     the stream yields, because the final packet (cut mid-GOP at recording stop)
     produces no displayable frame. Costs a full decode; use as the tie-breaker
     when metadata counts disagree, not as the fast path. Returns -1 on failure. #>
  param([Parameter(Mandatory)][string]$Path)
  $r = Invoke-FFmpegCapture -Arguments @(
          '-hide_banner','-nostdin','-i',$Path,'-map','0:v:0','-f','null','-')
  $m = [regex]::Matches($r.Text, 'frame=\s*(\d+)')
  if ($m.Count) { return [int]$m[$m.Count-1].Groups[1].Value }
  return -1
}

function Test-FrameParity {
  <# Does an output hold every frame of its source?

     The fast path compares container frame counts. They disagree for two
     legitimate reasons, and BOTH must be resolved by decoding rather than by
     rejecting the encode:
       * OBS-style recordings claim one more frame than the stream decodes --
         the final packet, cut mid-GOP when recording stops, yields no
         displayable frame.
       * Matroska stores no nb_frames at all, so the source count is an
         ESTIMATE (duration x avg_frame_rate, see Get-VideoInfo) that lands a
         frame or two off. Demanding exact equality against an estimate made
         encode_batch discard and re-encode complete .mkv outputs on every
         resume.

     A decode is expensive, so it is spent only when the gap is small enough to
     be metadata noise (<=0.5% of the frame count, floor 4). A genuinely
     truncated encode fails fast and cheaply.

     Returns @{ Ok=[bool]; Note=[string]; DecodedFrames=[int] } -- Note is
     human-readable provenance for the log, empty when the fast path settled it. #>
  param(
    [Parameter(Mandatory)]$SourceInfo,   # from Get-VideoInfo
    [Parameter(Mandatory)]$OutputInfo    # from Get-VideoInfo
  )
  if ($OutputInfo.Frames -eq $SourceInfo.Frames) {
    return @{ Ok = $true; Note = ''; DecodedFrames = -1 }
  }
  $gap = [math]::Abs($OutputInfo.Frames - $SourceInfo.Frames)
  $tol = [math]::Max(4, [int][math]::Ceiling($SourceInfo.Frames * 0.005))
  if ($gap -gt $tol) {
    return @{ Ok = $false; Note = "gap $gap frames exceeds tolerance $tol -- not metadata noise"; DecodedFrames = -1 }
  }
  $decoded = Get-DecodedFrameCount -Path $SourceInfo.Path
  # The OUTPUT can be an estimate too: a .mkv output (multi-track sources with
  # bitmap subtitles) stores no nb_frames, and its container duration is the
  # LONGEST stream's -- DVD audio runs ~50 ms past the video, so the estimate
  # came out 2 frames high and a complete encode was held aside as a mismatch
  # (Focus T25, 2026-09-08). An estimate is never compared against a count.
  $outFrames = $OutputInfo.Frames; $outNote = ''
  if ($OutputInfo.PSObject.Properties.Name -contains 'FramesEstimated' -and $OutputInfo.FramesEstimated) {
    $decodedOut = Get-DecodedFrameCount -Path $OutputInfo.Path
    if ($decodedOut -ge 0) { $outFrames = $decodedOut; $outNote = ", output estimate $($OutputInfo.Frames) decodes to $decodedOut" }
  }
  if ($decoded -ge 0 -and $outFrames -eq $decoded) {
    $why = if ($SourceInfo.FramesEstimated) { 'container stores no frame count, estimate was' } else { 'container claims' }
    return @{ Ok = $true; DecodedFrames = $decoded
              Note = " ($why $($SourceInfo.Frames), stream decodes to $decoded$outNote -- encode complete)" }
  }
  return @{ Ok = $false; DecodedFrames = $decoded
            Note = "source decodes to $decoded, output holds $outFrames$outNote" }
}

# --------------------------------------------------------- source <-> encode
function Get-EncodedPath {
  <# Where the encode of a given source file lives.

     Outputs are ALWAYS .mp4: the encoder writes an MP4 stream, and naming it
     after the source extension produced files like "recording.mkv" that are
     actually MP4 (11 of them in the 2026-08-25 run). Players cope; an archive
     and any tool that trusts extensions do not.

     Trees encoded before that change kept the source extension, so when the
     canonical .mp4 is absent and a legacy same-name file is present, the legacy
     path is returned -- existing archives keep verifying without a re-encode. #>
  param(
    [Parameter(Mandatory)][string]$EncDir,
    [Parameter(Mandatory)][string]$SourceName,  # leaf name, e.g. 'clip.mkv'
    # The container this source's encode is written in -- '.mp4' unless the
    # source carries bitmap subtitles (see Get-OutputExtension). Readers that
    # only have a name pass nothing and get whichever output exists.
    [string]$Extension = '.mp4'
  )
  $stem = [IO.Path]::GetFileNameWithoutExtension($SourceName)
  $canonical = Join-Path $EncDir ($stem + $Extension)
  if (Test-Path -LiteralPath $canonical) { return $canonical }
  # an existing output in the other container (multi-track sources encode to .mkv)
  foreach ($ext in @('.mp4','.mkv')) {
    if ($ext -eq $Extension) { continue }
    $alt = Join-Path $EncDir ($stem + $ext)
    if (Test-Path -LiteralPath $alt) { return $alt }
  }
  $legacy = Join-Path $EncDir $SourceName
  if ($legacy -ne $canonical -and (Test-Path -LiteralPath $legacy)) { return $legacy }
  return $canonical
}

# ------------------------------------------------------------- chroma fidelity
function Invoke-ChromaSsim {
  <# Per-plane SSIM (Y/U/V) between an encode and its source over a frame
     window. Exists because VMAF is luma-dominant: a pure COLOR defect --
     desaturation, a chroma plane swap, a matrix mix-up -- could sail through
     the VMAF gates almost unnoticed. Uses the same index-based pairing as
     Invoke-Vmaf (settb+setpts=N) because framesync's timestamp matching slips
     on VFR input. Returns Y/U/V/All SSIM or $null. #>
  param(
    [Parameter(Mandatory)][string]$Distorted,
    [Parameter(Mandatory)][string]$Reference,
    [int]$StartFrame = 0,
    [int]$EndFrame = 0
  )
  $trim = if ($EndFrame -gt 0) { "trim=start_frame=$StartFrame`:end_frame=$EndFrame," }
          elseif ($StartFrame -gt 0) { "trim=start_frame=$StartFrame," }
          else { '' }
  $sync = 'settb=1/1000,setpts=N'
  $lavfi = "[0:v]${trim}${sync}[d];[1:v]${trim}${sync}[r];[d][r]ssim"
  $r = Invoke-FFmpegCapture -Arguments @(
        '-hide_banner','-nostdin','-i',$Distorted,'-i',$Reference,
        '-lavfi',$lavfi,'-f','null','-')
  $m = [regex]::Match($r.Text, '(?s)SSIM Y:([0-9.]+).*?U:([0-9.]+).*?V:([0-9.]+).*?All:([0-9.]+)')
  if ($m.Success) {
    return [pscustomobject]@{
      Y = [double]$m.Groups[1].Value; U = [double]$m.Groups[2].Value
      V = [double]$m.Groups[3].Value; All = [double]$m.Groups[4].Value }
  }
  return $null
}

# ----------------------------------------------------------- image color info
function Get-ImageColorInfo {
  <# Detects an embedded ICC profile and its primaries. WebP cannot carry ICC
     (verified: ffmpeg drops it, with or without iccgen), and dropping a
     Display-P3 profile visibly desaturates the photo in color-managed viewers
     even when the pixel VALUES survive perfectly -- caught by the operator's
     eyes on real S24U photos, not by SSIM. #>
  param([Parameter(Mandatory)][string]$Path)
  $raw = Invoke-FFprobeJson -Arguments @('-v','error','-select_streams','v:0',
           '-show_frames','-read_intervals','%+#1','--',$Path)
  $hasIcc = ($raw -match 'ICC profile')
  $prim = ''; $matrix = ''; $range = ''
  if ($hasIcc) {
    $r = Invoke-FFmpegCapture -Arguments @('-hide_banner','-nostdin','-v','info','-i',$Path,
          '-frames:v','1','-vf','iccdetect,showinfo','-f','null','-')
    $prim   = [regex]::Match($r.Text, 'color_primaries:(\w+)').Groups[1].Value
    $matrix = [regex]::Match($r.Text, 'color_space:(\w+)').Groups[1].Value
    $range  = [regex]::Match($r.Text, 'color_range:(\w+)').Groups[1].Value
  }
  [pscustomobject]@{ HasIcc = $hasIcc; Primaries = $prim; Matrix = $matrix; Range = $range }
}

function Get-P3MapFilter {
  <# zscale filter that gamut-maps Display-P3 pixels to sRGB, so the untagged
     WebP renders with CORRECT color in every viewer (verified on real photos:
     numeric SAT 18.66 -> 22.13, matching the P3 rendering intent). Slightly
     lossy for colors outside sRGB entirely -- lossy tier only. #>
  param([Parameter(Mandatory)]$ColorInfo)
  $mIn = switch ($ColorInfo.Matrix) { 'bt470bg' {'470bg'} 'smpte170m' {'170m'} 'bt709' {'709'} default {'470bg'} }
  $rIn = if ($ColorInfo.Range -eq 'tv') { 'limited' } else { 'full' }
  return "zscale=rangein=$rIn`:primariesin=smpte432:transferin=iec61966-2-1:matrixin=$mIn`:primaries=709:transfer=iec61966-2-1:matrix=170m:range=full"
}

# ---------------------------------------------------------- audio bit-exactness
function Get-AudioStreamMd5 {
  <# MD5 of the COPIED audio packets. Identical source/output hashes prove the
     audio was never re-encoded -- a guarantee the video side cannot have. #>
  param([Parameter(Mandatory)][string]$Path, [int]$Index = 0)   # Index = the N in 0:a:N
  $r = Invoke-FFmpegCapture -Arguments @(
          '-hide_banner','-nostdin','-v','error','-i',$Path,
          '-map',"0:a:$Index",'-c','copy','-copyinkf','-f','md5','-')
  if ($r.Text -match 'MD5=([0-9a-fA-F]+)') {
    $md5 = $Matches[1].ToLower()
    # d41d8cd9... is the md5 of ZERO BYTES: the muxer ran but no packet reached
    # it. Treating it as a real hash would let two empty streams compare equal
    # and false-PASS a file whose audio was silently dropped. No audio = null.
    if ($md5 -eq 'd41d8cd98f00b204e9800998ecf8427e') { return $null }
    return $md5
  }
  return $null
}

function Get-StreamPacketMd5 {
  <# MD5 of the copied packets of ANY stream given a selector such as '0:v:2'
     (cover art) -- the generic form of Get-AudioStreamMd5. Null when nothing
     reached the muxer. #>
  param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Selector)
  $r = Invoke-FFmpegCapture -Arguments @(
          '-hide_banner','-nostdin','-v','error','-i',$Path,
          '-map',$Selector,'-c','copy','-f','md5','-')
  if ($r.Text -match 'MD5=([0-9a-fA-F]+)') {
    $md5 = $Matches[1].ToLower()
    if ($md5 -eq 'd41d8cd98f00b204e9800998ecf8427e') { return $null }
    return $md5
  }
  return $null
}

function Get-SubtitleStreamMd5 {
  <# MD5 of the COPIED packets of subtitle stream 0:s:Index. Same contract as
     Get-AudioStreamMd5: equal hashes prove the track was carried untouched;
     the zero-byte MD5 (no packet reached the muxer) is reported as null. #>
  param([Parameter(Mandatory)][string]$Path, [int]$Index = 0)
  $r = Invoke-FFmpegCapture -Arguments @(
          '-hide_banner','-nostdin','-v','error','-i',$Path,
          '-map',"0:s:$Index",'-c','copy','-f','md5','-')
  if ($r.Text -match 'MD5=([0-9a-fA-F]+)') {
    $md5 = $Matches[1].ToLower()
    if ($md5 -eq 'd41d8cd98f00b204e9800998ecf8427e') { return $null }
    return $md5
  }
  return $null
}

function Get-AttachmentHashes {
  <# SHA-256 of every Matroska attachment, keyed by filename, obtained by
     dumping them to a scratch folder (ffmpeg -dump_attachment). Equal maps on
     source and output prove the fonts / cover files were carried verbatim.
     Returns an empty hashtable when the file has no attachments. #>
  param([Parameter(Mandatory)][string]$Path)
  $out = @{}
  $info = Get-VideoInfo -Path $Path
  if (-not $info.AttachmentCount) { return $out }
  $dir = Join-Path $env:TEMP ("att_" + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  Push-Location $dir
  try {
    # each attachment is dumped BY INDEX to a name we choose: dumping by its own
    # filename tag would write to an absolute path when the tag holds one, and
    # the wrapper cannot pass the empty-string form of -dump_attachment anyway
    $dumpArgs = @('-hide_banner','-nostdin','-v','error')
    foreach ($a in $info.Attachments) { $dumpArgs += @("-dump_attachment:t:$($a.Index)", (Join-Path $dir "att_$($a.Index)")) }
    $null = Invoke-FFmpegCapture -Arguments ($dumpArgs + @('-i',$Path,'-f','null','-'))
    foreach ($a in $info.Attachments) {
      $f = Join-Path $dir "att_$($a.Index)"
      if (Test-Path -LiteralPath $f) { $out[$a.Filename] = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLower() }
    }
  } finally {
    Pop-Location
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
  }
  return $out
}

# ------------------------------------------------------------------- utility
function Format-Bytes {
  param([Parameter(Mandatory)][double]$Bytes)
  if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes/1GB)) }
  if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes/1MB)) }
  return ('{0:N0} KB' -f ($Bytes/1KB))
}

function Assert-NotSourceDrive {
  <# Hard guard: refuse to write anywhere under a protected originals tree.
     Called by every script that produces output. Set the environment variable
     ARCHIVE_ENCODER_PROTECTED_ROOT to the folder holding your irreplaceable
     originals (e.g. [Environment]::SetEnvironmentVariable(
       'ARCHIVE_ENCODER_PROTECTED_ROOT','X:\My Originals','User')).
     Unset = no guard (the scripts still never write to their SourceDir). #>
  param(
    [Parameter(Mandatory)][string]$OutputPath,
    [string]$ProtectedRoot = $env:ARCHIVE_ENCODER_PROTECTED_ROOT
  )
  if ([string]::IsNullOrWhiteSpace($ProtectedRoot)) { return }
  $full = [System.IO.Path]::GetFullPath($OutputPath)
  if ($full.StartsWith($ProtectedRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw "REFUSING to write inside the protected originals tree: $full"
  }
}
