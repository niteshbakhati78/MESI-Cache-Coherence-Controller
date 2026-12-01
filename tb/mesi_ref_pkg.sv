// mesi_ref_pkg.sv
// Independent, spec-derived reference model for the 2-core MESI system.
// Ported from verif/mesi_model.py (the executable MESI spec), NOT from the RTL,
// so it can disagree with the DUT and thereby catch RTL bugs. Used by
// tb/tb_coherence_ref.sv as a transaction-level scoreboard.
//
// Transaction-level: read()/write() return the predicted CPU-visible result and
// update predicted per-core MESI state + a modelled L2. The testbench applies
// the SAME op stream to the DUT and compares at each transaction boundary.
//
// Two deliberate deviations from mesi_model.py, made to match the DUT's actual
// microarchitecture (see tb header / docs): (1) the victim way is always
// lru_evict[set] with NO empty-way preference; (2) snoops do NOT update LRU.
// State encoding matches the RTL: I=0, S=1, E=2, M=3.

package mesi_ref_pkg;

  localparam int NS    = 16;   // num sets
  localparam int NW    = 2;    // num ways
  localparam int LWRDS = 4;    // line words
  localparam int LINEW = LWRDS * 32;  // 128

  typedef enum bit [1:0] { R_I = 2'd0, R_S = 2'd1, R_E = 2'd2, R_M = 2'd3 } rstate_e;

  // Bus ops (match mesi_pkg: RD=0, RDX=1, UPGR=2)
  typedef enum bit [1:0] { B_RD = 2'd0, B_RDX = 2'd1, B_UPGR = 2'd2 } rbus_e;

  typedef struct {
    bit               had_copy;
    bit               has_data;
    logic [LINEW-1:0] data;
  } snoop_res_t;

  typedef struct {
    logic [LINEW-1:0] data;
    bit               shared;
  } bus_res_t;

  class mesi_ref_model;

    // Per-core cache arrays: [core][set][way]
    bit [1:0]         state [2][NS][NW];
    int               tagv  [2][NS][NW];           // -1 == empty/invalid
    logic [LINEW-1:0] line  [2][NS][NW];
    int               lru   [2][NS];               // way to evict next

    // Modelled inclusive L2 (keyed by line address; absent => zero)
    logic [LINEW-1:0] l2m [int];

    function new();
      reset();
    endfunction

    function void reset();
      for (int c = 0; c < 2; c++) begin
        for (int s = 0; s < NS; s++) begin
          lru[c][s] = 0;
          for (int w = 0; w < NW; w++) begin
            state[c][s][w] = R_I;
            tagv [c][s][w] = -1;
            line [c][s][w] = '0;
          end
        end
      end
      l2m.delete();
    endfunction

    // ── Address decode (matches RTL: line=addr>>4, set=line%NS, tag=line/NS) ──
    function automatic int line_of(input logic [31:0] addr);   return addr >> 4;            endfunction
    function automatic int woff_of(input logic [31:0] addr);   return (addr >> 2) & 2'h3;   endfunction
    function automatic int set_of (input int line_addr);       return line_addr % NS;       endfunction
    function automatic int tag_of (input int line_addr);       return line_addr / NS;       endfunction

    function automatic int find_way(input int core, input int s, input int tag);
      for (int w = 0; w < NW; w++)
        if (state[core][s][w] != R_I && tagv[core][s][w] == tag) return w;
      return -1;
    endfunction

    function automatic bit [1:0] peek_state_line(input int core, input int line_addr);
      int s, tag, w;
      s = set_of(line_addr); tag = tag_of(line_addr);
      w = find_way(core, s, tag);
      return (w < 0) ? R_I : state[core][s][w];
    endfunction

    function automatic bit [1:0] peek_state(input int core, input logic [31:0] addr);
      return peek_state_line(core, line_of(addr));
    endfunction

    function automatic logic [LINEW-1:0] l2_read(input int line_addr);
      if (l2m.exists(line_addr)) return l2m[line_addr];
      return '0;
    endfunction

    function automatic void l2_write(input int line_addr, input logic [LINEW-1:0] v);
      l2m[line_addr] = v;
    endfunction

    // LRU touch: mark the OTHER way as next victim (matches DUT lru_bit<=~way)
    function automatic void touch(input int core, input int s, input int w);
      lru[core][s] = 1 - w;
    endfunction

    // ── Snoop (applied to the non-requesting core) ─────────────────────────
    function automatic snoop_res_t snoop(input int core, input rbus_e op, input int line_addr);
      snoop_res_t r;
      int s, tag, w;
      bit [1:0] prior;
      r.had_copy = 0; r.has_data = 0; r.data = '0;
      s = set_of(line_addr); tag = tag_of(line_addr);
      w = find_way(core, s, tag);
      if (w < 0) return r;
      prior = state[core][s][w];

      case (op)
        B_RD: begin
          r.had_copy = 1;
          if (prior == R_M) begin
            r.has_data = 1; r.data = line[core][s][w];
            state[core][s][w] = R_S;                // M->S, supply data
          end else if (prior == R_E) begin
            state[core][s][w] = R_S;                // E->S, clean
          end
          // S stays S
        end
        B_RDX: begin
          r.had_copy = 1;
          if (prior == R_M) begin
            r.has_data = 1; r.data = line[core][s][w];
          end
          state[core][s][w] = R_I;                  // all -> I
          tagv [core][s][w] = -1;
        end
        B_UPGR: begin
          if (prior == R_E || prior == R_M)
            $fatal(1, "[REF] illegal BUS_UPGR snoop: other core had E/M");
          if (prior == R_S) begin
            r.had_copy = 1;
            state[core][s][w] = R_I;
            tagv [core][s][w] = -1;
          end
        end
      endcase
      return r;
    endfunction

    // ── Fill a line into the requesting core; returns nothing (WB to L2) ───
    function automatic void install_line(input int core, input int line_addr,
                                          input logic [LINEW-1:0] data, input bit [1:0] newst);
      int s, tag, victim, victim_la;
      s = set_of(line_addr); tag = tag_of(line_addr);
      victim = lru[core][s];                        // DUT: always lru, no empty pref
      if (state[core][s][victim] == R_M && tagv[core][s][victim] >= 0) begin
        victim_la = tagv[core][s][victim] * NS + s;
        l2_write(victim_la, line[core][s][victim]); // dirty writeback
      end
      state[core][s][victim] = newst;
      tagv [core][s][victim] = tag;
      line [core][s][victim] = data;
      touch(core, s, victim);
    endfunction

    // ── Bus transaction from the requesting core's perspective ─────────────
    function automatic bus_res_t bus_txn(input int core, input rbus_e op, input int line_addr);
      bus_res_t res;
      snoop_res_t sr;
      bit snoop_has_data;
      logic [LINEW-1:0] snoop_data;
      res.shared = 0; res.data = '0;
      snoop_has_data = 0; snoop_data = '0;

      for (int other = 0; other < 2; other++) begin
        if (other == core) continue;
        sr = snoop(other, op, line_addr);
        res.shared |= sr.had_copy;
        if (sr.has_data) begin snoop_has_data = 1; snoop_data = sr.data; end
      end

      if (op == B_UPGR) begin res.data = l2_read(line_addr); return res; end
      if (snoop_has_data) begin
        l2_write(line_addr, snoop_data);
        res.data = snoop_data; res.shared = 1; return res;
      end
      res.data = l2_read(line_addr);
      return res;
    endfunction

    function automatic logic [31:0] get_word(input int core, input int s, input int w, input int woff);
      return line[core][s][w][woff*32 +: 32];
    endfunction

    // ── Public: read, returns predicted CPU read value ─────────────────────
    function automatic logic [31:0] read(input int core, input logic [31:0] addr);
      int la, woff, s, tag, w;
      bus_res_t b;
      logic [31:0] val;
      la = line_of(addr); woff = woff_of(addr); s = set_of(la); tag = tag_of(la);
      w = find_way(core, s, tag);
      if (w >= 0) begin                              // hit
        touch(core, s, w);
        val = get_word(core, s, w, woff);
        check_invariants(la);
        return val;
      end
      // miss -> BUS_RD
      b = bus_txn(core, B_RD, la);
      install_line(core, la, b.data, b.shared ? R_S : R_E);
      w = find_way(core, s, tag);
      val = get_word(core, s, w, woff);
      check_invariants(la);
      return val;
    endfunction

    // ── Public: write ──────────────────────────────────────────────────────
    function automatic void write(input int core, input logic [31:0] addr, input logic [31:0] value);
      int la, woff, s, tag, w;
      bus_res_t b;
      la = line_of(addr); woff = woff_of(addr); s = set_of(la); tag = tag_of(la);
      w = find_way(core, s, tag);

      if (w >= 0 && state[core][s][w] == R_M) begin
        line[core][s][w][woff*32 +: 32] = value; touch(core, s, w);
        check_invariants(la); return;
      end
      if (w >= 0 && state[core][s][w] == R_E) begin
        state[core][s][w] = R_M;
        line[core][s][w][woff*32 +: 32] = value; touch(core, s, w);
        check_invariants(la); return;
      end
      if (w >= 0 && state[core][s][w] == R_S) begin
        void'(bus_txn(core, B_UPGR, la));
        state[core][s][w] = R_M;
        line[core][s][w][woff*32 +: 32] = value; touch(core, s, w);
        check_invariants(la); return;
      end
      // miss -> BUS_RDX, install M, write word
      b = bus_txn(core, B_RDX, la);
      install_line(core, la, b.data, R_M);
      w = find_way(core, s, tag);
      line[core][s][w][woff*32 +: 32] = value;
      check_invariants(la);
    endfunction

    // ── SWMR / exclusivity invariants (spec, independent of DUT) ───────────
    function automatic void check_invariants(input int line_addr);
      bit [1:0] s0, s1;
      s0 = peek_state_line(0, line_addr);
      s1 = peek_state_line(1, line_addr);
      if (s0 == R_M && s1 == R_M) $fatal(1, "[REF] SWMR: both cores M for line %0d", line_addr);
      if (s0 == R_E && s1 != R_I) $fatal(1, "[REF] E must be unshared (line %0d)", line_addr);
      if (s1 == R_E && s0 != R_I) $fatal(1, "[REF] E must be unshared (line %0d)", line_addr);
      if (s0 == R_M && s1 != R_I) $fatal(1, "[REF] M must be exclusive (line %0d)", line_addr);
      if (s1 == R_M && s0 != R_I) $fatal(1, "[REF] M must be exclusive (line %0d)", line_addr);
    endfunction

  endclass

endpackage
