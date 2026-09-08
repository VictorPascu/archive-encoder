<#
  Toolchain smoke test. Validates the machinery the real job depends on,
  using a synthetic clip so no user footage is read or written.

  Covers:
    * Get-VideoInfo populates every field it promises
    * Get-EncoderArgs produces args ffmpeg actually accepts, for all 3 codecs
      (this is where hevc_nvenc / av1_nvenc option names get proven on this GPU)
    * the preservation tail muxes without error
    * frame-count parity through an encode
    * Get-AudioStreamMd5 detects identical vs re-encoded audio
    * Invoke-Vmaf: Windows path escaping, model selection, JSON parsing
#>

[CmdletBinding()]
# $PSScriptRoot is EMPTY in param defaults under `powershell -File` -- resolve in the body.
param([string]$WorkDir = '')

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\core\_common.ps1"
if (-not $WorkDir) { $WorkDir = Join-Path $PSScriptRoot 'smoke' }

if (-not (Test-Path -LiteralPath $WorkDir)) { New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null }

$pass = 0; $fail = 0
function Check {
  param([string]$Name, [bool]$Ok, [string]$Detail = '')
  if ($Ok) { $script:pass++; Write-Host ("  PASS  {0,-42} {1}" -f $Name, $Detail) -ForegroundColor Green }
  else     { $script:fail++; Write-Host ("  FAIL  {0,-42} {1}" -f $Name, $Detail) -ForegroundColor Red }
}

# ---------------------------------------------------------------- 0. synth src
Write-Host ""
Write-Host "=== Building synthetic 4K source (2s, HEVC + AAC) ===" -ForegroundColor Cyan
$src = Join-Path $WorkDir 'synth_src.mp4'
if (Test-Path -LiteralPath $src) { Remove-Item -LiteralPath $src -Force }

$null = Invoke-FFmpegCapture -Arguments @(
  '-hide_banner','-nostdin','-v','error',
  '-f','lavfi','-i','testsrc2=size=3840x2160:rate=60:duration=2',
  '-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=2',
  '-c:v','libx265','-preset','ultrafast','-crf','18','-pix_fmt','yuv420p','-tag:v','hvc1',
  '-c:a','aac','-b:a','256k','-ac','2',
  '-video_track_timescale','90000',
  $src)

Check 'synthetic source created' (Test-Path -LiteralPath $src)
if (-not (Test-Path -LiteralPath $src)) { Write-Host "Cannot continue."; exit 1 }

# ---------------------------------------------------------------- 1. probe
Write-Host ""
Write-Host "=== Get-VideoInfo ===" -ForegroundColor Cyan
$si = Get-VideoInfo -Path $src
Check 'width/height parsed'   ($si.Width -eq 3840 -and $si.Height -eq 2160) "$($si.Width)x$($si.Height)"
Check 'frame count parsed'    ($si.Frames -gt 100)                          "$($si.Frames) frames"
Check 'duration parsed'       ($si.Duration -gt 1.5)                        "$([math]::Round($si.Duration,2))s"
Check 'avg fps computed'      ($si.AvgFps -gt 50)                           "$($si.AvgFps) fps"
Check 'display dims computed' ($si.DisplayW -eq 3840)                       "rot=$($si.Rotation)"
Check 'audio detected'        ($si.AudioCodec -eq 'aac' -and $si.AudioCh -eq 2) "$($si.AudioCodec) $($si.AudioCh)ch"
Check 'Is4K flag'             ($si.Is4K -eq $true)

# ---------------------------------------------------------------- 2. audio md5
Write-Host ""
Write-Host "=== Get-AudioStreamMd5 ===" -ForegroundColor Cyan
$md5a = Get-AudioStreamMd5 -Path $src
Check 'audio md5 returned' ([bool]$md5a) $md5a

# ---------------------------------------------------------------- 3. VMAF model
Write-Host ""
Write-Host "=== VMAF model detection ===" -ForegroundColor Cyan
$model = Get-VmafModel
Check 'model resolved' ([bool]$model) $model
$escaped = ConvertTo-FilterPath 'L:\Some Dir\vmaf out.json'
Check 'filter path escaping' ($escaped -eq 'L\\:/Some Dir/vmaf out.json') $escaped

# ---------------------------------------------------------------- 4. encoders
Write-Host ""
Write-Host "=== Encoders (args + mux + frame parity + audio copy + VMAF) ===" -ForegroundColor Cyan

$cases = @(
  @{ Codec='x265';       Q=24; Preset='ultrafast' },   # fast preset: proving args, not speed
  @{ Codec='hevc_nvenc'; Q=28; Preset='slow'      },
  @{ Codec='av1_nvenc';  Q=34; Preset='slow'      }
)

foreach ($c in $cases) {
  Write-Host ""
  Write-Host ("--- {0} q={1} ---" -f $c.Codec, $c.Q) -ForegroundColor White
  $out = Join-Path $WorkDir ("synth_{0}_q{1}.mp4" -f $c.Codec, $c.Q)
  if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force }

  $ffArgs = @('-hide_banner','-nostdin','-v','error','-i',$src,'-map','0:v:0','-map','0:a:0') +
            (Get-EncoderArgs -Codec $c.Codec -Quality $c.Q -X265Preset $c.Preset) +
            (Get-CommonTailArgs) + @($out)

  $sw  = [Diagnostics.Stopwatch]::StartNew()
  $err = (Invoke-FFmpegCapture -Arguments $ffArgs).Text
  $sw.Stop()

  $made = Test-Path -LiteralPath $out
  Check 'encode + mux succeeded' $made ("{0:N1}s" -f $sw.Elapsed.TotalSeconds)
  if (-not $made) {
    $firstLines = (($err.Trim() -split "`r?`n") | Select-Object -First 3) -join ' | '
    Write-Host ("        ffmpeg said: " + $firstLines) -ForegroundColor DarkRed
    continue
  }

  $oi = Get-VideoInfo -Path $out
  Check 'frame count preserved' ($oi.Frames -eq $si.Frames) "$($oi.Frames) vs $($si.Frames)"
  Check 'duration preserved'    ([math]::Abs($oi.Duration - $si.Duration) -lt 0.1) `
        ("delta {0:N4}s" -f ($oi.Duration - $si.Duration))

  $md5b = Get-AudioStreamMd5 -Path $out
  Check 'audio bit-identical'   ($md5a -and $md5b -and $md5a -eq $md5b) `
        $(if ($md5a -eq $md5b) { 'hashes match' } else { "$md5a vs $md5b" })

  $v = Invoke-Vmaf -Distorted $out -Reference $src -HwDecode
  Check 'VMAF computed'         ([bool]$v) `
        $(if ($v) { "mean $($v.Mean)  1%low $($v.P1Low)  min $($v.Min)  over $($v.FrameCount) fr  in $($v.Seconds)s" } else { 'returned null' })
  if ($v) {
    Check 'VMAF in sane range'   ($v.Mean -gt 40 -and $v.Mean -le 100) "mean $($v.Mean)"
    Check 'VMAF frames = clip'   ($v.FrameCount -eq $si.Frames) "$($v.FrameCount) vs $($si.Frames)"
    Check 'VMAF used 4k model'   ($v.Model -like '*4k*') $v.Model

    # the two models are different scales -- prove the override works and that
    # we are not silently reading a 1080p-viewing score for 4K content
    $v1080 = Invoke-Vmaf -Distorted $out -Reference $src -HwDecode -Model 'version=vmaf_v0.6.1'
    Check 'model override honoured' ($v1080 -and $v1080.Mean -ne $v.Mean) `
          $(if ($v1080) { "4k=$($v.Mean)  1080p=$($v1080.Mean)" } else { 'null' })
  }

  Write-Host ("        size {0}  ({1} Mbps)" -f (Format-Bytes $oi.Bytes), $oi.Mbps) -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- 5. re-encoded audio must be DETECTED as different
Write-Host ""
Write-Host "=== Negative control: re-encoded audio must NOT hash equal ===" -ForegroundColor Cyan
$reAudio = Join-Path $WorkDir 'synth_reaudio.mp4'
if (Test-Path -LiteralPath $reAudio) { Remove-Item -LiteralPath $reAudio -Force }
$null = Invoke-FFmpegCapture -Arguments @(
    '-hide_banner','-nostdin','-v','error','-i',$src,'-map','0:v:0','-map','0:a:0',
    '-c:v','copy','-c:a','aac','-b:a','128k',$reAudio)
if (Test-Path -LiteralPath $reAudio) {
  $md5c = Get-AudioStreamMd5 -Path $reAudio
  Check 'detects re-encoded audio as different' ($md5c -ne $md5a) "$md5c"
} else {
  Check 'negative control built' $false
}

# ---------------------------------------------------------------- 5b. multi-track sources
# A source with several audio tracks must come out with ALL of them, each
# bit-identical, and the verifier must count them. (Before 2026-09-08 only
# 0:a:0 was mapped and only 0:a:0 was hashed -- the other tracks vanished
# without a word.)
Write-Host ""
Write-Host "=== Multi-track: every audio track carried and verified ===" -ForegroundColor Cyan
$mt = Join-Path $WorkDir 'synth_multitrack.mp4'
if (Test-Path -LiteralPath $mt) { Remove-Item -LiteralPath $mt -Force }
$null = Invoke-FFmpegCapture -Arguments @(
  '-hide_banner','-nostdin','-v','error',
  '-f','lavfi','-i','testsrc2=size=640x360:rate=30:duration=2',
  # audio deliberately outruns the video by 100 ms, as DVD audio does: a .mkv
  # output's frame count is estimated from the container duration (the
  # longest stream) and must NOT be judged against the source's real count
  '-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=2.1',
  '-f','lavfi','-i','sine=frequency=880:sample_rate=48000:duration=2.1',
  '-map','0:v:0','-map','1:a:0','-map','2:a:0',
  '-c:v','libx264','-preset','ultrafast','-crf','18','-pix_fmt','yuv420p',
  '-c:a','aac','-b:a','128k','-ac','2', $mt)
Check 'multi-track source created' (Test-Path -LiteralPath $mt)
if (Test-Path -LiteralPath $mt) {
  $mi = Get-VideoInfo -Path $mt
  Check 'AudioCount = 2'          ($mi.AudioCount -eq 2) "$($mi.AudioCount)"
  Check 'output extension .mp4'   ((Get-OutputExtension -Info $mi) -eq '.mp4')
  # any subtitle stream -- bitmap OR text -- must route the output to Matroska:
  # MP4 cannot hold bitmap subs at all and holds text subs only re-encoded
  $fakeText   = [pscustomobject]@{ SubtitleCount = 1; HasBitmapSubs = $false }
  $fakeBitmap = [pscustomobject]@{ SubtitleCount = 1; HasBitmapSubs = $true }
  Check 'text subtitles -> .mkv'   ((Get-OutputExtension -Info $fakeText)   -eq '.mkv')
  Check 'bitmap subtitles -> .mkv' ((Get-OutputExtension -Info $fakeBitmap) -eq '.mkv')
  $maps = Get-StreamMaps -Info $mi
  Check 'maps include 0:a:1'      ($maps -contains '0:a:1') ($maps -join ' ')
  $mtOut = Join-Path $WorkDir 'synth_multitrack_enc.mp4'
  if (Test-Path -LiteralPath $mtOut) { Remove-Item -LiteralPath $mtOut -Force }
  $null = Invoke-FFmpegCapture -Arguments (@('-hide_banner','-nostdin','-v','error','-i',$mt) + $maps +
            (Get-EncoderArgs -Codec 'x265' -Quality 24 -X265Preset 'ultrafast') + (Get-CommonTailArgs) + (Get-StreamCopyArgs -Info $mi) + @($mtOut))
  Check 'multi-track encode muxed' (Test-Path -LiteralPath $mtOut)
  if (Test-Path -LiteralPath $mtOut) {
    $mo = Get-VideoInfo -Path $mtOut
    Check 'both tracks present in output' ($mo.AudioCount -eq 2) "$($mo.AudioCount)"
    $ok0 = (Get-AudioStreamMd5 -Path $mt -Index 0) -eq (Get-AudioStreamMd5 -Path $mtOut -Index 0)
    $ok1 = (Get-AudioStreamMd5 -Path $mt -Index 1) -eq (Get-AudioStreamMd5 -Path $mtOut -Index 1)
    Check 'track 0 bit-identical'  $ok0
    Check 'track 1 bit-identical'  $ok1
    Check 'tracks are distinct'    ((Get-AudioStreamMd5 -Path $mt -Index 0) -ne (Get-AudioStreamMd5 -Path $mt -Index 1))
  }
  # the same encode into Matroska: no nb_frames, duration = audio's, so the
  # estimated count is HIGH -- parity must decode the output, not reject it
  $mkvOut = Join-Path $WorkDir 'synth_multitrack_enc.mkv'
  if (Test-Path -LiteralPath $mkvOut) { Remove-Item -LiteralPath $mkvOut -Force }
  $null = Invoke-FFmpegCapture -Arguments (@('-hide_banner','-nostdin','-v','error','-i',$mt) + $maps +
            (Get-EncoderArgs -Codec 'x265' -Quality 24 -X265Preset 'ultrafast') + (Get-CommonTailArgs) + (Get-StreamCopyArgs -Info $mi) + @($mkvOut))
  Check '.mkv encode muxed (mp4-only flags ignored)' (Test-Path -LiteralPath $mkvOut)
  if (Test-Path -LiteralPath $mkvOut) {
    $mko = Get-VideoInfo -Path $mkvOut
    Check '.mkv frame count is an estimate' ($mko.FramesEstimated -and $mko.Frames -ne $mi.Frames) "est $($mko.Frames) vs real $($mi.Frames)"
    $par = Test-FrameParity -SourceInfo $mi -OutputInfo $mko
    Check 'parity decodes the .mkv output'  $par.Ok $par.Note
    Check 'Get-EncodedPath resolves .mkv'   ((Get-EncodedPath -EncDir $WorkDir -SourceName 'synth_multitrack_enc.mp4' -Extension '.mkv') -eq $mkvOut)
  }
}

# ---------------------------------------------------------------- 5c. cover art, attachments, second video stream
# Cover art (attached_pic) must be COPIED, not re-encoded, and must survive the
# MP4 mux -- which means the codec tag scoped to stream 0 and +use_metadata_tags
# off (it silently discards the copied picture). Matroska attachments must
# arrive byte-identical. A second REAL video stream must be recognised, so the
# batch can refuse it instead of dropping it.
Write-Host ""
Write-Host "=== Cover art / attachments / second video stream ===" -ForegroundColor Cyan
$cvBase = Join-Path $WorkDir 'synth_cover_base.mp4'; $cvPng = Join-Path $WorkDir 'synth_cover.png'; $cv = Join-Path $WorkDir 'synth_cover.mp4'
foreach ($p in @($cvBase, $cvPng, $cv)) { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } }
$null = Invoke-FFmpegCapture -Arguments @('-hide_banner','-nostdin','-v','error','-f','lavfi','-i','testsrc2=size=320x240:rate=30:duration=1',
          '-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=1','-c:v','libx264','-preset','ultrafast','-pix_fmt','yuv420p','-c:a','aac',$cvBase)
$null = Invoke-FFmpegCapture -Arguments @('-hide_banner','-nostdin','-v','error','-f','lavfi','-i','color=c=red:size=64x64:duration=1','-frames:v','1',$cvPng)
$null = Invoke-FFmpegCapture -Arguments @('-hide_banner','-nostdin','-v','error','-i',$cvBase,'-i',$cvPng,'-map','0','-map','1','-c','copy','-c:v:1','png','-disposition:v:1','attached_pic',$cv)
Check 'cover-art source created' (Test-Path -LiteralPath $cv)
if (Test-Path -LiteralPath $cv) {
  $ci = Get-VideoInfo -Path $cv
  Check 'cover art detected, not counted as video' ($ci.AttachedPics.Count -eq 1 -and $ci.VideoCount -eq 1) "pics=$($ci.AttachedPics.Count) video=$($ci.VideoCount)"
  Check 'cover-art source stays .mp4'  ((Get-OutputExtension -Info $ci) -eq '.mp4')
  $cvOut = Join-Path $WorkDir 'synth_cover_enc.mp4'
  if (Test-Path -LiteralPath $cvOut) { Remove-Item -LiteralPath $cvOut -Force }
  $null = Invoke-FFmpegCapture -Arguments (@('-hide_banner','-nostdin','-v','error','-i',$cv) + (Get-StreamMaps -Info $ci) +
            (Get-EncoderArgs -Codec 'x265' -Quality 24 -X265Preset 'ultrafast') + (Get-CommonTailArgs -NoMetadataTags:($ci.AttachedPics.Count -gt 0)) +
            (Get-StreamCopyArgs -Info $ci) + @($cvOut))
  Check 'cover-art encode muxed' (Test-Path -LiteralPath $cvOut)
  if (Test-Path -LiteralPath $cvOut) {
    $co = Get-VideoInfo -Path $cvOut
    Check 'cover art present in output'   ($co.AttachedPics.Count -eq 1) "pics=$($co.AttachedPics.Count)"
    Check 'cover art bit-identical'       ((Get-StreamPacketMd5 -Path $cv -Selector "0:v:$($ci.AttachedPics[0].Index)") -eq (Get-StreamPacketMd5 -Path $cvOut -Selector "0:v:$($co.AttachedPics[0].Index)"))
    Check 'main video tagged hvc1'        ($co.CodecTag -eq 'hvc1') $co.CodecTag
    Check 'frames preserved beside cover' ($co.Frames -eq $ci.Frames) "$($co.Frames) vs $($ci.Frames)"
  }
}
$atSrc = Join-Path $WorkDir 'synth_attach.mkv'; $atFile = Join-Path $WorkDir 'synth_font.ttf'
foreach ($p in @($atSrc, $atFile)) { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } }
[IO.File]::WriteAllText($atFile, ('fake font bytes ' * 50))
$null = Invoke-FFmpegCapture -Arguments @('-hide_banner','-nostdin','-v','error','-i',$cvBase,'-attach',$atFile,'-metadata:s:t:0','mimetype=font/ttf','-map','0','-c','copy',$atSrc)
Check 'attachment source created' (Test-Path -LiteralPath $atSrc)
if (Test-Path -LiteralPath $atSrc) {
  $ai = Get-VideoInfo -Path $atSrc
  Check 'attachment detected'            ($ai.AttachmentCount -eq 1 -and $ai.Attachments[0].Filename -eq 'synth_font.ttf') "$($ai.AttachmentCount) $($ai.Attachments[0].Filename)"
  Check 'attachment source -> .mkv'      ((Get-OutputExtension -Info $ai) -eq '.mkv')
  $atOut = Join-Path $WorkDir 'synth_attach_enc.mkv'
  if (Test-Path -LiteralPath $atOut) { Remove-Item -LiteralPath $atOut -Force }
  $null = Invoke-FFmpegCapture -Arguments (@('-hide_banner','-nostdin','-v','error','-i',$atSrc) + (Get-StreamMaps -Info $ai) +
            (Get-EncoderArgs -Codec 'x265' -Quality 24 -X265Preset 'ultrafast') + (Get-CommonTailArgs) + (Get-StreamCopyArgs -Info $ai) + @($atOut))
  Check 'attachment encode muxed' (Test-Path -LiteralPath $atOut)
  if (Test-Path -LiteralPath $atOut) {
    $ha = Get-AttachmentHashes -Path $atSrc; $hb = Get-AttachmentHashes -Path $atOut
    Check 'attachment carried byte-identical' ($ha.Count -eq 1 -and $hb.Count -eq 1 -and $ha['synth_font.ttf'] -eq $hb['synth_font.ttf'])
  }
}
# chapters: an MP4 chapter track is folded into container chapters by ffmpeg
# and must come out of the encode with the same count, times and titles
$chMeta = Join-Path $WorkDir 'synth_chapters.ffmeta'; $chSrc = Join-Path $WorkDir 'synth_chapters.mp4'
foreach ($p in @($chMeta, $chSrc)) { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } }
[IO.File]::WriteAllText($chMeta, ";FFMETADATA1`n[CHAPTER]`nTIMEBASE=1/1000`nSTART=0`nEND=400`ntitle=Warm up`n[CHAPTER]`nTIMEBASE=1/1000`nSTART=400`nEND=1000`ntitle=Work`n")
$null = Invoke-FFmpegCapture -Arguments @('-hide_banner','-nostdin','-v','error','-i',$cvBase,'-i',$chMeta,'-map','0','-map_metadata','1','-map_chapters','1','-c','copy',$chSrc)
Check 'chaptered source created' (Test-Path -LiteralPath $chSrc)
if (Test-Path -LiteralPath $chSrc) {
  $chi = Get-VideoInfo -Path $chSrc
  Check 'chapters detected'  ($chi.ChapterCount -eq 2 -and $chi.Chapters[1].Title -eq 'Work') "$($chi.ChapterCount) chapters, titles $($chi.Chapters.Title -join '/')"
  $chOut = Join-Path $WorkDir 'synth_chapters_enc.mp4'
  if (Test-Path -LiteralPath $chOut) { Remove-Item -LiteralPath $chOut -Force }
  $null = Invoke-FFmpegCapture -Arguments (@('-hide_banner','-nostdin','-v','error','-i',$chSrc) + (Get-StreamMaps -Info $chi) +
            (Get-EncoderArgs -Codec 'x265' -Quality 24 -X265Preset 'ultrafast') + (Get-CommonTailArgs) + (Get-StreamCopyArgs -Info $chi) + @($chOut))
  if (Test-Path -LiteralPath $chOut) {
    $cho = Get-VideoInfo -Path $chOut
    Check 'chapters carried through encode' ($cho.ChapterCount -eq 2 -and $cho.Chapters[0].Title -eq 'Warm up' -and [math]::Abs($cho.Chapters[1].Start - 0.4) -lt 0.002) "$($cho.ChapterCount) chapters"
  } else { Check 'chaptered encode muxed' $false }
}
$twoV = Join-Path $WorkDir 'synth_two_video.mkv'
if (Test-Path -LiteralPath $twoV) { Remove-Item -LiteralPath $twoV -Force }
$null = Invoke-FFmpegCapture -Arguments @('-hide_banner','-nostdin','-v','error','-i',$cvBase,'-i',$cvBase,'-map','0:v','-map','1:v','-map','0:a','-c','copy',$twoV)
if (Test-Path -LiteralPath $twoV) {
  $tv = Get-VideoInfo -Path $twoV
  Check 'second REAL video stream counted' ($tv.VideoCount -eq 2) "VideoCount=$($tv.VideoCount)"
} else { Check 'two-video source built' $false }

# ---------------------------------------------------------------- 6. guard rail
Write-Host ""
Write-Host "=== Assert-NotSourceDrive guard ===" -ForegroundColor Cyan
$prevRoot = $env:ARCHIVE_ENCODER_PROTECTED_ROOT
$env:ARCHIVE_ENCODER_PROTECTED_ROOT = Join-Path $WorkDir 'pretend-originals'
$blocked = $false
try { Assert-NotSourceDrive -OutputPath (Join-Path $WorkDir 'pretend-originals\sub\x.mp4') }
catch { $blocked = $true }
Check 'refuses to write into protected root' $blocked
$allowed = $true
try { Assert-NotSourceDrive -OutputPath (Join-Path $WorkDir 'elsewhere\x.mp4') } catch { $allowed = $false }
Check 'allows paths outside protected root' $allowed
$env:ARCHIVE_ENCODER_PROTECTED_ROOT = $prevRoot

# ---------------------------------------------------------------- done
Write-Host ""
Write-Host "==================== SMOKE TEST ====================" -ForegroundColor Cyan
Write-Host ("Passed: {0}    Failed: {1}" -f $pass, $fail) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
Write-Host ("Artifacts: {0}" -f $WorkDir) -ForegroundColor DarkGray
if ($fail) { exit 1 } else { exit 0 }
