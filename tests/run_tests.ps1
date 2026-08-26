<#
  End-to-end test of the drop-folder flow, in a disposable sandbox.

  What it does:
    1. Builds a temp repo-root under %TEMP% (never touches the real sources/)
    2. Generates one tiny S24U-format clip per tier -- 4K HEVC 8-bit BT.709,
       AAC stereo, com.android.capture.fps tag, GPS tag, mp4
    3. Runs run_encode.ps1 against the sandbox
    4. Asserts: exit 0, outputs exist at mirrored paths, and each tier used the
       right engine (x265 for important, NVENC for regular -- or the documented
       CPU fallback when no NVENC is present)
    5. Runs confirm_quick.ps1 and confirm_deep.ps1 -- both must PASS
    6. Asserts the sandbox sources are byte-identical afterward (nothing wrote
       to them)
    7. Cleans up the sandbox (always -- also on failure, unless -KeepSandbox)

  Exit 0 = all green. Runtime: roughly a minute; the x265-slow tier on a tiny
  4K clip is the slow part.
#>

[CmdletBinding()]
param(
  [switch]$KeepSandbox
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. "$repo\core\_common.ps1"

$pass = 0; $fail = 0
function Check {
  param([string]$Name, [bool]$Ok, [string]$Detail = '')
  if ($Ok) { $script:pass++; Write-Host ("  PASS  {0,-52} {1}" -f $Name, $Detail) -ForegroundColor Green }
  else     { $script:fail++; Write-Host ("  FAIL  {0,-52} {1}" -f $Name, $Detail) -ForegroundColor Red }
}

$sandbox = Join-Path $env:TEMP ("encscripts_test_" + [guid]::NewGuid().ToString('N').Substring(0,8))

try {
  # ---------------------------------------------------------- 1. scaffold
  Write-Host ""
  Write-Host "=== sandbox: $sandbox ===" -ForegroundColor Cyan
  foreach ($d in @('sources\important','sources\regular\trip')) {
    New-Item -ItemType Directory -Path (Join-Path $sandbox $d) -Force | Out-Null
  }

  # ---------------------------------------------------------- 2. tiny clips
  function New-TestClip {
    param([string]$RelPath, [int]$Rate)
    $p = Join-Path $sandbox $RelPath
    $r = Invoke-FFmpegCapture -Arguments @(
      '-hide_banner','-nostdin','-v','error',
      '-f','lavfi','-i',"testsrc2=size=3840x2160:rate=$Rate`:duration=2",
      '-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=2',
      '-c:v','libx265','-preset','ultrafast','-crf','20','-pix_fmt','yuv420p','-tag:v','hvc1',
      '-c:a','aac','-b:a','256k','-ac','2',
      '-metadata','com.android.capture.fps=30.000000',
      '-metadata','location=+00.0000+000.0000/',
      '-video_track_timescale','90000','-movflags','+use_metadata_tags',
      $p)
    return ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $p))
  }
  Check 'important-tier test clip created'          (New-TestClip -RelPath 'sources\important\clip_hq.mp4' -Rate 30)
  Check 'regular-tier test clip created (nested)'   (New-TestClip -RelPath 'sources\regular\trip\clip_fast.mp4' -Rate 30)

  # a clip with NO audio stream (screen capture / timelapse case)
  $silent = Join-Path $sandbox 'sources\regular\clip_silent.mp4'
  $rs = Invoke-FFmpegCapture -Arguments @(
    '-hide_banner','-nostdin','-v','error',
    '-f','lavfi','-i','testsrc2=size=1920x1080:rate=30:duration=2',
    '-c:v','libx265','-preset','ultrafast','-crf','20','-pix_fmt','yuv420p','-tag:v','hvc1',
    '-video_track_timescale','90000', $silent)
  Check 'no-audio test clip created' ($rs.ExitCode -eq 0 -and (Test-Path -LiteralPath $silent))

  # a Matroska source: no nb_frames in the container, so the source frame count
  # is an ESTIMATE. Exercises both the .mp4 output naming and the resume path
  # that used to re-encode such files from scratch on every run.
  $mkv = Join-Path $sandbox 'sources\regular\clip_matroska.mkv'
  $rm = Invoke-FFmpegCapture -Arguments @(
    '-hide_banner','-nostdin','-v','error',
    '-f','lavfi','-i','testsrc2=size=1280x720:rate=30:duration=2',
    '-f','lavfi','-i','sine=frequency=440:sample_rate=48000:duration=2',
    '-c:v','libx265','-preset','ultrafast','-crf','20','-pix_fmt','yuv420p',
    '-c:a','aac','-b:a','128k','-ac','2', $mkv)
  Check 'matroska test clip created' ($rm.ExitCode -eq 0 -and (Test-Path -LiteralPath $mkv))
  if (Test-Path -LiteralPath $mkv) {
    $mi = Get-VideoInfo -Path $mkv
    Check 'matroska frame count is flagged as an estimate' ($mi.FramesEstimated -eq $true) "frames=$($mi.Frames)"
  }

  $srcHashes = @{}
  foreach ($f in (Get-ChildItem (Join-Path $sandbox 'sources') -Recurse -File)) {
    $srcHashes[$f.FullName] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
  }

  # NVENC present? Decides what engine the regular tier is EXPECTED to use.
  $probe = Invoke-FFmpegCapture -Arguments @(
    '-hide_banner','-nostdin','-v','error',
    '-f','lavfi','-i','testsrc2=size=640x360:rate=30:duration=0.3',
    '-c:v','hevc_nvenc','-f','null','-')
  $hasNvenc = ($probe.ExitCode -eq 0)
  Write-Host ("  (NVENC available: {0} -- regular tier expected on {1})" -f $hasNvenc, $(if ($hasNvenc) { 'hevc_nvenc q24' } else { 'x265 CPU fallback' })) -ForegroundColor DarkGray

  # ---------------------------------------------------------- 3. encode
  Write-Host ""
  Write-Host "=== run_encode.ps1 against the sandbox ===" -ForegroundColor Cyan
  & "$repo\video\run_encode.ps1" -RepoRoot $sandbox | Out-Host
  Check 'run_encode exited 0' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"

  # ---------------------------------------------------------- 4. outputs
  $outHq   = Join-Path $sandbox 'encoded_outputs\important\clip_hq.mp4'
  $outFast = Join-Path $sandbox 'encoded_outputs\regular\trip\clip_fast.mp4'
  Check 'important output exists at mirrored path' (Test-Path -LiteralPath $outHq)
  Check 'regular output exists at nested mirrored path' (Test-Path -LiteralPath $outFast)

  Check 'important tier used x265 q22' `
    (Test-Path -LiteralPath (Join-Path $sandbox 'encoded_outputs\important\encode-log-x265-q22.csv'))
  # regular defaults to q24 (see the tier comment in run_encode.ps1: q30 failed
  # the visually-lossless gate on 59% of real phone footage, twice)
  $expectedRegularLog = if ($hasNvenc) { 'encode-log-hevc_nvenc-q24.csv' } else { 'encode-log-x265-q22.csv' }
  Check "regular tier used $(if ($hasNvenc) { 'hevc_nvenc q24' } else { 'x265 fallback' })" `
    (Test-Path -LiteralPath (Join-Path $sandbox "encoded_outputs\regular\trip\$expectedRegularLog"))

  Check 'master manifest written' (Test-Path -LiteralPath (Join-Path $sandbox 'encoded_outputs\manifest.csv'))

  if ((Test-Path -LiteralPath $outHq) -and (Test-Path -LiteralPath $outFast)) {
    $iHq = Get-VideoInfo -Path $outHq
    $iF  = Get-VideoInfo -Path $outFast
    Check 'important output frame count = 60' ($iHq.Frames -eq 60) "$($iHq.Frames)"
    Check 'regular output frame count = 60'   ($iF.Frames -eq 60)  "$($iF.Frames)"
    Check 'metadata survived (location tag)'  ($iHq.Location -ne '') $iHq.Location
  }

  $outSilent = Join-Path $sandbox 'encoded_outputs\regular\clip_silent.mp4'
  Check 'no-audio clip encoded' (Test-Path -LiteralPath $outSilent)
  if (Test-Path -LiteralPath $outSilent) {
    $iS = Get-VideoInfo -Path $outSilent
    Check 'no-audio output has no audio stream' (-not $iS.AudioCodec)
  }

  # ---- outputs are always .mp4, never the source extension
  $outMkvWrong = Join-Path $sandbox 'encoded_outputs\regular\clip_matroska.mkv'
  $outMkvRight = Join-Path $sandbox 'encoded_outputs\regular\clip_matroska.mp4'
  Check '.mkv source encoded to <stem>.mp4'      (Test-Path -LiteralPath $outMkvRight)
  Check 'no MP4 stream left named .mkv'          (-not (Test-Path -LiteralPath $outMkvWrong))
  if (Test-Path -LiteralPath $outMkvRight) {
    $fmt = (Invoke-FFprobeJson -Arguments @('-v','error','-show_entries','format=format_name','-of','default=nw=1','--',$outMkvRight))
    Check 'that output really is an MP4 container' ($fmt -match 'mp4') ($fmt.Trim())
  }

  # ---- Get-EncodedPath resolves legacy trees (encoded before the .mp4 rule)
  $legacyDir = Join-Path $sandbox 'legacy_enc'
  New-Item -ItemType Directory -Path $legacyDir -Force | Out-Null
  Copy-Item -LiteralPath $outMkvRight -Destination (Join-Path $legacyDir 'clip_matroska.mkv')
  Check 'legacy same-extension encode still resolves' `
    ((Get-EncodedPath -EncDir $legacyDir -SourceName 'clip_matroska.mkv') -eq (Join-Path $legacyDir 'clip_matroska.mkv'))
  Check 'canonical .mp4 wins when both exist' `
    ((Get-EncodedPath -EncDir (Split-Path $outMkvRight -Parent) -SourceName 'clip_matroska.mkv') -eq $outMkvRight)

  # ---------------------------------------------------------- 4b. resume
  # A second run must SKIP everything, including the .mkv whose source frame
  # count is only an estimate. Before Test-FrameParity was used on the resume
  # path, such a file was re-encoded from scratch on every run -- six hours of
  # it on one 2h18m capture during the 2026-08-25 corpus.
  Write-Host ""
  Write-Host "=== run_encode.ps1 again (resume must skip everything) ===" -ForegroundColor Cyan
  $mkvBefore = (Get-Item -LiteralPath $outMkvRight).LastWriteTimeUtc
  & "$repo\video\run_encode.ps1" -RepoRoot $sandbox | Out-Host
  Check 'second run_encode exited 0' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"

  $regLog = Join-Path $sandbox ("encoded_outputs\regular\encode-log-{0}.csv" -f $(if ($hasNvenc) { 'hevc_nvenc-q24' } else { 'x265-q22' }))
  if (Test-Path -LiteralPath $regLog) {
    $mkvRow = @(Import-Csv -LiteralPath $regLog | Where-Object name -eq 'clip_matroska.mkv')
    Check '.mkv skipped on resume, not re-encoded' `
      ($mkvRow.Count -eq 1 -and $mkvRow[0].status -eq 'SKIPPED_EXISTING') `
      $(if ($mkvRow.Count) { $mkvRow[0].status } else { 'no row' })
  } else {
    Check '.mkv skipped on resume, not re-encoded' $false "log not found: $regLog"
  }
  Check '.mkv output untouched by the resume run' `
    ((Get-Item -LiteralPath $outMkvRight).LastWriteTimeUtc -eq $mkvBefore)

  # ---------------------------------------------------------- 5. confirms
  Write-Host ""
  Write-Host "=== confirm_quick.ps1 ===" -ForegroundColor Cyan
  & "$repo\video\confirm_quick.ps1" -RepoRoot $sandbox | Out-Host
  Check 'confirm_quick PASS' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"

  Write-Host ""
  Write-Host "=== confirm_deep.ps1 ===" -ForegroundColor Cyan
  & "$repo\video\confirm_deep.ps1" -RepoRoot $sandbox -ScreenshotFiles 1 | Out-Host
  Check 'confirm_deep PASS' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"

  $reviewPairs = @(Get-ChildItem (Join-Path $sandbox 'encoded_outputs\_review') -Filter '*.jpg' -ErrorAction SilentlyContinue)
  Check 'screenshot pairs produced' ($reviewPairs.Count -ge 2) "$($reviewPairs.Count) jpgs"

  # ---- the ledger: confirm_deep must be resumable, not all-or-nothing
  $ledger = Join-Path $sandbox 'encoded_outputs\confirm-ledger.csv'
  Check 'confirm_deep wrote a resume ledger' (Test-Path -LiteralPath $ledger)
  $ledgerRows = @(Import-Csv -LiteralPath $ledger)
  $srcCount = @(Get-ChildItem (Join-Path $sandbox 'sources') -Recurse -File).Count
  Check 'ledger holds one row per source file' ($ledgerRows.Count -eq $srcCount) "$($ledgerRows.Count) of $srcCount"

  # drop one row and re-run: exactly that one file should be re-verified
  @($ledgerRows | Where-Object relpath -ne 'clip_silent.mp4') |
    Export-Csv -LiteralPath $ledger -NoTypeInformation -Encoding utf8
  Write-Host ""
  Write-Host "=== confirm_deep.ps1 again (must verify only the missing row) ===" -ForegroundColor Cyan
  # 6>&1: these scripts report with Write-Host, which goes to the information
  # stream -- a plain pipe captures nothing at all.
  $again = & "$repo\video\confirm_deep.ps1" -RepoRoot $sandbox -ScreenshotFiles 1 6>&1 | Out-String
  Write-Host $again
  Check 'resumed confirm re-verified only the missing file' `
    ($again -match 'verifying 1 file\(s\)' -and $again -match 'already in the ledger')
  Check 'resumed confirm still PASSes' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"
  Check 'ledger restored to full size' (@(Import-Csv -LiteralPath $ledger).Count -eq $srcCount)

  # ---- a MISSING output must be reported as FAIL, not crash the pass.
  # verify_encoded emits a narrower row for that case, and reading an absent
  # property is a terminating error under Set-StrictMode -Version Latest -- so
  # this is the case most likely to take the whole run down.
  $hidden = Join-Path $sandbox 'encoded_outputs\regular\clip_silent.mp4'
  $stash  = Join-Path $sandbox 'clip_silent.stashed'
  Move-Item -LiteralPath $hidden -Destination $stash
  Remove-Item -LiteralPath $ledger -Force
  Write-Host ""
  Write-Host "=== confirm_deep.ps1 with one output missing (must FAIL cleanly) ===" -ForegroundColor Cyan
  $miss = & "$repo\video\confirm_deep.ps1" -RepoRoot $sandbox -ScreenshotFiles 1 6>&1 | Out-String
  $missExit = $LASTEXITCODE
  Check 'missing output => exit 1, no crash' ($missExit -eq 1) "exit $missExit"
  Check 'missing output reported as missing_output' ($miss -match 'missing_output')
  Check 'ledger still written despite the failure' `
    (@(Import-Csv -LiteralPath $ledger).Count -eq $srcCount) `
    "$(@(Import-Csv -LiteralPath $ledger).Count) rows"
  Move-Item -LiteralPath $stash -Destination $hidden

  # ---- -Fresh must discard the ledger and re-verify everything
  Write-Host ""
  Write-Host "=== confirm_deep.ps1 -Fresh (must re-verify all) ===" -ForegroundColor Cyan
  $fresh = & "$repo\video\confirm_deep.ps1" -RepoRoot $sandbox -ScreenshotFiles 1 -Fresh 6>&1 | Out-String
  Check '-Fresh re-verifies every file' ($fresh -match "verifying $srcCount file\(s\)") `
    ($(if ($fresh -match 'verifying (\d+) file') { "$($Matches[1]) of $srcCount" } else { 'no match' }))
  Check '-Fresh run still PASSes' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"

  # ---------------------------------------------------------- 5b. not smaller
  # A source that is already tiny for its content (noise at crf 40) grows when
  # re-encoded at a quality tier. That is a valid encode and a pointless trade:
  # it must be reported as OK_NOT_SMALLER, warned about by the verifier, and
  # must NOT fail the batch -- the caller decides to keep the original.
  Write-Host ""
  Write-Host "=== not-smaller detection ===" -ForegroundColor Cyan
  $nsSrc = Join-Path $sandbox 'notsmaller_src'
  $nsOut = Join-Path $sandbox 'notsmaller_out'
  New-Item -ItemType Directory -Path $nsSrc, $nsOut -Force | Out-Null
  $rn = Invoke-FFmpegCapture -Arguments @(
    '-hide_banner','-nostdin','-v','error',
    '-f','lavfi','-i','nullsrc=size=640x480:rate=30:duration=1,geq=random(1)*255:128:128',
    '-c:v','libx265','-preset','ultrafast','-crf','40','-pix_fmt','yuv420p',
    (Join-Path $nsSrc 'noise.mp4'))
  if ($rn.ExitCode -eq 0) {
    & "$repo\core\encode_batch.ps1" -Codec x265 -Quality 18 -X265Preset ultrafast `
      -SourceDir $nsSrc -OutDir $nsOut -Filter '*.mp4' | Out-Host
    Check 'not-smaller batch still exits 0 (not a failure)' ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"
    $nsLog = Join-Path $nsOut 'encode-log-x265-q18.csv'
    if (Test-Path -LiteralPath $nsLog) {
      $nsRow = @(Import-Csv -LiteralPath $nsLog)[0]
      $grew = ([int64]$nsRow.out_bytes -ge [int64]$nsRow.src_bytes)
      Check 'bigger-than-source encode marked OK_NOT_SMALLER' `
        ((-not $grew) -or $nsRow.status -eq 'OK_NOT_SMALLER') "status=$($nsRow.status) ratio=$($nsRow.ratio)"
      if ($grew) {
        $vTmp = Join-Path $env:TEMP ("ns_verify_" + [guid]::NewGuid().ToString('N') + ".csv")
        & "$repo\core\verify_encoded.ps1" -SourceDir $nsSrc -EncDir $nsOut -Filter '*.mp4' -SkipVmaf -ManifestOut $vTmp | Out-Null
        $vRow = @(Import-Csv -LiteralPath $vTmp)[0]
        Check 'verifier warns not_smaller_than_source' ($vRow.warnings -like '*not_smaller_than_source*') $vRow.warnings
        Check 'and it is a warning, never a failure' ($vRow.verdict -ne 'FAIL') $vRow.verdict
        Remove-Item -LiteralPath $vTmp -Force -ErrorAction SilentlyContinue
      } else {
        Write-Host "  (noise clip did not grow on this build -- not-smaller path not exercised)" -ForegroundColor DarkGray
      }
    }
  }

  # ---------------------------------------------------------- 6. sources untouched
  $unchanged = $true
  foreach ($k in $srcHashes.Keys) {
    if ((Get-FileHash -LiteralPath $k -Algorithm SHA256).Hash -ne $srcHashes[$k]) { $unchanged = $false }
  }
  Check 'sandbox sources byte-identical after everything' $unchanged

} finally {
  # ---------------------------------------------------------- 7. cleanup
  if ($KeepSandbox) {
    Write-Host ""
    Write-Host "sandbox kept for inspection: $sandbox" -ForegroundColor Yellow
  } elseif (Test-Path -LiteralPath $sandbox) {
    Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
  }
}

Write-Host ""
Write-Host "==================== E2E TEST ====================" -ForegroundColor Cyan
Write-Host ("Passed: {0}    Failed: {1}" -f $pass, $fail) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
if ($fail) { exit 1 } else { exit 0 }
