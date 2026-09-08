<#
  Phase 2 -- batch encode all originals with the setting chosen in Phase 1.

  Safety properties:
    * Reads H: only. Refuses to write anywhere under the originals tree.
    * Encodes to "<name>.part.mp4" and renames on success, so an interrupted
      run can never leave a truncated file that looks finished.
    * Resumable: an existing output whose frame count already matches its
      source is skipped.
    * Never deletes or modifies a source file. Nothing is deleted at all.

  Usage:
    .\encode_batch.ps1 -Codec hevc_nvenc -Quality 26
    .\encode_batch.ps1 -Codec x265 -Quality 22 -X265Preset slow
    .\encode_batch.ps1 -Codec hevc_nvenc -Quality 26 -DryRun
#>

[CmdletBinding()]
param(
  [Parameter(Mandatory)][ValidateSet('x265','hevc_nvenc','av1_nvenc')][string]$Codec,
  [Parameter(Mandatory)][int]$Quality,
  [Parameter(Mandatory)][string]$SourceDir,
  [Parameter(Mandatory)][string]$OutDir,
  [string]$Filter     = '*.mp4',
  [string]$X265Preset = 'slow',
  # Largest first by default: in the 2026-08-25 run one 2h18m capture held more
  # frames than the other 877 files of its batch combined, and encoding it last
  # meant every phase ended in a multi-hour tail behind a meaningless ETA. The
  # biggest files are also the likeliest to fail, so they surface early.
  [ValidateSet('Size','Name')][string]$Order = 'Size',
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\_common.ps1"

Assert-NotSourceDrive -OutputPath $OutDir
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }

# ------------------------------------------------------------------ survey
Write-Host ""
Write-Host "Surveying source..." -ForegroundColor Cyan
# -Force: without it Get-ChildItem silently omits hidden and system files. A
# hidden source would simply never be encoded, and nothing would say so.
$srcFiles = @(Get-ChildItem -LiteralPath $SourceDir -File -Filter $Filter -Force)
$srcFiles = @(if ($Order -eq 'Size') { $srcFiles | Sort-Object Length -Descending } else { $srcFiles | Sort-Object Name })
if ($srcFiles.Count -eq 0) { throw "No files matching '$Filter' in $SourceDir" }

# Screen out anything that is not actually a movie before committing hours to it.
# A filter without an extension (e.g. '20251112_1*') happily matches JPEGs, and
# ffprobe reports a still image as a video stream with 1 frame -- so without this
# guard the batch cheerfully "encodes" photographs and reports them as failures.
$stillCodecs = @('mjpeg','png','bmp','gif','tiff','webp','jpegls','jpeg2000','ppm','pgm','targa','dpx')
$infos = @(); $notVideo = @()
foreach ($f in $srcFiles) {
  $i = $null
  try { $i = Get-VideoInfo -Path $f.FullName }
  catch { $notVideo += [pscustomobject]@{ Name=$f.Name; Why='no readable video stream' }; continue }

  if ($stillCodecs -contains $i.Codec) {
    $notVideo += [pscustomobject]@{ Name=$f.Name; Why="still image (codec=$($i.Codec))" }; continue
  }
  if ($i.Frames -le 1) {
    $notVideo += [pscustomobject]@{ Name=$f.Name; Why="single frame (codec=$($i.Codec), frames=$($i.Frames))" }; continue
  }
  # 10-bit / HDR sources would be SILENTLY squashed to 8-bit SDR by the forced
  # yuv420p output -- real, irreversible quality loss. A loud skip beats silent
  # damage; handle such footage deliberately (10-bit encode params) instead.
  $okPixFmts = @('yuv420p','yuvj420p','nv12')
  if ($i.PixFmt -and $okPixFmts -notcontains $i.PixFmt) {
    $notVideo += [pscustomobject]@{ Name=$f.Name; Why="unsupported pixel format '$($i.PixFmt)' (10-bit/HDR? needs manual handling -- NOT encoded to avoid silent quality loss)" }; continue
  }
  # A second REAL video stream (dual-angle DVD, picture-in-picture) is not
  # something this pipeline encodes or verifies -- only the first would be
  # kept, and nothing would say so. Refuse loudly instead. (Cover art is not a
  # real video stream and is carried by copy -- see Get-StreamMaps.)
  if ($i.VideoCount -gt 1) {
    $notVideo += [pscustomobject]@{ Name=$f.Name; Why="multiple video streams ($($i.VideoCount)) -- dual-angle/multi-video needs manual handling, NOT encoded to avoid silently dropping a stream" }; continue
  }
  $infos += $i
}

if ($notVideo.Count) {
  Write-Host ""
  Write-Host ("  Excluded {0} non-video file(s) matched by the filter '{1}':" -f $notVideo.Count, $Filter) -ForegroundColor Yellow
  $notVideo | Group-Object Why | ForEach-Object {
    Write-Host ("    {0,5} x {1}" -f $_.Count, $_.Name) -ForegroundColor DarkYellow
  }
  Write-Host "    (add an extension to -Filter, e.g. '*.mp4', to avoid matching these)" -ForegroundColor DarkGray
}
if ($infos.Count -eq 0) { throw "Filter '$Filter' matched no actual video files in $SourceDir" }

# Every output is <stem>.mp4 (or <stem>.mkv when the source carries bitmap
# subtitles), so two sources sharing a stem ('clip.mkv' and 'clip.mp4') would
# encode over each other. Refuse the batch instead of silently keeping
# whichever finished last.
$stemClash = @($infos | Group-Object { [IO.Path]::GetFileNameWithoutExtension($_.Name) } | Where-Object Count -gt 1)
if ($stemClash.Count) {
  $detail = ($stemClash | ForEach-Object { "{0} <- {1}" -f ($_.Name + '.*'), (($_.Group.Name) -join ', ') }) -join '; '
  throw "Sources collide on the output name (outputs are named after the stem): $detail"
}

# Multi-track sources are carried whole: every audio track, every subtitle
# track, streamcopied and verified per track; bitmap subtitles force .mkv.
$multi = @($infos | Where-Object { $_.AudioCount -gt 1 -or $_.SubtitleCount -gt 0 -or $_.AttachedPics.Count -gt 0 -or $_.AttachmentCount -gt 0 })
if ($multi.Count) {
  Write-Host ("  {0} multi-track source(s): all audio, subtitle, cover-art and attachment streams will be streamcopied" -f $multi.Count) -ForegroundColor Cyan
  foreach ($m in $multi) {
    Write-Host ("    {0,-40} {1} audio, {2} subtitle, {3} cover, {4} attachment -> {5}" -f $m.Name, $m.AudioCount, $m.SubtitleCount, $m.AttachedPics.Count, $m.AttachmentCount, (Get-OutputExtension -Info $m)) -ForegroundColor DarkCyan
  }
}

$totalBytes  = ($infos | Measure-Object Bytes  -Sum).Sum
$totalFrames = ($infos | Measure-Object Frames -Sum).Sum

Write-Host ("  {0} files, {1}, {2:N0} frames" -f $infos.Count, (Format-Bytes $totalBytes), $totalFrames)
Write-Host ""
Write-Host ("Encoder : {0}  q={1}{2}" -f $Codec, $Quality, $(if ($Codec -eq 'x265') { "  preset=$X265Preset" } else { '' })) -ForegroundColor Cyan
Write-Host ("Output  : {0}" -f $OutDir)
Write-Host ""
Write-Host "Preservation contract applied to every file:" -ForegroundColor DarkGray
Write-Host "  -fps_mode passthrough        keeps original VFR timestamps (29.8-60.0 fps range)" -ForegroundColor DarkGray
Write-Host "  -video_track_timescale 90000 matches source timebase, no rounding drift" -ForegroundColor DarkGray
Write-Host "  -c:a copy                    audio stays bit-for-bit identical" -ForegroundColor DarkGray
Write-Host "  -map_metadata 0 +use_metadata_tags   creation_time, GPS, com.samsung.*" -ForegroundColor DarkGray
Write-Host ""

if ($DryRun) {
  Write-Host "DRY RUN -- showing the command for the first file, then exiting." -ForegroundColor Yellow
  $i = $infos[0]
  $o = Join-Path $OutDir ([IO.Path]::GetFileNameWithoutExtension($i.Name) + (Get-OutputExtension -Info $i))
  $maps = Get-StreamMaps -Info $i
  $a = @('-hide_banner','-nostdin','-i',$i.Path) + $maps +
       (Get-EncoderArgs -Codec $Codec -Quality $Quality -X265Preset $X265Preset) +
       (Get-CommonTailArgs -NoMetadataTags:($i.AttachedPics.Count -gt 0)) + (Get-StreamCopyArgs -Info $i) + @($o)
  Write-Host ""
  Write-Host "ffmpeg $($a -join ' ')"
  Write-Host ""
  exit 0
}

# ------------------------------------------------------------------ encode
$rows      = New-Object System.Collections.Generic.List[object]
$swAll     = [Diagnostics.Stopwatch]::StartNew()
$n         = 0
$doneFrames = 0
$outBytesTotal = 0
$csv = Join-Path $OutDir ("encode-log-{0}-q{1}.csv" -f $Codec, $Quality)

foreach ($i in $infos) {
  $n++
  $ext     = Get-OutputExtension -Info $i
  $out     = Get-EncodedPath -EncDir $OutDir -SourceName $i.Name -Extension $ext
  $partOut = Join-Path $OutDir ([IO.Path]::GetFileNameWithoutExtension($i.Name) + '.part' + $ext)

  Write-Host ("[{0,2}/{1}] {2,-24} {3,9} {4,5}x{5,-5} {6,6} fr  " -f `
    $n, $infos.Count, $i.Name, (Format-Bytes $i.Bytes), $i.Width, $i.Height, $i.Frames) -NoNewline

  # ---- resume: accept an existing output that holds every frame of its source.
  # Uses the same parity test as the post-encode gate below, so a container that
  # cannot report an exact frame count (Matroska) does not force a re-encode of
  # a complete output every time the run is resumed.
  if (Test-Path -LiteralPath $out) {
    $existing = $null
    try { $existing = Get-VideoInfo -Path $out } catch { }
    $resume = if ($existing) { Test-FrameParity -SourceInfo $i -OutputInfo $existing } else { @{ Ok = $false; Note = '' } }
    if ($resume.Ok) {
      $doneFrames    += $i.Frames
      $outBytesTotal += $existing.Bytes
      Write-Host ("SKIP (already done, {0}){1}" -f (Format-Bytes $existing.Bytes), $resume.Note) -ForegroundColor DarkGray
      $rows.Add([pscustomobject]@{
        name=$i.Name; status='SKIPPED_EXISTING'
        src_bytes=$i.Bytes; out_bytes=$existing.Bytes
        ratio=[math]::Round($i.Bytes/$existing.Bytes,2)
        src_frames=$i.Frames; out_frames=$existing.Frames
        src_mbps=$i.Mbps; out_mbps=$existing.Mbps
        enc_sec=$null; enc_fps=$null })
      continue
    } else {
      # a mismatched output is set aside, never deleted
      $aside = Join-Path $OutDir ($i.Name + '.mismatched-' + (Get-Random) + '.bak')
      Move-Item -LiteralPath $out -Destination $aside
      Write-Host "(set aside prior mismatched output) " -NoNewline -ForegroundColor Yellow
    }
  }

  if (Test-Path -LiteralPath $partOut) { Remove-Item -LiteralPath $partOut -Force }  # our own temp only

  # every audio and subtitle stream of the source is mapped (a silent video maps
  # none -- nothing is hardcoded); see Get-StreamMaps for why this is not 0:a:0
  $maps = Get-StreamMaps -Info $i
  # copy directives AFTER the encoder + tail (a later -c:v would override them);
  # +use_metadata_tags is dropped when cover art rides along (it discards it)
  $encArgs = @('-hide_banner','-nostdin','-v','error','-i',$i.Path) + $maps +
             (Get-EncoderArgs -Codec $Codec -Quality $Quality -X265Preset $X265Preset) +
             (Get-CommonTailArgs -NoMetadataTags:($i.AttachedPics.Count -gt 0)) + (Get-StreamCopyArgs -Info $i) + @($partOut)

  $sw  = [Diagnostics.Stopwatch]::StartNew()
  $err = (Invoke-FFmpegCapture -Arguments $encArgs).Text
  $sw.Stop()

  if (-not (Test-Path -LiteralPath $partOut)) {
    Write-Host "FAILED" -ForegroundColor Red
    if ($err.Trim()) { Write-Host "        $($err.Trim())" -ForegroundColor DarkRed }
    $rows.Add([pscustomobject]@{
      name=$i.Name; status='ENCODE_FAILED'
      src_bytes=$i.Bytes; out_bytes=$null; ratio=$null
      src_frames=$i.Frames; out_frames=$null
      src_mbps=$i.Mbps; out_mbps=$null
      enc_sec=[math]::Round($sw.Elapsed.TotalSeconds,1); enc_fps=$null })
    $doneFrames += $i.Frames
    continue
  }

  $oi = Get-VideoInfo -Path $partOut

  # Frame parity gate before the file is promoted to its final name. Container
  # frame counts are metadata, not truth (README gotcha #9), so Test-FrameParity
  # falls back to a real decode when they disagree -- see its comment for the
  # two ways they legitimately can.
  $parity     = Test-FrameParity -SourceInfo $i -OutputInfo $oi
  $parityOk   = $parity.Ok
  $parityNote = $parity.Note
  if (-not $parityOk) {
    $bad = Join-Path $OutDir ($i.Name + '.FRAMEMISMATCH.bak')
    Move-Item -LiteralPath $partOut -Destination $bad -Force
    Write-Host ("FRAME MISMATCH {0} vs {1} -- held aside ({2})" -f $oi.Frames, $i.Frames, $parity.Note) -ForegroundColor Red
    $rows.Add([pscustomobject]@{
      name=$i.Name; status='FRAME_MISMATCH'
      src_bytes=$i.Bytes; out_bytes=$oi.Bytes; ratio=$null
      src_frames=$i.Frames; out_frames=$oi.Frames
      src_mbps=$i.Mbps; out_mbps=$oi.Mbps
      enc_sec=[math]::Round($sw.Elapsed.TotalSeconds,1)
      enc_fps=[math]::Round($oi.Frames/$sw.Elapsed.TotalSeconds,1) })
    $doneFrames += $i.Frames
    continue
  }

  Move-Item -LiteralPath $partOut -Destination $out -Force

  # keep the archive sorting chronologically
  $srcItem = Get-Item -LiteralPath $i.Path
  $outItem = Get-Item -LiteralPath $out
  $outItem.LastWriteTime = $srcItem.LastWriteTime
  try { $outItem.CreationTime = $srcItem.CreationTime } catch { }

  $doneFrames    += $i.Frames
  $outBytesTotal += $oi.Bytes
  $encFps = [math]::Round($oi.Frames / [Math]::Max($sw.Elapsed.TotalSeconds, 0.001), 1)
  $ratio  = [math]::Round($i.Bytes / $oi.Bytes, 2)

  # ETA from frames completed so far
  $eta = ''
  if ($doneFrames -gt 0) {
    $secPerFrame = $swAll.Elapsed.TotalSeconds / $doneFrames
    $remain      = ($totalFrames - $doneFrames) * $secPerFrame
    $eta         = "  ETA {0:hh\:mm\:ss}" -f [TimeSpan]::FromSeconds($remain)
  }

  # An encode that is not smaller than its source is a valid file and a pointless
  # trade: re-encoding cost quality for nothing. It is reported as its own status
  # (24 files in the 2026-08-25 run, all .webm, one at ratio 0.87) so a caller can
  # keep the original instead of swapping in something bigger. Not a failure --
  # the file is complete and verifiable -- so the batch gate stays green.
  $notSmaller = ($oi.Bytes -ge $i.Bytes)
  $status = if ($notSmaller) { 'OK_NOT_SMALLER' } else { 'OK' }
  $colour = if ($notSmaller) { 'Yellow' } else { 'Green' }
  $flag   = if ($notSmaller) { '  NOT SMALLER -- keeping the original is the better trade' } else { '' }

  Write-Host ("{0,9}  {1,5}x  {2,5} Mbps  {3,5} fps{4}{5}{6}" -f `
    (Format-Bytes $oi.Bytes), $ratio, $oi.Mbps, $encFps, $eta, $parityNote, $flag) -ForegroundColor $colour

  $rows.Add([pscustomobject]@{
    name=$i.Name; status=$status
    src_bytes=$i.Bytes; out_bytes=$oi.Bytes; ratio=$ratio
    src_frames=$i.Frames; out_frames=$oi.Frames
    src_mbps=$i.Mbps; out_mbps=$oi.Mbps
    enc_sec=[math]::Round($sw.Elapsed.TotalSeconds,1); enc_fps=$encFps })

  $rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding utf8   # incremental
}

$swAll.Stop()
$rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding utf8

# ------------------------------------------------------------------ summary
$ok         = @($rows | Where-Object status -in @('OK','OK_NOT_SMALLER','SKIPPED_EXISTING'))
$notSmaller = @($rows | Where-Object status -eq 'OK_NOT_SMALLER')
$failed     = @($rows | Where-Object status -in @('ENCODE_FAILED','FRAME_MISMATCH'))

Write-Host ""
Write-Host "==================== PHASE 2 RESULT ====================" -ForegroundColor Cyan
Write-Host ("Encoded OK   : {0}/{1}" -f $ok.Count, $rows.Count)
Write-Host ("Failed       : {0}" -f $failed.Count)
Write-Host ("Source total : {0}" -f (Format-Bytes $totalBytes))
Write-Host ("Output total : {0}" -f (Format-Bytes $outBytesTotal))
if ($outBytesTotal -gt 0) {
  Write-Host ("Reduction    : {0:N2}x  (saved {1})" -f `
    ($totalBytes/$outBytesTotal), (Format-Bytes ($totalBytes - $outBytesTotal))) -ForegroundColor Green
}
Write-Host ("Elapsed      : {0:N1} min" -f $swAll.Elapsed.TotalMinutes)
Write-Host ("Log          : {0}" -f $csv)

if ($notSmaller.Count) {
  Write-Host ""
  Write-Host ("NOT SMALLER  : {0} file(s) encoded no smaller than the source." -f $notSmaller.Count) -ForegroundColor Yellow
  Write-Host "               They are complete and verifiable, but keeping the ORIGINAL is the" -ForegroundColor DarkYellow
  Write-Host "               better trade -- re-encoding spent quality for no space:" -ForegroundColor DarkYellow
  $notSmaller | ForEach-Object {
    Write-Host ("                 {0}  ({1} -> {2})" -f $_.name, (Format-Bytes $_.src_bytes), (Format-Bytes $_.out_bytes)) -ForegroundColor DarkYellow
  }
}

if ($failed.Count) {
  Write-Host ""
  Write-Host "FAILED FILES (originals untouched, partial outputs held aside as .bak):" -ForegroundColor Red
  $failed | ForEach-Object { Write-Host "  $($_.name)  [$($_.status)]" -ForegroundColor Red }
  Write-Host ""
  Write-Host "GATE: FAIL -- resolve these before Phase 3." -ForegroundColor Red
  exit 1
}

Write-Host ""
Write-Host "GATE: PASS -- run verify_encoded.ps1 next." -ForegroundColor Green
exit 0
