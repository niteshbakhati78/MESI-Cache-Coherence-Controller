# run_seeds.ps1 -- Multi-seed regression (verification-plan item 5, adapted).
#
# ModelSim Starter Edition has no coverage database / vcover merge, so instead
# of "merged coverage %" this runs the independent-reference scoreboard across
# many random seeds (vsim -sv_seed) and aggregates pass/fail. Each seed is a
# different constrained-random transaction stream checked against the spec model.
#
#   powershell -ExecutionPolicy Bypass -File verif/run_seeds.ps1 [-Seeds 50]

param([int]$Seeds = 30)

$root = Resolve-Path "$PSScriptRoot\.."
$work = Join-Path $root "verif\seed_work"
New-Item -ItemType Directory -Force -Path $work | Out-Null
Set-Location $work
Remove-Item -Recurse -Force "$work\work" -ErrorAction SilentlyContinue
vlib work | Out-Null

$files = @(
  "$root\tb\mesi_ref_pkg.sv",
  "$root\rtl\l1_cache_controller.sv",
  "$root\rtl\bus_arbiter.sv",
  "$root\rtl\l2_cache.sv",
  "$root\rtl\coherence_system.sv",
  "$root\tb\tb_coherence_ref.sv"
)
$clog = vlog -sv @files 2>&1 | Out-String
if ($clog -notmatch "Errors:\s*0") { Write-Host "COMPILE FAIL"; Write-Host $clog; exit 1 }

$pass = 0; $fail = 0; $failSeeds = @()
foreach ($s in 1..$Seeds) {
  $o = vsim -c -sv_seed $s tb_coherence_ref -do "run -all; quit -f" 2>&1 | Out-String
  if ($o -match "tb_coherence_ref: PASS") { $pass++ } else { $fail++; $failSeeds += $s }
}

Write-Host ""
Write-Host "=== Multi-seed regression (tb_coherence_ref) ==="
Write-Host "Seeds run : $Seeds  (500 transactions each)"
Write-Host "PASS      : $pass"
Write-Host "FAIL      : $fail"
if ($fail -gt 0) { Write-Host ("Failing seeds: " + ($failSeeds -join ', ')) }
else            { Write-Host "All seeds passed." }
