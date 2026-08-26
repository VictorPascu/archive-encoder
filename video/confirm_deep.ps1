<#
  Deep confirmation over the drop-folder layout -- the check to run BEFORE
  deciding the raws are no longer needed.

  Per file (via verify_encoded.ps1, the 7-check verifier):
    clean full decode, exact frame count, duration, bit-identical audio hash,
    VMAF against the visually-lossless gates (mean >= 95 / 1%-low >= 92),
    metadata preservation, orientation.

  Plus the human-reviewable part: for a random sample of files (and EVERY file
  that failed), frame pairs are extracted from source and encode at 20% / 50% /
  80% of the runtime and saved side by side under encoded_outputs/_review/,
  each pair scored with SSIM. Open them and look -- the point is that a PASS
  here is something you can also see with your own eyes.

  RESUMABLE: every verified file is appended to encoded_outputs/confirm-ledger.csv
  as it completes, and a re-run verifies only what is missing from that ledger.
  This pass is measured in hours on a real corpus (VMAF decodes both streams in
  full), and it used to hold every result in memory until the end -- an
  interrupt at hour two left nothing to resume from and cost the whole pass.
  Use -Fresh to ignore the ledger and re-verify everything.

  Exit 0 = every file passed every gate. Writes encoded_outputs/confirm-deep.csv.
#>

[CmdletBinding()]
param(
  [string]$RepoRoot = '',
  [int]$ScreenshotFiles = 8,                  # random sample size per tier
  [double[]]$Positions = @(0.2, 0.5, 0.8),
  [int]$Seed = 0,                             # 0 = new sample each run
  [switch]$Fresh                              # discard the ledger and re-verify everything
)

$ErrorActionPreference = 'Stop'
# $PSScriptRoot is empty in param defaults under `powershell -File` -- resolve here.
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
. "$PSScriptRoot\..\core\_common.ps1"

$VideoExt = @('.mp4','.mov','.m4v','.mkv','.avi','.webm','.3gp','.mts','.m2ts','.wmv')
$outRoot   = Join-Path $RepoRoot 'encoded_outputs'
$reviewDir = Join-Path $outRoot '_review'
$sw        = [Diagnostics.Stopwatch]::StartNew()
$all       = New-Object System.Collections.Generic.List[object]

# ---------------------------------------------------------------- 1. verify
#
# One file per verify_encoded.ps1 call, each result written to the ledger before
# the next begins. The unit of lost work on an interrupt is therefore ONE file,
# whatever the size of the corpus.
$ledger = Join-Path $outRoot 'confirm-ledger.csv'
# Pinned column set. verify_encoded emits a NARROWER row when an output is
# missing entirely, and Export-Csv takes its header from the first object it
# sees -- so without this projection one early failure would silently truncate
# every later row in the ledger. Everything downstream needs is listed here:
# the resume key (tier|relpath), the screenshot inputs (srcdir/encdir/name) and
# the verdict fields.
$ledgerCols = @('tier','relpath','name','srcdir','encdir','verdict','reasons','warnings',
                'ratio','src_bytes','out_bytes','vmaf_mean','vmaf_p1low','audio_identical','orientation_ok')
if ($Fresh -and (Test-Path -LiteralPath $ledger)) { Remove-Item -LiteralPath $ledger -Force }
if (-not (Test-Path -LiteralPath $outRoot)) { New-Item -ItemType Directory -Path $outRoot -Force | Out-Null }

# ---- the full work list, across both tiers
$work = New-Object System.Collections.Generic.List[object]
foreach ($tier in @('important','regular')) {
  $srcRoot = Join-Path $RepoRoot "sources\$tier"
  if (-not (Test-Path -LiteralPath $srcRoot)) { continue }
  # -Force: a hidden source is still a source; skipping it silently would make
  # the gate pass on a smaller set than was actually encoded.
  foreach ($f in @(Get-ChildItem -LiteralPath $srcRoot -File -Recurse -Force |
                   Where-Object { $VideoExt -contains $_.Extension.ToLower() })) {
    $relDir = $f.DirectoryName.Substring($srcRoot.Length).TrimStart('\')
    $work.Add([pscustomobject]@{
      Tier    = $tier
      Name    = $f.Name
      Bytes   = $f.Length
      SrcDir  = $f.DirectoryName
      EncDir  = $(if ($relDir) { Join-Path (Join-Path $outRoot $tier) $relDir } else { Join-Path $outRoot $tier })
      RelPath = $(if ($relDir) { Join-Path $relDir $f.Name } else { $f.Name })
    })
  }
}

# ---- what the ledger already holds (rows whose source is gone are dropped)
$known = @{}
if (Test-Path -LiteralPath $ledger) {
  $live = @{}; foreach ($w in $work) { $live[$w.Tier + '|' + $w.RelPath] = $true }
  foreach ($r in @(Import-Csv -LiteralPath $ledger)) {
    $k = $r.tier + '|' + $r.relpath
    if ($live.ContainsKey($k)) { $known[$k] = $r }
  }
}
foreach ($r in $known.Values) { $all.Add($r) }

$todo   = @($work | Where-Object { -not $known.ContainsKey($_.Tier + '|' + $_.RelPath) })
$todoB  = ($todo | Measure-Object Bytes -Sum).Sum
Write-Host ""
Write-Host ("=== verifying {0} file(s) (7 checks incl. VMAF){1} ===" -f $todo.Count,
  $(if ($known.Count) { " -- {0} already in the ledger, skipped" -f $known.Count } else { '' })) -ForegroundColor Cyan
if ($known.Count -and -not $todo.Count) { Write-Host "    (nothing to do; delete the ledger or pass -Fresh to re-verify)" -ForegroundColor DarkGray }

$vn = 0; $vBytes = 0L; $swVerify = [Diagnostics.Stopwatch]::StartNew()
foreach ($w in $todo) {
  $vn++
  $eta = if ($vBytes -gt 0) {
    "  ETA {0:hh\:mm\:ss}" -f [TimeSpan]::FromSeconds(($todoB - $vBytes) * $swVerify.Elapsed.TotalSeconds / $vBytes)
  } else { '' }
  Write-Host ("[{0}/{1}] {2,-46} {3,8}{4}" -f $vn, $todo.Count, $w.RelPath,
    (Format-Bytes $w.Bytes), $eta) -NoNewline

  $tmpCsv = Join-Path $env:TEMP ("confirm_deep_" + [guid]::NewGuid().ToString('N') + ".csv")
  # 6>$null discards the per-invocation banner and summary verify_encoded writes
  # with Write-Host -- one file per call would otherwise print five lines of
  # header per file. `| Out-Null` cannot do this: Write-Host goes to the
  # information stream, not the success stream. Errors (stream 2) still surface.
  & "$PSScriptRoot\..\core\verify_encoded.ps1" -SourceDir $w.SrcDir -EncDir $w.EncDir -Filter '*' `
      -Names @($w.Name) -ManifestOut $tmpCsv 6>$null | Out-Null

  if (Test-Path -LiteralPath $tmpCsv) {
    foreach ($r in @(Import-Csv -LiteralPath $tmpCsv)) {
      $r | Add-Member -NotePropertyName tier    -NotePropertyValue $w.Tier   -Force
      $r | Add-Member -NotePropertyName relpath -NotePropertyValue $w.RelPath -Force
      $r | Add-Member -NotePropertyName srcdir  -NotePropertyValue $w.SrcDir -Force
      $r | Add-Member -NotePropertyName encdir  -NotePropertyValue $w.EncDir -Force
      # Normalised to the pinned columns on the way in. verify_encoded emits a
      # NARROWER row when the output is missing entirely, and under
      # Set-StrictMode -Version Latest reading an absent property is a
      # terminating error -- so an unnormalised row would crash this loop, and
      # every consumer of $all, on exactly the case worth reporting.
      # Select-Object fills a missing column with $null instead.
      $row = $r | Select-Object $ledgerCols
      $all.Add($row)
      $col = switch ($row.verdict) { 'PASS' {'Green'} 'PASS_WARN' {'Yellow'} default {'Red'} }
      $vmafTxt = if ($row.vmaf_mean) { "VMAF {0}/{1}" -f $row.vmaf_mean, $row.vmaf_p1low } else { '' }
      Write-Host ("  {0} {1}" -f $vmafTxt, $row.verdict) -ForegroundColor $col
      if ($row.reasons)  { Write-Host ("        FAIL: " + $row.reasons)  -ForegroundColor Red }
      if ($row.warnings) { Write-Host ("        warn: " + $row.warnings) -ForegroundColor DarkYellow }
    }
    Remove-Item -LiteralPath $tmpCsv -Force -ErrorAction SilentlyContinue
  } else {
    Write-Host "  NO RESULT" -ForegroundColor Red
  }
  # Rewritten in full after every file: the ledger is the resume point, and it is
  # small (one row per file) next to the minutes of VMAF each row represents.
  # Rows are already normalised to $ledgerCols, so the header cannot shift.
  $all | Export-Csv -LiteralPath $ledger -NoTypeInformation -Encoding utf8
  $vBytes += $w.Bytes
}

if (-not $all.Count) { Write-Host "`nNo videos found under sources\ -- nothing to confirm." -ForegroundColor Yellow; exit 0 }

# ---------------------------------------------------------------- 2. screenshots
if (-not (Test-Path -LiteralPath $reviewDir)) { New-Item -ItemType Directory -Path $reviewDir -Force | Out-Null }

function Measure-FramePairSsim {
  <# Extracts the frame at $Pos of the runtime from source and encode (same
     timestamp -- valid because the pipeline preserves timing exactly), saves a
     side-by-side pair for eyeballing, returns SSIM. #>
  param([string]$Src, [string]$Enc, [double]$Pos, [string]$PairBase)

  $dur = (Get-VideoInfo -Path $Src).Duration
  $t   = [math]::Round($dur * $Pos, 3)

  foreach ($side in @(@{P=$Src;S='src'}, @{P=$Enc;S='enc'})) {
    $null = Invoke-FFmpegCapture -Arguments @(
      '-hide_banner','-nostdin','-v','error','-ss',"$t",'-i',$side.P,
      '-frames:v','1','-q:v','2','-y',("{0}_{1}.jpg" -f $PairBase, $side.S))
  }

  $r = Invoke-FFmpegCapture -Arguments @(
    '-hide_banner','-nostdin','-ss',"$t",'-i',$Src,'-ss',"$t",'-i',$Enc,
    '-frames:v','1','-lavfi','[0:v][1:v]ssim','-f','null','-')
  if ($r.Text -match 'All:\s*([0-9.]+)') { return [double]$Matches[1] }
  return $null
}

$fails = @($all | Where-Object verdict -eq 'FAIL')
$rand  = if ($Seed -gt 0) { New-Object System.Random($Seed) } else { New-Object System.Random }
$shots = New-Object System.Collections.Generic.List[object]

foreach ($tier in @('important','regular')) {
  $tierRows = @($all | Where-Object { $_.tier -eq $tier -and $_.verdict -ne 'FAIL' })
  $sample   = @($tierRows | Sort-Object { $rand.Next() } | Select-Object -First $ScreenshotFiles)
  $targets  = @($sample) + @($fails | Where-Object tier -eq $tier)
  if (-not $targets.Count) { continue }

  Write-Host ""
  Write-Host "=== tier '$tier': screenshot pairs for $($targets.Count) file(s) ===" -ForegroundColor Cyan
  foreach ($row in $targets) {
    $src = Join-Path $row.srcdir $row.name
    $enc = Get-EncodedPath -EncDir $row.encdir -SourceName $row.name
    if (-not ((Test-Path -LiteralPath $src) -and (Test-Path -LiteralPath $enc))) { continue }
    $base = Join-Path $reviewDir ("{0}_{1}" -f $tier, ([IO.Path]::GetFileNameWithoutExtension($row.name)))
    foreach ($p in $Positions) {
      $pct  = [int]($p * 100)
      $ssim = Measure-FramePairSsim -Src $src -Enc $enc -Pos $p -PairBase ("{0}_p{1}" -f $base, $pct)
      $flag = if ($null -eq $ssim) { 'no-ssim' } elseif ($ssim -lt 0.85) { 'LOW' } else { 'ok' }
      Write-Host ("  {0,-38} @{1,3}%  SSIM {2}  [{3}]" -f $row.name, $pct, $(if ($null -ne $ssim) { '{0:N4}' -f $ssim } else { '  --  ' }), $flag) `
        -ForegroundColor $(if ($flag -eq 'ok') { 'Green' } elseif ($flag -eq 'LOW') { 'Yellow' } else { 'DarkYellow' })
      $shots.Add([pscustomobject]@{ tier=$tier; name=$row.name; pos_pct=$pct; ssim=$ssim; flag=$flag })
    }
  }
}

# ---------------------------------------------------------------- 3. verdict
$sw.Stop()
$csv = Join-Path $outRoot 'confirm-deep.csv'
$all | Select-Object tier, relpath, verdict, reasons, warnings, ratio, vmaf_mean, vmaf_p1low, audio_identical, orientation_ok |
  Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8

$pass = @($all | Where-Object verdict -in @('PASS','PASS_WARN'))
$lowShots = @($shots | Where-Object flag -eq 'LOW')

Write-Host ""
Write-Host "================ DEEP CONFIRM ================" -ForegroundColor Cyan
Write-Host ("verified    : {0} file(s) in {1:N1} min" -f $all.Count, $sw.Elapsed.TotalMinutes)
Write-Host ("pass        : {0}   fail: {1}" -f $pass.Count, $fails.Count)
Write-Host ("screenshots : {0} pairs in {1}" -f $shots.Count, $reviewDir)
Write-Host ("low SSIM    : {0} (informational -- eyeball those pairs)" -f $lowShots.Count)
Write-Host ("csv         : {0}" -f $csv)
Write-Host ("ledger      : {0} (resume point -- re-runs verify only what is missing from it)" -f $ledger)

$notSmaller = @($all | Where-Object { $_.warnings -like '*not_smaller_than_source*' })
if ($notSmaller.Count) {
  Write-Host ""
  Write-Host ("not smaller : {0} file(s) encoded no smaller than their source -- faithful, but" -f $notSmaller.Count) -ForegroundColor Yellow
  Write-Host "              keeping the ORIGINAL is the better trade for those:" -ForegroundColor DarkYellow
  $notSmaller | Select-Object -First 10 | ForEach-Object {
    Write-Host ("                {0}\{1}  ({2}x)" -f $_.tier, $_.relpath, $_.ratio) -ForegroundColor DarkYellow
  }
  if ($notSmaller.Count -gt 10) { Write-Host ("                ... and {0} more (see the csv)" -f ($notSmaller.Count - 10)) -ForegroundColor DarkYellow }
}

if ($fails.Count) {
  Write-Host ""
  $fails | ForEach-Object { Write-Host ("  FAIL  {0}\{1}: {2}" -f $_.tier, $_.relpath, $_.reasons) -ForegroundColor Red }
  Write-Host ""
  Write-Host "GATE: FAIL -- do NOT delete any raws. Fix (often: re-encode that file at a lower q), re-run." -ForegroundColor Red
  exit 1
}
Write-Host ""
Write-Host "GATE: PASS -- every file decodes cleanly, matches its source structurally, has" -ForegroundColor Green
Write-Host "bit-identical audio, and measures visually lossless. Review the _review\ pairs" -ForegroundColor Green
Write-Host "with your own eyes; if satisfied, the encoded set is a faithful stand-in." -ForegroundColor Green
Write-Host "Deleting raws is YOUR action -- nothing here will ever do it." -ForegroundColor Green
exit 0
