`timescale 1ns/1ps
/////////////////////////////////////////////////////////////////////////////
// Company:
// Engineer: Long
//
// Create Date: 01/20/2019 10:36:50 AM
// Module Name: OTTER_MCU
// Description: Six-stage RV32IM in-order core with valid/stall/flush pipeline
//              control, EX1 branch resolution, caches, and CSR/trap support.
/////////////////////////////////////////////////////////////////////////////

module OTTER_MCU(
    input logic CLK,
    input logic INTR,
    input logic RESET,
    input logic [31:0] IOBUS_IN,

    output logic IOBUS_WR,
    output logic [31:0] IOBUS_OUT,
    output logic [31:0] IOBUS_ADDR
);

    // Shared payload carried by each pipeline register. The valid bit turns the
    // struct into an explicit bubble when stalls/flushes inject empty work, and
    // the prediction fields let EX1 compare actual control flow against the
    // fetch-time guess that brought the instruction into the pipe.
    typedef struct packed {
        logic valid;
        logic predicted_taken;
        logic [31:0] predicted_target;

        logic [31:0] pc;
        logic [31:0] pc_4;
        logic [31:0] ir;

        logic regWrite;
        logic memRead;
        logic memWrite;
        logic [1:0] rf_wr_sel;

        logic alu_src_a;
        logic [1:0] alu_src_b;
        logic [4:0] alu_fun;

        logic csr_en;
        logic csr_use_imm;
        logic [1:0] csr_cmd;
        logic csr_write;
        logic [11:0] csr_addr;
        logic [31:0] csr_rdata;
        logic [31:0] csr_wdata;

        logic [31:0] rs1;
        logic [31:0] rs2;
        logic [31:0] alu_result;
        logic [31:0] mem_data;

        logic trap_taken;
        logic mret;
        logic fence_i;
        logic [31:0] trap_cause;
        logic [31:0] trap_tval;
    } pipe_t;

    pipe_t if_id, id_ex, ex1_ex2, ex_mem, mem_wb;

//////////////////////////////////////////////////////////////////
    // IF stage

    logic pc_rst, pc_write;
    logic [31:0] pc_out, pc_out_inc, pc_next;

    logic dc_stall;
    logic dc_ctrl_stall;
    logic ic_stall;
    logic cache_stall;
    logic global_stall;
    logic RESETf;

    logic stallIF, stallID, stallEX1;
    logic flushID, flushEX;
    logic stallIF_hz, stallID_hz, flushEX_hz;
    logic loadUseStall_hz;
    logic [1:0] forwardA_ex1, forwardB_ex1;

    logic redirect_valid_ex1;
    logic [31:0] redirect_target_ex1;
    logic redirect_pending_valid;
    logic [31:0] redirect_pending_target;
    logic predicted_taken_if;
    logic [31:0] predicted_target_if;
    logic bht_taken_if;

    localparam int BHT_ENTRIES = 16;
    localparam int BTB_ENTRIES = 8;
    localparam int RAS_DEPTH = 4;

    logic [31:0] ras_top;
    logic ras_valid;

    logic fetch_is_branch, fetch_is_jal, fetch_is_jalr, fetch_is_return;
    logic fetch_rd_is_link, fetch_rs1_is_link;
    logic [31:0] fetch_jal_offset;
    logic older_control_unresolved_if;
    logic btb_hit_if;
    logic [31:0] btb_target_if;

    logic [2:0] pc_source_id;

    logic [13:0] addr1;
    logic mem_rden1;
    logic [31:0] ir_fetch;

//////////////////////////////////////////////////////////////////
    // Data memory / cache path

    logic mem_sign;
    logic [1:0] mem_size;
    logic [3:0] mem_mask;

    logic [31:0] mem_dout2_mem;
    logic [31:0] mem_dout2;
    logic [31:0] rdata;
    logic l2_hit, l2_miss, l2_cacheability;
    logic enable_write, last;
    logic [2:0] l2_select;

    logic mem_rden2_dc, mem_we2_dc;
    logic [31:0] mem_addr2_dc, mem_din2_dc;
    logic [1:0] mem_size_dc;
    logic mem_sign_dc;
    logic dcache_miss_start;
    logic dcache_busy;
    logic storebuf_full;
    logic storebuf_empty;
    logic [31:0] storebuf_drain_addr;
    logic [31:0] storebuf_drain_data;
    logic [3:0] storebuf_drain_mask;
    logic storebuf_drain_valid;
    logic storebuf_drain_accept;
    logic storebuf_forward_hit;
    logic storebuf_forward_conflict;
    logic [31:0] storebuf_forward_word;
    logic [31:0] storebuf_forward_data;
    logic [3:0] storebuf_enqueue_mask;
    logic storebuf_enqueue_event;
    logic storebuf_forward_event;
    logic storebuf_full_stall_event;
    logic storebuf_conflict_stall_event;
    logic storebuf_drain_event;
    logic fence_wait_event;
    logic [2:0] storebuf_occupancy;

//////////////////////////////////////////////////////////////////
    // Instruction cache path

    logic [31:0] w0, w1, w2, w3, w4, w5, w6, w7;
    logic [31:0] pw0, pw1, pw2, pw3, pw4, pw5, pw6, pw7;
    logic [31:0] rd;
    logic hit, miss;
    logic cache_update;
    logic pc_stall_cache;
    logic prefetch_hit_event;
    logic prefetch_useless_event;

//////////////////////////////////////////////////////////////////
    // ID / CSR / trap decode

    logic [31:0] csr_rdata_id;
    logic [31:0] mtvec_csr, mepc_csr;
    logic csr_read_if_id;
    logic csr_access_illegal_id;
    logic trap_taken_id, mret_id, illegal_instr_id, ecall_id, ebreak_id;
    logic fence_i_id;
    logic legal_instr_de;
    logic csr_write_attempt_id;
    logic instr_present_id;
    logic [31:0] trap_cause_id;
    logic [31:0] trap_tval_id;
    logic [11:0] csr_addr_hazard_id;
    logic csr_en_de;
    logic machine_ctrl_hazard_id;

    logic [4:0] id_rs1, id_rs2;
    logic [31:0] rs1_val, rs2_val;
    logic [31:0] wd;

    logic alu_src_a_de;
    logic [1:0] alu_src_b_de;
    logic [4:0] alu_fun_de;
    logic [1:0] rf_wr_sel_de;
    logic mem_we2;
    logic mem_rden2;
    logic reg_wr_wb;
    logic csr_use_imm_de;
    logic [1:0] csr_cmd_de;

//////////////////////////////////////////////////////////////////
    // EX1 / EX2 signals

    logic [31:0] Utype, Itype, Stype, Btype, Jtype;
    logic [31:0] rs1f, rs2f;
    logic [31:0] aluA, aluB;
    logic [31:0] alu_result_ex1;
    logic [31:0] exec_result_ex1;
    logic [31:0] ex1_ex2_fwd_data;
    logic [31:0] ex_mem_fwd_data;
    logic [31:0] csr_src_ex1, csr_wdata_ex1;
    logic csr_write_ex1;

    logic [31:0] branch_tgt_ex1, jalr_tgt_ex1, jal_tgt_ex1;
    logic [2:0] pc_source_branch_ex1;
    logic is_branch_ex1, is_jal_ex1, is_jalr_ex1;
    logic is_call_ex1, is_return_ex1;
    logic ex1_rd_is_link, ex1_rs1_is_link;
    logic branch_redirect_ex1;
    logic [31:0] branch_redirect_target_ex1;
    logic branch_mispredict_ex1;

    logic trap_commit_ex1, mret_commit_ex1;
    logic fence_i_wait_ex1, fence_i_complete_ex1, fence_i_invalidate;
    logic control_kill_ex1;
    logic branch_flush_event_ex1;
    logic retire_event_wb;
    logic mext_busy_event;

    localparam int STOREBUF_DEPTH = 4;
    localparam logic [31:0] MCAUSE_ILLEGAL_INSTR = 32'd2;
    localparam logic [31:0] MCAUSE_BREAKPOINT = 32'd3;
    localparam logic [31:0] MCAUSE_ECALL_MMODE = 32'd11;

    function automatic logic [3:0] byte_mask_for_req(
        input logic [1:0] size,
        input logic [1:0] byte_offset
    );
        begin
            unique case (size)
                2'd0: byte_mask_for_req = (4'b0001 << byte_offset);
                2'd1: byte_mask_for_req = (4'b0011 << byte_offset);
                2'd2: byte_mask_for_req = 4'b1111;
                default: byte_mask_for_req = 4'b0000;
            endcase
        end
    endfunction

    function automatic logic [31:0] format_load_word(
        input logic [31:0] raw_word,
        input logic [1:0] size,
        input logic unsigned_load,
        input logic [1:0] byte_offset
    );
        logic [7:0] loaded_byte;
        logic [15:0] loaded_half;
        begin
            loaded_byte = 8'b0;
            loaded_half = 16'b0;
            format_load_word = 32'b0;

            unique case (size)
                2'd0: begin
                    unique case (byte_offset)
                        2'd0: loaded_byte = raw_word[7:0];
                        2'd1: loaded_byte = raw_word[15:8];
                        2'd2: loaded_byte = raw_word[23:16];
                        2'd3: loaded_byte = raw_word[31:24];
                        default: loaded_byte = 8'b0;
                    endcase
                    format_load_word = unsigned_load ? {24'd0, loaded_byte} :
                                                       {{24{loaded_byte[7]}}, loaded_byte};
                end
                2'd1: begin
                    unique case (byte_offset)
                        2'd0: loaded_half = raw_word[15:0];
                        2'd1: loaded_half = raw_word[23:8];
                        2'd2: loaded_half = raw_word[31:16];
                        default: loaded_half = 16'b0;
                    endcase
                    format_load_word = unsigned_load ? {16'd0, loaded_half} :
                                                       {{16{loaded_half[15]}}, loaded_half};
                end
                2'd2: format_load_word = raw_word;
                default: format_load_word = 32'b0;
            endcase
        end
    endfunction

//////////////////////////////////////////////////////////////////
    // Front-end control

    assign ic_stall = pc_stall_cache;
    assign dc_stall = dc_ctrl_stall || storebuf_full_stall_event;
    assign cache_stall = ic_stall || dc_stall;
    assign stallEX1 = fence_i_wait_ex1;
    assign stallIF = stallIF_hz || stallEX1;
    assign stallID = stallID_hz || stallEX1;
    assign flushID = redirect_valid_ex1;
    assign flushEX = flushEX_hz || redirect_valid_ex1;
    assign global_stall = stallIF || cache_stall;

    assign pc_rst = RESETf;
    assign pc_out_inc = pc_out + 32'd4;
    assign pc_write = ~(stallIF || ic_stall || dc_stall);

    assign fetch_is_branch = (rd[6:0] == 7'b1100011);
    assign fetch_is_jal = (rd[6:0] == 7'b1101111);
    assign fetch_is_jalr = (rd[6:0] == 7'b1100111) && (rd[14:12] == 3'b000);
    assign fetch_rd_is_link = (rd[11:7] == 5'd1) || (rd[11:7] == 5'd5);
    assign fetch_rs1_is_link = (rd[19:15] == 5'd1) || (rd[19:15] == 5'd5);
    assign fetch_jal_offset = {{12{rd[31]}}, rd[19:12], rd[20], rd[30:21], 1'b0};
    assign fetch_is_return = fetch_is_jalr &&
                             (rd[11:7] == 5'd0) &&
                             fetch_rs1_is_link &&
                             (rd[31:20] == 12'd0);
    // Do not let a younger direct JAL redirect fetch if an older control-flow
    // instruction is still unresolved in IF/ID or EX1. That keeps prediction
    // from skipping over a still-pending older redirect.
    assign older_control_unresolved_if =
        (if_id.valid &&
         ((if_id.ir[6:0] == 7'b1100011) ||
          (if_id.ir[6:0] == 7'b1101111) ||
          ((if_id.ir[6:0] == 7'b1100111) && (if_id.ir[14:12] == 3'b000)))) ||
        (id_ex.valid &&
         (is_branch_ex1 || is_jal_ex1 || is_jalr_ex1 ||
          id_ex.trap_taken || id_ex.mret || id_ex.fence_i));

    // The front end keeps the policy logic local, but the BHT/BTB/RAS storage
    // and training state live in their own module so they can evolve
    // independently of the main pipeline.
    BranchPredictor #(
        .BHT_ENTRIES(BHT_ENTRIES),
        .BTB_ENTRIES(BTB_ENTRIES),
        .RAS_DEPTH(RAS_DEPTH)
    ) OTTER_BRANCH_PREDICTOR (
        .clk(CLK),
        .rst(RESET),
        .fetch_pc(pc_out),
        .bht_taken(bht_taken_if),
        .btb_hit(btb_hit_if),
        .btb_target(btb_target_if),
        .ras_valid(ras_valid),
        .ras_top(ras_top),
        .train_enable(~dc_stall),
        .branch_update_valid(is_branch_ex1),
        .branch_taken(branch_redirect_ex1),
        .branch_pc(id_ex.pc),
        .btb_update_valid((is_branch_ex1 && branch_redirect_ex1) || is_jal_ex1 || is_jalr_ex1),
        .btb_update_pc(id_ex.pc),
        .btb_update_target(branch_redirect_target_ex1),
        .ras_pop(is_return_ex1),
        .ras_push(is_call_ex1),
        .ras_push_addr(id_ex.pc_4)
    );

    always_comb begin
        predicted_taken_if = 1'b0;
        predicted_target_if = pc_out_inc;

        if (~ic_stall && ~stallIF && ~dc_stall) begin
            // Direct JAL can be predicted from the fetch packet alone. Returns
            // use the RAS, and all other dynamic targets come from the BTB.
            if (fetch_is_jal && ~older_control_unresolved_if) begin
                predicted_taken_if = 1'b1;
                predicted_target_if = pc_out + fetch_jal_offset;
            end else if (fetch_is_return && ras_valid) begin
                predicted_taken_if = 1'b1;
                predicted_target_if = ras_top;
            end else if (btb_hit_if) begin
                if (fetch_is_jalr) begin
                    predicted_taken_if = 1'b1;
                    predicted_target_if = btb_target_if;
                end else if (fetch_is_branch && bht_taken_if) begin
                    predicted_taken_if = 1'b1;
                    predicted_target_if = btb_target_if;
                end
            end
        end
    end

    // Redirects from EX1 always beat speculative fetch. If EX1 resolves while
    // the PC is frozen, hold the redirect until the front end can consume it.
    always_comb begin
        pc_next = pc_out_inc;

        if (redirect_valid_ex1)
            pc_next = redirect_target_ex1;
        else if (redirect_pending_valid)
            pc_next = redirect_pending_target;
        else if (predicted_taken_if)
            pc_next = predicted_target_if;
    end

    PC_REG OTTER_PC(
        .CLK(CLK),
        .RST(pc_rst),
        .D(pc_write),
        .IN(pc_next),
        .OUT(pc_out)
    );

    always_ff @(posedge CLK) begin
        if (RESET) begin
            redirect_pending_valid <= 1'b0;
            redirect_pending_target <= 32'b0;
        end else begin
            if (redirect_valid_ex1 && ~pc_write) begin
                redirect_pending_valid <= 1'b1;
                redirect_pending_target <= redirect_target_ex1;
            end else if (pc_write && redirect_pending_valid) begin
                redirect_pending_valid <= 1'b0;
            end
        end
    end

    assign addr1 = pc_out[15:2];
    assign mem_rden1 = 1'b1;

//////////////////////////////////////////////////////////////////
    // Instruction cache

    imem OTTER_IMEM(
        .CLK(CLK),
        .a(pc_out),
        .snoop_we(mem_we2_dc),
        .snoop_addr(mem_addr2_dc),
        .snoop_wdata(mem_din2_dc),
        .snoop_size(mem_size_dc),
        .w0(w0),
        .w1(w1),
        .w2(w2),
        .w3(w3),
        .w4(w4),
        .w5(w5),
        .w6(w6),
        .w7(w7)
    );

    imem OTTER_IMEM_PREFETCH(
        .CLK(CLK),
        .a(pc_out + 32'd32),
        .snoop_we(mem_we2_dc),
        .snoop_addr(mem_addr2_dc),
        .snoop_wdata(mem_din2_dc),
        .snoop_size(mem_size_dc),
        .w0(pw0),
        .w1(pw1),
        .w2(pw2),
        .w3(pw3),
        .w4(pw4),
        .w5(pw5),
        .w6(pw6),
        .w7(pw7)
    );

    Cache OTTER_CACHE(
        .PC(pc_out),
        .CLK(CLK),
        .RST(RESET),
        .update(cache_update),
        .invalidate(fence_i_invalidate),
        .w0(w0),
        .w1(w1),
        .w2(w2),
        .w3(w3),
        .w4(w4),
        .w5(w5),
        .w6(w6),
        .w7(w7),
        .pw0(pw0),
        .pw1(pw1),
        .pw2(pw2),
        .pw3(pw3),
        .pw4(pw4),
        .pw5(pw5),
        .pw6(pw6),
        .pw7(pw7),
        .rd(rd),
        .hit(hit),
        .miss(miss),
        .prefetch_hit_event(prefetch_hit_event),
        .prefetch_useless_event(prefetch_useless_event)
    );

    CacheFSM OTTER_CACHE_FSM(
        .hit(hit),
        .miss(miss),
        .CLK(CLK),
        .RST(RESET),
        .update(cache_update),
        .pc_stall(pc_stall_cache)
    );

//////////////////////////////////////////////////////////////////
    // Data cache

    assign storebuf_enqueue_mask = byte_mask_for_req(mem_size, ex_mem.alu_result[1:0]);

    // The MEM stage no longer writes memory directly. Stores first post into
    // the FIFO buffer, while loads query that same buffer before touching the D$.
    StoreBuffer #(
        .DEPTH(STOREBUF_DEPTH)
    ) OTTER_STORE_BUFFER(
        .clk(CLK),
        .rst(RESET),

        .enqueue_valid(ex_mem.valid && ex_mem.memWrite && ~dc_stall),
        .enqueue_addr(ex_mem.alu_result),
        .enqueue_data(ex_mem.rs2),
        .enqueue_mask(storebuf_enqueue_mask),

        .drain_accept(storebuf_drain_accept),

        .query_valid(ex_mem.valid && ex_mem.memRead && l2_cacheability),
        .query_addr(ex_mem.alu_result),
        .query_mask(mem_mask),

        .full(storebuf_full),
        .empty(storebuf_empty),
        .occupancy(storebuf_occupancy),

        .drain_valid(storebuf_drain_valid),
        .drain_addr(storebuf_drain_addr),
        .drain_data(storebuf_drain_data),
        .drain_mask(storebuf_drain_mask),

        .forward_hit(storebuf_forward_hit),
        .forward_conflict(storebuf_forward_conflict),
        .forward_data_word(storebuf_forward_word)
    );

    datacache OTTER_DCACHE(
        .clk(CLK),
        .rst(RESET),

        .loadAddr(ex_mem.alu_result),
        .loadRead(ex_mem.valid && ex_mem.memRead),
        .loadSize(mem_size),
        .loadSign(mem_sign),

        .drainStoreValid(storebuf_drain_accept),
        .drainStoreAddr(storebuf_drain_addr),
        .drainStoreData(storebuf_drain_data),
        .drainStoreMask(storebuf_drain_mask),

        .enable_write(enable_write),
        .select(l2_select),
        .word_data(mem_dout2_mem),
        .last(last),

        .loadRData(rdata),
        .loadHit(l2_hit),
        .loadMiss(l2_miss),
        .loadCacheable(l2_cacheability)
    );

    datacachefsm OTTER_DCACHE_FSM(
        .clk(CLK),
        .rst(RESET),

        .exmemRead(ex_mem.valid && ex_mem.memRead),
        .exmemWrite(ex_mem.valid && ex_mem.memWrite),
        .exmemAddr(ex_mem.alu_result),
        .exmemSize(mem_size),
        .exmemSign(mem_sign),

        .cacheMemReady(l2_cacheability),
        .hit(l2_hit),
        .loadForwardHit(storebuf_forward_hit),
        .loadForwardConflict(storebuf_forward_conflict),

        .storebufFull(storebuf_full),
        .storebufEmpty(storebuf_empty),
        .storebufDrainValid(storebuf_drain_valid),
        .storebufDrainAddr(storebuf_drain_addr),
        .storebufDrainData(storebuf_drain_data),
        .storebufDrainMask(storebuf_drain_mask),

        .stall(dc_ctrl_stall),

        .enable_write(enable_write),
        .select(l2_select),
        .last(last),

        .mem_rden2(mem_rden2_dc),
        .mem_we2(mem_we2_dc),
        .mem_addr2(mem_addr2_dc),
        .mem_din2(mem_din2_dc),
        .mem_size(mem_size_dc),
        .mem_sign(mem_sign_dc),
        .storebufDrainAccept(storebuf_drain_accept),
        .miss_start(dcache_miss_start),
        .busy(dcache_busy),
        .drain_event(storebuf_drain_event)
    );

    // These one-cycle hooks feed both the new perf counters and the optional
    // LSU trace in the testbench.
    assign storebuf_forward_data = format_load_word(storebuf_forward_word, mem_size, mem_sign, ex_mem.alu_result[1:0]);
    assign storebuf_enqueue_event = ex_mem.valid && ex_mem.memWrite && ~dc_stall;
    assign storebuf_forward_event = ex_mem.valid && ex_mem.memRead && storebuf_forward_hit && ~dc_stall;
    assign storebuf_full_stall_event = ex_mem.valid && ex_mem.memWrite && storebuf_full;
    assign storebuf_conflict_stall_event = ex_mem.valid && ex_mem.memRead && storebuf_forward_conflict;
    assign fence_wait_event = fence_i_wait_ex1;

    // Loads prefer forwarded data first, then D$ hits, then the backing memory path.
    assign mem_dout2 = (ex_mem.valid && ex_mem.memRead && storebuf_forward_hit) ? storebuf_forward_data :
                       (l2_cacheability && ex_mem.valid && ex_mem.memRead && l2_hit) ? rdata :
                       mem_dout2_mem;

    Memory OTTER_MEMORY(
        .MEM_CLK(CLK),
        .MEM_RDEN1(1'b0),
        .MEM_RDEN2(mem_rden2_dc),
        .MEM_WE2(mem_we2_dc),
        .MEM_ADDR1(14'd0),
        .MEM_ADDR2(mem_addr2_dc),
        .MEM_DIN2(mem_din2_dc),
        .MEM_SIZE(mem_size_dc),
        .MEM_SIGN(mem_sign_dc),
        .IO_IN(IOBUS_IN),
        .IO_WR(IOBUS_WR),
        .MEM_DOUT1(ir_fetch),
        .MEM_DOUT2(mem_dout2_mem)
    );

//////////////////////////////////////////////////////////////////
    // CSR file

    CSR_FILE OTTER_CSR_FILE(
        .CLK(CLK),
        .RST(RESET),
        .read_addr(if_id.ir[31:20]),
        .read_data(csr_rdata_id),
        .access_write_attempt(csr_write_attempt_id),
        .access_illegal(csr_access_illegal_id),
        .write_en(mem_wb.valid && mem_wb.csr_write & ~dc_stall),
        .write_addr(mem_wb.csr_addr),
        .write_data(mem_wb.csr_wdata),
        .trap_en(trap_commit_ex1),
        .trap_pc(id_ex.pc),
        .trap_cause(id_ex.trap_cause),
        .trap_tval(id_ex.trap_tval),
        .mret_en(mret_commit_ex1),
        .retire_event(retire_event_wb),
        .branch_flush_event(branch_flush_event_ex1),
        .load_use_stall_event(loadUseStall_hz),
        .icache_miss_event(cache_update),
        .dcache_miss_event(dcache_miss_start),
        .prefetch_hit_event(prefetch_hit_event),
        .prefetch_useless_event(prefetch_useless_event),
        .trap_event(trap_commit_ex1),
        .mext_busy_event(mext_busy_event),
        .mext_stall_event(1'b0),
        .storebuf_enqueue_event(storebuf_enqueue_event),
        .storebuf_full_stall_event(storebuf_full_stall_event),
        .store_to_load_forward_event(storebuf_forward_event),
        .store_conflict_stall_event(storebuf_conflict_stall_event),
        .dcache_store_drain_event(storebuf_drain_event),
        .fence_wait_event(fence_wait_event),
        .mtvec(mtvec_csr),
        .mepc(mepc_csr)
    );

//////////////////////////////////////////////////////////////////
    // Hazard unit

    Hazard OTTER_HAZARD(
        .valid_if_id(if_id.valid),
        .opcode_if_id(if_id.ir[6:0]),
        .funct3_if_id(if_id.ir[14:12]),
        .rs1_if_id(if_id.ir[19:15]),
        .rs2_if_id(if_id.ir[24:20]),
        .csrRead_if_id(csr_read_if_id),
        .csrAddr_if_id(csr_addr_hazard_id),
        .machineCtrl_if_id(machine_ctrl_hazard_id),

        .valid_id_ex(id_ex.valid),
        .rs1_id_ex(id_ex.ir[19:15]),
        .rs2_id_ex(id_ex.ir[24:20]),
        .rd_id_ex(id_ex.ir[11:7]),
        .regWrite_id_ex(id_ex.regWrite),
        .memRead_id_ex(id_ex.memRead),
        .csrWrite_id_ex(id_ex.csr_en),
        .csrAddr_id_ex(id_ex.csr_addr),

        .valid_ex1_ex2(ex1_ex2.valid),
        .rd_ex1_ex2(ex1_ex2.ir[11:7]),
        .regWrite_ex1_ex2(ex1_ex2.regWrite),
        .memRead_ex1_ex2(ex1_ex2.memRead),
        .csrWrite_ex1_ex2(ex1_ex2.csr_write),
        .csrAddr_ex1_ex2(ex1_ex2.csr_addr),

        .valid_ex_mem(ex_mem.valid),
        .rd_ex_mem(ex_mem.ir[11:7]),
        .regWrite_ex_mem(ex_mem.regWrite),
        .memRead_ex_mem(ex_mem.memRead),
        .csrWrite_ex_mem(ex_mem.csr_write),
        .csrAddr_ex_mem(ex_mem.csr_addr),

        .valid_mem_wb(mem_wb.valid),
        .rd_mem_wb(mem_wb.ir[11:7]),
        .regWrite_mem_wb(mem_wb.regWrite),
        .csrWrite_mem_wb(mem_wb.csr_write),
        .csrAddr_mem_wb(mem_wb.csr_addr),

        .stallIF(stallIF_hz),
        .stallID(stallID_hz),
        .flushEX(flushEX_hz),
        .loadUseStall(loadUseStall_hz),
        .forwardA_ex1(forwardA_ex1),
        .forwardB_ex1(forwardB_ex1)
    );

//////////////////////////////////////////////////////////////////
    // IF/ID register
    // Flushes and cache misses clear the slot into an explicit bubble, while
    // decode-side stalls simply preserve the current instruction and its
    // prediction metadata.

    always_ff @(posedge CLK) begin
        if (RESET) begin
            if_id <= '0;
        end else if (dc_stall) begin
            if_id <= if_id;
        end else if (flushID) begin
            if_id <= '0;
        end else if (stallID) begin
            if_id <= if_id;
        end else if (ic_stall) begin
            if_id <= '0;
        end else begin
            if_id <= '0;
            if_id.valid <= 1'b1;
            if_id.pc <= pc_out;
            if_id.pc_4 <= pc_out_inc;
            if_id.ir <= rd;
            if_id.predicted_taken <= predicted_taken_if;
            if_id.predicted_target <= predicted_target_if;
        end
    end

//////////////////////////////////////////////////////////////////
    // ID stage

    assign id_rs1 = if_id.ir[19:15];
    assign id_rs2 = if_id.ir[24:20];

    REG_FILE OTTER_REG_FILE(
        .CLK(CLK),
        .EN(mem_wb.valid && mem_wb.regWrite & ~dc_stall),
        .ADR1(id_rs1),
        .ADR2(id_rs2),
        .WA(mem_wb.ir[11:7]),
        .WD(wd),
        .RS1(rs1_val),
        .RS2(rs2_val)
    );

    CU_DCDR OTTER_CU_DCDR(
        .clk(CLK),
        .IR_30(if_id.ir[30]),
        .IR_OPCODE(if_id.ir[6:0]),
        .IR_FUNCT(if_id.ir[14:12]),
        .IR_FUNCT7(if_id.ir[31:25]),
        .rst(RESET),
        .reset(RESETf),
        .ALU_SRCA(alu_src_a_de),
        .ALU_SRCB(alu_src_b_de),
        .ALU_FUN(alu_fun_de),
        .RF_WR_SEL(rf_wr_sel_de),
        .MEM_WR_EN2(mem_we2),
        .MEM_RD_EN2(mem_rden2),
        .REGWRITE(reg_wr_wb),
        .CSR_EN(csr_en_de),
        .CSR_USE_IMM(csr_use_imm_de),
        .CSR_CMD(csr_cmd_de),
        .LEGAL_INSTR(legal_instr_de)
    );

    assign instr_present_id = if_id.valid;
    assign ecall_id = instr_present_id &&
                      (if_id.ir[6:0] == 7'b1110011) &&
                      (if_id.ir[14:12] == 3'b000) &&
                      (if_id.ir[31:20] == 12'h000);
    assign ebreak_id = instr_present_id &&
                       (if_id.ir[6:0] == 7'b1110011) &&
                       (if_id.ir[14:12] == 3'b000) &&
                       (if_id.ir[31:20] == 12'h001);
    assign mret_id = instr_present_id &&
                     (if_id.ir[6:0] == 7'b1110011) &&
                     (if_id.ir[14:12] == 3'b000) &&
                     (if_id.ir[31:20] == 12'h302);
    assign fence_i_id = instr_present_id &&
                        (if_id.ir[6:0] == 7'b0001111) &&
                        (if_id.ir[14:12] == 3'b001);

    assign csr_write_attempt_id = instr_present_id && csr_en_de &&
                                  ((csr_cmd_de == 2'b01) ||
                                   (if_id.ir[19:15] != 5'd0));

    assign illegal_instr_id = instr_present_id &&
                              (~legal_instr_de ||
                               (csr_en_de && csr_access_illegal_id) ||
                               ((if_id.ir[6:0] == 7'b1110011) &&
                                (if_id.ir[14:12] == 3'b000) &&
                                ~(ecall_id || ebreak_id || mret_id)));

    assign trap_taken_id = illegal_instr_id || ecall_id || ebreak_id;
    assign trap_cause_id = illegal_instr_id ? MCAUSE_ILLEGAL_INSTR :
                           ebreak_id ? MCAUSE_BREAKPOINT :
                           MCAUSE_ECALL_MMODE;
    assign trap_tval_id = illegal_instr_id ? if_id.ir : 32'b0;

    assign csr_read_if_id = instr_present_id && csr_en_de;
    assign csr_addr_hazard_id = if_id.ir[31:20];
    assign machine_ctrl_hazard_id = trap_taken_id || mret_id;

//////////////////////////////////////////////////////////////////
    // ID/EX1 register
    // This is the main decode-to-execute handoff. Control, operand, CSR, and
    // prediction metadata all advance together so EX1 has everything needed to
    // resolve dataflow and control-flow in one place.

    always_ff @(posedge CLK) begin
        if (RESET) begin
            id_ex <= '0;
        end else if (dc_stall) begin
            id_ex <= id_ex;
        end else if (stallEX1) begin
            id_ex <= id_ex;
        end else if (flushEX) begin
            id_ex <= '0;
        end else begin
            id_ex <= '0;
            if (if_id.valid) begin
                id_ex.valid <= 1'b1;
                id_ex.predicted_taken <= if_id.predicted_taken;
                id_ex.predicted_target <= if_id.predicted_target;
                id_ex.pc <= if_id.pc;
                id_ex.pc_4 <= if_id.pc_4;
                id_ex.ir <= if_id.ir;

                id_ex.rs1 <= rs1_val;
                id_ex.rs2 <= rs2_val;

                id_ex.alu_src_a <= alu_src_a_de;
                id_ex.alu_src_b <= alu_src_b_de;
                id_ex.alu_fun <= alu_fun_de;

                id_ex.rf_wr_sel <= rf_wr_sel_de;
                id_ex.memWrite <= mem_we2;
                id_ex.memRead <= mem_rden2;
                id_ex.regWrite <= reg_wr_wb;

                id_ex.csr_en <= csr_en_de;
                id_ex.csr_use_imm <= csr_use_imm_de;
                id_ex.csr_cmd <= csr_cmd_de;
                id_ex.csr_addr <= if_id.ir[31:20];
                id_ex.csr_rdata <= csr_rdata_id;
                id_ex.csr_write <= 1'b0;
                id_ex.csr_wdata <= 32'b0;

                id_ex.trap_taken <= trap_taken_id;
                id_ex.mret <= mret_id;
                id_ex.fence_i <= fence_i_id;
                id_ex.trap_cause <= trap_cause_id;
                id_ex.trap_tval <= trap_tval_id;
            end
        end
    end

//////////////////////////////////////////////////////////////////
    // EX1 stage
    // All operand-consuming work now converges here: ALU execution, branch/jump
    // resolution, CSR write-data formation, trap/mret/fence.i control, and the
    // bypass network that feeds them.

    ImmediateGenerator OTTER_IMGEN(
        .IR(id_ex.ir[31:7]),
        .U_TYPE(Utype),
        .I_TYPE(Itype),
        .S_TYPE(Stype),
        .B_TYPE(Btype),
        .J_TYPE(Jtype)
    );

    assign ex1_ex2_fwd_data = (ex1_ex2.rf_wr_sel == 2'b00) ? ex1_ex2.pc_4 : ex1_ex2.alu_result;
    assign ex_mem_fwd_data = (ex_mem.rf_wr_sel == 2'b00) ? ex_mem.pc_4 :
                             (ex_mem.rf_wr_sel == 2'b10) ? mem_dout2 :
                             ex_mem.alu_result;

    FourMux OTTER_FWD_MUXA(
        .SEL(forwardA_ex1),
        .ZERO(id_ex.rs1),
        .ONE(wd),
        .TWO(ex_mem_fwd_data),
        .THREE(ex1_ex2_fwd_data),
        .OUT(rs1f)
    );

    FourMux OTTER_FWD_MUXB(
        .SEL(forwardB_ex1),
        .ZERO(id_ex.rs2),
        .ONE(wd),
        .TWO(ex_mem_fwd_data),
        .THREE(ex1_ex2_fwd_data),
        .OUT(rs2f)
    );

    TwoMux OTTER_ALU_MUXA2(
        .ALU_SRC_A(id_ex.alu_src_a),
        .RS1(rs1f),
        .U_TYPE(Utype),
        .SRC_A(aluA)
    );

    FourMux OTTER_ALU_MUXB(
        .SEL(id_ex.alu_src_b),
        .ZERO(rs2f),
        .ONE(Itype),
        .TWO(Stype),
        .THREE(id_ex.pc),
        .OUT(aluB)
    );

    ALU OTTER_ALU(
        .SRC_A(aluA),
        .SRC_B(aluB),
        .ALU_FUN(id_ex.alu_fun),
        .RESULT(alu_result_ex1)
    );

    BranchGenerator OTTER_BRANCH_GEN_EX1(
        .J(Jtype),
        .B(Btype),
        .I(Itype),
        .PC(id_ex.pc),
        .rs1(rs1f),
        .rs2(rs2f),
        .IR_OPCODE(id_ex.ir[6:0]),
        .IR_FUNCT(id_ex.ir[14:12]),
        .branch(branch_tgt_ex1),
        .jalr(jalr_tgt_ex1),
        .jal(jal_tgt_ex1),
        .pcsource(pc_source_branch_ex1)
    );

    assign csr_src_ex1 = id_ex.csr_use_imm ? {27'd0, id_ex.ir[19:15]} : rs1f;
    assign csr_wdata_ex1 = (id_ex.csr_cmd == 2'b01) ? csr_src_ex1 :
                           (id_ex.csr_cmd == 2'b10) ? (id_ex.csr_rdata | csr_src_ex1) :
                           (id_ex.csr_cmd == 2'b11) ? (id_ex.csr_rdata & ~csr_src_ex1) :
                           id_ex.csr_rdata;
    assign csr_write_ex1 = id_ex.valid && id_ex.csr_en &&
                           ((id_ex.csr_cmd == 2'b01) || (csr_src_ex1 != 32'b0));
    assign exec_result_ex1 = id_ex.csr_en ? id_ex.csr_rdata : alu_result_ex1;

    assign is_branch_ex1 = id_ex.valid && (id_ex.ir[6:0] == 7'b1100011);
    assign is_jal_ex1 = id_ex.valid && (id_ex.ir[6:0] == 7'b1101111);
    assign is_jalr_ex1 = id_ex.valid &&
                         (id_ex.ir[6:0] == 7'b1100111) &&
                         (id_ex.ir[14:12] == 3'b000);
    assign ex1_rd_is_link = (id_ex.ir[11:7] == 5'd1) || (id_ex.ir[11:7] == 5'd5);
    assign ex1_rs1_is_link = (id_ex.ir[19:15] == 5'd1) || (id_ex.ir[19:15] == 5'd5);
    assign is_call_ex1 = id_ex.valid &&
                         ((is_jal_ex1 && ex1_rd_is_link) ||
                          (is_jalr_ex1 && ex1_rd_is_link));
    assign is_return_ex1 = id_ex.valid && is_jalr_ex1 &&
                           (id_ex.ir[11:7] == 5'd0) &&
                           ex1_rs1_is_link &&
                           (id_ex.ir[31:20] == 12'd0);

    assign branch_redirect_ex1 = (pc_source_branch_ex1 != 3'b000);
    assign branch_redirect_target_ex1 = (pc_source_branch_ex1 == 3'b001) ? jalr_tgt_ex1 :
                                        (pc_source_branch_ex1 == 3'b010) ? branch_tgt_ex1 :
                                        (pc_source_branch_ex1 == 3'b011) ? jal_tgt_ex1 :
                                        id_ex.pc_4;

    // Hold branch resolution off while the data side is stalled so we never
    // compare predictions against transient load-miss timing.
    assign branch_mispredict_ex1 = id_ex.valid && ~dc_stall &&
                                   (is_branch_ex1 || is_jal_ex1 || is_jalr_ex1) &&
                                   ((id_ex.predicted_taken != branch_redirect_ex1) ||
                                    (branch_redirect_ex1 &&
                                     (id_ex.predicted_target != branch_redirect_target_ex1)));

    assign trap_commit_ex1 = id_ex.valid && id_ex.trap_taken && ~dc_stall;
    assign mret_commit_ex1 = id_ex.valid && id_ex.mret && ~dc_stall;

    // fence.i waits in EX1 until older memory traffic drains, then issues a
    // front-end invalidate and redirects fetch to the architectural fallthrough.
    assign fence_i_wait_ex1 = id_ex.valid && id_ex.fence_i &&
                              ((ex1_ex2.valid && (ex1_ex2.memRead || ex1_ex2.memWrite)) ||
                               (ex_mem.valid && (ex_mem.memRead || ex_mem.memWrite)) ||
                               dcache_busy || dc_stall);
    assign fence_i_complete_ex1 = id_ex.valid && id_ex.fence_i &&
                                  ~fence_i_wait_ex1 && ~dc_stall;
    assign fence_i_invalidate = fence_i_complete_ex1;

    assign control_kill_ex1 = trap_commit_ex1 || mret_commit_ex1 || fence_i_complete_ex1;
    assign redirect_valid_ex1 = trap_commit_ex1 || mret_commit_ex1 ||
                                fence_i_complete_ex1 || branch_mispredict_ex1;
    assign redirect_target_ex1 = trap_commit_ex1 ? mtvec_csr :
                                 mret_commit_ex1 ? mepc_csr :
                                 fence_i_complete_ex1 ? id_ex.pc_4 :
                                 branch_redirect_ex1 ? branch_redirect_target_ex1 :
                                 id_ex.pc_4;

    // Preserve the original debug-style PC source visibility, but suppress it
    // while the data side is stalled so it only reflects committed EX1 control.
    assign pc_source_id = dc_stall ? 3'b000 :
                          trap_commit_ex1 ? 3'b100 :
                          mret_commit_ex1 ? 3'b101 :
                          fence_i_complete_ex1 ? 3'b110 :
                          pc_source_branch_ex1;

    assign branch_flush_event_ex1 = branch_mispredict_ex1 && ~dc_stall;

    assign mext_busy_event = id_ex.valid && ~dc_stall &&
                             (id_ex.ir[6:0] == 7'b0110011) &&
                             (id_ex.ir[31:25] == 7'b0000001);

//////////////////////////////////////////////////////////////////
    // EX1/EX2 register
    // Control-only instructions are killed after EX1 because they resolve
    // architecturally there; everything else continues into the back half of
    // the six-stage pipe.

    always_ff @(posedge CLK) begin
        if (RESET) begin
            ex1_ex2 <= '0;
        end else if (dc_stall) begin
            ex1_ex2 <= ex1_ex2;
        end else begin
            ex1_ex2 <= '0;
            if (id_ex.valid && ~stallEX1 && ~control_kill_ex1) begin
                ex1_ex2.valid <= 1'b1;
                ex1_ex2.pc <= id_ex.pc;
                ex1_ex2.pc_4 <= id_ex.pc_4;
                ex1_ex2.ir <= id_ex.ir;

                ex1_ex2.rs2 <= rs2f;
                ex1_ex2.alu_result <= exec_result_ex1;

                ex1_ex2.rf_wr_sel <= id_ex.rf_wr_sel;
                ex1_ex2.regWrite <= id_ex.regWrite;
                ex1_ex2.memRead <= id_ex.memRead;
                ex1_ex2.memWrite <= id_ex.memWrite;

                ex1_ex2.csr_en <= id_ex.csr_en;
                ex1_ex2.csr_use_imm <= id_ex.csr_use_imm;
                ex1_ex2.csr_cmd <= id_ex.csr_cmd;
                ex1_ex2.csr_addr <= id_ex.csr_addr;
                ex1_ex2.csr_rdata <= id_ex.csr_rdata;
                ex1_ex2.csr_write <= csr_write_ex1;
                ex1_ex2.csr_wdata <= csr_wdata_ex1;
            end
        end
    end

//////////////////////////////////////////////////////////////////
    // EX2/MEM register
    // EX2 is intentionally a thin timing split. It keeps the pipe in order
    // while giving the execute/memory boundary its own registered stage.

    always_ff @(posedge CLK) begin
        if (RESET) begin
            ex_mem <= '0;
        end else if (dc_stall) begin
            ex_mem <= ex_mem;
        end else begin
            ex_mem <= '0;
            if (ex1_ex2.valid) begin
                ex_mem.valid <= 1'b1;
                ex_mem.pc <= ex1_ex2.pc;
                ex_mem.pc_4 <= ex1_ex2.pc_4;
                ex_mem.ir <= ex1_ex2.ir;

                ex_mem.rs2 <= ex1_ex2.rs2;
                ex_mem.alu_result <= ex1_ex2.alu_result;

                ex_mem.rf_wr_sel <= ex1_ex2.rf_wr_sel;
                ex_mem.regWrite <= ex1_ex2.regWrite;
                ex_mem.memRead <= ex1_ex2.memRead;
                ex_mem.memWrite <= ex1_ex2.memWrite;

                ex_mem.csr_en <= ex1_ex2.csr_en;
                ex_mem.csr_use_imm <= ex1_ex2.csr_use_imm;
                ex_mem.csr_cmd <= ex1_ex2.csr_cmd;
                ex_mem.csr_addr <= ex1_ex2.csr_addr;
                ex_mem.csr_rdata <= ex1_ex2.csr_rdata;
                ex_mem.csr_write <= ex1_ex2.csr_write;
                ex_mem.csr_wdata <= ex1_ex2.csr_wdata;
            end
        end
    end

//////////////////////////////////////////////////////////////////
    // MEM stage

    assign mem_sign = ex_mem.ir[14];
    assign mem_size = ex_mem.ir[13:12];
    assign mem_mask = byte_mask_for_req(mem_size, ex_mem.alu_result[1:0]);

    assign IOBUS_OUT = mem_din2_dc;
    assign IOBUS_ADDR = mem_addr2_dc;

//////////////////////////////////////////////////////////////////
    // MEM/WB register
    // WB is the architectural commit point for register and CSR writes, so the
    // last stage holds the finalized memory/ALU result bundle.

    always_ff @(posedge CLK) begin
        if (RESET) begin
            mem_wb <= '0;
        end else if (dc_stall) begin
            mem_wb <= mem_wb;
        end else begin
            mem_wb <= '0;
            if (ex_mem.valid) begin
                mem_wb.valid <= 1'b1;
                mem_wb.pc <= ex_mem.pc;
                mem_wb.pc_4 <= ex_mem.pc_4;
                mem_wb.ir <= ex_mem.ir;

                mem_wb.alu_result <= ex_mem.alu_result;
                mem_wb.mem_data <= mem_dout2;

                mem_wb.rf_wr_sel <= ex_mem.rf_wr_sel;
                mem_wb.regWrite <= ex_mem.regWrite;

                mem_wb.csr_en <= ex_mem.csr_en;
                mem_wb.csr_use_imm <= ex_mem.csr_use_imm;
                mem_wb.csr_cmd <= ex_mem.csr_cmd;
                mem_wb.csr_addr <= ex_mem.csr_addr;
                mem_wb.csr_rdata <= ex_mem.csr_rdata;
                mem_wb.csr_write <= ex_mem.csr_write;
                mem_wb.csr_wdata <= ex_mem.csr_wdata;
            end
        end
    end

//////////////////////////////////////////////////////////////////
    // WB stage

    FourMux OTTER_WB_MUX(
        .SEL(mem_wb.rf_wr_sel),
        .ZERO(mem_wb.pc_4),
        .ONE(32'b0),
        .TWO(mem_wb.mem_data),
        .THREE(mem_wb.alu_result),
        .OUT(wd)
    );

    assign retire_event_wb = ~RESET && ~dc_stall && mem_wb.valid;

endmodule
// i love cpe333
