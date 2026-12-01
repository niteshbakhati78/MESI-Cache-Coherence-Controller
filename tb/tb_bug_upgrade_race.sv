// tb_bug_upgrade_race.sv
// Directed reproduction for BUG-3: concurrent BusUpgr race leaves a dual owner.
//
// Scenario (system level, coherence_system):
//   1. Both cores read line L (tag 0) -> both Shared.
//   2. Both cores write L in the SAME cycle. Each is a write-hit on Shared, so
//      each issues a BusUpgr and sits in MISS_BUS waiting for the bus.
//   3. The arbiter serializes: the winner upgrades S->M and its BusUpgr
//      invalidates the loser (S->I, tag cleared to 0).
//
// MESI spec: exactly ONE core may end in Modified; the loser, having been
// invalidated, must re-acquire via read-for-ownership, not silently become M.
//
// Buggy RTL: the loser's FSM is already committed to BusUpgr and, on ack,
// unconditionally sets state<-M (without restoring the tag) -> loser ends
// M with tag 0. With L at tag 0 that is a true dual-Modified; the final read
// values from the two cores also disagree.
//
// Check uses RAW state arrays (tag-independent), because the loser's tag is
// corrupted -- the same reason the existing tb_coherence_system test 3.5
// (which uses a non-zero tag and a tag-filtered lookup) failed to notice this.
// Fails on pre-fix RTL, passes after the fix. See docs/BUGS_FOUND.md.

`timescale 1ns/1ps

module tb_bug_upgrade_race;

  localparam int NUM_SETS = 16, NUM_WAYS = 2, LINE_WORDS = 4, WORD_W = 32;
  localparam int L2_LINES = 256, L2_LATENCY = 4;
  localparam bit [1:0] ST_I = 2'd0, ST_S = 2'd1, ST_E = 2'd2, ST_M = 2'd3;

  logic clk = 1'b0; always #5 clk = ~clk;
  logic rst_n;
  logic cpu0_req, cpu0_we; logic [31:0] cpu0_addr, cpu0_wdata, cpu0_rdata; logic cpu0_ack;
  logic cpu1_req, cpu1_we; logic [31:0] cpu1_addr, cpu1_wdata, cpu1_rdata; logic cpu1_ack;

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

  task automatic tick; @(posedge clk); #1ps; endtask

  int pass_count = 0, fail_count = 0;
  task automatic check(input string name, input logic cond);
    if (cond) begin $display("  PASS: %s", name); pass_count++; end
    else      begin $display("  FAIL: %s", name); fail_count++; end
  endtask

  task automatic c0(input logic we, input logic [31:0] a, input logic [31:0] wd, output logic [31:0] rd);
    automatic int t;
    cpu0_req = 1; cpu0_we = we; cpu0_addr = a; cpu0_wdata = wd;
    for (t = 0; t < 300; t++) begin tick(); if (cpu0_ack) break; end
    rd = cpu0_rdata; cpu0_req = 0; cpu0_we = 0; tick();
  endtask
  task automatic c1(input logic we, input logic [31:0] a, input logic [31:0] wd, output logic [31:0] rd);
    automatic int t;
    cpu1_req = 1; cpu1_we = we; cpu1_addr = a; cpu1_wdata = wd;
    for (t = 0; t < 300; t++) begin tick(); if (cpu1_ack) break; end
    rd = cpu1_rdata; cpu1_req = 0; cpu1_we = 0; tick();
  endtask

  // Raw dual-Modified detector for the tag-0 line in set 0 (tag-independent
  // in the sense that it does not rely on a matching-tag lookup to find M).
  function automatic int count_m_set0();
    int n; n = 0;
    for (int w = 0; w < NUM_WAYS; w++) begin
      if (dut.l1_0.state_arr[0][w] == ST_M) n++;
      if (dut.l1_1.state_arr[0][w] == ST_M) n++;
    end
    return n;
  endfunction

  localparam logic [31:0] L = 32'h0000;   // set 0, tag 0, word 0
  logic [31:0] r0, r1;

  initial begin
    rst_n = 0;
    cpu0_req = 0; cpu0_we = 0; cpu0_addr = 0; cpu0_wdata = 0;
    cpu1_req = 0; cpu1_we = 0; cpu1_addr = 0; cpu1_wdata = 0;
    repeat (4) tick();
    for (int i = 0; i < L2_LINES; i++) dut.l2.mem[i] = '0;
    rst_n = 1; repeat (2) tick();

    $display("=== tb_bug_upgrade_race: BUG-3 reproduction ===");

    // Setup: both cores Shared on L
    c0(0, L, 0, r0);
    c1(0, L, 0, r1);
    check("setup: both cores Shared",
          dut.l1_0.state_arr[0][0] == ST_S && dut.l1_1.state_arr[0][0] == ST_S);

    // Simultaneous writes to L (both are S -> both issue BusUpgr)
    @(posedge clk); #1ps;
    cpu0_req = 1; cpu0_we = 1; cpu0_addr = L; cpu0_wdata = 32'hAAAA_AAAA;
    cpu1_req = 1; cpu1_we = 1; cpu1_addr = L; cpu1_wdata = 32'hBBBB_BBBB;
    begin : wboth
      automatic int t;
      for (t = 0; t < 400; t++) begin
        @(posedge clk); #1ps;
        if (cpu0_ack) begin cpu0_req = 0; cpu0_we = 0; end
        if (cpu1_ack) begin cpu1_req = 0; cpu1_we = 0; end
        if (!cpu0_req && !cpu1_req) break;
      end
    end
    repeat (4) tick();

    // Spec: exactly one core holds the line Modified.
    $display("  INFO: set0 M-count=%0d  l0[0..1]=%0d,%0d  l1[0..1]=%0d,%0d",
             count_m_set0(),
             dut.l1_0.state_arr[0][0], dut.l1_0.state_arr[0][1],
             dut.l1_1.state_arr[0][0], dut.l1_1.state_arr[0][1]);
    check("BUG-3: exactly one Modified owner (no dual-M)", count_m_set0() == 1);

    // Coherence: both cores must read the same final value for L.
    c0(0, L, 0, r0);
    c1(0, L, 0, r1);
    check("BUG-3: both cores read identical final value", r0 === r1);
    $display("  INFO: final read r0=%h r1=%h", r0, r1);

    $display("\n=== tb_bug_upgrade_race RESULTS: PASS=%0d FAIL=%0d ===", pass_count, fail_count);
    if (fail_count == 0) $display("tb_bug_upgrade_race: PASS (bug fixed)");
    else                 $display("tb_bug_upgrade_race: FAIL (BUG-3 present)");
    $finish;
  end

  initial begin #500000; $fatal(1, "[TB] watchdog timeout"); end

endmodule
