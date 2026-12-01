# run_injection.ps1 -- Bug-injection regression (verification-plan item 4).
#
# For the golden RTL and each INJECT_* define, recompiles the design and runs a
# set of testbenches, recording which one catches the injected bug. A test that
# FAILS on an injected build = it CAUGHT the bug (good). The golden build must
# PASS everywhere (no false positives).
#
# Requires ModelSim/Questa (vlib/vlog/vsim) on PATH:
#   powershell -ExecutionPolicy Bypass -File verif/run_injection.ps1
#
# tb_coherence_stress is excluded: it has a known OPEN issue (BUG-4) that fails
# on golden, and the injection suite needs a clean golden baseline.

$root = Resolve-Path "$PSScriptRoot\.."
$work = Join-Path $root "verif\inj_work"
New-Item -ItemType Directory -Force -Path $work | Out-Null
Set-Location $work

$rtl = @(
  "$root\tb\mesi_ref_pkg.sv",
  "$root\rtl\l1_cache_controller.sv",
  "$root\rtl\bus_arbiter.sv",
  "$root\rtl\l2_cache.sv",
  "$root\rtl\coherence_system.sv"
)
$tbs = @(
  "$root\tb\tb_coherence_ref.sv",
  "$root\tb\tb_coherence_system.sv",
  "$root\tb\tb_bug_arbiter_winner.sv"
)

$injections = [ordered]@{
  "GOLDEN"                      = "(no injection; must pass everywhere)"
  "INJECT_BUSRDX_NOINV"         = "BusRDX snoop does not invalidate sharer"
  "INJECT_SNOOP_RD_NODOWNGRADE" = "line stays M/E after a BusRD snoop"
  "INJECT_FILL_ALWAYS_E"        = "fill Exclusive even when a sharer exists"
  "INJECT_DROP_WB"              = "dirty victim never written back"
  "INJECT_STALE_INTERVENTION"   = "dirty intervention supplies stale data"
  "INJECT_DUAL_GRANT"           = "arbiter grants both cores at once"
}

$tbInfo = [ordered]@{
  "tb_coherence_ref"      = @{ pass = "tb_coherence_ref: PASS";       col = "ref-scoreboard"  }
  "tb_coherence_system"   = @{ pass = "ALL TESTS PASS";               col = "directed-system" }
  "tb_bug_arbiter_winner" = @{ pass = "tb_bug_arbiter_winner: PASS";  col = "arbiter-checks"  }
}

$rows = @()
foreach ($inj in $injections.Keys) {
  Remove-Item -Recurse -Force "$work\work" -ErrorAction SilentlyContinue
  vlib work | Out-Null
  if ($inj -eq "GOLDEN") { $defArg = @() } else { $defArg = @("+define+$inj") }
  $clog = vlog -sv @defArg @rtl @tbs 2>&1 | Out-String
  if ($clog -notmatch "Errors:\s*0") { Write-Host "COMPILE FAIL for $inj"; Write-Host $clog; continue }

  $cells = @()
  foreach ($top in $tbInfo.Keys) {
    $o = vsim -c $top -do "run -all; quit -f" 2>&1 | Out-String
    $passed = $o -match [regex]::Escape($tbInfo[$top].pass)
    if ($inj -eq "GOLDEN") {
      if ($passed) { $cells += "pass" } else { $cells += "FALSE-FAIL" }
    } else {
      if ($passed) { $cells += "missed" } else { $cells += "CAUGHT" }
    }
  }
  $rows += [pscustomobject]@{ Injection = $inj; Desc = $injections[$inj]; Cells = ($cells -join ' | ') }
}

$cols = @()
foreach ($k in $tbInfo.Keys) { $cols += $tbInfo[$k].col }
$sep = @()
foreach ($c in $cols) { $sep += '---' }
Write-Host ""
Write-Host ("| Injection | Description | " + ($cols -join ' | ') + " |")
Write-Host ("|---|---|" + ($sep -join '|') + "|")
foreach ($r in $rows) {
  Write-Host ("| ``" + $r.Injection + "`` | " + $r.Desc + " | " + $r.Cells + " |")
}
Write-Host ""
Write-Host "Legend: GOLDEN = 'pass' everywhere (no false positives); injection rows ="
Write-Host "'CAUGHT' (that check detected the bug) or 'missed' (that test did not)."
