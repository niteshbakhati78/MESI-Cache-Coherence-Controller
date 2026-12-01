// tb_coverage.sv
// Functional coverage of MESI state transitions x bus operations.
//
// ModelSim Starter Edition cannot elaborate SystemVerilog covergroups (they need
// a QuestaSim verification license), so this collects the SAME coverage model
// PROCEDURALLY and reports a real number. The equivalent covergroup
// (cg_trans_x_busop) is also provided in assertions/coverage.sv for QuestaSim /
// EDA Playground.
//
// Coverage model:
//   - MESI transition arcs (10 legal): I->S,I->E,I->M,S->M,S->I,E->M,E->S,E->I,M->S,M->I
//   - Bus ops (4): BUS_RD, BUS_RDX, BUS_UPGR, BUS_WB
//   - Cross (transition x bus-op): the 11 physically-reachable {arc, op} pairs
//     (E->M is silent and has no bus op; it is a transition bin only).

`timescale 1ns/1ps

module tb_coverage;

  localparam int NUM_SETS = 16, NUM_WAYS = 2, L2_LINES = 256, L2_LATENCY = 4;
  localparam int N_OPS = 3000;
  localparam bit [1:0] I=2'd0, S=2'd1, E=2'd2, M=2'd3;
  localparam bit [1:0] RD=2'd0, RDX=2'd1, UPGR=2'd2, WB=2'd3;

  logic clk = 1'b0; always #5 clk = ~clk;
  logic rst_n;
  logic cpu0_req, cpu0_we; logic [31:0] cpu0_addr, cpu0_wdata, cpu0_rdata; logic cpu0_ack;
  logic cpu1_req, cpu1_we; logic [31:0] cpu1_addr, cpu1_wdata, cpu1_rdata; logic cpu1_ack;

  coherence_system #(
    .NUM_SETS (NUM_SETS), .NUM_WAYS (NUM_WAYS), .LINE_WORDS (4), .WORD_W (32),
    .L2_LINES (L2_LINES), .L2_LATENCY (L2_LATENCY)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .cpu0_req (cpu0_req), .cpu0_we (cpu0_we), .cpu0_addr (cpu0_addr),
    .cpu0_wdata (cpu0_wdata), .cpu0_rdata (cpu0_rdata), .cpu0_ack (cpu0_ack),
    .cpu1_req (cpu1_req), .cpu1_we (cpu1_we), .cpu1_addr (cpu1_addr),
    .cpu1_wdata (cpu1_wdata), .cpu1_rdata (cpu1_rdata), .cpu1_ack (cpu1_ack)
  );

  task automatic tick; @(posedge clk); #1ps; endtask

  task automatic c0_op(input logic we, input logic [31:0] a, input logic [31:0] wd);
    automatic int t; cpu0_req=1; cpu0_we=we; cpu0_addr=a; cpu0_wdata=wd;
    for (t=0;t<400;t++) begin @(posedge clk); #1ps; if (cpu0_ack) break; end
    cpu0_req=0; cpu0_we=0; @(posedge clk); #1ps;
  endtask
  task automatic c1_op(input logic we, input logic [31:0] a, input logic [31:0] wd);
    automatic int t; cpu1_req=1; cpu1_we=we; cpu1_addr=a; cpu1_wdata=wd;
    for (t=0;t<400;t++) begin @(posedge clk); #1ps; if (cpu1_ack) break; end
    cpu1_req=0; cpu1_we=0; @(posedge clk); #1ps;
  endtask

  // ── Coverage state ─────────────────────────────────────────────────────
  bit trans_hit [4][4];        // [prev][curr]
  bit busop_hit [4];           // [op]
  bit cross_hit [4][4][4];     // [prev][curr][op]
  logic [1:0] prev_state [2][NUM_SETS][NUM_WAYS];
  bit prev_init = 0;
  int ops_to_full_trans = -1;  // op count when all 10 arcs first covered

  function automatic logic [1:0] assoc_op(input int c);
    if (c == 0 && dut.arb.snoop0_valid) return dut.arb.snoop0_op;
    if (c == 1 && dut.arb.snoop1_valid) return dut.arb.snoop1_op;
    if (c == 0 && dut.l1_0.bus_req)      return dut.l1_0.bus_op;
    if (c == 1 && dut.l1_1.bus_req)      return dut.l1_1.bus_op;
    return dut.arb.r_op;
  endfunction

  always @(posedge clk) if (rst_n) begin
    // bus-op coverage: any op the arbiter is currently servicing
    if (dut.arb.arb_state != 3'd0) busop_hit[dut.arb.r_op] = 1;
    if (dut.l1_0.bus_req && dut.l1_0.bus_op == WB) busop_hit[WB] = 1;
    if (dut.l1_1.bus_req && dut.l1_1.bus_op == WB) busop_hit[WB] = 1;
    // transition coverage
    for (int c = 0; c < 2; c++)
      for (int s = 0; s < NUM_SETS; s++)
        for (int w = 0; w < NUM_WAYS; w++) begin
          automatic logic [1:0] cur = (c == 0) ? dut.l1_0.state_arr[s][w] : dut.l1_1.state_arr[s][w];
          if (prev_init && cur != prev_state[c][s][w]) begin
            automatic logic [1:0] p  = prev_state[c][s][w];
            automatic logic [1:0] op = assoc_op(c);
            trans_hit[p][cur]       = 1;
            cross_hit[p][cur][op]   = 1;
          end
          prev_state[c][s][w] = cur;
        end
    prev_init = 1;
  end

  // Legal arcs and declared cross bins
  localparam int N_ARCS = 10;
  bit [1:0] arcP [N_ARCS] = '{I,I,I,S,S,E,E,E,M,M};
  bit [1:0] arcQ [N_ARCS] = '{S,E,M,M,I,M,S,I,S,I};

  localparam int N_CROSS = 11;
  bit [1:0] cxP [N_CROSS] = '{I, I,  I,  S,   S,  S,   E,  E,  M, M,  M };
  bit [1:0] cxQ [N_CROSS] = '{S, E,  M,  M,   I,  I,   S,  I,  S, I,  I };
  bit [1:0] cxO [N_CROSS] = '{RD,RD, RDX,UPGR,RDX,UPGR,RD, RDX,RD,RDX,WB};

  function automatic string sname(input bit [1:0] st);
    case (st) I:return "I"; S:return "S"; E:return "E"; M:return "M"; endcase
  endfunction
  function automatic string oname(input bit [1:0] o);
    case (o) RD:return "RD"; RDX:return "RDX"; UPGR:return "UPGR"; WB:return "WB"; endcase
  endfunction

  // ── Stimulus: random 2-core traffic over 2 sets x 3 tags (forces sharing,
  //    upgrades, eviction, intervention, writeback) ──────────────────────────
  function automatic logic [31:0] rand_addr();
    int st, tg, wo; st=$urandom%2; tg=$urandom%3; wo=$urandom%4;
    return (tg<<8) | (st<<4) | (wo<<2);
  endfunction

  int covered_arcs;
  initial begin
    rst_n=0; cpu0_req=0; cpu0_we=0; cpu0_addr=0; cpu0_wdata=0;
    cpu1_req=0; cpu1_we=0; cpu1_addr=0; cpu1_wdata=0;
    repeat(4) tick();
    for (int i=0;i<L2_LINES;i++) dut.l2.mem[i]='0;
    rst_n=1; repeat(2) tick();

    $display("=== tb_coverage: MESI-transition x bus-op functional coverage ===");
    for (int i=0;i<N_OPS;i++) begin
      automatic int    core = $urandom%2;
      automatic logic  we   = ($urandom%100)<55;
      automatic logic [31:0] a = rand_addr();
      automatic logic [31:0] v = 32'hC0_00_00_00 | i;
      if (core==0) c0_op(we,a,v); else c1_op(we,a,v);

      // record when all 10 arcs first covered
      if (ops_to_full_trans < 0) begin
        covered_arcs = 0;
        for (int k=0;k<N_ARCS;k++) if (trans_hit[arcP[k]][arcQ[k]]) covered_arcs++;
        if (covered_arcs == N_ARCS) ops_to_full_trans = i+1;
      end
    end

    // ── Report ─────────────────────────────────────────────────────────────
    begin
      automatic int na=0, nb=0, nc=0;
      $display("\n-- MESI transition arcs --");
      for (int k=0;k<N_ARCS;k++) begin
        automatic bit h = trans_hit[arcP[k]][arcQ[k]];
        if (h) na++; else $display("    UNCOVERED arc: %s->%s", sname(arcP[k]), sname(arcQ[k]));
      end
      $display("-- bus ops --");
      for (int o=0;o<4;o++) begin
        if (busop_hit[o]) nb++; else $display("    UNCOVERED bus op: %s", oname(o[1:0]));
      end
      $display("-- cross (transition x bus-op) --");
      for (int k=0;k<N_CROSS;k++) begin
        automatic bit h = cross_hit[cxP[k]][cxQ[k]][cxO[k]];
        if (h) nc++; else $display("    UNCOVERED cross: %s->%s x %s",
                                   sname(cxP[k]), sname(cxQ[k]), oname(cxO[k]));
      end
      $display("\n=== COVERAGE SUMMARY (%0d transactions) ===", N_OPS);
      $display("  transition arcs : %0d/%0d = %0.1f%%", na, N_ARCS, 100.0*na/N_ARCS);
      $display("  bus ops         : %0d/%0d = %0.1f%%", nb, 4,      100.0*nb/4);
      $display("  cross bins      : %0d/%0d = %0.1f%%", nc, N_CROSS,100.0*nc/N_CROSS);
      $display("  overall         : %0.1f%%", 100.0*(na+nb+nc)/(N_ARCS+4+N_CROSS));
      if (ops_to_full_trans > 0)
        $display("  all 10 arcs covered after %0d transactions", ops_to_full_trans);
    end
    $finish;
  end

  initial begin #50000000; $fatal(1, "[TB] watchdog timeout"); end

endmodule
