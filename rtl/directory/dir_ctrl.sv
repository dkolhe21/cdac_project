// dir_ctrl.sv — Directory controller (WP Appendix B; §3.3 rules 1,3,4,7,9; §3.7 DTR)
// Step 3.2: the directory is a 32-entry array. Every entry is one packed 32-bit
// word (WP §3.2 physical layout: Valid | Sharers | Owner | State, MSB->LSB of the
// used bits) plus the resident line address as its tag. The FSM stays a single
// transient: one entry is "active" (the shadow registers) at a time and the array
// holds the other entries. A request for a line that lives in another slot loads
// that slot (one load cycle) and is then served from it; a request for a line
// that is not tracked allocates a free slot, and only when all 32 slots are
// occupied does the directory recall the LRU victim (the step 2.1 DIR_EVICT
// machinery) before filling the new line.
`ifndef DIR_CTRL_SV
`define DIR_CTRL_SV

module dir_ctrl import tile_pkg::*; #(
    parameter bit DMA_EN = 1'b0   // B4: gated, must remain 0 in 2x2 (N=2) builds
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [TILE_ID_W-1:0] tile_id,
    // L2 bank interface (R3 frozen)
    output logic        bank_req_valid,
    output logic        bank_req_is_write,
    output logic        bank_req_dirty,
    output logic [ADDR_W-1:0]  bank_req_addr,
    output logic [LINE_BITS-1:0] bank_req_wdata,
    output logic [LINE_BITS/8-1:0] bank_req_wstrb,
    output bank_src_e         bank_req_source,
    input  logic        bank_rsp_valid,
    input  logic [LINE_BITS-1:0] bank_rsp_rdata,
    input  logic [LINE_BITS/8-1:0] bank_rsp_rstrb,
    input  logic        bank_rsp_rlast,
    // NoC interface (flit level, 64 b)
    input  logic        noc_req_valid,
    input  logic [FLIT_W-1:0] noc_req_flit,
    output logic        noc_rsp_valid,
    output logic [FLIT_W-1:0] noc_rsp_flit,
    // Observability (tb / shadow / SVA)
    output dir_state_t  dir_state_o,
    output logic [TILE_ID_W-1:0] owner_o,
    output logic [TILE_COUNT-1:0] sharers_o,
    output logic [ADDR_W-1:0] dline_o,
    // SVA observability (does not change behaviour)
    output pending_op_t pending_op_o,
    output logic [TILE_ID_W-1:0] req_tile_o,
    output logic rxq_empty_o,
    // Q28 ruling (R-A): per-VC RX occupancy, 8 bits per VC. Conservative: the
    // mailbox holds RXQ_DEPTH = 4 entries per VC, so the field cannot wrap.
    output logic [3:0][7:0] rx_vc_occ_o,
    output msg_type_t rx_msg_o,
    output logic [TILE_ID_W-1:0] rx_src_o,
    output logic        rx_oflow_o,
    output logic        tx_oflow_o,
    output logic        dtr_busy,
    output logic        valid_o,
    // ── step 3.2: the directory-array probe (white-box read port) ──────────
    // dir_probe_idx selects one of the 32 entries; dir_probe_word is its packed
    // 32-bit word (WP §3.2) and dir_probe_tag the resident line address.
    input  logic [4:0]  dir_probe_idx,
    output logic [31:0] dir_probe_word,
    output logic [31:0] dir_probe_tag
);

  // ── directory entry (§3.2: one entry for the scaffold) ────────────────────
  dir_state_t state;
  logic valid;                // B10: entry allocated, independent of state
  logic [ADDR_W-1:0] dline;
  logic [TILE_ID_W-1:0] owner;
  logic [TILE_COUNT-1:0] sharers;
  pending_op_t pending_op;
  logic [TILE_ID_W-1:0] req_tile;
  logic [1:0] phase;          // bank sub-step: 0 idle, 1 awaiting rsp
  logic [TILE_COUNT-1:0] inv_mask;  // INVs not yet transmitted (INV_WAIT)
  logic data_sent;            // DATA to requester already pushed
  logic serving;              // stable-state bank read serve in progress

  // ── the DMA write payload (WP §3.11) ───────────────────────────────────────
  // A DMA_WRITE is a GETM with inline data: the data rides in the packet and
  // is committed to the bank after the coherence episode (the invalidations or
  // the owner's write-back) is over. It is held here because the mailbox entry
  // is popped as soon as the request is accepted.
  logic [LINE_BITS-1:0] dma_line;
  logic [LINE_BITS-1:0] dma_line_d;

  // ── directory array (step 3.2: 32 entries x packed 32-bit word, WP §3.2) ──
  // The packed word (MSB->LSB of the used bits): Valid, Sharers, Owner, State.
  //   2x2 (10 used): [31:10] pad, [9] V, [8:5] Sharers, [4:3] Owner, [2:0] State
  //   4x4 (24 used): [31:24] pad, [23] V, [22:7] Sharers, [6:3] Owner, [2:0] State
  localparam int DIR_ENTRIES   = 32;
  localparam int DIR_VALID_BIT = 3 + TILE_ID_W + TILE_COUNT;
  logic [31:0] ent_word [DIR_ENTRIES];  // the packed directory word
  logic [31:0] ent_tag  [DIR_ENTRIES];  // the resident line address (the tag)
  logic        ent_busy [DIR_ENTRIES];  // the slot is allocated (independent of Valid)
  logic        ent_dirty[DIR_ENTRIES];  // the bank dirty shadow (not in the word)
  logic [4:0]  ent_age  [DIR_ENTRIES];  // the LRU age: 0 = MRU, 31 = LRU
  logic [4:0]  cur_idx;                 // the active entry's slot
  logic [4:0]  cur_idx_d;

  // the slot hand-off: the active entry is switched to another slot with one
  // load cycle (the FSM idles while the slot is loaded).
  logic        sw_load;      // a slot load is pending
  logic        sw_load_d;
  logic [ADDR_W-1:0] sw_addr;   // the address the loaded slot belongs to
  logic [ADDR_W-1:0] sw_addr_d;
  logic [4:0]  sw_idx;        // the slot to load
  logic [4:0]  sw_idx_d;
  logic        sw_found;      // the slot already holds the line
  logic        sw_found_d;

  logic        touch;         // an entry was accessed (the LRU age update)
  logic [4:0]  touch_idx;

  // ── DIR_EVICT scaffold (step 2.1) ─────────────────────────────────────────
  evict_sub_t evict_sub, evict_sub_d;
  logic [ADDR_W-1:0]    v_addr, v_addr_d;        // victim line
  logic [TILE_ID_W-1:0] v_owner, v_owner_d;      // victim owner
  logic [TILE_COUNT-1:0] v_sharers, v_sharers_d; // outstanding INVACK mask
  logic v_dirty, v_dirty_d;                      // victim bank line dirty
  logic v_inv_sent, v_inv_sent_d;                // RECALL_OWNER INV issued
  logic line_dirty, line_dirty_d;                // shadow of the resident bank dirty bit

  // ── TX engine ─────────────────────────────────────────────────────────────
  // ponytail: parallel arrays, not an array of structs — iverilog 13 mis-elaborates
  // struct arrays; rebuild the struct when a newer simulator is the floor.
  localparam int TX_DEPTH = 4;
  logic [3:0]           txq_msg  [TX_DEPTH];
  logic [TILE_ID_W-1:0] txq_dst  [TX_DEPTH];
  logic [ADDR_W-1:0]    txq_addr [TX_DEPTH];
  logic [LINE_BITS-1:0] txq_data [TX_DEPTH];
  logic                 txq_we   [TX_DEPTH];
  logic                 txq_excl [TX_DEPTH];

  logic [$clog2(TX_DEPTH)-1:0] tx_wr, tx_rd;
  logic [2:0] tx_cnt;
  logic tx_busy;
  logic [3:0] tx_flt;
  logic [5:0] tx_len;
  logic [3:0]           tx_cur_msg;
  logic [TILE_ID_W-1:0] tx_cur_dst;
  logic [ADDR_W-1:0]    tx_cur_addr;
  logic [LINE_BITS-1:0] tx_cur_data;
  logic                 tx_cur_we, tx_cur_excl;

  logic [3:0]           iss0_msg,  iss1_msg;
  logic [TILE_ID_W-1:0] iss0_dst,  iss1_dst;
  logic [ADDR_W-1:0]    iss0_addr, iss1_addr;
  logic [LINE_BITS-1:0] iss0_data, iss1_data;
  logic                 iss0_we, iss1_we, iss0_excl, iss1_excl;
  logic [1:0] iss_n;

  // ── RX engine + per-VC mailboxes (B7.1: one queue per VC, popped by the ──
  //    fabric's class priority RESP > INV > FWD > REQ — WP §3.5, so a
  //    response is never head-of-line blocked by an earlier request)
  localparam int RXQ_DEPTH = 4;
  logic [3:0]           rxq_msg  [4][RXQ_DEPTH];
  logic [TILE_ID_W-1:0] rxq_src  [4][RXQ_DEPTH];
  logic [ADDR_W-1:0]    rxq_addr [4][RXQ_DEPTH];
  logic [LINE_BITS-1:0] rxq_data [4][RXQ_DEPTH];
  logic                 rxq_we   [4][RXQ_DEPTH];
  logic                 rxq_excl [4][RXQ_DEPTH];
  logic [$clog2(RXQ_DEPTH)-1:0] rxq_wr [4], rxq_rd [4];
  logic [2:0] rxq_cnt [4];
  logic rxq_empty;
  vc_id_t h_vc, rx_push_vc;
  logic [3:0]           h_msg;
  logic [TILE_ID_W-1:0] h_src;
  logic [ADDR_W-1:0]    h_addr;
  logic [LINE_BITS-1:0] h_data;
  logic                 h_we, h_excl;

  logic rx_active;
  logic [3:0] rx_flt;
  msg_type_t rx_hdr_msg;
  logic [TILE_ID_W-1:0] rx_hdr_src;
  logic [ADDR_W-1:0] rx_hdr_addr;
  logic rx_hdr_we, rx_hdr_excl;
  logic [LINE_BITS-1:0] rx_data;
  logic rx_publish;
  logic rx_unblock_stale;   // the arriving UNBLOCK cannot be a grant ack

  // ── Q29 ruling (R-B): reject a duplicate DATAFWD ─────────────────────────
  // At most one DATAFWD may be in flight per line per requester. The guard
  // remembers the line and the requesters that already forwarded it in the
  // current forward episode; a second DATAFWD for the same line from the same
  // requester is a protocol violation: the message is dropped (consumed, not
  // applied) and reported with $error (A_DATAFWD_SINGLE).
  logic                   dfw_guard_valid;
  logic [ADDR_W-1:0]     dfw_guard_addr;
  logic [TILE_COUNT-1:0] dfw_guard_src_mask;
  logic                   dfw_guard_valid_d;
  logic [ADDR_W-1:0]     dfw_guard_addr_d;
  logic [TILE_COUNT-1:0] dfw_guard_src_mask_d;
  logic                   dfw_dup;
  logic [TILE_COUNT-1:0] dfw_src_bit;
  assign dfw_src_bit = {{(TILE_COUNT-1){1'b0}}, 1'b1} << h_src;

  // ── helpers ───────────────────────────────────────────────────────────────
  function automatic logic [FLIT_W-1:0] mk_hdr(
      input msg_type_t m, input logic [TILE_ID_W-1:0] dst,
      input logic [ADDR_W-1:0] a, input logic we, input logic excl);
    mk_hdr = '0;
    mk_hdr[HDR_DEST_HI:HDR_DEST_LO] = {{(8-TILE_ID_W){1'b0}}, dst};
    mk_hdr[HDR_SRC_HI:HDR_SRC_LO]   = {{(8-TILE_ID_W){1'b0}}, tile_id};
    mk_hdr[HDR_MSG_HI:HDR_MSG_LO]   = m;
    mk_hdr[HDR_VC_HI:HDR_VC_LO]     = msg_to_vc(m);
    mk_hdr[HDR_HEAD]                = 1'b1;
    mk_hdr[HDR_TAIL]                = (msg_to_len(m) == 6'd1);
    mk_hdr[HDR_WE]                  = we;
    mk_hdr[HDR_EXCL]                = excl;
    mk_hdr[HDR_LEN_HI:HDR_LEN_LO]   = msg_to_len(m);
    mk_hdr[HDR_ADDR_HI:HDR_ADDR_LO] = a;
  endfunction

  task automatic send(input msg_type_t m, input logic [TILE_ID_W-1:0] dst,
                      input logic [ADDR_W-1:0] a, input logic [LINE_BITS-1:0] d,
                      input logic we, input logic excl);
    if (iss_n == 2'd0) begin
      iss0_msg = m; iss0_dst = dst; iss0_addr = a;
      iss0_data = d; iss0_we = we; iss0_excl = excl;
      iss_n = 2'd1;
    end else begin
      iss1_msg = m; iss1_dst = dst; iss1_addr = a;
      iss1_data = d; iss1_we = we; iss1_excl = excl;
      iss_n = 2'd2;
    end
  endtask

  function automatic logic [TILE_ID_W-1:0] low_tile(input logic [TILE_COUNT-1:0] m);
    for (int i = 0; i < TILE_COUNT; i++)
      if (m[i]) return TILE_ID_W'(i);
    return '0;
  endfunction

  // ── the packed directory word (WP §3.2) ────────────────────────────────────
  function automatic logic [31:0] pack_entry(
      input dir_state_t st, input logic [TILE_ID_W-1:0] ow,
      input logic [TILE_COUNT-1:0] sh, input logic v);
    pack_entry = '0;
    pack_entry[2:0]                          = st;
    pack_entry[3 +: TILE_ID_W]               = ow;
    pack_entry[3+TILE_ID_W +: TILE_COUNT]    = sh;
    pack_entry[DIR_VALID_BIT]                = v;
  endfunction

  // ── the array searches (fully associative, 32 entries) ─────────────────────
  logic        lookup_hit;    // the head's line is tracked in the array
  logic [4:0]  lookup_idx;
  logic        free_hit;      // a free slot exists
  logic [4:0]  free_idx;
  logic        lru_hit;       // the LRU victim (the oldest age)
  logic [4:0]  lru_idx;

  always_comb begin
    lookup_hit = 1'b0;
    lookup_idx = 5'd0;
    free_hit   = 1'b0;
    free_idx   = 5'd0;
    lru_hit    = 1'b0;
    lru_idx    = 5'd0;
    for (int i = 0; i < DIR_ENTRIES; i++) begin
      if (!lookup_hit && ent_busy[i] && ent_tag[i] == h_addr) begin
        lookup_hit = 1'b1;
        lookup_idx = i[4:0];
      end
      if (!free_hit && !ent_busy[i]) begin
        free_hit = 1'b1;
        free_idx = i[4:0];
      end
      if (ent_busy[i] && (!lru_hit || ent_age[i] > ent_age[lru_idx])) begin
        lru_hit = 1'b1;
        lru_idx = i[4:0];
      end
    end
  end

  // a line-scoped message names the line it acts on
  function automatic logic line_scoped(input logic [3:0] m);
    line_scoped = (m == MSG_GETS) || (m == MSG_GETM) ||
                  (m == MSG_PUTS) || (m == MSG_PUTM) ||
                  (m == MSG_DMA_WRITE);
  endfunction

  // ── D-rework: a UNBLOCK is a grant ack only while a grant is outstanding ──
  // The directory consumes a UNBLOCK in exactly three states (DIR_MEM_WAIT,
  // DIR_INV_WAIT, DIR_FWD_WAIT) and only from the requester of the line it is
  // granting. Every other UNBLOCK is stale. Enqueueing a stale UNBLOCK put it
  // at the head of VC_RESP, and because the pop arbitration is fixed-priority
  // (RESP > INV > FWD > REQ, §3.5) it starved every other VC. A stale UNBLOCK
  // is therefore DROPPED ON ARRIVAL and never enters the mailbox.
  function automatic logic unblock_is_stale(
      input logic [TILE_ID_W-1:0] src, input logic [ADDR_W-1:0] addr);
    logic grant_pending;
    grant_pending = (state == DIR_MEM_WAIT) || (state == DIR_FWD_WAIT) ||
                    (state == DIR_INV_WAIT);
    unblock_is_stale = !grant_pending || (src != req_tile) || (addr != dline);
  endfunction

  // ── FSM + issue + bank control (comb) ─────────────────────────────────────
  dir_state_t state_d;
  logic [ADDR_W-1:0] dline_d;
  logic [TILE_ID_W-1:0] owner_d, req_tile_d;
  logic [TILE_COUNT-1:0] sharers_d, inv_mask_d;
  pending_op_t pending_op_d;
  logic [1:0] phase_d;
  logic data_sent_d, serving_d;
  logic pop;
  logic valid_d;

  // ── the DMA write completion (WP §3.11) ───────────────────────────────────
  // The DMA's inline data is committed to the bank and the DMA is acked. The
  // line stays resident (B10) and dirty (the tap copy is stale, N3a). The DMA
  // tile keeps no copy of the line it wrote (its L1-lite drops it), so the
  // directory returns to DIR_I with no owner and no sharers.
  task automatic dma_finish;
    bank_req_valid    = 1'b1;
    bank_req_is_write = 1'b1;
    bank_req_dirty    = 1'b1;
    bank_req_addr     = dline;
    bank_req_wdata    = dma_line;
    bank_req_wstrb    = {LINE_BITS/8{1'b1}};
    bank_req_source   = SRC_REMOTE;
    valid_d      = 1'b1;              // B10: the write allocates the line
    line_dirty_d = 1'b1;              // N3a: the tap copy is stale
    owner_d      = '0;
    sharers_d    = '0;
    pending_op_d = POP_NONE;
    state_d      = DIR_I;
    phase_d      = 2'd0;
    data_sent_d  = 1'b0;
    send(MSG_DMA_ACK, req_tile, dline, '0, 1'b0, 1'b0);
  endtask

  always_comb begin
    state_d      = state;
    valid_d      = valid;
    dline_d      = dline;
    owner_d      = owner;
    sharers_d    = sharers;
    pending_op_d = pending_op;
    req_tile_d   = req_tile;
    phase_d      = phase;
    inv_mask_d   = inv_mask;
    data_sent_d  = data_sent;
    serving_d    = serving;
    dma_line_d   = dma_line;
    evict_sub_d  = evict_sub;
    v_addr_d     = v_addr;
    v_owner_d    = v_owner;
    v_sharers_d  = v_sharers;
    v_dirty_d    = v_dirty;
    v_inv_sent_d = v_inv_sent;
    line_dirty_d = line_dirty;
    pop          = 1'b0;
    dfw_guard_valid_d    = dfw_guard_valid;
    dfw_guard_addr_d     = dfw_guard_addr;
    dfw_guard_src_mask_d = dfw_guard_src_mask;
    dfw_dup              = 1'b0;
    // the array hand-off (step 3.2)
    sw_load_d  = sw_load;
    sw_addr_d  = sw_addr;
    sw_idx_d   = sw_idx;
    sw_found_d = sw_found;
    cur_idx_d  = cur_idx;
    touch      = 1'b0;
    touch_idx  = cur_idx;

    iss0_msg = MSG_RSVD0; iss0_dst = '0; iss0_addr = '0;
    iss0_data = '0; iss0_we = 1'b0; iss0_excl = 1'b0;
    iss1_msg = MSG_RSVD0; iss1_dst = '0; iss1_addr = '0;
    iss1_data = '0; iss1_we = 1'b0; iss1_excl = 1'b0;
    iss_n = 2'd0;

    bank_req_valid    = 1'b0;
    bank_req_is_write = 1'b0;
    bank_req_dirty    = 1'b0;
    bank_req_addr     = '0;
    bank_req_wdata    = '0;
    bank_req_wstrb    = '0;
    bank_req_source   = SRC_REMOTE;

    // ---- stable-state bank read serve (DIR_S / DIR_E / DIR_M owner GETS) ----
    if (serving) begin
      if (phase == 2'd0) begin
        bank_req_valid  = 1'b1;
        bank_req_addr   = dline;
        bank_req_source = SRC_REMOTE;
        phase_d = 2'd1;
      end else if (bank_rsp_valid) begin
        send(MSG_DATA, req_tile, dline, bank_rsp_rdata, 1'b0,
             (state != DIR_S));   // E/M owner reply keeps exclusivity
        if (state == DIR_S) sharers_d = sharers | (1 << req_tile);
        phase_d   = 2'd0;
        serving_d = 1'b0;
      end
    end
    // ---- DIR_MEM_WAIT: fill from bank, DATA, then UNBLOCK exit ----
    else if (state == DIR_MEM_WAIT) begin
      if (phase == 2'd0) begin
        if (pending_op == POP_DMA) begin
          // ── the DMA write (WP §3.11): no fill is needed, the inline data
          // goes straight into the bank and the DMA is acknowledged.
          dma_finish;
        end else begin
          bank_req_valid  = 1'b1;
          bank_req_addr   = dline;
          bank_req_source = SRC_REMOTE;
          phase_d = 2'd1;
        end
      end else if (phase == 2'd1 && bank_rsp_valid) begin
        send(MSG_DATA, req_tile, dline, bank_rsp_rdata, 1'b0, 1'b1);
        valid_d      = 1'b1;              // B10: fill from memory allocates line
        phase_d      = 2'd2;
        data_sent_d  = 1'b1;
      end else if (phase == 2'd2 && !rxq_empty &&
                   h_msg == MSG_UNBLOCK && h_src == req_tile && h_addr == dline) begin
        pop = 1'b1;
        owner_d      = req_tile;
        sharers_d    = (1 << req_tile);
        pending_op_d = POP_NONE;
        if (pending_op == POP_GETM) state_d = DIR_M;
        else                        state_d = DIR_E;
        phase_d      = 2'd0;
        data_sent_d  = 1'b0;
      end
    end
    // ---- DIR_INV_WAIT: INV sweep, INVACK collection, exclusive DATA ----
    else if (state == DIR_INV_WAIT) begin
      if (inv_mask != 0) begin
        send(MSG_INV, low_tile(inv_mask), dline, '0, 1'b0, 1'b0);
        inv_mask_d = inv_mask & (inv_mask - 1);
      end
      if (!rxq_empty) begin
        if (h_msg == MSG_INVACK || h_msg == MSG_PUTS) begin
          pop = 1'b1;
          sharers_d = sharers & ~(1 << h_src);
        end else if (h_msg == MSG_PUTM) begin
          pop = 1'b1;                       // a sharer cannot carry data; ignore
        end else if (h_msg == MSG_UNBLOCK && h_src == req_tile && data_sent) begin
          pop = 1'b1;
          owner_d      = req_tile;
          sharers_d    = (1 << req_tile);
          pending_op_d = POP_NONE;
          state_d      = DIR_M;
          data_sent_d  = 1'b0;
        end
      end
      if (sharers == 0 && inv_mask == 0 && !data_sent) begin
        if (pending_op == POP_DMA) begin
          // ── the DMA write (WP §3.11): the sharers are invalidated, so the
          // inline data goes straight into the bank and the DMA is acked.
          dma_finish;
        end else if (phase == 2'd0) begin
          bank_req_valid  = 1'b1;
          bank_req_addr   = dline;
          bank_req_source = SRC_REMOTE;
          phase_d = 2'd1;
        end else if (bank_rsp_valid) begin
          send(MSG_DATA, req_tile, dline, bank_rsp_rdata, 1'b0, 1'b1);
          data_sent_d = 1'b1;
          phase_d     = 2'd0;
        end
      end
    end
    // ---- DIR_FWD_WAIT: absorb DATAFWD/PUTM/PUTS, await UNBLOCK ----
    else if (state == DIR_FWD_WAIT) begin
      // bank-read fallback after the owner released cleanly (PUTS row 1049)
      if (phase == 2'd1 && bank_rsp_valid && !data_sent && pending_op != POP_DMA) begin
        send(MSG_DATA, req_tile, dline, bank_rsp_rdata, 1'b0,
             (pending_op == POP_GETM));
        data_sent_d = 1'b1;
        phase_d     = 2'd0;
      end
      // ── the DMA write (WP §3.11): the owner's write-back is committed to
      // the bank first (data_sent marks that), then the DMA's inline data is
      // committed - so the DMA's data is the final value in the bank.
      if (pending_op == POP_DMA && data_sent) begin
        dma_finish;
      end else if (!rxq_empty) begin
        if (h_msg == MSG_DATAFWD) begin
          pop = 1'b1;
          // Q29 interim ruling (R-B): reject-with-error. A second DATAFWD for
          // the same line from the same requester while one is in flight is a
          // protocol violation: it is dropped (consumed, NOT applied) and
          // reported with $error.
          if (dfw_guard_valid && dfw_guard_addr == h_addr &&
              dfw_guard_src_mask[h_src]) begin
            dfw_dup = 1'b1;
          end else if (pending_op == POP_DMA) begin
            // the owner's write-back (DATAFWD) goes into the bank first
            bank_req_valid    = 1'b1;
            bank_req_is_write = 1'b1;
            bank_req_dirty    = h_we;   // N3a: DATAFWD WE bit = dirty (owner held M)
            bank_req_addr     = dline;
            bank_req_wdata    = h_data;
            bank_req_wstrb    = {LINE_BITS/8{1'b1}};
            bank_req_source   = SRC_REMOTE;
            valid_d           = 1'b1;              // B10: forward write allocates line
            line_dirty_d      = h_we;
            data_sent_d       = 1'b1;              // the write-back is committed
            dfw_guard_valid_d    = 1'b1;
            dfw_guard_addr_d     = h_addr;
            dfw_guard_src_mask_d = dfw_src_bit;
          end else begin
            bank_req_valid    = 1'b1;
            bank_req_is_write = 1'b1;
            bank_req_dirty    = h_we;   // N3a: DATAFWD WE bit = dirty (owner held M)
            bank_req_addr     = dline;
            bank_req_wdata    = h_data;
            bank_req_wstrb    = {LINE_BITS/8{1'b1}};
            bank_req_source   = SRC_REMOTE;
            valid_d           = 1'b1;              // B10: forward write allocates line
            line_dirty_d      = h_we;
            if (!data_sent) begin
              send(MSG_DATA, req_tile, dline, h_data, 1'b0,
                   (pending_op == POP_GETM));
              data_sent_d = 1'b1;
            end
            // arm the guard: this requester has a DATAFWD in flight for this
            // line. A different line restarts the guard (the directory holds
            // one resident line).
            dfw_guard_valid_d    = 1'b1;
            dfw_guard_addr_d     = h_addr;
            dfw_guard_src_mask_d = (dfw_guard_valid && dfw_guard_addr != h_addr)
                                     ? dfw_src_bit
                                     : (dfw_guard_src_mask | dfw_src_bit);
          end
        end else if (h_msg == MSG_PUTM) begin
          pop = 1'b1;
          bank_req_valid    = 1'b1;
          bank_req_is_write = 1'b1;
          bank_req_dirty    = 1'b1;  // N3a: PUTM always dirty
          bank_req_addr     = h_addr;
          bank_req_wdata    = h_data;
          bank_req_wstrb    = {LINE_BITS/8{1'b1}};
          bank_req_source   = SRC_REMOTE;
          valid_d           = 1'b1;              // B10: PUTM write allocates line
          line_dirty_d      = 1'b1;
          sharers_d = sharers & ~(1 << h_src);
          send(MSG_PUTACK, h_src, h_addr, '0, 1'b0, 1'b0);
          if (!data_sent) begin
            send(MSG_DATA, req_tile, dline, h_data, 1'b0,
                 (pending_op == POP_GETM));
            data_sent_d = 1'b1;
          end
        end else if (h_msg == MSG_PUTS) begin
          pop = 1'b1;
          sharers_d = sharers & ~(1 << h_src);
          send(MSG_PUTACK, h_src, h_addr, '0, 1'b0, 1'b0);
          if (!data_sent && phase == 2'd0) begin
            bank_req_valid  = 1'b1;
            bank_req_addr   = dline;
            bank_req_source = SRC_REMOTE;
            phase_d = 2'd1;
          end
        end else if (h_msg == MSG_INVACK) begin
          pop = 1'b1;                       // duplicate release: ignore (row 1050)
        end else if (h_msg == MSG_UNBLOCK && h_src == req_tile && data_sent) begin
          pop = 1'b1;
          // the forward episode is over: no DATAFWD is in flight any more
          dfw_guard_valid_d    = 1'b0;
          dfw_guard_src_mask_d = '0;
          if (pending_op == POP_GETM) begin
            owner_d   = req_tile;
            sharers_d = (1 << req_tile);
            state_d   = DIR_M;
          end else begin
            owner_d   = '0;
            sharers_d = sharers;
            state_d   = DIR_S;
          end
          pending_op_d = POP_NONE;
          data_sent_d  = 1'b0;
        end
      end
    end
    // ---- DIR_EVICT: resolve the victim, then return to the pending fill ----
    else if (state == DIR_EVICT) begin
      case (evict_sub)
        EVICT_NONE: begin
          valid_d      = 1'b0;          // B10: the only place Valid is cleared
          line_dirty_d = 1'b0;
          state_d      = DIR_MEM_WAIT;
          phase_d      = 2'd0;
          evict_sub_d  = EVICT_NONE;
        end

        EVICT_INV_SHARERS: begin
          if (inv_mask != '0) begin
            send(MSG_INV, low_tile(inv_mask), v_addr, '0, 1'b0, 1'b0);
            inv_mask_d = inv_mask & (inv_mask - 1'b1);
          end
          if (!rxq_empty && h_addr == v_addr &&
              (h_msg == MSG_INVACK || h_msg == MSG_PUTS || h_msg == MSG_PUTM)) begin
            pop = 1'b1;
            v_sharers_d = v_sharers & ~(1 << h_src);
            if (h_msg == MSG_PUTM) begin
              bank_req_valid    = 1'b1;
              bank_req_is_write = 1'b1;
              bank_req_dirty    = 1'b1;
              bank_req_addr     = v_addr;
              bank_req_wdata    = h_data;
              bank_req_wstrb    = {LINE_BITS/8{1'b1}};
              bank_req_source   = SRC_REMOTE;
              v_dirty_d         = 1'b1;
            end
          end
          if (inv_mask == '0 && v_sharers == '0) begin
            if (v_dirty) begin
              evict_sub_d = EVICT_WRITE_BACK;
              phase_d     = 2'd0;
            end else begin
              valid_d      = 1'b0;
              line_dirty_d = 1'b0;
              state_d      = DIR_MEM_WAIT;
              phase_d      = 2'd0;
            end
          end
        end

        EVICT_RECALL_OWNER: begin
          if (!rxq_empty && h_src == v_owner && h_addr == v_addr &&
              (h_msg == MSG_PUTM || h_msg == MSG_PUTS || h_msg == MSG_INVACK)) begin
            pop = 1'b1;
            if (h_msg == MSG_PUTM) begin
              bank_req_valid    = 1'b1;
              bank_req_is_write = 1'b1;
              bank_req_dirty    = 1'b1;
              bank_req_addr     = v_addr;
              bank_req_wdata    = h_data;
              bank_req_wstrb    = {LINE_BITS/8{1'b1}};
              bank_req_source   = SRC_REMOTE;
              v_dirty_d         = 1'b1;
              evict_sub_d       = EVICT_WRITE_BACK;
              phase_d           = 2'd0;
            end else if (v_dirty) begin
              evict_sub_d = EVICT_WRITE_BACK;
              phase_d     = 2'd0;
            end else begin
              valid_d      = 1'b0;
              line_dirty_d = 1'b0;
              state_d      = DIR_MEM_WAIT;
              phase_d      = 2'd0;
            end
          end else if (!v_inv_sent) begin
            send(MSG_INV, v_owner, v_addr, '0, 1'b0, 1'b0);
            v_inv_sent_d = 1'b1;
          end
        end

        EVICT_WRITE_BACK: begin
          if (phase == 2'd0) begin
            bank_req_valid  = 1'b1;
            bank_req_addr   = v_addr;
            bank_req_source = SRC_REMOTE;
            phase_d         = 2'd1;
          end else if (bank_rsp_valid) begin
            // bank -> tap store is Step 2.2; this read is the 2.1 scaffold hook
            valid_d      = 1'b0;
            line_dirty_d = 1'b0;
            state_d      = DIR_MEM_WAIT;
            phase_d      = 2'd0;
            evict_sub_d  = EVICT_NONE;
          end
        end

        default: begin
          valid_d      = 1'b0;
          line_dirty_d = 1'b0;
          state_d      = DIR_MEM_WAIT;
          phase_d      = 2'd0;
        end
      endcase
    end
    // ---- stable states ----
    else if (!rxq_empty && !sw_load) begin
      if (line_scoped(h_msg) && h_addr != dline) begin
        if (!lookup_hit && !free_hit) begin
          // ── the array is full: recall the LRU victim, then fill the new line ──
          // The victim is the oldest entry (the largest age). Its metadata comes
          // from the array; the victim's slot is the one the new line reuses.
          pop          = 1'b1;
          v_addr_d     = ent_tag[lru_idx];
          v_owner_d    = ent_word[lru_idx][3 +: TILE_ID_W];
          v_sharers_d  = ent_word[lru_idx][3+TILE_ID_W +: TILE_COUNT];
          v_dirty_d    = ent_dirty[lru_idx];
          v_inv_sent_d = 1'b0;
          inv_mask_d   = '0;
          owner_d      = ent_word[lru_idx][3 +: TILE_ID_W];
          sharers_d    = ent_word[lru_idx][3+TILE_ID_W +: TILE_COUNT];
          valid_d      = ent_word[lru_idx][DIR_VALID_BIT];
          line_dirty_d = ent_dirty[lru_idx];
          dline_d      = h_addr;
          req_tile_d   = h_src;
          if (h_msg == MSG_GETM) pending_op_d = POP_GETM;
          else if (h_msg == MSG_DMA_WRITE) begin
            pending_op_d = POP_DMA;
            dma_line_d   = h_data;
          end else                   pending_op_d = POP_GETS;
          phase_d      = 2'd0;
          data_sent_d  = 1'b0;
          state_d      = DIR_EVICT;
          cur_idx_d    = lru_idx;
          touch        = 1'b1;
          touch_idx    = lru_idx;
          if (ent_word[lru_idx][2:0] == DIR_E || ent_word[lru_idx][2:0] == DIR_M) begin
            evict_sub_d = EVICT_RECALL_OWNER;
          end else if (ent_word[lru_idx][2:0] == DIR_S &&
                       ent_word[lru_idx][3+TILE_ID_W +: TILE_COUNT] != '0) begin
            evict_sub_d = EVICT_INV_SHARERS;
            inv_mask_d  = ent_word[lru_idx][3+TILE_ID_W +: TILE_COUNT];
          end else if (ent_dirty[lru_idx]) begin
            evict_sub_d = EVICT_WRITE_BACK;
          end else begin
            evict_sub_d = EVICT_NONE;
          end
        end else begin
          // ── the line lives in another slot (or a free slot is available) ──
          // Switch the active entry: one load cycle, then the request is served
          // from the loaded slot.
          sw_load_d  = 1'b1;
          sw_addr_d  = h_addr;
          sw_idx_d   = lookup_hit ? lookup_idx : free_idx;
          sw_found_d = lookup_hit;
        end
      end else begin
        case (state)
        DIR_I: begin
          pop = 1'b1;
          if (h_msg == MSG_GETS || h_msg == MSG_GETM ||
              (h_msg == MSG_DMA_WRITE && DMA_EN)) begin
            touch        = 1'b1;
            dline_d      = h_addr;
            req_tile_d   = h_src;
            if (h_msg == MSG_GETM) pending_op_d = POP_GETM;
            else if (h_msg == MSG_DMA_WRITE) begin
              // the DMA write (WP §3.11): a GETM with the data inline
              pending_op_d = POP_DMA;
              dma_line_d   = h_data;
            end else                   pending_op_d = POP_GETS;
            state_d      = DIR_MEM_WAIT;
            phase_d      = 2'd0;
            data_sent_d  = 1'b0;
          end else if (h_msg == MSG_PUTM) begin
            // not specified: a put for an untracked line still updates the bank
            bank_req_valid    = 1'b1;
            bank_req_is_write = 1'b1;
            bank_req_dirty    = 1'b1;  // N3a: PUTM always dirty
            bank_req_addr     = h_addr;
            bank_req_wdata    = h_data;
            bank_req_wstrb    = {LINE_BITS/8{1'b1}};
            bank_req_source   = SRC_REMOTE;
            valid_d           = 1'b1;              // B10: PUTM write allocates line
            line_dirty_d      = 1'b1;
            dline_d           = h_addr;
          end
          // PUTS / INVACK / UNBLOCK: stale, no state change
        end

        DIR_S: begin
          pop = 1'b1;
          if (h_msg == MSG_GETS) begin
            touch        = 1'b1;
            req_tile_d   = h_src;
            pending_op_d = POP_GETS;
            serving_d    = 1'b1;
            phase_d      = 2'd0;
          end else if (h_msg == MSG_GETM || (h_msg == MSG_DMA_WRITE && DMA_EN)) begin
            // the DMA write (WP §3.11) takes the GETM path: the sharers are
            // invalidated (DIR_INV_WAIT) and the data rides inline.
            if (h_msg == MSG_DMA_WRITE) begin
              pending_op_d = POP_DMA;
              dma_line_d   = h_data;
            end else                   pending_op_d = POP_GETM;
            req_tile_d   = h_src;
            owner_d      = '0;
            sharers_d    = sharers & ~(1 << h_src);
            inv_mask_d   = sharers & ~(1 << h_src);
            state_d      = DIR_INV_WAIT;
            phase_d      = 2'd0;
            data_sent_d  = 1'b0;
          end else if (h_msg == MSG_PUTS) begin
            sharers_d = sharers & ~(1 << h_src);
            if ((sharers & ~(1 << h_src)) == 0) state_d = DIR_I;
          end
          // INVACK / UNBLOCK: stale, no-op
        end

        DIR_E: begin
          if (h_msg == MSG_GETS || h_msg == MSG_GETM ||
              (h_msg == MSG_DMA_WRITE && DMA_EN)) begin
            pop = 1'b1;
            touch = 1'b1;
            if (h_msg == MSG_DMA_WRITE && h_src == owner) begin
              // the DMA overwrites the line it owns: its L1-lite copy is clean,
              // so the bank takes the DMA's data and the DMA is acked.
              req_tile_d   = h_src;
              pending_op_d = POP_DMA;
              dma_line_d   = h_data;
              dma_finish;
            end else if (h_src == owner) begin
              req_tile_d   = h_src;
              if (h_msg == MSG_GETM) pending_op_d = POP_GETM;
            else                   pending_op_d = POP_GETS;
              serving_d    = 1'b1;
              phase_d      = 2'd0;
            end else begin
              if (h_msg == MSG_GETM) pending_op_d = POP_GETM;
              else if (h_msg == MSG_DMA_WRITE) begin
                pending_op_d = POP_DMA;
                dma_line_d   = h_data;
              end else pending_op_d = POP_GETS;
              req_tile_d   = h_src;
              sharers_d    = (1 << owner) | (1 << h_src);
              state_d      = DIR_FWD_WAIT;
              phase_d      = 2'd0;
              data_sent_d  = 1'b0;
              if (h_msg == MSG_GETS)
                send(MSG_FWD_GETS, owner, dline, '0, 1'b0, 1'b0);
              else
                send(MSG_FWD_GETM, owner, dline, '0, 1'b0, 1'b0);
            end
          end else if (h_msg == MSG_PUTS) begin
            pop = 1'b1;
            if (h_src == owner) begin
              owner_d   = '0;
              sharers_d = '0;
              send(MSG_PUTACK, h_src, h_addr, '0, 1'b0, 1'b0);
              state_d   = DIR_I;
            end else begin
              sharers_d = sharers & ~(1 << h_src);
            end
          end else if (h_msg == MSG_PUTM) begin
            pop = 1'b1;
            if (h_src == owner) begin
              // N3a + B10: owner silently upgraded E->M and evicted; PUTM writes
              // payload into bank with dirty := 1 (N3a), valid stays 1 (B10), state -> DIR_I.
              bank_req_valid    = 1'b1;
              bank_req_is_write = 1'b1;
              bank_req_dirty    = 1'b1;  // N3a: PUTM always dirty (owner held M via silent E->M)
              bank_req_addr     = h_addr;
              bank_req_wdata    = h_data;
              bank_req_wstrb    = {LINE_BITS/8{1'b1}};
              bank_req_source   = SRC_REMOTE;
              owner_d   = '0;
              sharers_d = '0;
              send(MSG_PUTACK, h_src, h_addr, '0, 1'b0, 1'b0);
              state_d   = DIR_I;
              line_dirty_d = 1'b1;
              // valid_d NOT cleared: line stays resident (B10). Valid := 0 only on DIR_EVICT.
            end
          end
          // INVACK / UNBLOCK: stale, no-op
        end

        DIR_M: begin
          if (h_msg == MSG_GETS || h_msg == MSG_GETM ||
              (h_msg == MSG_DMA_WRITE && DMA_EN)) begin
            pop = 1'b1;
            touch = 1'b1;
            if (h_msg == MSG_DMA_WRITE && h_src == owner) begin
              // the DMA overwrites the line it owns: the owner copy is dirty
              // only in a CPU L1, so the bank takes the DMA's data.
              req_tile_d   = h_src;
              pending_op_d = POP_DMA;
              dma_line_d   = h_data;
              dma_finish;
            end else if (h_src == owner) begin
              // not specified where the data comes from; bank is stale in DIR_M.
              // Unreachable in practice (an owner never GETS its own line).
              req_tile_d   = h_src;
              if (h_msg == MSG_GETM) pending_op_d = POP_GETM;
            else                   pending_op_d = POP_GETS;
              serving_d    = 1'b1;
              phase_d      = 2'd0;
            end else begin
              if (h_msg == MSG_GETM) pending_op_d = POP_GETM;
              else if (h_msg == MSG_DMA_WRITE) begin
                pending_op_d = POP_DMA;
                dma_line_d   = h_data;
              end else pending_op_d = POP_GETS;
              req_tile_d   = h_src;
              sharers_d    = (1 << owner) | (1 << h_src);
              state_d      = DIR_FWD_WAIT;
              phase_d      = 2'd0;
              data_sent_d  = 1'b0;
              if (h_msg == MSG_GETS)
                send(MSG_FWD_GETS, owner, dline, '0, 1'b0, 1'b0);
              else
                send(MSG_FWD_GETM, owner, dline, '0, 1'b0, 1'b0);
            end
          end else if (h_msg == MSG_PUTM) begin
            pop = 1'b1;
            if (h_src == owner) begin
              bank_req_valid    = 1'b1;
              bank_req_is_write = 1'b1;
              bank_req_dirty    = 1'b1;  // N3a: PUTM always dirty
              bank_req_addr     = h_addr;
              bank_req_wdata    = h_data;
              bank_req_wstrb    = {LINE_BITS/8{1'b1}};
              bank_req_source   = SRC_REMOTE;
              owner_d   = '0;
              sharers_d = '0;
              send(MSG_PUTACK, h_src, h_addr, '0, 1'b0, 1'b0);
              state_d   = DIR_I;
              line_dirty_d = 1'b1;
              // Valid stays 1: owner PUTM writes data INTO the bank (B10: line stays allocated)
            end
          end else if (h_msg == MSG_PUTS) begin
            pop = 1'b1;                       // stale sharer release
          end
          // INVACK / UNBLOCK: stale, no-op
        end

        default: pop = 1'b1;                  // unreachable: DIR_EVICT handled above
        endcase
      end
    end
  end

  // ── TX capacity + retire ──────────────────────────────────────────────────
  logic [2:0] tx_free;
  logic       tx_push_ok;
  logic       tx_pop;

  assign tx_pop     = tx_busy && ({2'b00, tx_flt} == (tx_len - 6'd1));
  assign tx_free    = 3'd4 - tx_cnt + (tx_pop ? 3'd1 : 3'd0);
  assign tx_push_ok = (iss_n != 2'd0) && ({1'b0, iss_n} <= tx_free);

  // ── registered state ──────────────────────────────────────────────────────
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state      <= DIR_I;
      valid      <= 1'b0;              // B10: valid independent of state
      dline      <= '0;
      owner      <= '0;
      sharers    <= '0;
      pending_op <= POP_NONE;
      req_tile   <= '0;
      phase      <= 2'd0;
      inv_mask   <= '0;
      data_sent    <= 1'b0;
      serving      <= 1'b0;
      dma_line     <= '0;
      evict_sub  <= EVICT_NONE;
      v_addr     <= '0;
      v_owner    <= '0;
      v_sharers  <= '0;
      v_dirty    <= 1'b0;
      v_inv_sent <= 1'b0;
      line_dirty <= 1'b0;
      tx_wr <= '0; tx_rd <= '0; tx_cnt <= '0;
      tx_busy <= 1'b0; tx_flt <= '0; tx_len <= '0;
      tx_cur_msg <= MSG_RSVD0; tx_cur_dst <= '0; tx_cur_addr <= '0;
      tx_cur_data <= '0; tx_cur_we <= 1'b0; tx_cur_excl <= 1'b0;
      for (int vc = 0; vc < 4; vc++) begin
        rxq_wr[vc] <= '0; rxq_rd[vc] <= '0; rxq_cnt[vc] <= '0;
      end
      rx_active <= 1'b0; rx_flt <= '0;
      rx_hdr_msg <= MSG_RSVD0; rx_hdr_src <= '0; rx_hdr_addr <= '0;
      rx_hdr_we <= 1'b0; rx_hdr_excl <= 1'b0;
      rx_data <= '0;
      rx_oflow_o <= 1'b0;
      tx_oflow_o <= 1'b0;
      dfw_guard_valid    <= 1'b0;
      dfw_guard_addr     <= '0;
      dfw_guard_src_mask <= '0;
      cur_idx   <= 5'd0;
      sw_load   <= 1'b0;
      sw_addr   <= '0;
      sw_idx    <= 5'd0;
      sw_found  <= 1'b0;
      for (int i = 0; i < DIR_ENTRIES; i++) begin
        ent_word[i]  <= 32'd0;
        ent_tag[i]   <= 32'd0;
        ent_busy[i]  <= 1'b0;
        ent_dirty[i] <= 1'b0;
        ent_age[i]   <= 5'd0;
      end
    end else begin
      // ---- FSM ----
      state      <= state_d;
      valid      <= valid_d;
      dline      <= dline_d;
      owner      <= owner_d;
      sharers    <= sharers_d;
      pending_op <= pending_op_d;
      req_tile   <= req_tile_d;
      phase      <= phase_d;
      inv_mask   <= inv_mask_d;
      data_sent  <= data_sent_d;
      serving    <= serving_d;
      dma_line   <= dma_line_d;
      evict_sub  <= evict_sub_d;
      v_addr     <= v_addr_d;
      v_owner    <= v_owner_d;
      v_sharers  <= v_sharers_d;
      v_dirty    <= v_dirty_d;
      v_inv_sent <= v_inv_sent_d;
      line_dirty <= line_dirty_d;
      cur_idx    <= cur_idx_d;
      sw_load    <= sw_load_d;
      sw_addr    <= sw_addr_d;
      sw_idx     <= sw_idx_d;
      sw_found   <= sw_found_d;

      // ---- the directory array (step 3.2) ----
      // The shadow registers ARE the active entry: write them back into the
      // array every cycle (the packed word, the tag and the dirty shadow).
      // The write goes to cur_idx_d (the NEXT slot): when the FSM switches to
      // another slot (the eviction hand-off) the new entry's metadata lands in
      // the new slot and the old slot keeps the metadata it already had.
      ent_word[cur_idx_d]  <= pack_entry(state_d, owner_d, sharers_d, valid_d);
      ent_tag[cur_idx_d]   <= dline_d;
      ent_dirty[cur_idx_d] <= line_dirty_d;
      if (valid_d) ent_busy[cur_idx_d] <= 1'b1;

      // The slot hand-off: load the target slot into the shadow (one cycle).
      if (sw_load) begin
        sw_load    <= 1'b0;
        dline      <= sw_found ? ent_tag[sw_idx] : sw_addr;
        if (sw_found) state <= dir_state_t'(ent_word[sw_idx][2:0]);
        else          state <= DIR_I;
        owner      <= sw_found ? ent_word[sw_idx][3 +: TILE_ID_W] : '0;
        sharers    <= sw_found ? ent_word[sw_idx][3+TILE_ID_W +: TILE_COUNT] : '0;
        valid      <= sw_found ? ent_word[sw_idx][DIR_VALID_BIT] : 1'b0;
        line_dirty <= sw_found ? ent_dirty[sw_idx] : 1'b0;
        cur_idx    <= sw_idx;
        if (!sw_found) begin
          ent_busy[sw_idx]  <= 1'b1;
          ent_word[sw_idx]  <= 32'd0;
          ent_tag[sw_idx]   <= sw_addr;
          ent_dirty[sw_idx] <= 1'b0;
          ent_age[sw_idx]   <= 5'd0;
        end
      end

      // The LRU ages: the accessed entry becomes the most recently used, every
      // other entry ages (saturating at 31).
      if (touch) begin
        for (int i = 0; i < DIR_ENTRIES; i++) begin
          if (i[4:0] != touch_idx)
            ent_age[i] <= (ent_age[i] == 5'd31) ? 5'd31 : (ent_age[i] + 5'd1);
        end
        ent_age[touch_idx] <= 5'd0;
      end
      dfw_guard_valid    <= dfw_guard_valid_d;
      dfw_guard_addr     <= dfw_guard_addr_d;
      dfw_guard_src_mask <= dfw_guard_src_mask_d;

      // ---- TX queue + serializer ----
      if (tx_push_ok) begin
        txq_msg[tx_wr]  <= iss0_msg;   txq_dst[tx_wr]  <= iss0_dst;
        txq_addr[tx_wr] <= iss0_addr;  txq_data[tx_wr] <= iss0_data;
        txq_we[tx_wr]   <= iss0_we;    txq_excl[tx_wr] <= iss0_excl;
        if (iss_n == 2'd2) begin
          txq_msg[tx_wr + 1'b1]  <= iss1_msg;   txq_dst[tx_wr + 1'b1]  <= iss1_dst;
          txq_addr[tx_wr + 1'b1] <= iss1_addr;  txq_data[tx_wr + 1'b1] <= iss1_data;
          txq_we[tx_wr + 1'b1]   <= iss1_we;    txq_excl[tx_wr + 1'b1] <= iss1_excl;
        end
        tx_wr <= tx_wr + iss_n;
      end
      if (tx_pop) tx_rd <= tx_rd + 1'b1;
      tx_cnt <= tx_cnt + (tx_push_ok ? {1'b0, iss_n} : 3'd0)
                       - (tx_pop ? 3'd1 : 3'd0);
      if (iss_n != 2'd0 && !tx_push_ok) tx_oflow_o <= 1'b1;

      if (!tx_busy) begin
        if (tx_cnt > 3'd0) begin
          tx_busy <= 1'b1;
          tx_flt  <= 4'd0;
          tx_cur_msg  <= txq_msg[tx_rd];
          tx_cur_dst  <= txq_dst[tx_rd];
          tx_cur_addr <= txq_addr[tx_rd];
          tx_cur_data <= txq_data[tx_rd];
          tx_cur_we   <= txq_we[tx_rd];
          tx_cur_excl <= txq_excl[tx_rd];
          tx_len      <= msg_to_len(msg_type_t'(txq_msg[tx_rd]));
        end
      end else if (tx_pop) begin
        tx_busy <= 1'b0;
        tx_flt  <= 4'd0;
      end else begin
        tx_flt <= tx_flt + 4'd1;
      end

      // ---- RX reassembly into the mailbox ----
      if (noc_req_valid) begin
        if (!rx_active) begin
          if (noc_req_flit[HDR_HEAD]) begin
            rx_hdr_msg  <= msg_type_t'(noc_req_flit[HDR_MSG_HI:HDR_MSG_LO]);
            rx_hdr_src  <= noc_req_flit[HDR_SRC_LO +: TILE_ID_W];
            rx_hdr_addr <= noc_req_flit[HDR_ADDR_HI:HDR_ADDR_LO];
            rx_hdr_we   <= noc_req_flit[HDR_WE];
            rx_hdr_excl <= noc_req_flit[HDR_EXCL];
            if (noc_req_flit[HDR_LEN_HI:HDR_LEN_LO] == 6'd1) begin
              if (!rx_unblock_stale) begin
                rxq_msg[rx_push_vc][rxq_wr[rx_push_vc]]  <= noc_req_flit[HDR_MSG_HI:HDR_MSG_LO];
                rxq_src[rx_push_vc][rxq_wr[rx_push_vc]]  <= noc_req_flit[HDR_SRC_LO +: TILE_ID_W];
                rxq_addr[rx_push_vc][rxq_wr[rx_push_vc]] <= noc_req_flit[HDR_ADDR_HI:HDR_ADDR_LO];
                rxq_we[rx_push_vc][rxq_wr[rx_push_vc]]   <= noc_req_flit[HDR_WE];
                rxq_excl[rx_push_vc][rxq_wr[rx_push_vc]] <= noc_req_flit[HDR_EXCL];
                rxq_data[rx_push_vc][rxq_wr[rx_push_vc]] <= '0;
                rxq_wr[rx_push_vc] <= rxq_wr[rx_push_vc] + 1'b1;
                if (rxq_cnt[rx_push_vc] >= 3'd4) rx_oflow_o <= 1'b1;
              end
              // a stale UNBLOCK is dropped on arrival: it is never enqueued
            end else begin
              rx_active <= 1'b1;
              rx_flt    <= 4'd1;
            end
          end
        end else begin
          if (rx_flt == 4'd8) begin
            rx_active <= 1'b0;
            rxq_msg[rx_push_vc][rxq_wr[rx_push_vc]]  <= rx_hdr_msg;
            rxq_src[rx_push_vc][rxq_wr[rx_push_vc]]  <= rx_hdr_src;
            rxq_addr[rx_push_vc][rxq_wr[rx_push_vc]] <= rx_hdr_addr;
            rxq_we[rx_push_vc][rxq_wr[rx_push_vc]]   <= rx_hdr_we;
            rxq_excl[rx_push_vc][rxq_wr[rx_push_vc]] <= rx_hdr_excl;
            rxq_data[rx_push_vc][rxq_wr[rx_push_vc]] <= {noc_req_flit[63:0], rx_data[447:0]};
            rxq_wr[rx_push_vc] <= rxq_wr[rx_push_vc] + 1'b1;
            if (rxq_cnt[rx_push_vc] >= 3'd4) rx_oflow_o <= 1'b1;
          end else begin
            case (rx_flt)
              4'd1: rx_data[ 63:  0] <= noc_req_flit[63:0];
              4'd2: rx_data[127: 64] <= noc_req_flit[63:0];
              4'd3: rx_data[191:128] <= noc_req_flit[63:0];
              4'd4: rx_data[255:192] <= noc_req_flit[63:0];
              4'd5: rx_data[319:256] <= noc_req_flit[63:0];
              4'd6: rx_data[383:320] <= noc_req_flit[63:0];
              4'd7: rx_data[447:384] <= noc_req_flit[63:0];
              default: ;
            endcase
            rx_flt <= rx_flt + 4'd1;
          end
        end
      end

      // per-VC pointers: push above, pop below (pop the arbiter's pick; a
      // same-cycle push+pop on one queue holds its count)
      if (pop) rxq_rd[h_vc] <= rxq_rd[h_vc] + 1'b1;
      for (int vc = 0; vc < 4; vc++) begin
        rxq_cnt[vc] <= rxq_cnt[vc]
                     + ((rx_publish && vc == int'(rx_push_vc)) ? 3'd1 : 3'd0)
                     - ((pop       && vc == int'(h_vc))        ? 3'd1 : 3'd0);
      end
      if (rx_publish && rxq_cnt[rx_push_vc] >= 3'd4 &&
          !(pop && h_vc == rx_push_vc)) rx_oflow_o <= 1'b1;
`ifndef SYNTHESIS
      // ── Assertion A_DATAFWD_SINGLE ────────────────────────────────────────
      // Q29 interim ruling (R-B): at most one DATAFWD may be in flight per
      // line per requester. A second DATAFWD for the same line from the same
      // requester is rejected: the directory drops it (the message is
      // consumed, not applied) and reports it here. The formal assume that a
      // requester never issues a second DATAFWD for the same line is
      // deferred to the college machine.
      // Assertion ID: A_DATAFWD_SINGLE
      if (dfw_dup)
        $error("[A_DATAFWD_SINGLE] duplicate DATAFWD for line 0x%0h from tile %0d — dropped (Q29 reject-with-error)",
               h_addr, h_src);
`endif
    end
  end

  // ── RX publish detector + push-VC classification ──────────────────────────
  always_comb begin
    rx_publish       = 1'b0;
    rx_push_vc       = VC_REQ;
    rx_unblock_stale = 1'b0;
    if (noc_req_valid) begin
      if (!rx_active) begin
        rx_push_vc = msg_to_vc(msg_type_t'(noc_req_flit[HDR_MSG_HI:HDR_MSG_LO]));
        rx_unblock_stale = noc_req_flit[HDR_HEAD] &&
                           (noc_req_flit[HDR_LEN_HI:HDR_LEN_LO] == 6'd1) &&
                           (msg_type_t'(noc_req_flit[HDR_MSG_HI:HDR_MSG_LO]) == MSG_UNBLOCK) &&
                           unblock_is_stale(noc_req_flit[HDR_SRC_LO +: TILE_ID_W],
                                            noc_req_flit[HDR_ADDR_HI:HDR_ADDR_LO]);
        rx_publish = noc_req_flit[HDR_HEAD] &&
                     (noc_req_flit[HDR_LEN_HI:HDR_LEN_LO] == 6'd1) &&
                     !rx_unblock_stale;
      end else begin
        rx_publish = (rx_flt == 4'd8);
        rx_push_vc = msg_to_vc(rx_hdr_msg);
      end
    end
  end

  // ── TX flit output ────────────────────────────────────────────────────────
  always_comb begin
    noc_rsp_valid = tx_busy;
    noc_rsp_flit  = '0;
    if (tx_busy) begin
      if (tx_flt == 4'd0) begin
        noc_rsp_flit = mk_hdr(msg_type_t'(tx_cur_msg), tx_cur_dst, tx_cur_addr,
                              tx_cur_we, tx_cur_excl);
      end else begin
        case (tx_flt)
          4'd1: noc_rsp_flit = tx_cur_data[ 63:  0];
          4'd2: noc_rsp_flit = tx_cur_data[127: 64];
          4'd3: noc_rsp_flit = tx_cur_data[191:128];
          4'd4: noc_rsp_flit = tx_cur_data[255:192];
          4'd5: noc_rsp_flit = tx_cur_data[319:256];
          4'd6: noc_rsp_flit = tx_cur_data[383:320];
          4'd7: noc_rsp_flit = tx_cur_data[447:384];
          4'd8: noc_rsp_flit = tx_cur_data[511:448];
          default: ;
        endcase
      end
    end
  end

  // ── mailbox head + status ─────────────────────────────────────────────────
  // B7.1 pop arbitration: fixed class priority RESP > INV > FWD > REQ (WP §3.5)
  always_comb begin
    if      (rxq_cnt[VC_RESP] != 3'd0) h_vc = VC_RESP;
    else if (rxq_cnt[VC_INV]  != 3'd0) h_vc = VC_INV;
    else if (rxq_cnt[VC_FWD]  != 3'd0) h_vc = VC_FWD;
    else                               h_vc = VC_REQ;
  end
  assign rxq_empty = (rxq_cnt[VC_REQ]  == 3'd0) && (rxq_cnt[VC_FWD]  == 3'd0) &&
                     (rxq_cnt[VC_RESP] == 3'd0) && (rxq_cnt[VC_INV]  == 3'd0);
  assign h_msg  = rxq_msg[h_vc][rxq_rd[h_vc]];
  assign h_src  = rxq_src[h_vc][rxq_rd[h_vc]];
  assign h_addr = rxq_addr[h_vc][rxq_rd[h_vc]];
  assign h_data = rxq_data[h_vc][rxq_rd[h_vc]];
  assign h_we   = rxq_we[h_vc][rxq_rd[h_vc]];
  assign h_excl = rxq_excl[h_vc][rxq_rd[h_vc]];

  assign dir_state_o  = state;
  assign owner_o      = owner;
  assign sharers_o    = sharers;
  assign dline_o      = dline;
  assign pending_op_o = pending_op;
  assign req_tile_o   = req_tile;
  assign rxq_empty_o  = rxq_empty;
  // Q28 ruling (R-A): per-VC RX occupancy - the FIFO backpressure anchor the
  // mux uses in step 3.1. Index = vc_id_t (VC_REQ=0, VC_FWD=1, VC_RESP=2,
  // VC_INV=3); 8 bits per VC, so the field is conservative (the mailbox holds
  // RXQ_DEPTH = 4 entries per VC).
  assign rx_vc_occ_o[0] = {5'd0, rxq_cnt[VC_REQ]};
  assign rx_vc_occ_o[1] = {5'd0, rxq_cnt[VC_FWD]};
  assign rx_vc_occ_o[2] = {5'd0, rxq_cnt[VC_RESP]};
  assign rx_vc_occ_o[3] = {5'd0, rxq_cnt[VC_INV]};
  assign rx_msg_o     = msg_type_t'(h_msg);
  assign rx_src_o     = h_src;
  assign valid_o      = valid;
  assign dtr_busy    = (state != DIR_I);

  // ── the directory-array probe (step 3.2) ──────────────────────────────────
  assign dir_probe_word = ent_word[dir_probe_idx];
  assign dir_probe_tag  = ent_tag[dir_probe_idx];

  wire _unused_ok = &{1'b0, bank_rsp_rstrb, bank_rsp_rlast, h_we, h_excl, 1'b0};

`ifndef SYNTHESIS
  // ── Assertion A_VALID_NONEVICT ────────────────────────────────────────────
  // B10: valid may only be cleared (1->0) on the DIR_EVICT eviction path.
  // Any other transition that clears valid is a bug.
  // Step 3.2: the shadow is the ACTIVE entry, so a slot hand-off (the load
  // cycle) legitimately changes which entry the shadow holds - the check is
  // therefore scoped to the entry that does not change (cur_idx stable).
  // Assertion ID: A_VALID_NONEVICT
  logic valid_prev;
  dir_state_t state_prev;
  logic [4:0] cur_idx_prev;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid_prev <= 1'b0;
      state_prev <= DIR_I;
      cur_idx_prev <= 5'd0;
    end else begin
      valid_prev <= valid;
      state_prev <= state;
      cur_idx_prev <= cur_idx;
      if (valid_prev && !valid && state_prev != DIR_EVICT &&
          cur_idx_prev == cur_idx) begin
        $error("[A_VALID_NONEVICT] valid cleared in state %0d (not DIR_EVICT) — B10 violation",
               int'(state_prev));
      end
    end
  end

  // ── Assertion A_B4_NO_DMA_2X2 ─────────────────────────────────────────────
  // B4: DMA path (DMA_EN / POP_DMA / MSG_DMA_WRITE) is 4x4-only and must be
  // unreachable in 2x2 (N == 2) configurations.
  // Assertion ID: A_B4_NO_DMA_2X2
  logic dma_assert_fired;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dma_assert_fired <= 1'b0;
    end else begin
      if (N == 2 && !dma_assert_fired &&
          (DMA_EN || (pending_op == POP_DMA) ||
           (!rxq_empty && msg_type_t'(h_msg) == MSG_DMA_WRITE))) begin
        dma_assert_fired <= 1'b1;
        $error("[A_B4_NO_DMA_2X2] DMA path (POP_DMA/DMA_EN) enabled in 2x2 config (N=%0d) — ruling B4 violation",
               N);
      end
    end
  end
`endif

endmodule
`endif
