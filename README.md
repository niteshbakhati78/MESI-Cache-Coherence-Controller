# MESI Cache Coherence Controller (2-core)

A fully synthesizable 2-core MESI cache coherence controller in SystemVerilog —
two write-back L1 caches, a snooping bus arbiter with dirty intervention, and a
shared inclusive L2 — verified with an independent spec-derived scoreboard,
concurrent stress, functional coverage, bug injection, and memory-consistency
litmus tests.

- **Protocol:** MESI (Modified / Exclusive / Shared / Invalid)
- **Topology:** 2× L1 (2-way set-associative, write-back, write-allocate) + snooping bus arbiter (round-robin, dirty intervention) + shared inclusive L2
- **Geometry:** 16-byte lines (4 × 32-bit words); L1 = 2-way × 16 sets (512 B/core); L2 = 256 lines (4 KB)
- **Target:** Xilinx Artix-7 xc7a35tcpg236-1 (Basys3 / Arty)
- **Verification result:** 3 real RTL bugs found + fixed (1 further bug found and documented open); 100% MESI-transition × bus-op coverage; 6/6 injected bugs caught; 15,000-transaction multi-seed regression clean

> **Note on synthesis numbers:** the Fmax/utilization figures below were
> characterized on the **pre-verification RTL**. The coherence fixes add a small
> amount of logic and have **not been re-synthesized** yet, so treat those
> numbers as a baseline pending a fresh `scripts/run_synth.tcl` run.

---

## Repository Structure

```
rtl/                        Synthesizable SystemVerilog RTL
  mesi_pkg.sv               Shared enums and parameters
  mesi_fsm.sv               Standalone per-line MESI FSM (UVM target)
  l1_cache_controller.sv    2-way set-associative L1 with MESI FSM
  bus_arbiter.sv            Snooping bus arbiter (round-robin, dirty intervention)
  l2_cache.sv               Shared inclusive L2 (registered SRAM)
  coherence_system.sv       Top-level: 2× L1 + arbiter + L2
  cdc_sync.sv               2-flop CDC synchronizer

tb/                         Testbenches (ModelSim / Questa / Vivado XSIM)
  tb_mesi_fsm.sv            mesi_fsm unit tests
  tb_l1_cache.sv            L1 unit tests (read/write/eviction, MESI transitions)
  tb_coherence_system.sv    System tests (shared, producer-consumer, intervention…)
  tb_bus_arbiter.sv         Bus arbitration and snoop tests
  mesi_ref_pkg.sv           Independent MESI reference model (ported from the spec)
  tb_coherence_ref.sv       Transaction-level scoreboard (data + SWMR vs ref model)
  tb_coherence_stress.sv    Concurrent corner-case stress (procedural SWMR + fairness)
  tb_coverage.sv            Procedural MESI-transition × bus-op functional coverage
  tb_litmus.sv              Memory-consistency litmus tests (MP/SB/LB/CoRR/CoWW)
  tb_bug_snoop_race.sv      Directed reproduction for BUG-1
  tb_bug_arbiter_winner.sv  Directed reproduction for BUG-2
  tb_bug_upgrade_race.sv    Directed reproduction for BUG-3

assertions/
  mesi_sva.sv               SVA: SWMR (no dual-M / no S+M / E-unshared), BusRDX
                            invalidation, modified-writeback, reset-invalid
  bus_sva.sv                SVA: grant/ack mutual exclusion, liveness, fairness
  coverage.sv               Covergroups incl. MESI-transition × bus-op cross

docs/
  VERIFICATION.md           Verification plan, methodology, coverage, results
  BUGS_FOUND.md             Every bug: root cause, fix, reproduction, evidence
  PROJECT_BRIEF.md          Original microarchitecture write-up
  architecture.md           Detailed microarchitecture decisions

constraints/  artix7.xdc    Timing constraints (50 MHz, Artix-7)
scripts/      *.tcl         Vivado project / simulation / synthesis flows
verif/        mesi_model.py Executable MESI reference model (Python) + experiments
  run_injection.ps1         Bug-injection regression (which check catches each bug)
  run_seeds.ps1             Multi-seed pass/fail regression
uvm_tb/                     UVM testbench targeting mesi_fsm.sv
```

---

## Verification

The verification environment is spec-based, not RTL-mirrored: the scoreboard is
derived from the MESI specification, so it can disagree with the DUT and thereby
catch design bugs. Full detail in **[docs/VERIFICATION.md](docs/VERIFICATION.md)**
and **[docs/BUGS_FOUND.md](docs/BUGS_FOUND.md)**.

### Bugs found

| ID | Bug | Caught by | Status |
|----|-----|-----------|--------|
| BUG-1 | Snoop/FSM write-after-write race leaves a stale/corrupt Modified line on an E→M write-hit coincident with a snoop | directed repro + raw-entry check | **fixed** |
| BUG-2 | Arbiter routes grant/data to the wrong core on simultaneous requests (+ starvation) | arbiter data/routing check (ack-only test missed it) | **fixed** |
| BUG-3 | Concurrent BusUpgr race leaves two cores Modified (dual owner, divergent data) | concurrent stress (procedural SWMR) + directed repro | **fixed** |
| BUG-4 | Dual-Modified under heavy same-set contention | concurrent stress (procedural SWMR) | **open** (reproduced + characterized; needs waveform) |

Each fixed bug has a directed test that fails on the pre-fix RTL and passes after
the fix. Two bugs were masked from the original state-based directed tests by tag
corruption — the data-value and raw-entry checks are what exposed them.

### What is checked
- **Independent reference model** ([tb/mesi_ref_pkg.sv](tb/mesi_ref_pkg.sv)) — a
  SystemVerilog port of the MESI spec (`verif/mesi_model.py`), compared at
  transaction boundaries, not against the RTL's own logic.
- **Data-value invariant** — every read returns the most recent write, tracked in
  a replacement-independent shadow memory.
- **SWMR / exclusivity** — no dual-Modified, no Shared+Modified, Exclusive
  unshared, checked every cycle.
- **Concurrent corner cases** — simultaneous same-line requests, upgrade races,
  eviction-with-pending-snoop, back-to-back ops, forced evictions (narrow address
  space).

### Results
| Metric | Value |
|---|---|
| MESI-transition × bus-op functional coverage | **100%** (25/25 bins: 10 arcs, 4 bus ops, 11 cross) |
| Bug injection | **6/6** injected bugs caught; golden clean |
| Multi-seed regression | 30 seeds × 500 transactions = **15,000**, 0 fail |
| Memory consistency (MP/SB/LB/CoRR/CoWW, 200× each) | **0** SC-forbidden outcomes |
| SVA assertions | 16 (SWMR, liveness, bounded fairness, mutual exclusion, reset) |

```bash
# Bug-injection suite and multi-seed regression (PowerShell, ModelSim/Questa)
powershell -ExecutionPolicy Bypass -File verif/run_injection.ps1
powershell -ExecutionPolicy Bypass -File verif/run_seeds.ps1
```

> **Tooling note:** development used **ModelSim – Intel FPGA Starter Edition**,
> which does not execute SVA or covergroups. SWMR and coverage are therefore also
> implemented as **procedural checkers** (which caught the bugs above on the local
> sim); the SVA suites and the `covergroup` in `coverage.sv` run on QuestaSim /
> Xcelium / EDA Playground, where coverage can additionally be merged with
> `vcover`.

---

## RTL Implementation Results (pre-verification baseline)

**Target device:** Artix-7 xc7a35tcpg236-1 · **Tool:** Vivado 2024.x ·
*characterized before the coherence fixes; re-run `scripts/run_synth.tcl` to refresh.*

| Metric | Value |
|---|---|
| Achieved Fmax | **~50.4 MHz** (20 ns clock, WNS = +0.155 ns) |
| LUT utilization | 26,691 / 63,400 (42%) |
| Flip-Flop utilization | 11,261 / 126,800 (9%) |
| BRAM utilization | 2 / 50 (1%) |
| Setup / Hold violations | 0 / 0 |

---

## Python Golden Model

Validates protocol correctness and generates performance metrics independently of
the RTL. (This is also the spec that the SystemVerilog reference model is ported
from.)

**Windows (PowerShell):**
```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r verif\requirements.txt
.\.venv\Scripts\python.exe verif\run_tests.py --test all
.\.venv\Scripts\python.exe verif\run_experiments.py
```

**macOS / Linux:**
```bash
python -m venv .venv
source .venv/bin/activate
pip install -r verif/requirements.txt
python verif/run_tests.py --test all
python verif/run_experiments.py
```

### Simulation Results

| Workload | Total Cycles | Bus Utilization | L1 Hit Rate (Core 0) | L1 Hit Rate (Core 1) |
|---|---:|---:|---:|---:|
| private | 4,480 | 2.9% | 99.2% | 99.2% |
| producer_consumer | 40,384 | 39.6% | 98.4% | 0.0% |
| false_sharing | 64,000 | 25.0% | 0.0% | 0.0% |

![Bus utilization by workload](verif/results/plots/bus_utilization.png)
![BUS_RDX count by workload](verif/results/plots/bus_rdx.png)

The false-sharing workload shows 0% L1 hit rate because every access to the shared
line is invalidated by the other core — a classic coherence penalty the protocol
correctly captures.

---

## Running the testbenches

### ModelSim / Questa (verification environment)
```bash
vlib work
# Independent-reference scoreboard (data + SWMR)
vlog -sv tb/mesi_ref_pkg.sv rtl/l1_cache_controller.sv rtl/bus_arbiter.sv \
        rtl/l2_cache.sv rtl/coherence_system.sv tb/tb_coherence_ref.sv
vsim -c tb_coherence_ref -do "run -all; quit -f"
# Others: tb_coherence_stress, tb_coverage, tb_litmus, tb_bug_* (same compile set)
```

### Vivado XSIM (directed RTL tests)
```bash
vivado -mode batch -source scripts/run_sim.tcl -tclargs tb_coherence_system
vivado -mode batch -source scripts/run_sim.tcl -tclargs tb_l1_cache
```
Expected: every check prints a `PASS:` line and each testbench ends with `ALL TESTS PASS`.

### Synthesis & implementation
```bash
vivado -mode batch -source scripts/run_synth.tcl   # reports written to synth/
```

---

## UVM Testbench (mesi_fsm)

A UVM testbench targets the standalone `mesi_fsm.sv` module and exercises all
canonical MESI transitions (component hierarchy: test → env → agent
[sequencer/driver/monitor] + scoreboard). Note that this scoreboard mirrors
`mesi_fsm`'s `always_comb` and so is a tight self-check of that module; the
**system-level** coherence checking (and the bugs above) comes from the
independent reference-model scoreboard in `tb/`, not from this UVM environment.

**Questa:**
```bash
vlog -sv -f uvm_tb/run.f
vsim -c tb_top +UVM_TESTNAME=mesi_directed_test -do "run -all; quit -f"
vsim -c tb_top +UVM_TESTNAME=mesi_random_test   -do "run -all; quit -f"
```
**EDA Playground (free):** Riviera-PRO + UVM, upload `rtl/mesi_fsm.sv` + the 4
files in `uvm_tb/`, top = `tb_top`, add `+UVM_TESTNAME=mesi_directed_test`.

---

## License

MIT — see [LICENSE](LICENSE).
