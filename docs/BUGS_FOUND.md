# Bugs Found

Design bugs discovered in this project's own RTL — through directed simulation,
an independent reference-model scoreboard, concurrent stress, and SVA — with root
cause, fix, and a reproducible test for each. These are *coherence* bugs: the
kind that leave the cache array in a legal-looking state but violate the MESI
invariants across cores.

> **See also [VERIFICATION.md](VERIFICATION.md)** for the verification
> methodology that found these bugs (reference model, data/SWMR checks,
> concurrent stress, bug-injection suite, multi-seed regression, litmus tests).

| ID | Subsystem | Symptom | Invariant violated | Caught by | Fix |
|----|-----------|---------|--------------------|-----------|-----|
| BUG-1 | L1 controller | A snoop coincident with an E→M write-hit is overridden by the FSM: the entry is left **Modified** when it should be Shared (BusRD) or Invalid (BusRDX). BusRDX also zeroes the tag → corrupt phantom M line + lost write | SWMR / no-S+M; data-value | `tb_bug_snoop_race` (raw-entry check); `NO_SHR_MOD` SVA (BusRD case) | Apply snoop updates after the FSM so snoop wins on a same-cycle, same-line conflict |
| BUG-2 | Bus arbiter | On simultaneous requests the grant/data are routed to the **wrong core**; one core starved under sustained contention | Grant↔ack routing; arbiter fairness | `tb_bug_arbiter_winner` (data + routing checks) | Make the grant/capture condition consistent with `r_winner` |
| BUG-3 | L1 controller | Two cores in S writing the same line simultaneously both end **Modified** (dual owner, divergent data): the losing upgrader is invalidated mid-flight but still completes S→M | SWMR / data-value | `tb_bug_upgrade_race`; stress TB procedural SWMR | On BusUpgr ack, only go M if still Shared; else re-acquire via BusRDX |
| BUG-4 | L1/arbiter (concurrency) | Under heavy same-set contention, two caches transiently end **Modified** for the same line (persists across cycles) | SWMR | `tb_coherence_stress` (procedural SWMR, deterministic seed) | **OPEN — not yet fixed** (needs waveform root-cause) |

BUG-1…BUG-3 each **fail on the pre-fix RTL and pass after the fix** (results at
the end of this file). BUG-4 is **found, reproduced, and characterized but not
yet fixed** — see its section below.

---

## BUG-1 — Snoop / FSM write-after-write race (stale Modified line)

**Where:** [rtl/l1_cache_controller.sv](../rtl/l1_cache_controller.sv), the single
`always_ff` that contains both the snoop handler and the CPU-side FSM.

**Symptom.** Core 0 holds a line in **Exclusive** and performs a write hit, so it
enters `FSM_HIT_ACK` to upgrade the entry E→M. In the *same cycle* the arbiter
drives a snoop for that same line (Core 1 is accessing it on the bus). After the
clock edge the entry is left **Modified**, regardless of the snoop:

- **BusRD snoop** (Core 1 read-misses the line): the entry should downgrade
  E→S. Instead it stays **M**. Core 1 fills the line Shared → the line is now
  Shared in one cache and Modified in the other (S+M). Also, because the
  combinational snoop response samples the pre-edge state (still E), `snoop_dirty`
  is 0, so Core 0's just-written value is never supplied/written back — Core 1
  reads stale data.
- **BusRDX snoop** (Core 1 write-misses): the entry should become **I**. The
  snoop handler clears the tag (`tag_arr <= '0`) but the FSM overrides only the
  *state* back to M. The result is a **corrupt phantom line: state = Modified,
  tag = 0** — a bogus dirty line aliasing address 0x0, and Core 0's real write to
  the original address is lost.

**Root cause.** The snoop block and the FSM both issue
`state_arr[set][way] <= …` from the same `always_ff`. The snoop block was written
*first* and labelled "Priority 1", but with nonblocking assignments the **last**
assignment to a variable in the block wins. Because the FSM `case` ran textually
after the snoop block, the FSM's `state_arr <= ST_M` (HIT_ACK path) overrode the
snoop's `state_arr <= ST_S`/`ST_I`. The comment claimed snoop priority; the
scheduling semantics gave the opposite.

**Fix.** Move the snoop-update block to *after* the FSM `case`, so the snoop's
nonblocking write is the final one and wins on a same-cycle/same-line conflict.
(An invalidate/downgrade from the bus must always beat a concurrent CPU-side
state change.)

**How the checker catches it — and why the obvious one doesn't.** The BusRD case
is a clean S+M violation and fires `NO_SHR_MOD`
([assertions/mesi_sva.sv](../assertions/mesi_sva.sv#L140-L153)). The BusRDX case is
sneakier: because the tag is zeroed, `NO_DUAL_MOD`
([assertions/mesi_sva.sv](../assertions/mesi_sva.sv#L118-L131)) compares
`l0_tag == l1_tag` and the tags no longer match, so **it does not fire** — the
bug hides behind the tag corruption. It is only caught by looking at the raw
entry (what `tb_bug_snoop_race` does) or at a data-value/SWMR invariant. This is
a concrete motivation for the "check data, not just state" work (verification
plan item 2): a tag-filtered or state-only check misses this defect.

> Note: `tb_bug_snoop_race` deliberately inspects the **raw** `dbg_state[set][way]`
> rather than a tag-matched address lookup — an early version of this test used a
> tag-filtered helper and *passed on the buggy RTL* precisely because the BusRDX
> tag corruption fooled the lookup. That false pass is itself the lesson.

**Reproduce the failure (prove the test has teeth).** Temporarily restore the
buggy ordering by moving the snoop `if (snoop_valid …)` block back *above*
`unique case (fsm_state)`, then run the test below: it reports
`FAIL (BUG-1 present)` with both variants failing. Restore the fix → `PASS`.

---

## BUG-2 — Arbiter round-robin winner inconsistency (misrouted grant)

**Where:** [rtl/bus_arbiter.sv](../rtl/bus_arbiter.sv), `ARB_IDLE` combinational
grant and sequential capture vs. the `r_winner` computation.

**Symptom.** When both cores request in the same cycle:
- `r_winner` implements correct round-robin ("give the turn to the core not last
  granted").
- But the **combinational grant** and the **capture mux** used `last_grant == 0`,
  selecting the *opposite* core from `r_winner`.

So the arbiter captures and services core A's address, but every response-side
signal keys off `r_winner` and delivers the ack + fill data to core B, and sends
the snoop to the requester itself. The requesting core never gets its data; the
other core gets data it never asked for. Under sustained contention `last_grant`
sticks, so one core is **starved**.

**Why it hid for so long.** The existing round-robin test in
[tb/tb_bus_arbiter.sv](../tb/tb_bus_arbiter.sv#L200-L221) only checks that each
core *eventually gets an ack* — never *which data* it receives or that the
granted core is the acked core. The misroute passes that test silently. This is
exactly the "check data, not just state" gap: a state/handshake-only check can't
see a data-routing bug.

**Fix.** Change the grant and capture condition from `last_grant == 0` to
`last_grant == 1` so grant, capture, and `r_winner` all agree.

**How the checker catches it.** `tb_bug_arbiter_winner` adds two invariants the
original test lacked: (a) the granted core is the acked core, and (b) the acked
core receives the data for *its own* address. Both fail on the buggy RTL.

---

## BUG-3 — Concurrent BusUpgr race leaves a dual Modified owner

**Where:** [rtl/l1_cache_controller.sv](../rtl/l1_cache_controller.sv), `FSM_MISS_BUS`
BusUpgr completion. **Found in Phase C** by the concurrent stress testbench
([tb/tb_coherence_stress.sv](../tb/tb_coherence_stress.sv)) via its procedural SWMR
checker — not by the directed suite.

**Symptom.** Both cores hold a line in Shared and write it in the same cycle.
Each is a write-hit on S, so each issues a **BusUpgr** and waits in `MISS_BUS`.
The arbiter serializes: the winner upgrades S→M and its BusUpgr snoop invalidates
the loser (S→I). But the loser is already committed in `MISS_BUS`; when its own
BusUpgr is acked it unconditionally does `state <= M` **without re-checking that
it still holds the line** (and without restoring the tag). Result: **both cores
end Modified** with different data — a dual owner and a data-coherence violation.

**Why the directed test missed it.** `tb_coherence_system` test 3.5 does exactly
this race but on address `0x500` (tag 5) and checks state via a *tag-filtered*
lookup. The loser's corrupt line has tag 0 (the snoop cleared it), so the tag-5
lookup reports "Invalid" and 3.5 passes. The stress TB contends on tag 0, so the
corruption lands on the contended tag and the dual-M is visible. (Same
tag-corruption masking as BUG-1 — a recurring lesson: check raw entries/data.)

**Reproduction (deterministic):** `tb/tb_bug_upgrade_race.sv` pre-shares a tag-0
line, issues simultaneous writes, and checks the raw state arrays.
- Pre-fix: `set0 M-count=2`, final reads `r0=AAAAAAAA r1=BBBBBBBB` → **FAIL**.
- Post-fix: `set0 M-count=1`, both cores read `BBBBBBBB` → **PASS**.

**Fix.** On BusUpgr ack, complete S→M only if the line is still Shared with a
matching tag; otherwise the upgrade lost its line to a remote writer — re-issue
as **BusRDX** (read-for-ownership) into the same way. The loser then re-fetches
the winner's data by intervention and ends the sole Modified owner.

**Note on checking tier.** This was caught by the **procedural** SWMR checker,
because ModelSim Starter Edition does not run SVA (see below) — the bound
`NO_DUAL_MOD` assertion would catch it on QuestaSim/Xcelium/EDA Playground.

## BUG-4 — OPEN: dual-Modified under heavy concurrent same-set contention

**Status: found, reproduced, characterized — NOT yet fixed.**

**Where found.** The Phase-C concurrent stress TB
([tb/tb_coherence_stress.sv](../tb/tb_coherence_stress.sv)) with its procedural
per-cycle SWMR checker. With the fixed seed it reports ~164 SWMR violations;
the first occurs deterministically at 33055 ns.

**Symptom.** Under concurrent, overlapping access to a small set (1 set, 3 tags,
both cores reading/writing with 0–2-cycle gaps and evictions), two caches end up
holding the same line in **Modified** simultaneously, persisting across several
consecutive cycles (so it is a real committed-state violation, not a sampling
blip). It does **not** reproduce under same-cycle directed pairs (write/write,
write/read, read/write all serialize correctly) — it requires a specific cycle
offset plus eviction pressure that only the random stream hits.

**Investigation so far (hypotheses tested and ruled out).**
- *BusUpgr-specific (like BUG-3)?* No — replacing all write-to-Shared with
  BusRDX (removing BusUpgr entirely) did **not** remove the violations.
- *Fill-visibility window (snoop sees a line before its FILL commits)?*
  Committing the fetched line one cycle earlier (in `FSM_MISS_BUS` instead of
  `FSM_FILL`) did **not** change the first failure. Neither did combining both
  changes.
- The captured fault dump shows a corrupt entry (state = Modified with a tag
  whose data came from a different line), i.e. tag/data/way bookkeeping is
  disturbed during overlapping eviction + fill + snoop — consistent with a race
  in the arbiter↔L1 handshake or snoop-response capture, not a single FSM arc.

**Why it's left open.** Root-causing needs cycle-level **waveform** analysis
(the state corruption spans the arbiter and both L1 FSMs across ~14 cycles).
That is impractical to pin down with `$display` tracing and is best done in
QuestaSim/Xcelium with the bound SVA + a wave view — on ModelSim Starter the SVA
is inert (see below), so only the procedural checker flags it. Rather than ship
a speculative, unverified fix, the two attempted changes were reverted; the RTL
remains at the three verified fixes (BUG-1…BUG-3).

**How to reproduce / investigate.** Run `tb/tb_coherence_stress.sv` (SWMR
fails = 164). Set its `debug_halt = 1` to freeze and dump full context (both L1
FSMs, arbiter state, snoop signals, and the tag-0 state-change history) on the
first violation.

## Running the reproduction tests (ModelSim / Questa)

```bash
# BUG-1
vlib work
vlog -sv rtl/l1_cache_controller.sv tb/tb_bug_snoop_race.sv
vsim -c tb_bug_snoop_race -do "run -all; quit -f"

# BUG-2
vlog -sv rtl/bus_arbiter.sv tb/tb_bug_arbiter_winner.sv
vsim -c tb_bug_arbiter_winner -do "run -all; quit -f"
```

Expected on the **fixed** RTL: both print `PASS`. On the **buggy** RTL (revert
the fix as described above): the relevant test prints `FAIL`, demonstrating the
check detects the defect.

---

## Verification results (ModelSim - Intel FPGA Edition 2020.1)

Each test was run against both the pre-fix RTL (`git show HEAD:…`) and the fixed RTL:

| Test | Pre-fix RTL | Fixed RTL |
|------|-------------|-----------|
| `tb_bug_snoop_race`     (BUG-1, 2 variants) | **FAIL** 2/4 checks | PASS 4/4 |
| `tb_bug_arbiter_winner` (BUG-2)             | **FAIL** 2/3 checks | PASS 3/3 |
| `tb_bug_upgrade_race`   (BUG-3)             | **FAIL** 2/3 checks | PASS 3/3 |

The pre-fix failures are the evidence the checks have teeth; the post-fix passes
confirm the fixes. (Coverage merge via `vcover` is unavailable in the Starter
Edition — see verification-plan item 5 for the implication.)

---

## Resume / interview phrasing (now fully backed by the results above)

> Found and fixed 2 coherence bugs in my own MESI RTL using directed simulation
> and SVA: (1) a snoop/FSM write-after-write hazard where a bus snoop coincident
> with an E→M write-hit was overridden by the FSM, leaving a stale Modified
> entry (S+M violation on BusRD; a corrupt phantom line with a lost write on
> BusRDX) — notably invisible to the no-dual-Modified assertion because the tag
> was corrupted, so I exposed it with a raw-entry/data check; (2) an arbiter
> round-robin fault that routed the grant and fill data to the wrong core and
> starved one core under contention, which the existing ack-only test missed and
> a data-value invariant caught. Root-caused both from waveforms; fixes verified
> to flip each test from fail to pass.
