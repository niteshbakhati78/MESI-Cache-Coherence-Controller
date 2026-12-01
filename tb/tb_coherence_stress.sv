// tb_coherence_stress.sv
// Concurrent corner-case stress for coherence_system (verification-plan item 3),
// with the SVA suites (mesi_sva + bus_sva) bound in for item-7 checking:
// SWMR, bounded liveness, arbiter fairness, reset-invalid.
//
// Unlike tb_coherence_ref (sequential, transaction-level scoreboard), this TB
// runs the two cores CONCURRENTLY with overlapping/zero-gap requests, so it
// exercises the races where coherence bugs live:
//   - both cores request the same line in the same cycle (arbitration race)
//   - both cores in S write the same line (upgrade race)
//   - a snoop arrives while the other core is mid-transaction / mid-writeback
//   - back-to-back ops on the same line with no idle cycles
//
// Checking here is by assertion (bound SVA) + per-cycle SWMR + a starvation
// watchdog; precise concurrent data ordering is left to the litmus tests
// (plan item 6). Covergroups record that the corner cases were actually hit.

`timescale 1ns/1ps

module tb_coherence_stress;

  localparam int NUM_SETS   = 16;
  localparam int NUM_WAYS   = 2;
  localparam int LINE_WORDS = 4;
  localparam int WORD_W     = 32;
  localparam int L2_LINES   = 256;
  localparam int L2_LATENCY = 4;

  localparam bit [1:0] ST_I = 2'd0, ST_S = 2'd1, ST_E = 2'd2, ST_M = 2'd3;
  localparam bit [1:0] OP_WB = 2'd3;

  localparam int RAND_OPS = 400;   // per core

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic              rst_n;
  logic              cpu0_req, cpu0_we;  logic [31:0] cpu0_addr, cpu0_wdata, cpu0_rdata;  logic cpu0_ack;
  logic              cpu1_req, cpu1_we;  logic [31:0] cpu1_addr, cpu1_wdata, cpu1_rdata;  logic cpu1_ack;

  coherence_system #(
    .NUM_SETS (NUM_SETS), .NUM_WAYS (NUM_WAYS), .LINE_WORDS (LINE_WORDS),
    .WORD_W (WORD_W), .L2_LINES (L2_LINES), .L2_LATENCY (L2_LATENCY)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .cpu0_req (cpu0_req), .cpu0_we (cpu0_we), .cpu0_addr (cpu0_addr),
    .cpu0_wdata (cpu0_wdata), .cpu0_rdata (cpu0_rdata), .cpu0_ack (cpu0_ack),
    .cpu1_req (cpu1_req), .cpu1_we (cpu1_we), .cpu1_addr (cpu1_addr),
    .cpu1_wdata (cpu1_wdata), .cpu1_rdata (cpu1_rdata), .cpu1_ack (cpu1_ack)
  );

  // ── Bind the SVA suites into the DUT ───────────────────────────────────
  bind coherence_system mesi_sva #(
    .NUM_SETS (NUM_SETS), .NUM_WAYS (NUM_WAYS),
    .LINE_WORDS (LINE_WORDS), .WORD_W (WORD_W)
  ) sva_mesi (
    .clk (clk), .rst_n (rst_n),
    .l0_state (dbg_l0_state), .l0_tag (dbg_l0_tag),
    .l1_state (dbg_l1_state), .l1_tag (dbg_l1_tag),
    .bus_snoop0_valid (snoop0_valid), .bus_snoop0_op (snoop0_op),
    .bus_snoop1_valid (snoop1_valid), .bus_snoop1_op (snoop1_op),
    .snoop0_dirty (snoop0_dirty), .snoop1_dirty (snoop1_dirty),
    .l0_ack (l0_ack), .l1_ack (l1_ack), .l0_op (l0_op), .l1_op (l1_op),
    .bus_addr_arb (arb.r_addr)
  );

  bind coherence_system bus_sva #(
    .LINE_WORDS (LINE_WORDS), .WORD_W (WORD_W)
  ) sva_bus (
    .clk (clk), .rst_n (rst_n),
    .l0_gnt (l0_gnt), .l1_gnt (l1_gnt),
    .l0_ack (l0_ack), .l1_ack (l1_ack),
    .arb_state (arb.arb_state),
    .l0_req (l0_req), .l1_req (l1_req)
  );

  // ── Observable corner-case events (for coverage) ───────────────────────
  wire same_line        = (cpu0_addr[31:4] == cpu1_addr[31:4]);
  wire simul_same_req   = cpu0_req && cpu1_req && same_line;
  wire snoop_active     = dut.arb.snoop0_valid || dut.arb.snoop1_valid;
  wire in_wb_state      = (dut.arb.arb_state == 3'd2) || (dut.arb.arb_state == 3'd5); // SNOOP_WB / WB_WAIT
  wire snoop_during_wb  = snoop_active && in_wb_state;
  wire evict_wb         = (dut.l1_0.bus_req && dut.l1_0.bus_op == OP_WB) ||
                          (dut.l1_1.bus_req && dut.l1_1.bus_op == OP_WB);
  wire evict_with_snoop = evict_wb && snoop_active;

  // Manual functional-coverage flags for the named corner cases.
  // (ModelSim Starter Edition has no covergroup license; these flags are the
  //  portable equivalent for "was this corner exercised?". On QuestaSim this
  //  would be a covergroup with a merged coverage DB — see docs/VERIFICATION.md.)
  bit seen_simul_same   = 0;
  bit seen_snoop_wb     = 0;
  bit seen_dirty_evict  = 0;
  bit seen_evict_snoop  = 0;

  // ── Per-cycle SWMR check + starvation watchdog (TB-side summary) ───────
  int swmr_fails = 0;
  int starve_fails = 0;
  int l0_wait = 0, l1_wait = 0;

  // ── Debug instrumentation: recent-transaction ring buffer + fault dump ──
  string ev_log[$];
  bit    dumped = 0;
  bit    debug_halt = 0;   // 1 = freeze + dump context on first SWMR violation
  task automatic logev(input string s);
    ev_log.push_back($sformatf("t=%0t %s", $time, s));
    if (ev_log.size() > 24) void'(ev_log.pop_front());
  endtask
  // Focused monitor: track the tag-0 line (set 0) in both caches and log every
  // state change with context, so the fault dump shows how dual-M forms.
  function automatic logic [1:0] tag0_state(input int core);
    for (int w = 0; w < NUM_WAYS; w++) begin
      if (core == 0 && dut.l1_0.state_arr[0][w] != 2'd0 && dut.l1_0.tag_arr[0][w] == 0)
        return dut.l1_0.state_arr[0][w];
      if (core == 1 && dut.l1_1.state_arr[0][w] != 2'd0 && dut.l1_1.tag_arr[0][w] == 0)
        return dut.l1_1.state_arr[0][w];
    end
    return 2'd0;
  endfunction
  logic [1:0] prev_t0_l0 = 0, prev_t0_l1 = 0;
  string chg_log[$];

  task automatic dump_ctx();
    $display("\n######## FIRST SWMR VIOLATION — context dump ########");
    $display("TIME=%0t", $time);
    $display("--- tag0 (set0) state-change history [l0,l1 | fsm0,fsm1 | arb,win,op,addr | snp0,snp1] ---");
    foreach (chg_log[i]) $display("  %s", chg_log[i]);
    $display("L1_0 fsm=%0d r_set=%0d r_hit_way=%0d r_victim=%0d r_req_op=%0d",
      dut.l1_0.fsm_state, dut.l1_0.r_set, dut.l1_0.r_hit_way, dut.l1_0.r_victim_way, dut.l1_0.r_req_op);
    $display("L1_1 fsm=%0d r_set=%0d r_hit_way=%0d r_victim=%0d r_req_op=%0d",
      dut.l1_1.fsm_state, dut.l1_1.r_set, dut.l1_1.r_hit_way, dut.l1_1.r_victim_way, dut.l1_1.r_req_op);
    for (int w = 0; w < NUM_WAYS; w++)
      $display("  set0 way%0d: L0 st=%0d tag=%h d0=%h | L1 st=%0d tag=%h d0=%h", w,
        dut.l1_0.state_arr[0][w], dut.l1_0.tag_arr[0][w], dut.l1_0.data_arr[0][w][31:0],
        dut.l1_1.state_arr[0][w], dut.l1_1.tag_arr[0][w], dut.l1_1.data_arr[0][w][31:0]);
    $display("ARB state=%0d r_winner=%0d r_op=%0d r_addr=%h last_grant=%0d",
      dut.arb.arb_state, dut.arb.r_winner, dut.arb.r_op, dut.arb.r_addr, dut.arb.last_grant);
    $display("snoop0_valid=%0d op=%0d  snoop1_valid=%0d op=%0d",
      dut.arb.snoop0_valid, dut.arb.snoop0_op, dut.arb.snoop1_valid, dut.arb.snoop1_op);
    $display("--- recent transactions (issue order) ---");
    foreach (ev_log[i]) $display("  %s", ev_log[i]);
    $display("####################################################\n");
  endtask

  task automatic swmr_cycle();
    logic [1:0] a, b; logic [23:0] ta, tb;
    for (int s = 0; s < NUM_SETS; s++)
      for (int w0 = 0; w0 < NUM_WAYS; w0++)
        for (int w1 = 0; w1 < NUM_WAYS; w1++) begin
          a = dut.l1_0.state_arr[s][w0]; ta = dut.l1_0.tag_arr[s][w0];
          b = dut.l1_1.state_arr[s][w1]; tb = dut.l1_1.tag_arr[s][w1];
          if (a != ST_I && b != ST_I && ta == tb)
            if ((a == ST_M && b == ST_M) ||
                (a == ST_M && b == ST_S) || (a == ST_S && b == ST_M) ||
                (a == ST_E && b != ST_I) || (b == ST_E && a != ST_I)) begin
              $display("  SWMR FAIL @%0t: set=%0d tag=%h l0=%0d l1=%0d", $time, s, ta, a, b);
              swmr_fails++;
            end
        end
  endtask

  bit run_checks = 0;
  always @(posedge clk) if (run_checks) begin
    // tag0 state-change monitor
    begin
      automatic logic [1:0] t0 = tag0_state(0);
      automatic logic [1:0] t1 = tag0_state(1);
      if (t0 !== prev_t0_l0 || t1 !== prev_t0_l1) begin
        chg_log.push_back($sformatf("t=%0t l0=%0d l1=%0d | fsm0=%0d fsm1=%0d | arb=%0d win=%0d op=%0d addr=%h | snp0=%0d/%0d snp1=%0d/%0d",
          $time, t0, t1, dut.l1_0.fsm_state, dut.l1_1.fsm_state,
          dut.arb.arb_state, dut.arb.r_winner, dut.arb.r_op, dut.arb.r_addr,
          dut.arb.snoop0_valid, dut.arb.snoop0_op, dut.arb.snoop1_valid, dut.arb.snoop1_op));
        if (chg_log.size() > 40) void'(chg_log.pop_front());
        prev_t0_l0 = t0; prev_t0_l1 = t1;
      end
    end
    swmr_cycle();
    // Set debug_halt=1 to freeze+dump on the first violation (root-cause mode).
    // Default: run to completion and report the total violation count.
    if (debug_halt && swmr_fails > 0 && !dumped) begin dumped = 1; dump_ctx(); $finish; end
    // functional-coverage flags for the named corner cases
    if (simul_same_req)   seen_simul_same  = 1;
    if (snoop_during_wb)  seen_snoop_wb    = 1;
    if (evict_wb)         seen_dirty_evict = 1;
    if (evict_with_snoop) seen_evict_snoop = 1;
    // starvation watchdog on request->ack
    l0_wait = (cpu0_req && !cpu0_ack) ? l0_wait + 1 : 0;
    l1_wait = (cpu1_req && !cpu1_ack) ? l1_wait + 1 : 0;
    if (l0_wait > 150) begin $display("  STARVE FAIL @%0t: core0 waited %0d", $time, l0_wait); starve_fails++; l0_wait = 0; end
    if (l1_wait > 150) begin $display("  STARVE FAIL @%0t: core1 waited %0d", $time, l1_wait); starve_fails++; l1_wait = 0; end
  end

  // ── Narrow address space: 1 set, 3 tags (forces sharing+eviction) ──────
  function automatic logic [31:0] rand_addr();
    int t, woff;
    t    = $urandom % 3;            // tags 0,1,2 in set 0 (3 > 2 ways -> evictions)
    woff = $urandom % LINE_WORDS;
    return (t << 8) | (0 << 4) | (woff << 2);
  endfunction

  // ── Concurrent random driver per core ──────────────────────────────────
  task automatic drive(input int core, input int nops);
    for (int i = 0; i < nops; i++) begin
      automatic int          gap = $urandom % 3;   // 0..2 -> includes back-to-back
      automatic logic        we  = ($urandom % 100) < 45;
      automatic logic [31:0] a   = rand_addr();
      automatic logic [31:0] v   = (core == 0 ? 32'hA000_0000 : 32'hB000_0000) | i;
      repeat (gap) @(posedge clk);
      @(posedge clk); #1ps;
      if (core == 0) begin cpu0_req = 1; cpu0_we = we; cpu0_addr = a; cpu0_wdata = v; end
      else           begin cpu1_req = 1; cpu1_we = we; cpu1_addr = a; cpu1_wdata = v; end
      logev($sformatf("RAND c%0d %s @%h v=%h", core, we ? "W" : "R", a, v));
      forever begin
        @(posedge clk); #1ps;
        if (core == 0 && cpu0_ack) break;
        if (core == 1 && cpu1_ack) break;
      end
      if (core == 0) begin cpu0_req = 0; cpu0_we = 0; end
      else           begin cpu1_req = 0; cpu1_we = 0; end
    end
  endtask

  // ── Directed synchronized contention burst (both cores, same cycle) ────
  // Pre-share a line, then both write it the same cycle (upgrade race), repeat.
  task automatic contention_burst(input logic [31:0] a, input int iters);
    for (int i = 0; i < iters; i++) begin
      // both read same line same cycle -> both Shared (arbitration race)
      @(posedge clk); #1ps;
      cpu0_req = 1; cpu0_we = 0; cpu0_addr = a; cpu0_wdata = 0;
      cpu1_req = 1; cpu1_we = 0; cpu1_addr = a; cpu1_wdata = 0;
      forever begin @(posedge clk); #1ps; if (cpu0_ack) begin cpu0_req = 0; end
                    if (cpu1_ack) begin cpu1_req = 0; end
                    if (!cpu0_req && !cpu1_req) break; end
      // both write same line same cycle -> upgrade/ownership race
      @(posedge clk); #1ps;
      cpu0_req = 1; cpu0_we = 1; cpu0_addr = a; cpu0_wdata = 32'hC0DE_0000 | i;
      cpu1_req = 1; cpu1_we = 1; cpu1_addr = a; cpu1_wdata = 32'hDA7A_0000 | i;
      forever begin @(posedge clk); #1ps; if (cpu0_ack) begin cpu0_req = 0; cpu0_we = 0; end
                    if (cpu1_ack) begin cpu1_req = 0; cpu1_we = 0; end
                    if (!cpu0_req && !cpu1_req) break; end
    end
  endtask

  initial begin
    rst_n = 0;
    cpu0_req = 0; cpu0_we = 0; cpu0_addr = 0; cpu0_wdata = 0;
    cpu1_req = 0; cpu1_we = 0; cpu1_addr = 0; cpu1_wdata = 0;

    repeat (4) @(posedge clk);
    for (int i = 0; i < L2_LINES; i++) dut.l2.mem[i] = '0;
    rst_n = 1;
    repeat (2) @(posedge clk); #1ps;
    run_checks = 1;

    $display("=== tb_coherence_stress: concurrent corner-case stress ===");

    // Phase 1: directed synchronized contention bursts on two shared lines.
    contention_burst(32'h0000, 40);   // set 0, tag 0
    contention_burst(32'h0100, 40);   // set 0, tag 1

    // Phase 2: concurrent constrained-random traffic (both cores overlap).
    fork
      drive(0, RAND_OPS);
      drive(1, RAND_OPS);
    join

    repeat (10) @(posedge clk);
    run_checks = 0;

    $display("\n=== tb_coherence_stress RESULTS ===");
    $display("SWMR fails=%0d  starvation fails=%0d", swmr_fails, starve_fails);
    $display("Corner coverage (hit=1/miss=0): simul-same-req=%0d snoop-during-WB=%0d dirty-evict=%0d evict+pend-snoop=%0d",
             seen_simul_same, seen_snoop_wb, seen_dirty_evict, seen_evict_snoop);
    $display("Corners hit: %0d / 4", seen_simul_same + seen_snoop_wb + seen_dirty_evict + seen_evict_snoop);
    if (swmr_fails == 0 && starve_fails == 0)
      $display("tb_coherence_stress: PASS (no coherence/liveness violations)");
    else
      $display("tb_coherence_stress: FAIL");
    $finish;
  end

  initial begin #5000000; $fatal(1, "[TB] watchdog timeout"); end

endmodule
