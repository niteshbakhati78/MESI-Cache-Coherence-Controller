# Verification Plan & Methodology

Living verification document for the MESI coherence system. Tracks what is
checked, how, and the evidence that each checker has teeth.

> **See also [BUGS_FOUND.md](BUGS_FOUND.md)** for the specific bugs this
> environment caught — root cause, fix, and a reproducible test for each
> (3 real bugs fixed, 1 open, plus the injected-bug suite).

## Checking layers

| Layer | What it proves | Where |
|-------|----------------|-------|
| Directed unit/system tests | Specific MESI arcs & scenarios | `tb/tb_l1_cache.sv`, `tb/tb_bus_arbiter.sv`, `tb/tb_coherence_system.sv` |
| Directed bug-repro tests | The two known RTL bugs stay fixed | `tb/tb_bug_snoop_race.sv`, `tb/tb_bug_arbiter_winner.sv` ([BUGS_FOUND.md](BUGS_FOUND.md)) |
| **Independent reference model** | DUT matches the MESI *spec*, not itself | `tb/mesi_ref_pkg.sv` + `tb/tb_coherence_ref.sv` |
| **Data-value invariant** | Every read == most recent write (shadow memory) | `tb/tb_coherence_ref.sv` |
| **SWMR safety** | No dual-M / S+M / shared-E, every cycle | `tb/tb_coherence_ref.sv`, `assertions/mesi_sva.sv` |

## Independent reference model (plan item 1)

`tb/mesi_ref_pkg.sv` is a transaction-level MESI model ported from the executable
spec in `verif/mesi_model.py` — deliberately **not** derived from the RTL, so it
can disagree with the DUT and catch design bugs. (The prior UVM scoreboard for
`mesi_fsm` mirrored the RTL's `always_comb`, so it could only catch typos, not
spec errors.)

`tb/tb_coherence_ref.sv` drives constrained-random sequential transactions to the
DUT and the model over a narrow address space (2 sets × 3 tags × 4 words, which
forces conflict misses, evictions, sharing, upgrades and interventions). At each
transaction boundary it compares, for both cores:
- the CPU read data against the model's prediction **and** an independent
  word-addressed shadow memory (data-value invariant, plan item 2);
- the per-line MESI state against the model;
- SWMR on the DUT state arrays, every cycle.

Two model/DUT alignment subtleties were found and encoded (good interview
material): the DUT always evicts `lru_bit[set]` with **no empty-way preference**,
and it **never updates LRU on a snoop** — both differ from the Python model and
had to be matched to avoid false mismatches.

### Baseline result (fixed RTL)
```
500 transactions: data=634 state=1000 checks | PASS=1634 FAIL=0 | SWMR fails=0
tb_coherence_ref: PASS
```

### Proof the checkers have teeth (bug injection, previews plan item 4)
Two realistic functional bugs injected one at a time into
`l1_cache_controller.sv` and run through the same scoreboard:

| Injected bug | Result | Caught by |
|--------------|--------|-----------|
| Fill **E instead of S** when a sharer exists | FAIL 371 + **5411 SWMR fails** | state compare + SWMR |
| **Drop the dirty writeback** on eviction | FAIL **144, SWMR fails = 0** | **data-value invariant only** |

The second case is the important one: with the dirty writeback dropped the DUT's
states stayed perfectly coherent every cycle (SWMR = 0 fails), so a
state-only/SWMR-only methodology would have declared the design correct. Only the
data-value (shadow-memory) invariant caught the stale reads. This is the concrete
justification for "check data, not just state."

## How to run (ModelSim)
```bash
vlib work
vlog -sv tb/mesi_ref_pkg.sv rtl/l1_cache_controller.sv rtl/bus_arbiter.sv \
        rtl/l2_cache.sv rtl/coherence_system.sv tb/tb_coherence_ref.sv
vsim -c tb_coherence_ref -do "run -all; quit -f"
```
Expected: `tb_coherence_ref: PASS (DUT matches independent spec model)`.

## Scope note
The scoreboard drives one transaction to completion before the next, so it
targets *functional* coherence (transitions, data, writeback, intervention). The
two concurrency bugs in [BUGS_FOUND.md](BUGS_FOUND.md) require same-cycle overlap
and are covered by the directed repro tests; the per-cycle SWMR check here is the
safety net once concurrent stress (plan item 3) is added.

## Concurrent stress + assertions (plan items 3 & 7)

`tb/tb_coherence_stress.sv` runs the two cores **concurrently** (overlapping and
zero-gap requests, plus directed synchronized contention bursts on a shared line)
over a 1-set / 3-tag space, hitting the races the sequential scoreboard cannot:
simultaneous same-line requests, upgrade races, snoop-during-transaction,
back-to-back same-line ops. Checking is by a per-cycle **procedural** SWMR check
and a request→ack **starvation watchdog**; manual coverage flags record that each
named corner was exercised.

Item 7 added two SVA properties — all-lines-Invalid-after-reset
([mesi_sva.sv](../assertions/mesi_sva.sv)) and bounded arbiter fairness
([bus_sva.sv](../assertions/bus_sva.sv)) — alongside the existing SWMR / liveness
/ mutual-exclusion assertions.

> **Tooling limitation (important):** ModelSim - Intel FPGA **Starter Edition**
> does **not** run SystemVerilog concurrent assertions or covergroups
> (`"supported only in QuestaSim"`), and has no `vcover`. So on the local sim the
> `assertions/*.sv` suites are inert and the **procedural** checkers in the stress
> TB are the real safety net. The SVA suites still run on QuestaSim / Xcelium /
> EDA Playground (Riviera). This is why item 5's merged-coverage metric and item 7's
> SVA need a higher sim tier.

### Result: BUG-3 found by this environment
The concurrent stress immediately exposed **BUG-3** (concurrent BusUpgr race →
dual Modified owner) via the procedural SWMR check — a bug the directed suite
missed due to tag-corruption masking. Found, root-caused, reproduced
deterministically (`tb/tb_bug_upgrade_race.sv`), and fixed. See
[BUGS_FOUND.md](BUGS_FOUND.md).

### Open: BUG-4 — residual dual-M under heavy contention (not yet fixed)
After the BUG-3 fix the stress TB still reports ~164 SWMR violations (dual-M,
persisting across consecutive cycles, deterministic at 33055 ns). This is a real
committed-state violation = **a further concurrency bug (BUG-4)**. It does not
reproduce under same-cycle directed pairs — it needs a specific cycle offset plus
eviction pressure. Hypotheses tested and **ruled out** by experiment: it is not
BusUpgr-specific (removing BusUpgr didn't help) and not the fill-commit-visibility
window (committing a cycle earlier didn't help). The fault dump shows tag/data/way
corruption spanning the arbiter and both L1 FSMs, so it needs **cycle-level
waveform** root-cause (best in QuestaSim/Xcelium with the bound SVA + waves; the
SVA is inert on ModelSim Starter). Both speculative fixes were reverted — the RTL
stays at the three verified fixes. Full investigation record in
[BUGS_FOUND.md](BUGS_FOUND.md#bug-4--open-dual-modified-under-heavy-concurrent-same-set-contention).

Regression status (all on fixed RTL): BUG-1/2/3 repros PASS; `tb_l1_cache`,
`tb_coherence_system` (24/0), `tb_coherence_ref` (1634 checks, 0 fail) all pass.

## Bug injection + multi-seed regression (plan items 4 & 5)

### Bug injection (item 4)
Six realistic bugs are built into the RTL behind `` `ifdef INJECT_* `` guards
(golden build = no define = correct). `verif/run_injection.ps1` recompiles the
design for each injection and runs three testbenches, recording which one
catches it. A test that FAILS on an injected build = it caught the bug; the
golden build must pass everywhere.

| Injection | Description | ref-scoreboard | directed-system | arbiter-checks |
|---|---|---|---|---|
| `GOLDEN` | no injection | pass | pass | pass |
| `INJECT_BUSRDX_NOINV` | BusRDX snoop does not invalidate sharer | CAUGHT | CAUGHT | missed |
| `INJECT_SNOOP_RD_NODOWNGRADE` | line stays M/E after a BusRD snoop | CAUGHT | CAUGHT | missed |
| `INJECT_FILL_ALWAYS_E` | fill Exclusive even when a sharer exists | CAUGHT | CAUGHT | missed |
| `INJECT_DROP_WB` | dirty victim never written back | **CAUGHT** | missed | missed |
| `INJECT_STALE_INTERVENTION` | dirty intervention supplies stale data | CAUGHT | CAUGHT | missed |
| `INJECT_DUAL_GRANT` | arbiter grants both cores at once | missed | missed | **CAUGHT** |

All six injected bugs are caught by at least one check, and the golden build
passes everywhere (no false positives). Two results justify the layered
methodology:
- **`INJECT_DROP_WB` is caught only by the data-value scoreboard** — the
  directed state-based tests leave coherent-looking states and miss it. (This is
  the same class as the real BUG-1 tag-corruption masking: check data, not state.)
- **`INJECT_DUAL_GRANT` is caught only by the concurrent arbiter check** — the
  sequential scoreboard never issues two same-cycle requests, so it cannot
  trigger it. You need both sequential spec-checking and concurrent stress.

The three *real* bugs (BUG-1/2/3) were likewise each caught by the environment;
together that is 9 distinct coherence/arbitration defects detected by this suite.

### Multi-seed regression (item 5, adapted)
ModelSim Starter has no `vcover`/merged coverage, so instead of a coverage-%
metric, `verif/run_seeds.ps1` runs the independent-reference scoreboard across N
random seeds (`vsim -sv_seed`) and aggregates pass/fail. Latest run:

```
30 seeds x 500 transactions = 15,000 checked transactions -> 30 PASS / 0 FAIL
```

(Seed count is a parameter; raise it for a longer soak. On QuestaSim/Xcelium the
same sweep would additionally merge functional coverage via `vcover merge`.)

### Functional coverage: MESI transitions x bus operations
ModelSim Starter cannot elaborate covergroups, so coverage is collected two ways:
- **Procedurally** in `tb/tb_coverage.sv` (runs on Starter) — the standard DV
  cross of MESI transition arcs x bus operations, reported as a real number.
- As a **`covergroup`** (`cg_trans_x_busop` in `assertions/coverage.sv`) for
  QuestaSim / EDA Playground, giving a `get_coverage()` figure and a mergeable DB.

Procedural result over 3,000 random transactions (2 cores, 2 sets x 3 tags):

| Coverage group | Covered | % |
|---|---|---|
| MESI transition arcs (I->S,I->E,I->M,S->M,S->I,E->M,E->S,E->I,M->S,M->I) | 10/10 | 100% |
| Bus operations (BUS_RD, BUS_RDX, BUS_UPGR, BUS_WB) | 4/4 | 100% |
| Cross: transition x bus-op (11 reachable {arc, op} bins) | 11/11 | 100% |
| **Overall** | **25/25** | **100%** |

All 10 transition arcs were hit within the first ~25 transactions. (`E->M` is a
silent transition with no bus op, so it is a transition bin but not a cross bin;
the 11 cross bins are the physically-reachable {arc, op} pairs.)

## Memory-consistency litmus tests (plan item 6)

`tb/tb_litmus.sv` runs the classic two-core litmus tests, each 200 times with
randomized timing perturbation (core-1 start skew 0–55 cycles, inter-op gaps),
and checks that no outcome **forbidden under Sequential Consistency (SC)** ever
occurs. Each iteration resets the DUT and zeroes L2 (x = y = 0); x and y live in
different cache lines.

| Test | Program (core0 \| core1) | SC-forbidden | Observed outcomes (200 runs) | Forbidden seen |
|---|---|---|---|---|
| MP   | `x=1; y=1` \| `r1=y; r2=x` | `y=1 ∧ x=0` | `y=0,x=1` (73), `y=1,x=1` (127) | **0** |
| SB   | `x=1; r1=y` \| `y=1; r2=x` | `r1=0 ∧ r2=0` | `r1=0,r2=1` (123), `r1=1,r2=1` (77) | **0** |
| LB   | `r1=x; y=1` \| `r2=y; x=1` | `r1=1 ∧ r2=1` | `r1=0,r2=0` (73), `r1=0,r2=1` (127) | **0** |
| CoRR | `x=1; x=2` \| `r1=x; r2=x` | `r1=2 ∧ r2=1` | `0,0` (5), `1,1` (64), `2,2` (131) | **0** |
| CoWW | `x=1` \| `x=2`, then both read | cores disagree | `2,2` (199), `1,1` (1) | **0** |

The perturbation is wide enough to exercise the interesting windows (e.g. MP
shows both "flag not yet seen" and "flag seen with data"), yet the SC-forbidden
outcome never appears in any test.

**Why the design is SC (interview answer).** Each core is in-order and blocking
(one outstanding request, waits for ack), there is **no store buffer**, and the
snooping bus is **atomic** — exactly one coherence transaction commits at a time
and all cores observe writes to a location in one global order (confirmed by
CoRR/CoWW). With no way to reorder a store after a later load, SB's `r1=r2=0` and
LB's `r1=r2=1` are unreachable. **Future work:** adding a store buffer would make
the machine TSO — SB's `r1=r2=0` would become legal — a natural next experiment
and a good illustration of the SC-vs-TSO distinction.

## Status
- [x] Phase A — lock in the two real bugs (`BUGS_FOUND.md`)
- [x] Phase B — independent reference model (item 1) + data/SWMR checks (item 2)
- [~] Phase C — concurrent stress (item 3) + assertions (item 7) built; BUG-3
      found & fixed; **residual concurrency violations still open** (continued triage)
- [x] Phase D — bug-injection suite (item 4, `verif/run_injection.ps1`, 6/6 caught)
      + multi-seed regression (item 5, `verif/run_seeds.ps1`, pass/fail seed sweep;
      `vcover` merge needs QuestaSim)
- [x] Phase E — memory-consistency litmus tests (item 6, `tb/tb_litmus.sv`):
      MP/SB/LB/CoRR/CoWW × 200 perturbed runs, 0 SC-forbidden outcomes
- [ ] Phase F — repo polish (item 9); optional N-core (item 8)
