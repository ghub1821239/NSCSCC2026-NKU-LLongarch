`include "csr_def.vh"
`ifdef SCHOOL_OOO
import ooo_contract::*;
`endif
module mycpu_core #(
    parameter  TLBNUM = 16,
    parameter  ISSUE  = 2
)(
    input  wire                clk,
    input  wire                resetn,
    // inst sram interface [handshake]
    output wire                inst_sram_req,
    output wire                inst_sram_wr, // 1表示write 0表示read
    output wire [ 3:0]         inst_sram_wstrb,// wstrb 对应原始数据的字节写使能
    output wire [ 1:0]         inst_sram_size,
    output wire [31:0]         inst_sram_addr,// 
    output wire [31:0]         inst_sram_wdata,
    input  wire [127:0]        inst_sram_rdata,
    input  wire                inst_sram_addr_ok,
    input  wire                inst_sram_data_ok,
    output wire                inst_uncache_valid,
    output wire                inst_uncache_wr,
    // data sram interface
    output wire                data_sram_req,
    output wire                data_sram_wr, // 1表示write 0表示read
    output wire [ 3:0]         data_sram_wstrb,// wstrb 对应原始数据的字节写使能
    output wire [ 1:0]         data_sram_size,//
    output wire [31:0]         data_sram_addr,// 
    output wire [31:0]         data_sram_wdata,
    input  wire                data_sram_addr_ok,
    input  wire                data_sram_data_ok,
    input  wire [31:0]         data_sram_rdata,
    output wire                data_uncache_valid,
    output wire                data_uncache_wr,
    //cache_code
    output wire                cacop_valid,
    output wire [4:0]          cache_code,
    input  wire                cacop_done,
    // trace debug interface
    output wire [31:0]         debug_wb_pc,
    output wire [ 3:0]         debug_wb_rf_we,
    output wire [ 4:0]         debug_wb_rf_wnum,
    output wire [31:0]         debug_wb_rf_wdata,
    output wire [ISSUE-1:0]    debug_commit_valid,
    output wire [ISSUE-1:0]    debug_commit_exception,
    output wire [5:0]          debug_commit_ecode,
    output wire [8:0]          debug_commit_esubcode,
    output wire [ISSUE*32-1:0] debug_commit_pc,
    output wire [ISSUE*4-1:0]  debug_commit_rf_wen,
    output wire [ISSUE*5-1:0]  debug_commit_rf_wnum,
    output wire [ISSUE*32-1:0] debug_commit_rf_wdata,
    //硬件中断输入
    input  wire [ 7:0]         hw_int_in
);
//------------------------{5-stage pipeline control signals define}begin-------------------------//
// Select the private platform profile once for all existing pipeline stages.
localparam bit SCHOOL_RAM_PROFILE =
`ifndef MIPS_TEACHING
    1'b0;
`elsif SCHOOL_OOO
`ifdef SCHOOL_CACHED_RAM
    1'b1;
`else
    1'b0;
`endif
`else
    1'b0;
`endif
wire  valid_in;
wire  preIF1_preIF2_valid;
wire  preIF2_IF_valid;
wire  IF_ID_valid;
wire  ID_EXE1_valid;
wire  EXE1_EXE2_valid;
wire  EXE2_MEM_valid;
wire  MEM_WB_valid;

wire  preIF1_allow_in;
wire  preIF2_allow_in;
wire  IF_allow_in;
wire  ID_allow_in;
wire  EXE1_allow_in;
wire  EXE2_allow_in;
wire  MEM_allow_in;
wire  WB_allow_in;

wire  preIF1_valid;
wire  preIF2_valid;
wire  IF_valid;
wire  ID_valid;
wire  EXE1_valid;
wire  EXE2_valid;
wire  MEM_valid;
wire  WB_valid;

wire  preIF1_ready_go;
wire  preIF2_ready_go;
wire  IF_ready_go;
wire  ID_ready_go;
wire  EXE1_ready_go;
wire  EXE2_ready_go;
wire  MEM_ready_go;
wire  WB_ready_go;
//------------------------{5-stage pipeline control signals define}end-------------------------//

//------------------------{5-stage pipeline control signals assignment}begin-------------------------//
wire    ID_can_accept_IF;
wire    EXE2_MEM_fire;

assign  preIF1_allow_in     = !preIF1_valid || (preIF2_allow_in && preIF1_ready_go);
assign  preIF2_allow_in     = !preIF2_valid || (IF_allow_in && preIF2_ready_go);
assign  IF_allow_in         = !IF_valid || (ID_allow_in && ID_can_accept_IF && IF_ready_go);
`ifdef SCHOOL_OOO
assign ID_allow_in = ID_can_accept_IF;
`else
assign  ID_allow_in         = !ID_valid || (EXE1_allow_in && ID_ready_go);
`endif
assign  EXE1_allow_in       = !EXE1_valid || (EXE2_allow_in && EXE1_ready_go);
assign  EXE2_allow_in       = !EXE2_valid || (MEM_allow_in && EXE2_ready_go);
assign  MEM_allow_in        = !MEM_valid || (WB_allow_in && MEM_ready_go);
`ifdef SCHOOL_OOO
assign WB_allow_in = !WB_valid || (WB_ready_go && (!ooo_complete_valid || ooo_source_ready[0]));
`else
assign  WB_allow_in         = !WB_valid || (WB_ready_go);
`endif

`ifdef SCHOOL_OOO
assign valid_in = !ooo_fault_halted && !ooo_head_fault;
`else
assign  valid_in            = 1'b1;
`endif
assign  preIF1_preIF2_valid = preIF1_valid & preIF1_ready_go;
assign  preIF2_IF_valid     = preIF2_valid & preIF2_ready_go;
assign  IF_ID_valid         = IF_valid & IF_ready_go;
`ifdef SCHOOL_OOO
`ifdef SCHOOL_WIDE
assign ID_EXE1_valid = ooo_issue_valid[0];
`else
assign ID_EXE1_valid = ooo_pick_valid && ooo_start_ready[0];
`endif
`else
assign  ID_EXE1_valid       = ID_valid & ID_ready_go;
`endif
assign  EXE1_EXE2_valid     = EXE1_valid & EXE1_ready_go & ~EXE1_need_cancel;
`ifdef SCHOOL_OOO
// An accepted LW belongs to its reserved completion slot, not legacy MEM/WB.
assign  EXE2_MEM_valid      = EXE2_valid && EXE2_MEM_fire && !ooo_exe2_load && !ooo_exe2_store;
`else
assign  EXE2_MEM_valid      = EXE2_valid & EXE2_MEM_fire;
`endif
assign  MEM_WB_valid        = MEM_valid & MEM_ready_go;
//------------------------{5-stage pipeline control signals assignment}end-------------------------//

//------------------------{regfile}begin-------------------------//
wire [4:0]  rf_raddr1[ISSUE - 1 : 0];
wire [4:0]  rf_raddr2[ISSUE - 1 : 0];
wire [2:0]  rf_raddr1_slot0_bank1;
wire [2:0]  rf_raddr1_slot0_bank2;
wire [2:0]  rf_raddr1_slot0_bank3;
wire [2:0]  rf_raddr2_slot0_bank1;
wire [2:0]  rf_raddr2_slot0_bank2;
wire [2:0]  rf_raddr2_slot0_bank3;
wire [4:0]  rf_waddr [ISSUE - 1 : 0];

wire [31:0] rf_rdata1[ISSUE - 1 : 0];
wire [31:0] rf_rdata2[ISSUE - 1 : 0];
wire [31:0] rf_wdata [ISSUE - 1 : 0];

wire        rf_we    [ISSUE - 1 : 0];

`ifdef SCHOOL_OOO
// The existing execution pipeline supplies results. Tags advance on the exact
// same transfers as its data, including bubbles and downstream backpressure.
wire [1:0] ooo_dispatch_count, ooo_dispatch_take, ooo_commit_count;
candidate_t ooo_dispatch[0:2];
allocation_t ooo_allocation[0:2];
allocation_t ooo_pick_id;
wire [4:0] ooo_iq_free, ooo_head_rob;
wire [63:0] ooo_phys_ready;
wire ooo_pick_valid, ooo_pick_load, ooo_exe2_load, ooo_load_mmio_blocked;
wire ooo_dispatch_store, ooo_pick_store, ooo_exe2_store, ooo_store_permitted;
wire [2:0] ooo_pick_lsq;
wire ooo_agu_req;
wire [31:0] ooo_agu_addr, ooo_agu_wdata;
wire [3:0] ooo_agu_wstrb;
wire [1:0] ooo_agu_size;
wire [7:0] ooo_load_fault_code;
wire [31:0] ooo_load_vaddr;
wire ooo_recovery_accept;
recovery_t ooo_recovery_event;
reg ooo_fault_halted;

    typedef struct packed {
        logic is_branch;
        logic [2:0] cmp;
        logic [1:0] kind;
        logic [31:0] target, pred_next;
        logic pred_taken, pred_hit;
        logic [7:0] ghr;
        logic fault;
        logic [7:0] code;
        logic [31:0] info;
    } control_t;

control_t ooo_dispatch_ctl, branch_ctl[0:31];
`ifdef SCHOOL_WIDE
school_control_t ooo_wide_control[0:2];
wire [2:0] preIF1_wide_count, preIF2_wide_count, ooo_if_count;
wire [155:0] ooo_if_packet[0:3];
`endif
reg [31:0] ooo_side_live, branch_resolved, branch_pending, branch_outcome;
reg [31:0] branch_successor[0:31];
wire ooo_recovery_busy, ooo_recovery_done;
wire ooo_branch_taken;
wire [31:0] ooo_branch_next;
wire [4:0] recovery_age = ooo_recovery_event.rob - ooo_head_rob;
function automatic logic keep_row(input logic [4:0] rob, head, boundary, input logic head_fault);
    logic [4:0] distance;
    begin
        distance = rob - head;
        keep_row = !head_fault && distance <= boundary;
    end
endfunction
wire ooo_head_fault = ooo_recovery_accept && ooo_recovery_event.exception;
`ifdef SCHOOL_WIDE
// The uncached teaching profile has no instruction-cache invalidation protocol.
// Serialize its Store boundaries before any younger instruction is renamed,
// then refetch after the committed write has actually responded. The cached
// RAM profile keeps its existing behavior; this is not I-cache coherence.
reg ooo_store_fetch_wait, ooo_store_fetch_retired;
reg [4:0] ooo_store_fetch_rob;
reg [31:0] ooo_store_fetch_pc;
wire ooo_store_fetch_begin, ooo_store_fetch_resume;
reg ooo_false_hit_fire;
reg [31:0] ooo_false_hit_next;
always @* begin
    ooo_false_hit_fire=0; ooo_false_hit_next=0;
    for(integer d=0; d<3; d=d+1) if(d<int'(ooo_dispatch_take) &&
        !ooo_wide_control[d].is_branch && !ooo_wide_control[d].fault &&
        ooo_wide_control[d].pred_next!=ooo_dispatch[d].pc+32'd4) begin
        ooo_false_hit_fire=1; ooo_false_hit_next=ooo_dispatch[d].pc+32'd4;
    end
end
`else
wire ooo_store_fetch_resume = 1'b0;
wire [31:0] ooo_store_fetch_pc = 32'd0;
wire ooo_false_hit_fire = ooo_dispatch_take != 0 && !ooo_dispatch_ctl.is_branch &&
                          !ooo_dispatch_ctl.fault && ooo_dispatch_ctl.pred_next != ooo_dispatch[0].pc + 32'd4;
wire [31:0] ooo_false_hit_next = ooo_dispatch[0].pc + 32'd4;
`endif
reg ooo_branch_request_valid;
reg [4:0] ooo_branch_request_rob;
// Circular oldest-first order is [head,31], then [0,head). Encode both
// physical ranges with balanced splits instead of 32 rotated serial probes.
function automatic [5:0] branch_first_pending(input logic [31:0] pending_bits);
    logic [15:0] half_bits;
    logic [7:0] quarter_bits;
    logic [3:0] group_bits;
    logic [1:0] pair_bits;
    logic [4:0] row_index;
    begin
        row_index[4] = !(|pending_bits[15:0]);
        half_bits = row_index[4] ? pending_bits[31:16] : pending_bits[15:0];
        row_index[3] = !(|half_bits[7:0]);
        quarter_bits = row_index[3] ? half_bits[15:8] : half_bits[7:0];
        row_index[2] = !(|quarter_bits[3:0]);
        group_bits = row_index[2] ? quarter_bits[7:4] : quarter_bits[3:0];
        row_index[1] = !(|group_bits[1:0]);
        pair_bits = row_index[1] ? group_bits[3:2] : group_bits[1:0];
        row_index[0] = !pair_bits[0];
        branch_first_pending = {(|pending_bits), row_index};
    end
endfunction
wire [31:0] branch_pending_from_head;
generate for(genvar row=0; row<32; row=row+1) begin: branch_priority_range
    assign branch_pending_from_head[row] = branch_pending[row] && (5'(row) >= ooo_head_rob);
end endgenerate
wire [5:0] branch_first_high = branch_first_pending(branch_pending_from_head);
wire [5:0] branch_first_any = branch_first_pending(branch_pending);
always @* begin
    ooo_branch_request_valid = branch_first_any[5];
    ooo_branch_request_rob = !branch_first_any[5] ? 5'd0 :
                             branch_first_high[5] ? branch_first_high[4:0] : branch_first_any[4:0];
end
wire [31:0] branch_retire_block = branch_pending | ~branch_resolved;
wire [4:0] ooo_source_ready, ooo_source_accept;
wire [4:0] ooo_source_valid;
completion_t ooo_source[0:4];
wire [2:0] ooo_complete_valid_bus;
wire [2:0] ooo_complete_park;
wire [2:0] ooo_start_valid_bus;
`ifdef SCHOOL_WIDE
wire [1:0] ooo_fast_pick_valid, ooo_fast_result_valid, ooo_fast_start_ready;
allocation_t ooo_fast_pick_id[0:1], ooo_fast_result_id[0:1];
wire [2:0] ooo_issue_ready, ooo_issue_valid;
wire [2:0] ooo_execute_ready = {ooo_fast_start_ready,EXE1_allow_in};
wire [2:0] ooo_execute_fire = ooo_issue_valid & ooo_execute_ready;
allocation_t ooo_issue_id[0:2];
allocation_t ooo_fast_execute_id[0:1];
wire [18:0] ooo_fast_op[0:1];
wire [31:0] ooo_fast_a[0:1], ooo_fast_b[0:1], ooo_fast_result[0:1];
wire [31:0] ooo_fast_src0[0:1], ooo_fast_src1[0:1];
reg [31:0] ooo_result_value[0:31];
wire [31:0] ooo_retire_value[0:2];
`ifdef SCHOOL_PERF3
localparam integer SCHOOL_RETIRE_WIDTH = 3;
`else
localparam integer SCHOOL_RETIRE_WIDTH = 2;
`endif
`else
localparam integer SCHOOL_RETIRE_WIDTH = 1;
`endif
wire [2:0] ooo_start_ready, ooo_start_accept, ooo_complete_ready, ooo_complete_accept;
wire [4:0] ooo_start_rob[0:2];
wire [5:0] ooo_read_addr[0:5];
wire [31:0] ooo_read_data[0:5];
completion_t ooo_complete[0:2];
retire_t ooo_commit[0:2];
allocation_t tag_exe1, tag_exe2, tag_mem, tag_wb;
wire [4:0] ooo_exe1_rob = tag_exe1.rob;
wire [ISSUE-1:0] ooo_wb_valid;
wire [31:0] ooo_wb_data[ISSUE-1:0];
wire [1:0] ooo_no_forward[ISSUE-1:0];
wire ooo_complete_valid = tag_wb.valid && ooo_wb_valid[0];
wire ooo_branch_resolve_fire = tag_exe1.valid && ooo_side_live[tag_exe1.rob] &&
                               branch_ctl[tag_exe1.rob].is_branch && EXE1_EXE2_valid && EXE2_allow_in;
wire resolve_kept = !ooo_recovery_accept ||
                    keep_row(tag_exe1.rob,ooo_head_rob,recovery_age,ooo_recovery_event.exception);
wire completion_kept = ooo_side_live[tag_wb.rob] && (!ooo_recovery_accept ||
                       keep_row(tag_wb.rob,ooo_head_rob,recovery_age,ooo_recovery_event.exception));
always @(posedge clk) begin
    if (!resetn) begin
        ooo_side_live <= 0;
        branch_resolved <= 0;
        branch_pending <= 0;
        branch_outcome <= 0;
    end else begin
        if (ooo_recovery_accept) begin
            for (integer row=0; row<32; row=row+1) begin
                if (!keep_row(row[4:0],ooo_head_rob,recovery_age,ooo_recovery_event.exception)) begin
                    ooo_side_live[row] <= 0;
                    branch_pending[row] <= 0;
                end
            end
            branch_pending[ooo_recovery_event.rob] <= 0;
        end
        if (ooo_branch_resolve_fire && resolve_kept) begin
            branch_resolved[tag_exe1.rob] <= 1;
            branch_outcome[tag_exe1.rob] <= ooo_branch_taken;
            branch_successor[tag_exe1.rob] <= ooo_branch_next;
        end
        if (ooo_source_accept[0] && completion_kept && branch_ctl[tag_wb.rob].is_branch)
            branch_pending[tag_wb.rob] <= branch_successor[tag_wb.rob] != branch_ctl[tag_wb.rob].pred_next;
        for (integer c=0; c<3; c=c+1)
            if (ooo_commit[c].valid) ooo_side_live[ooo_commit[c].rob] <= 0;
`ifdef SCHOOL_WIDE
        for(integer d=0; d<3; d=d+1) if(d<int'(ooo_dispatch_take)) begin
            branch_ctl[ooo_allocation[d].rob]<=ooo_wide_control[d];
            ooo_side_live[ooo_allocation[d].rob]<=1;
            branch_resolved[ooo_allocation[d].rob]<=0;
            branch_pending[ooo_allocation[d].rob]<=0;
        end
`else
        if (ooo_dispatch_take != 0) begin
            branch_ctl[ooo_allocation[0].rob] <= ooo_dispatch_ctl;
            ooo_side_live[ooo_allocation[0].rob] <= 1;
            branch_resolved[ooo_allocation[0].rob] <= 0;
            branch_pending[ooo_allocation[0].rob] <= 0;
        end
`endif
    end
end

// Program-order memory reservations persist through retirement. Stores prepare
// in their own reserved rows; loads issue only at the head after committed writes drain.
reg [4:0] load_rob_queue[0:7];
reg [2:0] load_head, load_tail;
typedef struct packed {
    logic [4:0] rob;
    logic [31:0] addr, wdata;
    logic [3:0] wstrb;
    logic [1:0] size, mat;
} store_payload_t;
reg [7:0] lsq_is_store, lsq_prepared, lsq_permitted, lsq_load_parked;
reg [3:0] kept_lsq_count;
always @* begin
    kept_lsq_count = 0;
    for (integer offset=0; offset<8; offset=offset+1)
        if (offset < ooo_lsq_count && keep_row(load_rob_queue[3'(load_head+offset[2:0])],
            ooo_head_rob,recovery_age,ooo_recovery_event.exception))
            kept_lsq_count = kept_lsq_count + 1'b1;
end
store_payload_t lsq_store[0:7], fifo_rows[0:3];
reg [1:0] fifo_head, fifo_tail;
reg [2:0] fifo_count;
reg store_sent;
typedef enum logic [1:0] {STORE_IDLE, STORE_ADDRESS, STORE_RESULT} store_state_t;
store_state_t store_state;
allocation_t store_owner_id;
reg [2:0] store_owner_lsq;
reg store_failed;
reg [7:0] store_code;
reg [31:0] store_bad_vaddr;
reg [3:0] ooo_lsq_count;
wire [3:0] ooo_lsq_free = 4'd8 - ooo_lsq_count;
wire [4:0] ooo_oldest_load_rob = load_rob_queue[load_head];
reg load_allocate;
reg [4:0] memory_allocation_rob;
always @* begin
    load_allocate=0; memory_allocation_rob=0;
    // Dispatch admits at most one memory operation, at any prefix position.
    for(integer d=0; d<3; d=d+1) if(d<int'(ooo_dispatch_take) && ooo_dispatch[d].needs_lsq) begin
        load_allocate=1; memory_allocation_rob=ooo_allocation[d].rob;
    end
end
wire load_retire = (ooo_lsq_count != 0) &&
                   ((ooo_commit[0].valid && ooo_commit[0].rob == ooo_oldest_load_rob) ||
                    (ooo_commit[1].valid && ooo_commit[1].rob == ooo_oldest_load_rob) ||
                    (ooo_commit[2].valid && ooo_commit[2].rob == ooo_oldest_load_rob));
wire mem_head_match = (ooo_lsq_count != 0);
wire store_selected = fifo_count != 0;
wire store_addr_fire = store_selected && data_sram_req && data_sram_addr_ok;
wire store_rsp_fire = store_selected && data_sram_data_ok && (store_sent || store_addr_fire);
wire store_credit = (fifo_count < 4) || store_rsp_fire;
wire store_retire_ready = lsq_prepared[load_head] && lsq_permitted[load_head] && store_credit;
wire store_push = load_retire && lsq_is_store[load_head];
`ifdef SCHOOL_WIDE
assign ooo_store_fetch_begin = !SCHOOL_RAM_PROFILE && load_allocate && ooo_dispatch_store;
assign ooo_store_fetch_resume = !SCHOOL_RAM_PROFILE && ooo_store_fetch_wait &&
                               ooo_store_fetch_retired && store_rsp_fire &&
                               fifo_rows[fifo_head].rob==ooo_store_fetch_rob && !ooo_recovery_accept;
always @(posedge clk) begin
    if(!resetn) begin
        ooo_store_fetch_wait<=0; ooo_store_fetch_retired<=0;
        ooo_store_fetch_rob<=0; ooo_store_fetch_pc<=0;
    end else if(ooo_recovery_accept) begin
        // No younger instruction was dispatched beyond this Store. Any
        // accepted recovery therefore cancels it or is its own head fault.
        ooo_store_fetch_wait<=0; ooo_store_fetch_retired<=0;
    end else begin
        if(ooo_store_fetch_resume) begin
            ooo_store_fetch_wait<=0; ooo_store_fetch_retired<=0;
        end
        if(ooo_store_fetch_begin) begin
            ooo_store_fetch_wait<=1; ooo_store_fetch_retired<=0;
            ooo_store_fetch_rob<=memory_allocation_rob;
            for(integer d=0; d<3; d=d+1)
                if(d<int'(ooo_dispatch_take) && ooo_dispatch[d].needs_lsq)
                    ooo_store_fetch_pc<=ooo_dispatch[d].pc;
        end
        if(ooo_store_fetch_wait && store_push && lsq_store[load_head].rob==ooo_store_fetch_rob)
            ooo_store_fetch_retired<=1;
    end
end
// synthesis translate_off
reg store_fetch_resume_previous;
reg [31:0] store_fetch_target_previous;
reg store_fetch_recovery_previous;
always @(posedge clk) begin
    if(!resetn) begin
        store_fetch_resume_previous<=0; store_fetch_target_previous<=0;
        store_fetch_recovery_previous<=0;
    end else begin
        if(ooo_store_fetch_begin)
            assert(!ooo_store_fetch_wait && memory_allocation_rob==ooo_allocation[ooo_dispatch_take-1'b1].rob)
                else $fatal(1,"STORE_FETCH_ALLOCATION_BOUNDARY");
        if(ooo_store_fetch_wait) assert(ooo_dispatch_take==0)
            else $fatal(1,"STORE_FETCH_WAIT_DISPATCH");
        if(ooo_store_fetch_resume)
            assert(ooo_store_fetch_retired && store_selected && store_rsp_fire && !ooo_recovery_accept &&
                   fifo_rows[fifo_head].rob==ooo_store_fetch_rob && ooo_dispatch_take==0)
                else $fatal(1,"STORE_FETCH_RESPONSE_IDENTITY");
        if(store_fetch_resume_previous)
            assert(br_taken && preIF_IF_ID_need_cancel && br_target==store_fetch_target_previous && ooo_dispatch_take==0)
                else $fatal(1,"STORE_FETCH_CANCEL_WINDOW");
        if(store_fetch_recovery_previous) assert(!ooo_store_fetch_wait)
            else $fatal(1,"STORE_FETCH_RECOVERY_PRIORITY");
        store_fetch_resume_previous<=ooo_store_fetch_resume;
        store_fetch_target_previous<=ooo_store_fetch_pc+32'd4;
        store_fetch_recovery_previous<=ooo_recovery_accept;
    end
end
// synthesis translate_on
`endif
wire ooo_store_can_start = (store_state == STORE_IDLE);
wire ooo_store_start = ooo_start_accept[0] && ooo_pick_store;
wire store_prepare_fire = (store_state == STORE_ADDRESS) && ooo_exe2_store && EXE2_allow_in &&
                          tag_exe2.valid && tag_exe2.rob == store_owner_id.rob;
wire store_row_kept = ooo_side_live[store_owner_id.rob] && (!ooo_recovery_accept ||
                      keep_row(store_owner_id.rob,ooo_head_rob,recovery_age,ooo_recovery_event.exception));
wire ooo_store_complete_valid = (store_state == STORE_RESULT);
store_payload_t calculated_store;
always @* begin
    calculated_store.rob   = store_owner_id.rob;
    calculated_store.addr  = ooo_agu_addr;
    calculated_store.wdata = ooo_agu_wdata;
    calculated_store.wstrb = ooo_agu_wstrb;
    calculated_store.size  = ooo_agu_size;
    calculated_store.mat   = data_mat;
end
always @(posedge clk) begin
    if (!resetn) begin
        lsq_load_parked <= 0;
        load_head <= 0;
        load_tail <= 0;
        ooo_lsq_count <= 0;
        lsq_is_store <= 0;
        lsq_prepared <= 0;
        lsq_permitted <= 0;
    end else if (ooo_recovery_accept) begin
        load_tail <= load_head + kept_lsq_count[2:0];
        ooo_lsq_count <= kept_lsq_count;
        for (integer row=0; row<8; row=row+1) begin
            if (!keep_row(load_rob_queue[row],ooo_head_rob,recovery_age,ooo_recovery_event.exception)) begin
                lsq_is_store[row] <= 0;
                lsq_prepared[row] <= 0;
                lsq_permitted[row] <= 0;
                lsq_load_parked[row] <= 0;
            end
        end
        if (store_prepare_fire && store_row_kept) begin
            lsq_store[store_owner_lsq] <= calculated_store;
            lsq_prepared[store_owner_lsq] <= 1;
            lsq_permitted[store_owner_lsq] <= ooo_store_permitted;
        end
        if (ooo_load_park_fire && load_row_kept) lsq_load_parked[load_head] <= 1;
    end else begin
        if (ooo_load_park_fire && load_row_kept) lsq_load_parked[load_head] <= 1;
        if (load_allocate) begin
            lsq_load_parked[load_tail] <= 0;
            lsq_is_store[load_tail] <= ooo_dispatch_store;
            lsq_prepared[load_tail] <= 0;
            lsq_permitted[load_tail] <= 0;
            load_rob_queue[load_tail] <= memory_allocation_rob;
            load_tail <= load_tail + 1'b1;
        end
        if (store_prepare_fire && store_row_kept) begin
            lsq_store[store_owner_lsq] <= calculated_store;
            lsq_prepared[store_owner_lsq] <= 1;
            lsq_permitted[store_owner_lsq] <= ooo_store_permitted;
        end
        if (load_retire) begin
            lsq_prepared[load_head] <= 0;
            lsq_permitted[load_head] <= 0;
            lsq_is_store[load_head] <= 0;
            load_head <= load_head + 1'b1;
        end
        case ({load_allocate,load_retire})
            2'b10: ooo_lsq_count <= ooo_lsq_count + 1'b1;
            2'b01: ooo_lsq_count <= ooo_lsq_count - 1'b1;
            default: ;
        endcase
    end
end

// The speculative SW token ends on its tagged completion, regardless of later
// retirement, MMIO permission or FIFO space. Recovery can therefore drain it.
always @(posedge clk) begin
    if (!resetn) begin
        store_state <= STORE_IDLE;
        store_owner_id <= '0;
        store_owner_lsq <= 0;
        store_failed <= 0;
        store_code <= 0;
        store_bad_vaddr <= 0;
    end else case (store_state)
        STORE_IDLE: if (ooo_store_start) begin
            store_owner_id <= ooo_pick_id;
            store_owner_lsq <= ooo_pick_lsq;
            store_state <= STORE_ADDRESS;
        end
        STORE_ADDRESS: if (store_prepare_fire) begin
            store_failed <= EXE2_ex;
            store_code <= EXE2_ex ? ooo_load_fault_code : 0;
            store_bad_vaddr <= EXE2_ex ? ooo_load_vaddr : 0;
            store_state <= STORE_RESULT;
        end
        STORE_RESULT: if (ooo_source_accept[2]) store_state <= STORE_IDLE;
        default: store_state <= STORE_IDLE;
    endcase
end

// The FIFO contains only irrevocably retired stores. Keep its payload through
// address backpressure and the corresponding response, even after a younger fault.
always @(posedge clk) begin
    if (!resetn) begin
        fifo_head <= 0;
        fifo_tail <= 0;
        fifo_count <= 0;
        store_sent <= 0;
    end else begin
        if (store_push) begin
            fifo_rows[fifo_tail] <= lsq_store[load_head];
            fifo_tail <= fifo_tail + 1'b1;
        end
        if (store_rsp_fire) begin
            store_sent <= 0;
            fifo_head <= fifo_head + 1'b1;
        end else if (store_addr_fire) store_sent <= 1;
        case ({store_push, store_rsp_fire})
            2'b10: fifo_count <= fifo_count + 1'b1;
            2'b01: fifo_count <= fifo_count - 1'b1;
            default: ;
        endcase
    end
end
wire issue_fifo_write = resetn && store_selected && !store_sent;
assign data_sram_req   = store_selected ? issue_fifo_write : ooo_agu_req;
assign data_sram_wr    = issue_fifo_write;
assign data_sram_wstrb = issue_fifo_write ? fifo_rows[fifo_head].wstrb : 4'b0;
assign data_sram_wdata = store_selected ? fifo_rows[fifo_head].wdata : ooo_agu_wdata;
assign data_sram_size  = store_selected ? fifo_rows[fifo_head].size : ooo_agu_size;
assign data_sram_addr  = store_selected ? fifo_rows[fifo_head].addr : ooo_agu_addr;

// Keep the one physical response reservation from AGU acceptance through
// writeback. data_ok cannot be backpressured; an integer may complete with it.
typedef enum logic [1:0] {LOAD_IDLE, LOAD_ADDRESS, LOAD_WAIT, LOAD_RESULT} load_state_t;
load_state_t load_state;
allocation_t load_owner_id;
reg [31:0] load_value, load_fault_address;
reg [7:0] load_exception_code;
reg load_failed, load_park_result, load_offer_held;
wire load_row_kept = ooo_side_live[load_owner_id.rob] && (!ooo_recovery_accept ||
                     keep_row(load_owner_id.rob,ooo_head_rob,recovery_age,ooo_recovery_event.exception));
wire suppress_unoffered_load = load_state == LOAD_ADDRESS && !load_row_kept && !load_offer_held;
wire ooo_load_cancel_fire = suppress_unoffered_load && ooo_exe2_load && EXE2_allow_in;
wire ooo_load_park_fire = load_state == LOAD_ADDRESS && ooo_load_mmio_blocked &&
                          !suppress_unoffered_load && EXE2_allow_in;
always @(posedge clk) begin
    if (!resetn || load_state != LOAD_ADDRESS || ooo_load_req_fire) load_offer_held <= 0;
    else if (!store_selected && data_sram_req) load_offer_held <= 1;
end
wire ooo_load_can_start = (load_state == LOAD_IDLE) && (ooo_lsq_count != 0) && !lsq_is_store[load_head] && !lsq_load_parked[load_head] && !store_selected;
wire ooo_load_start = ooo_start_accept[0] && ooo_pick_load;
wire ooo_integer_start = ooo_start_accept[0] && !ooo_pick_load && !ooo_pick_store &&
                         !branch_ctl[ooo_pick_id.rob].is_branch && !branch_ctl[ooo_pick_id.rob].fault;
wire ooo_load_req_fire = !store_selected && data_sram_req && data_sram_addr_ok && ooo_exe2_load;
wire ooo_load_rsp_fire = !store_selected && data_sram_data_ok && ((load_state == LOAD_WAIT) || ooo_load_req_fire);
wire ooo_load_fault_fire = (load_state == LOAD_ADDRESS) && ooo_exe2_load && EXE2_ex && EXE2_allow_in;
wire ooo_load_complete_valid = (load_state == LOAD_RESULT);
always @(posedge clk) begin
    if (!resetn) begin
        load_state <= LOAD_IDLE;
        load_owner_id <= '0;
        load_park_result <= 0;
        load_failed <= 0;
        load_exception_code <= 0;
        load_fault_address <= 0;
        load_value <= 0;
        ooo_fault_halted <= 0;
    end else begin
        // The software trap vector is a later milestone. Keep the recovered
        // machine stopped at its precise fault boundary until a cold reset.
        if (ooo_head_fault) ooo_fault_halted <= 1;
        case (load_state)
            LOAD_IDLE: if (ooo_load_start) begin
                load_owner_id <= ooo_pick_id;
                load_park_result <= 0;
                load_failed <= 0;
                load_exception_code <= 0;
                load_fault_address <= 0;
                load_state <= LOAD_ADDRESS;
            end
            LOAD_ADDRESS: if (ooo_load_park_fire || ooo_load_cancel_fire) begin
                load_park_result <= 1;
                load_value <= 0;
                load_state <= LOAD_RESULT;
            end else if (ooo_load_fault_fire) begin
                load_failed <= 1;
                load_exception_code <= ooo_load_fault_code;
                load_fault_address <= ooo_load_vaddr;
                load_value <= 0;
                load_state <= LOAD_RESULT;
            end else if (ooo_load_req_fire) begin
                if (ooo_load_rsp_fire) begin
                    load_value <= data_sram_rdata;
                    load_state <= LOAD_RESULT;
                end else load_state <= LOAD_WAIT;
            end
            LOAD_WAIT: if (ooo_load_rsp_fire) begin
                load_value <= data_sram_rdata;
                load_state <= LOAD_RESULT;
            end
            LOAD_RESULT: if (ooo_source_accept[1]) load_state <= LOAD_IDLE;
        endcase
    end
end

assign ooo_start_rob[0] = ooo_pick_id.rob;
`ifdef SCHOOL_WIDE
assign ooo_read_addr[0] = ooo_issue_id[0].src0;
assign ooo_read_addr[1] = ooo_issue_id[0].src1;
assign ooo_start_valid_bus[0] = ooo_pick_valid && ooo_issue_ready[0];
`else
assign ooo_read_addr[0] = ooo_pick_id.src0;
assign ooo_read_addr[1] = ooo_pick_id.src1;
assign ooo_start_valid_bus[0] = ooo_pick_valid && EXE1_allow_in;
`endif
`ifdef SCHOOL_WIDE
generate for (genvar f=0; f<2; f=f+1) begin: fast_identity_ports
    assign ooo_start_rob[f+1] = ooo_fast_pick_id[f].rob;
    assign ooo_fast_execute_id[f] = ooo_issue_id[f+1];
    assign ooo_read_addr[2*f+2] = ooo_issue_id[f+1].src0;
    assign ooo_read_addr[2*f+3] = ooo_issue_id[f+1].src1;
    assign ooo_fast_src0[f] = ooo_read_data[2*f+2];
    assign ooo_fast_src1[f] = ooo_read_data[2*f+3];
    assign ooo_start_valid_bus[f+1] = ooo_fast_pick_valid[f] && ooo_issue_ready[f+1];
end endgenerate
generate for (genvar c=0; c<3; c=c+1) begin: retirement_value_ports
    assign ooo_retire_value[c] = ooo_commit[c].dst_valid ? ooo_result_value[ooo_commit[c].rob] : 0;
end endgenerate
// Completion ownership is checked by the ROB before this value is captured.
// A row cannot be reused until every previous token, including cancellation, drains.
always @(posedge clk) begin
    for (integer c=0; c<3; c=c+1)
        if (ooo_complete_accept[c] && !ooo_complete_park[c] && !ooo_complete[c].exception)
            ooo_result_value[ooo_complete[c].rob] <= ooo_complete[c].value;
end
`else
assign ooo_start_rob[1] = 0;
assign ooo_start_rob[2] = 0;
assign ooo_start_valid_bus[2:1] = 0;
assign ooo_read_addr[2] = ooo_commit[0].pnew;
assign ooo_read_addr[3] = 0;
assign ooo_read_addr[4] = 0;
assign ooo_read_addr[5] = 0;
`endif
always @* begin
    ooo_source[0] = '0;
    ooo_source[0].rob = tag_wb.rob;
    ooo_source[0].dst_valid = tag_wb.dst_valid;
    ooo_source[0].pdst = tag_wb.pnew;
    ooo_source[0].value = tag_wb.dst_valid ? ooo_wb_data[0] : 0;
    if (tag_wb.valid && branch_ctl[tag_wb.rob].fault) begin
        ooo_source[0].exception = 1;
        ooo_source[0].code = branch_ctl[tag_wb.rob].code;
        ooo_source[0].info = branch_ctl[tag_wb.rob].info;
    end
    ooo_source[1] = '0;
    ooo_source[1].rob = load_owner_id.rob;
    ooo_source[1].dst_valid = load_owner_id.dst_valid;
    ooo_source[1].pdst = load_owner_id.pnew;
    ooo_source[1].value = load_owner_id.dst_valid ? load_value : 0;
    ooo_source[1].exception = load_failed;
    ooo_source[1].code = load_exception_code;
    ooo_source[1].info = load_fault_address;
    ooo_source[2] = '0;
    ooo_source[2].rob = store_owner_id.rob;
    ooo_source[2].exception = store_failed;
    ooo_source[2].code = store_code;
    ooo_source[2].info = store_bad_vaddr;
end
`ifdef SCHOOL_WIDE
always @* begin
    for (integer f=0; f<2; f=f+1) begin
        ooo_source[f+3] = '0;
        ooo_source[f+3].rob = ooo_fast_result_id[f].rob;
        ooo_source[f+3].dst_valid = ooo_fast_result_id[f].dst_valid;
        ooo_source[f+3].pdst = ooo_fast_result_id[f].pnew;
        ooo_source[f+3].value = ooo_fast_result_id[f].dst_valid ? ooo_fast_result[f] : 0;
    end
end
assign ooo_source_valid = {ooo_fast_result_valid, ooo_store_complete_valid, ooo_load_complete_valid, ooo_complete_valid};
reg [2:0] completion_cursor;
reg [2:0] completion_source[0:2];
reg [2:0] selected_valid, selected_park;
reg [4:0] selected_ready, selected_accept;
// The count saturates at three; the largest pre-wrap source index is 7+4.
reg [1:0] selected_count;
reg [3:0] candidate_source;
always @* begin
    selected_count=0; selected_valid=0; selected_park=0;
    selected_ready=0; selected_accept=0; candidate_source=0;
    for (integer c=0; c<3; c=c+1) begin ooo_complete[c]='0; completion_source[c]=0; end
    for (integer offset=0; offset<5; offset=offset+1) begin
        candidate_source=int'(completion_cursor)+offset;
        if (candidate_source>=5) candidate_source=candidate_source-5;
        if (ooo_source_valid[candidate_source] && selected_count<3) begin
            ooo_complete[selected_count]=ooo_source[candidate_source];
            completion_source[selected_count]=candidate_source[2:0];
            selected_valid[selected_count]=1;
            selected_park[selected_count]=candidate_source==1 && load_park_result;
            selected_count=selected_count+1;
        end
    end
    for (integer c=0; c<3; c=c+1) if(selected_valid[c]) begin
        selected_ready[completion_source[c]]=ooo_complete_ready[c];
        selected_accept[completion_source[c]]=ooo_complete_accept[c];
    end
end
assign ooo_complete_valid_bus=selected_valid;
assign ooo_complete_park=selected_park;
assign ooo_source_ready=selected_ready;
assign ooo_source_accept=selected_accept;
always @(posedge clk) begin
    if(!resetn) completion_cursor<=0;
    else for(integer c=0; c<3; c=c+1) if(ooo_complete_accept[c])
        completion_cursor<=completion_source[c]==4 ? 0 : completion_source[c]+1'b1;
end
`else
assign ooo_source_valid={2'b00,ooo_store_complete_valid,ooo_load_complete_valid,ooo_complete_valid};
assign ooo_complete_valid_bus=ooo_source_valid[2:0];
assign ooo_complete_park={1'b0,load_park_result,1'b0};
assign ooo_source_ready={2'b00,ooo_complete_ready};
assign ooo_source_accept={2'b00,ooo_complete_accept};
always @* begin
    for(integer c=0; c<3; c=c+1) ooo_complete[c]=ooo_source[c];
    ooo_source[3]='0; ooo_source[4]='0;
end
`endif
rename_rob #(.RETIRE_WIDTH(SCHOOL_RETIRE_WIDTH),.INTEGRATED_CONTROL(1)) u_rename_rob (
    .clk(clk), .resetn(resetn),
    .dispatch_count(ooo_dispatch_count), .dispatch(ooo_dispatch),
    .iq_free(ooo_iq_free), .lsq_free(ooo_lsq_free),
    .dispatch_take(ooo_dispatch_take), .allocation(ooo_allocation),
    `ifdef SCHOOL_WIDE
    .complete_park(ooo_complete_park),
`endif
    .branch_retire_block(branch_retire_block), .park_load_completion(load_park_result),
    .issue_ready_bits(ooo_phys_ready), .oldest_rob(ooo_head_rob),
    .memory_head_valid(mem_head_match), .memory_head_rob(ooo_oldest_load_rob),
    .memory_head_is_store(lsq_is_store[load_head]), .store_retire_ready(store_retire_ready),
    .start_valid(ooo_start_valid_bus),
    .start_rob(ooo_start_rob), .start_ready(ooo_start_ready), .start_accept(ooo_start_accept),
    .complete_valid(ooo_complete_valid_bus), .complete(ooo_complete),
    .complete_ready(ooo_complete_ready), .complete_accept(ooo_complete_accept),
    .read_addr(ooo_read_addr), .read_data(ooo_read_data), .read_ready(),
    .commit_count(ooo_commit_count), .commit(ooo_commit),
    .branch_valid(ooo_branch_request_valid), .branch_rob(ooo_branch_request_rob), .branch_ready(), .recovery_accept(ooo_recovery_accept),
    .recovery_event(ooo_recovery_event), .recovery_busy(ooo_recovery_busy), .recovery_done(ooo_recovery_done), .recovery_info(),
    .rob_count(), .token_count(), .checkpoint_count(), .free_count()
);

always @(posedge clk) begin
    if (!resetn) begin
        tag_exe1 <= '0;
        tag_exe2 <= '0;
        tag_mem <= '0;
        tag_wb <= '0;
    end else begin
`ifdef SCHOOL_WIDE
        if (EXE1_allow_in) tag_exe1 <= ooo_issue_valid[0] ? ooo_issue_id[0] : '0;
`else
        if (EXE1_allow_in) tag_exe1 <= ooo_start_accept[0] ? ooo_pick_id : '0;
`endif
        if (EXE2_allow_in) tag_exe2 <= EXE1_EXE2_valid ? tag_exe1 : '0;
        if (MEM_allow_in)  tag_mem <= EXE2_MEM_valid ? tag_exe2 : '0;
        if (WB_allow_in)   tag_wb <= MEM_WB_valid ? tag_mem : '0;
    end
end

wire retire_fire = ooo_commit[0].valid;
wire retire_write = retire_fire && ooo_commit[0].dst_valid;
`ifdef SCHOOL_WIDE
wire [31:0] retire_data = ooo_retire_value[0];
`else
wire [31:0] retire_data = retire_write ? ooo_read_data[2] : 0;
`endif
genvar port;
generate for (port=0;port<ISSUE;port=port+1) begin: school_retirement_ports
    assign ooo_no_forward[port] = 0;
`ifdef SCHOOL_WIDE
    assign rf_we[port] = ooo_commit[port].valid && ooo_commit[port].dst_valid;
    assign rf_waddr[port] = rf_we[port] ? ooo_commit[port].dst : 0;
    assign rf_wdata[port] = ooo_retire_value[port];
    assign debug_commit_valid[port] = ooo_commit[port].valid || (port==0 && ooo_head_fault);
    assign debug_commit_exception[port] = port==0 && ooo_head_fault;
    assign debug_commit_pc[port*32+:32] = port==0 && ooo_head_fault ? ooo_recovery_event.pc :
                                        ooo_commit[port].valid ? ooo_commit[port].pc : 0;
`else
    assign rf_we[port] = port == 0 && retire_write;
    assign rf_waddr[port] = port == 0 && retire_write ? ooo_commit[0].dst : 0;
    assign rf_wdata[port] = port == 0 ? retire_data : 0;
    assign debug_commit_valid[port] = port == 0 && (retire_fire || ooo_head_fault);
    assign debug_commit_exception[port] = port == 0 && ooo_head_fault;
    assign debug_commit_pc[port*32+:32] = port == 0 && ooo_head_fault ? ooo_recovery_event.pc :
                                         port == 0 && retire_fire ? ooo_commit[0].pc : 0;
`endif
    assign debug_commit_rf_wen[port*4+:4] = {4{rf_we[port]}};
    assign debug_commit_rf_wnum[port*5+:5] = rf_waddr[port];
    assign debug_commit_rf_wdata[port*32+:32] = rf_wdata[port];
end endgenerate
assign debug_wb_pc = debug_commit_pc[31:0];
assign debug_wb_rf_we = debug_commit_rf_wen[3:0];
assign debug_wb_rf_wnum = rf_waddr[0];
assign debug_wb_rf_wdata = rf_wdata[0];
`endif

//regfile instantiation
regfile u_regfile(
`ifdef SCHOOL_WIDE
    .ooo_we3(ooo_commit[2].valid && ooo_commit[2].dst_valid),
    .ooo_waddr3(ooo_commit[2].dst), .ooo_wdata3(ooo_retire_value[2]),
`endif
    .clk    (clk       ),
    .resetn (resetn    ),
    .raddr1 (rf_raddr1 ),
    .raddr1_slot0_bank1 (rf_raddr1_slot0_bank1),
    .raddr1_slot0_bank2 (rf_raddr1_slot0_bank2),
    .raddr1_slot0_bank3 (rf_raddr1_slot0_bank3),
    .rdata1 (rf_rdata1 ),
    .raddr2 (rf_raddr2 ),
    .raddr2_slot0_bank1 (rf_raddr2_slot0_bank1),
    .raddr2_slot0_bank2 (rf_raddr2_slot0_bank2),
    .raddr2_slot0_bank3 (rf_raddr2_slot0_bank3),
    .rdata2 (rf_rdata2 ),
    .we     (rf_we     ),
    .waddr  (rf_waddr  ),
    .wdata  (rf_wdata  )
);
//------------------------{regfile}end-------------------------//

//------------------------{Stable counter}begin-------------------------//
reg [63:0] stable_counter;
always @ (posedge clk)begin
    if(!resetn)begin
        stable_counter <= 64'b0;
    end
    else begin
        stable_counter <= stable_counter+64'b1;
    end
end
//------------------------{Stable counter}end-------------------------//

//------------------------{DMW define}begin-------------------------//
wire [2:0] dmw_vseg0 [ISSUE-1:0];
wire       dmw_found0[ISSUE-1:0];
wire [2:0] dmw_pseg0 [ISSUE-1:0];
wire [2:0] dmw_vseg1 [ISSUE-1:0];
wire       dmw_found1[ISSUE-1:0];
wire [2:0] dmw_pseg1 [ISSUE-1:0];
//------------------------{DMW define}end-------------------------//

//------------------------{TLB}begin-------------------------//
wire [31:0] csr_TLBEHI;
wire [31:0] csr_TLBIDX;
wire [1:0]  csr_CRMD_PLV;

wire        tlbrd_we;
wire        tlbsrch_we;
wire        tlbwr_we;
wire        tlbfill_we;
reg  [3:0]  tlbfill_random;

// tlbfill random begin
always @(posedge clk) begin
    if (!resetn)
        tlbfill_random <= 4'b0001; // 初始值不为 0
    else if (tlbfill_we)
        tlbfill_random <= {tlbfill_random[2:0],
                           tlbfill_random[3] ^ tlbfill_random[2]};
end

// search port 0 (for fetch the inst)
wire   [18:0]               s0_vppn               [ISSUE-1:0];
wire                        s0_va_bit12           [ISSUE-1:0];
wire   [9:0]                s0_asid;
wire                        s0_found              [ISSUE-1:0];
wire   [$clog2(TLBNUM)-1:0] s0_index              [ISSUE-1:0]; // 实际使用的index位宽为log2(TLBNUM)
wire   [19:0]               s0_ppn                [ISSUE-1:0];
wire   [5:0]                s0_ps                 [ISSUE-1:0];
wire   [1:0]                s0_plv                [ISSUE-1:0];
wire   [1:0]                s0_mat                [ISSUE-1:0];
wire                        s0_d                  [ISSUE-1:0];
wire                        s0_v                  [ISSUE-1:0];

// search port 1 (for load/store the data)
wire   [18:0]               s1_vppn               [ISSUE-1:0];
wire                        s1_va_bit12           [ISSUE-1:0];
wire   [9:0]                s1_asid               [ISSUE-1:0];
wire   [9:0]                tlbinv_asid; // 标量，来自 EXE1 选出的 invtlb 槽
wire   [9:0]                s1_asid_without_invtlb;
wire                        s1_found              [ISSUE-1:0];
wire   [$clog2(TLBNUM)-1:0] s1_index              [ISSUE-1:0];
wire   [19:0]               s1_ppn                [ISSUE-1:0];
wire   [5:0]                s1_ps                 [ISSUE-1:0];
wire   [1:0]                s1_plv                [ISSUE-1:0];
wire   [1:0]                s1_mat                [ISSUE-1:0];
wire                        s1_d                  [ISSUE-1:0];
wire                        s1_v                  [ISSUE-1:0];

// invtlb opcode（标量）
wire                        invtlb_valid;
wire                        invtlb_None_ex;
wire                        invtlb_index;
wire   [4:0]                invtlb_op;

genvar                      s1_asid_i;
generate
    for(s1_asid_i = 0; s1_asid_i < ISSUE; s1_asid_i = s1_asid_i + 1) begin : gen_s1_asid
        // invtlb 当拍各 search 槽共用同一 ASID（同行无 mem）
        assign  s1_asid[s1_asid_i] = invtlb_None_ex ? tlbinv_asid : s1_asid_without_invtlb;
    end
endgenerate

// write port
wire                        we;
wire   [$clog2(TLBNUM)-1:0] w_index_from_csr;
wire   [$clog2(TLBNUM)-1:0] w_index;
wire                        w_e;
wire   [18:0]               w_vppn;
wire   [5:0]                w_ps;
wire   [9:0]                w_asid;
wire                        w_g;
wire   [19:0]               w_ppn0;
wire   [1:0]                w_plv0;
wire   [1:0]                w_mat0;
wire                        w_d0;
wire                        w_v0;
wire   [19:0]               w_ppn1;
wire   [1:0]                w_plv1;
wire   [1:0]                w_mat1;
wire                        w_d1;
wire                        w_v1;

assign                      we                   = tlbwr_we | tlbfill_we;
assign                      w_index              = tlbwr_we ? w_index_from_csr : tlbfill_we ? tlbfill_random : 4'h0;

// read port
wire   [$clog2(TLBNUM)-1:0] r_index;
wire                        r_e;
wire   [18:0]               r_vppn;
wire   [5:0]                r_ps;
wire   [9:0]                r_asid;
wire                        r_g;
wire   [19:0]               r_ppn0;
wire   [1:0]                r_plv0;
wire   [1:0]                r_mat0;
wire                        r_d0;
wire                        r_v0;
wire   [19:0]               r_ppn1;
wire   [1:0]                r_plv1;
wire   [1:0]                r_mat1;
wire                        r_d1;
wire                        r_v1;

//tlb_ex
wire                        ex_tlb_reload0      [ISSUE-1:0];//tlb重填异常
wire                        ex_tlb_reload1      [ISSUE-1:0];//tlb重填异常
wire                        ex_tlb_ld_unvalid   [ISSUE-1:0];//tlb的load页无效
wire                        ex_tlb_st_unvalid   [ISSUE-1:0];//tlb的store页无效
wire                        ex_tlb_preif_unvalid[ISSUE-1:0];//tlb取指页无效
wire                        ex_tlb_plv0         [ISSUE-1:0];//tlb的页权限上访
wire                        ex_tlb_plv1         [ISSUE-1:0];//tlb的页权限上访
wire                        ex_tlb_page_modify  [ISSUE-1:0];//tlb页修改

wire                        tlb_inst_req;
wire                        tlb_data_req        [ISSUE-1:0];
wire                        tlb_load_req        [ISSUE-1:0];
wire                        tlb_store_req       [ISSUE-1:0];

tlb #(
    .TLBNUM               (TLBNUM               ),
    .ISSUE                (ISSUE                )
) u_tlb(
    .clk                  (clk                  ),
    .resetn               (resetn               ),

    // search port 0 (for fetch the inst)
    .s0_vppn              (s0_vppn              ),
    .s0_va_bit12          (s0_va_bit12          ),
    .s0_asid              (s0_asid              ),
    .s0_found             (s0_found             ),
    .s0_index             (s0_index             ), // 实际使用的index位宽为log2(TLBNUM)
    .s0_ppn               (s0_ppn               ),
    .s0_ps                (s0_ps                ),
    .s0_plv               (s0_plv               ),
    .s0_mat               (s0_mat               ),
    .s0_d                 (s0_d                 ),
    .s0_v                 (s0_v                 ),

    // search port 1 (for load/store the data)
    .s1_vppn              (s1_vppn              ),
    .s1_va_bit12          (s1_va_bit12          ),
    .s1_asid              (s1_asid              ),
    .s1_found             (s1_found             ),
    .s1_index             (s1_index             ),
    .s1_ppn               (s1_ppn               ),
    .s1_ps                (s1_ps                ),
    .s1_plv               (s1_plv               ),
    .s1_mat               (s1_mat               ),
    .s1_d                 (s1_d                 ),
    .s1_v                 (s1_v                 ),

    // invtlb opcode
    .invtlb_valid         (invtlb_valid         ),
    .invtlb_index         (invtlb_index         ),
    .invtlb_op            (invtlb_op            ),
    
    // write port
    .we                   (we                   ),
    .w_index              (w_index              ),
    .w_e                  (w_e                  ),
    .w_vppn               (w_vppn               ),
    .w_ps                 (w_ps                 ),
    .w_asid               (w_asid               ),
    .w_g                  (w_g                  ),
    .w_ppn0               (w_ppn0               ),
    .w_plv0               (w_plv0               ),
    .w_mat0               (w_mat0               ),
    .w_d0                 (w_d0                 ),
    .w_v0                 (w_v0                 ),
    .w_ppn1               (w_ppn1               ),
    .w_plv1               (w_plv1               ),
    .w_mat1               (w_mat1               ),
    .w_d1                 (w_d1                 ),
    .w_v1                 (w_v1                 ),

    // read port
    .r_index              (r_index              ),
    .r_e                  (r_e                  ),
    .r_vppn               (r_vppn               ),
    .r_ps                 (r_ps                 ),
    .r_asid               (r_asid               ),
    .r_g                  (r_g                  ),
    .r_ppn0               (r_ppn0               ),
    .r_plv0               (r_plv0               ),
    .r_mat0               (r_mat0               ),
    .r_d0                 (r_d0                 ),
    .r_v0                 (r_v0                 ),
    .r_ppn1               (r_ppn1               ),
    .r_plv1               (r_plv1               ),
    .r_mat1               (r_mat1               ),
    .r_d1                 (r_d1                 ),
    .r_v1                 (r_v1                 ),
    .csr_CRMD_PLV         (csr_CRMD_PLV         ),

    //tlb_ex
    .ex_tlb_reload0       (ex_tlb_reload0       ),//tlb重填异常
    .ex_tlb_reload1       (ex_tlb_reload1       ),//tlb重填异常
    .ex_tlb_ld_unvalid    (ex_tlb_ld_unvalid    ),//tlb的load页无效
    .ex_tlb_st_unvalid    (ex_tlb_st_unvalid    ),//tlb的store页无效
    .ex_tlb_preif_unvalid (ex_tlb_preif_unvalid ),//tlb取指页无效
    .ex_tlb_plv0          (ex_tlb_plv0          ),//tlb的页权限上访
    .ex_tlb_plv1          (ex_tlb_plv1          ),//tlb的页权限上访
    .ex_tlb_page_modify   (ex_tlb_page_modify   ),//tlb页修改
    .tlb_inst_req         (tlb_inst_req         ),
    .tlb_data_req         (tlb_data_req         ),
    .tlb_load_req         (tlb_load_req         ),
    .tlb_store_req        (tlb_store_req        ),

    //DWM
    .dmw_found0           (dmw_found0           ),
    .dmw_found1           (dmw_found1           )
);
//------------------------{TLB}end-------------------------//

//------------------------{csr_ex_front}begin-------------------------//
wire    EXE2_ex;
wire    MEM_ex;
wire    WB_ex;

wire    older_ex_for_exe1;
wire    older_ex_for_exe2;
wire    older_ex_for_mem;
assign  older_ex_for_exe1 = EXE2_ex | MEM_ex | WB_ex;
assign  older_ex_for_exe2 = MEM_ex | WB_ex;
assign  older_ex_for_mem  = WB_ex;
//------------------------{csr_ex_front}end-------------------------//

//------------------------{cacop}begin-------------------------//
wire   [31:0] inst_sram_addr_without_cacop;
assign        inst_sram_addr               = (cacop_valid && cache_code[2:0] == 3'b0) ? data_sram_addr : inst_sram_addr_without_cacop;
// cacop_need_cancel当出现了要清除 icache 的时候说明从 preIF1->EXE1 拿到的指令都是不可信的，需要重取
// 和 ibar 这种纯血 cancel 不同，他不应该取消 exe2
reg           cacop_need_cancel;
always @(posedge clk)begin
    if(!resetn)begin
        cacop_need_cancel <= 1'b0;
    end
    else if(flush | older_ex_for_exe2)begin
        cacop_need_cancel <= 1'b0;
    end
    else if(cacop_done)begin
        cacop_need_cancel <= 1'b0;
    end
    else if (cacop_valid & cache_code[2:0] == 3'b0)begin
        cacop_need_cancel <= 1'b1;
    end
end
//------------------------{cacop}end-------------------------//

//------------------------{front_push}begin-------------------------//
wire          flush;
wire   [31:0] flush_target;
wire   [31:0] cancel_target;//cacop flush br 融合 target

wire   [31:0] front_push_rdata1      [ISSUE - 1 : 0];
wire   [31:0] front_push_rdata2      [ISSUE - 1 : 0];
reg    [31:0] front_push_br_rdata1   [ISSUE - 1 : 0];
reg    [31:0] front_push_br_rdata2   [ISSUE - 1 : 0];// 是为了always * case选择，不是为了打拍


wire   [31:0] exe2_front_data        [ISSUE - 1 : 0];
wire   [31:0] mem_front_data         [ISSUE - 1 : 0];
wire   [31:0] mem_front_data_nonld   [ISSUE - 1 : 0];
wire          wb_front_valid         [ISSUE - 1 : 0];
wire   [31:0] wb_front_data          [ISSUE - 1 : 0];
wire   [ 4:0] exe2_front_addr        [ISSUE - 1 : 0];
wire   [ 4:0] mem_front_addr         [ISSUE - 1 : 0];
wire   [ 4:0] wb_front_addr          [ISSUE - 1 : 0];
wire          exe2_can_not_front_push[ISSUE - 1 : 0];
wire          mem_can_not_front_push [ISSUE - 1 : 0];
wire          wb_can_not_front_push  [ISSUE - 1 : 0];

genvar        i;

//【优·EXP8B-HIER：branch forwarding 先在各流水级内缩减 slot，再在流水级间选择】
// stage match[1:0] = {slot0, slot1}
wire   [1:0]  exe2_br_match_rdata1   [ISSUE-1:0];
wire   [1:0]  mem_br_match_rdata1    [ISSUE-1:0];
wire   [1:0]  wb_br_match_rdata1     [ISSUE-1:0];
wire          exe2_br_hit_rdata1     [ISSUE-1:0];
wire          mem_br_hit_rdata1      [ISSUE-1:0];
wire          wb_br_hit_rdata1       [ISSUE-1:0];
wire   [31:0] exe2_br_data_rdata1    [ISSUE-1:0];
wire   [31:0] mem_br_data_rdata1     [ISSUE-1:0];
wire   [31:0] wb_br_data_rdata1      [ISSUE-1:0];

wire   [1:0]  exe2_br_match_rdata2   [ISSUE-1:0];
wire   [1:0]  mem_br_match_rdata2    [ISSUE-1:0];
wire   [1:0]  wb_br_match_rdata2     [ISSUE-1:0];
wire          exe2_br_hit_rdata2     [ISSUE-1:0];
wire          mem_br_hit_rdata2      [ISSUE-1:0];
wire          wb_br_hit_rdata2       [ISSUE-1:0];
wire   [31:0] exe2_br_data_rdata2    [ISSUE-1:0];
wire   [31:0] mem_br_data_rdata2     [ISSUE-1:0];
wire   [31:0] wb_br_data_rdata2      [ISSUE-1:0];

generate
    for (i = 0; i < ISSUE; i = i + 1) begin : gen_front_push
        // 给br的都不是从dcache来的ld拿回来的
        // 专门给br开了一个wb可以前递的

        assign  exe2_br_match_rdata1[i] = {
                                                   EXE2_valid & ~exe2_can_not_front_push[0] & (exe2_front_addr[0] == rf_raddr1[i]),
                                                   EXE2_valid & ~exe2_can_not_front_push[1] & (exe2_front_addr[1] == rf_raddr1[i])
                                          };
        assign  mem_br_match_rdata1[i]  = {
                                                   MEM_valid & ~mem_can_not_front_push[0] & ~mem_need_stall_inst[0] & (mem_front_addr[0] == rf_raddr1[i]),
                                                   MEM_valid & ~mem_can_not_front_push[1] & ~mem_need_stall_inst[1] & (mem_front_addr[1] == rf_raddr1[i])
                                           };
        assign  wb_br_match_rdata1[i]   = {
                                                   WB_valid & wb_front_valid[0] & (wb_front_addr[0] == rf_raddr1[i]),
                                                   WB_valid & wb_front_valid[1] & (wb_front_addr[1] == rf_raddr1[i])
                                          };

        assign  exe2_br_match_rdata2[i] = {
                                                   EXE2_valid & ~exe2_can_not_front_push[0] & (exe2_front_addr[0] == rf_raddr2[i]),
                                                   EXE2_valid & ~exe2_can_not_front_push[1] & (exe2_front_addr[1] == rf_raddr2[i])
                                          };
        assign  mem_br_match_rdata2[i]  = {
                                                   MEM_valid & ~mem_can_not_front_push[0] & ~mem_need_stall_inst[0] & (mem_front_addr[0] == rf_raddr2[i]),
                                                   MEM_valid & ~mem_can_not_front_push[1] & ~mem_need_stall_inst[1] & (mem_front_addr[1] == rf_raddr2[i])
                                          };
        assign  wb_br_match_rdata2[i]   = {
                                                   WB_valid & wb_front_valid[0] & (wb_front_addr[0] == rf_raddr2[i]),
                                                   WB_valid & wb_front_valid[1] & (wb_front_addr[1] == rf_raddr2[i])
                                          };

        assign  exe2_br_hit_rdata1[i]  = |exe2_br_match_rdata1[i];
        assign  mem_br_hit_rdata1[i]   = |mem_br_match_rdata1[i];
        assign  wb_br_hit_rdata1[i]    = |wb_br_match_rdata1[i];
        assign  exe2_br_data_rdata1[i] = exe2_br_match_rdata1[i][1] ? exe2_front_data[0]      : exe2_front_data[1];
        assign  mem_br_data_rdata1[i]  = mem_br_match_rdata1[i][1]  ? mem_front_data_nonld[0] : mem_front_data_nonld[1];
        assign  wb_br_data_rdata1[i]   = wb_br_match_rdata1[i][1]   ? wb_front_data[0]        : wb_front_data[1];

        assign  exe2_br_hit_rdata2[i]  = |exe2_br_match_rdata2[i];
        assign  mem_br_hit_rdata2[i]   = |mem_br_match_rdata2[i];
        assign  wb_br_hit_rdata2[i]    = |wb_br_match_rdata2[i];
        assign  exe2_br_data_rdata2[i] = exe2_br_match_rdata2[i][1] ? exe2_front_data[0]      : exe2_front_data[1];
        assign  mem_br_data_rdata2[i]  = mem_br_match_rdata2[i][1]  ? mem_front_data_nonld[0] : mem_front_data_nonld[1];
        assign  wb_br_data_rdata2[i]   = wb_br_match_rdata2[i][1]   ? wb_front_data[0]        : wb_front_data[1];

        always @(*) begin
            if (rf_raddr1[i] == 5'd0) begin
                front_push_br_rdata1[i] = 32'd0;
            end
            else begin
                casez ({exe2_br_hit_rdata1[i], mem_br_hit_rdata1[i], wb_br_hit_rdata1[i]})
                    3'b1??:  front_push_br_rdata1[i] = exe2_br_data_rdata1[i];
                    3'b01?:  front_push_br_rdata1[i] = mem_br_data_rdata1[i];
                    3'b001:  front_push_br_rdata1[i] = wb_br_data_rdata1[i];
                    default: front_push_br_rdata1[i] = rf_rdata1[i];
                endcase
            end
        end
        always @(*) begin
            if (rf_raddr2[i] == 5'd0) begin
                front_push_br_rdata2[i] = 32'd0;
            end
            else begin
                casez ({exe2_br_hit_rdata2[i], mem_br_hit_rdata2[i], wb_br_hit_rdata2[i]})
                    3'b1??:  front_push_br_rdata2[i] = exe2_br_data_rdata2[i];
                    3'b01?:  front_push_br_rdata2[i] = mem_br_data_rdata2[i];
                    3'b001:  front_push_br_rdata2[i] = wb_br_data_rdata2[i];
                    default: front_push_br_rdata2[i] = rf_rdata2[i];
                endcase
            end
        end


        // 普通路径：CSR producer 已在注册的 wb_front_valid 中排除
        assign  front_push_rdata1[i] =
                                       (rf_raddr1[i] == 5'b0) ? 32'b0 :
                                       (EXE2_valid & ~exe2_can_not_front_push[0] & (exe2_front_addr[0] == rf_raddr1[i])) ? exe2_front_data[0] :
                                       (EXE2_valid & ~exe2_can_not_front_push[1] & (exe2_front_addr[1] == rf_raddr1[i])) ? exe2_front_data[1] :
                                       (MEM_valid  & ~mem_can_not_front_push[0]  & (mem_front_addr[0]  == rf_raddr1[i])) ? mem_front_data[0]  :
                                       (MEM_valid  & ~mem_can_not_front_push[1]  & (mem_front_addr[1]  == rf_raddr1[i])) ? mem_front_data[1]  :
                                       (WB_valid & wb_front_valid[0] & (wb_front_addr[0] == rf_raddr1[i])) ? wb_front_data[0] :
                                       (WB_valid & wb_front_valid[1] & (wb_front_addr[1] == rf_raddr1[i])) ? wb_front_data[1] :
                                       rf_rdata1[i];
        assign  front_push_rdata2[i] =
                                       (rf_raddr2[i] == 5'b0) ? 32'b0 :
                                       (EXE2_valid & ~exe2_can_not_front_push[0] & (exe2_front_addr[0] == rf_raddr2[i])) ? exe2_front_data[0] :
                                       (EXE2_valid & ~exe2_can_not_front_push[1] & (exe2_front_addr[1] == rf_raddr2[i])) ? exe2_front_data[1] :
                                       (MEM_valid  & ~mem_can_not_front_push[0]  & (mem_front_addr[0]  == rf_raddr2[i])) ? mem_front_data[0]  :
                                       (MEM_valid  & ~mem_can_not_front_push[1]  & (mem_front_addr[1]  == rf_raddr2[i])) ? mem_front_data[1]  :
                                       (WB_valid & wb_front_valid[0] & (wb_front_addr[0] == rf_raddr2[i])) ? wb_front_data[0] :
                                       (WB_valid & wb_front_valid[1] & (wb_front_addr[1] == rf_raddr2[i])) ? wb_front_data[1] :
                                       rf_rdata2[i];
    end
endgenerate 
//ibar也在EXE2 所以可以直接赋值cacop_pc
assign  cancel_target = flush             ? flush_target :
                        ibar_cancel       ? idbar_pc     :
                        cacop_need_cancel ? cacop_pc     : 
                        br_taken          ? br_target    : flush_target;
//------------------------{front_push}end-------------------------//

//------------------------{stall}begin-------------------------//
wire  br_use_rj  [ISSUE - 1 : 0];
wire  br_use_rk  [ISSUE - 1 : 0];
wire  mem_load_we[ISSUE-1:0];
wire  rj_same_ld [ISSUE-1:0];
wire  rk_same_ld [ISSUE-1:0];
generate
    for (i = 0; i < ISSUE; i = i + 1) begin : mem_ID_stall_same_ld
        assign  mem_load_we[i] = MEM_valid & mem_need_stall_inst[i] & ~mem_can_not_front_push[i]
                                           & (MEM_rf_dest[i] != 5'd0);
        assign  rj_same_ld[i]  = ID_valid & br_use_rj[i] & (rf_raddr1[i] != 5'd0) &
                                 ( (mem_load_we[0] & (rf_raddr1[i] == MEM_rf_dest[0]))
                                 | (mem_load_we[1] & (rf_raddr1[i] == MEM_rf_dest[1])) );
        assign  rk_same_ld[i]  = ID_valid & br_use_rk[i] & (rf_raddr2[i] != 5'd0) &
                                 ( (mem_load_we[0] & (rf_raddr2[i] == MEM_rf_dest[0]))
                                 | (mem_load_we[1] & (rf_raddr2[i] == MEM_rf_dest[1])) );
    end
endgenerate


wire        EXE1_rf_gr_we       [ISSUE - 1 : 0];
wire [ 4:0] EXE1_rf_dest        [ISSUE - 1 : 0];
wire        EXE1_can_front    [ISSUE - 1 : 0];
wire [ 4:0] EXE2_rf_dest        [ISSUE - 1 : 0];
wire [ 4:0] MEM_rf_dest         [ISSUE - 1 : 0];
wire [ 4:0] WB_rf_dest          [ISSUE - 1 : 0];
wire        src1_stall          [ISSUE - 1 : 0];
wire        src2_stall          [ISSUE - 1 : 0];
wire        need_stall;
wire        exe2_need_stall_inst[ISSUE - 1 : 0];
wire        exe2_need_stall_csr [ISSUE - 1 : 0];
wire        mem_need_stall_inst [ISSUE - 1 : 0];
wire        mem_need_stall_csr  [ISSUE - 1 : 0];
wire        wb_need_stall_csr   [ISSUE - 1 : 0];
wire        mem_load_wait       [ISSUE - 1 : 0];

// =========================  decode 先发起请求，然后进入exe1再进行替换  ==========================
wire        ID_need_alu1_rj        [ISSUE - 1 : 0];
wire        ID_need_src2_withST    [ISSUE - 1 : 0];
wire        ID_need_alu2_rk        [ISSUE - 1 : 0];

wire [ 1:0] src1_capture_sel    [ISSUE - 1 : 0];
wire [ 1:0] src2_capture_sel    [ISSUE - 1 : 0];
// 和前面front_push的match格式一致：[1:0] = {slot0, slot1}
wire [ 1:0] exe1_capture_match_rdata1[ISSUE - 1 : 0];
wire [ 1:0] exe1_capture_match_rdata2[ISSUE - 1 : 0];
wire        src1_capture_valid  [ISSUE - 1 : 0];
wire        src2_capture_valid  [ISSUE - 1 : 0];

generate
    for(i=0;i<ISSUE;i=i+1)begin:gen_ID_EXE1_similar_front
        // 也就是exe1的dest刚好是decode的src的match
        //1. decode有两个slot
        //2. 一个有两个src
        //3. 一个src需要与exe1中两个slot计算出来的对比
        assign  exe1_capture_match_rdata1[i] = {
                    (rf_raddr1[i] != 5'd0) && ID_valid && EXE1_valid && EXE1_rf_gr_we[0] &&
                    (rf_raddr1[i] == EXE1_rf_dest[0]),//slot0
                    (rf_raddr1[i] != 5'd0) && ID_valid && EXE1_valid && EXE1_rf_gr_we[1] &&
                    (rf_raddr1[i] == EXE1_rf_dest[1])//slot1
                };
        assign  exe1_capture_match_rdata2[i] = {
                    (rf_raddr2[i] != 5'd0) && ID_valid && EXE1_valid && EXE1_rf_gr_we[0] &&
                    (rf_raddr2[i] == EXE1_rf_dest[0]),
                    (rf_raddr2[i] != 5'd0) && ID_valid && EXE1_valid && EXE1_rf_gr_we[1] &&
                    (rf_raddr2[i] == EXE1_rf_dest[1])
                };

        // 正常issue不会让两个EXE1 lane同时写同一个寄存器
        // 这里仍写完整：两个都命中时必须两个都能capture，并优先更年轻的lane1
        assign  src1_capture_valid[i] = ID_need_alu1_rj[i] & EXE1_allow_in &
                                        ~EXE1_need_cancel &
                                        // 匹配成功 & 对应槽可以前递
                                        (|exe1_capture_match_rdata1[i]) &
                                        (~exe1_capture_match_rdata1[i][1] | EXE1_can_front[0]) &
                                        (~exe1_capture_match_rdata1[i][0] | EXE1_can_front[1]);
        assign  src2_capture_valid[i] = ID_need_src2_withST[i] & EXE1_allow_in &
                                        ~EXE1_need_cancel &
                                        (|exe1_capture_match_rdata2[i]) &
                                        (~exe1_capture_match_rdata2[i][1] | EXE1_can_front[0]) &
                                        (~exe1_capture_match_rdata2[i][0] | EXE1_can_front[1]);
        // slot0 : 10 
        // slot1 : 01
        assign  src1_capture_sel[i] = ~src1_capture_valid[i]             ? 2'b00 :
                                       exe1_capture_match_rdata1[i][0]   ? 2'b10 : 2'b01;
        assign  src2_capture_sel[i] = ~src2_capture_valid[i]             ? 2'b00 :
                                       exe1_capture_match_rdata2[i][0]   ? 2'b10 : 2'b01;
    end
endgenerate
        
// =========================  decode 先发起请求，然后进入exe1再进行替换  ==========================

generate
    for (i = 0; i < ISSUE; i = i + 1) begin : gen_stall
        assign  mem_load_wait[i] = mem_need_stall_inst[i] & ~data_sram_data_ok;
        assign  src1_stall[i]    =
                                   (rf_raddr1[i] != 5'd0) && ID_valid &&
                                   ~src1_capture_valid[i] &&//无法exe1类前递就要stall
                                   ((|exe1_capture_match_rdata1[i]) ||
                                   ((rf_raddr1[i] == EXE2_rf_dest[0]) && EXE2_valid && ((exe2_need_stall_inst[0]) || exe2_need_stall_csr[0])) ||
                                   ((rf_raddr1[i] == EXE2_rf_dest[1]) && EXE2_valid && ((exe2_need_stall_inst[1]) || exe2_need_stall_csr[1])) ||
                                   ((rf_raddr1[i] == MEM_rf_dest[0])  && MEM_valid  && (mem_load_wait[0] || mem_need_stall_csr[0])) ||
                                   ((rf_raddr1[i] == MEM_rf_dest[1])  && MEM_valid  && (mem_load_wait[1] || mem_need_stall_csr[1])) ||
                                   ((rf_raddr1[i] == WB_rf_dest[0])   && WB_valid   && !flush & ~wb_can_not_front_push[0] && wb_need_stall_csr[0]) ||
                                   ((rf_raddr1[i] == WB_rf_dest[1])   && WB_valid   && !flush & ~wb_can_not_front_push[1] && wb_need_stall_csr[1]));
        assign  src2_stall[i]    =
                                   (rf_raddr2[i] != 5'd0) && ID_valid &&
                                   ~src2_capture_valid[i] &&
                                   ((|exe1_capture_match_rdata2[i]) ||
                                   ((rf_raddr2[i] == EXE2_rf_dest[0]) && EXE2_valid && ((exe2_need_stall_inst[0]) || exe2_need_stall_csr[0])) ||
                                   ((rf_raddr2[i] == EXE2_rf_dest[1]) && EXE2_valid && ((exe2_need_stall_inst[1]) || exe2_need_stall_csr[1])) ||
                                   ((rf_raddr2[i] == MEM_rf_dest[0])  && MEM_valid  && (mem_load_wait[0] || mem_need_stall_csr[0])) ||
                                   ((rf_raddr2[i] == MEM_rf_dest[1])  && MEM_valid  && (mem_load_wait[1] || mem_need_stall_csr[1])) ||
                                   ((rf_raddr2[i] == WB_rf_dest[0])   && WB_valid   && !flush & ~wb_can_not_front_push[0] && wb_need_stall_csr[0]) ||
                                   ((rf_raddr2[i] == WB_rf_dest[1])   && WB_valid   && !flush & ~wb_can_not_front_push[1] && wb_need_stall_csr[1]));
    end
endgenerate

wire        need_stall_s0;
wire        need_stall_s1;

assign  need_stall_s0 = src1_stall[0] | src2_stall[0] | rj_same_ld[0] | rk_same_ld[0];
assign  need_stall_s1 = src1_stall[1] | src2_stall[1] | rj_same_ld[1] | rk_same_ld[1];
// 只把「最老指令」的 stall 送给 ID_ready_go / 前端空端口，槽1 改走 decode 的 soft kill
assign  need_stall    = need_stall_s0;
// assign  need_stall        = src1_stall[0] | src1_stall[1] | src2_stall[0] | src2_stall[1] |
//                             rj_same_ld[0] | rj_same_ld[1] | rk_same_ld[0] | rk_same_ld[1];// 给br的都不是从dcache来的ld拿回来的，如果冲突就需要阻塞

wire    IDLE_stall;
reg     preIF1_IDLE_stall;
always @(posedge clk)begin
    if(!resetn)begin
        preIF1_IDLE_stall <= 1'b0;
    end
    else if (has_int)begin
        preIF1_IDLE_stall <= 1'b0;
    end
    else if (IDLE_stall)begin
        preIF1_IDLE_stall <= 1'b1;
    end
end
// 本拍 IDLE_stall 也要挡住取指，不能等寄存器晚一拍
wire  preIF1_idle_block = preIF1_IDLE_stall | IDLE_stall;
//------------------------{stall}end-------------------------//

//------------------------{req_to_dataok_trigger}begin-------------------------//
wire  req_to_dataok_trigger;
wire  inst_resp_discard;
//------------------------{req_to_dataok_trigger}end-------------------------//

//------------------------{branch prediction}begin---------------------------//

wire [7:0] query_ghr_snap;
wire [7:0] bht_update_ghr;

//btb
// query port: preIF lookup
wire        query_valid     [ISSUE-1:0];
wire [31:0] query_pc        [ISSUE-1:0];
wire        btb_query_hit   [ISSUE-1:0];//valid and tag match
wire [31:0] btb_query_target[ISSUE-1:0];
wire [ 1:0] query_type      [ISSUE-1:0];
// update port: Decode writes back real result
wire        update_valid;
wire [31:0] update_pc;
wire [31:0] update_target;//real target
wire [ 1:0] update_type;
btb u_btb(
    .clk           (clk                       ),
    .resetn        (resetn                    ),
    // query port: preIF lookup
    .query_valid0  (query_valid[0]            ),
    .query_pc0     (query_pc[0]               ),
    .query_hit0    (btb_query_hit[0]          ),//valid and tag match
    .query_target0 (btb_query_target[0]       ),
    .query_type0   (query_type[0]             ),

    .query_valid1  (query_valid[1]            ),
    .query_pc1     (query_pc[1]               ),
    .query_hit1    (btb_query_hit[1]          ),//valid and tag match
    .query_target1 (btb_query_target[1]       ),
    .query_type1   (query_type[1]             ),
    // update port: Decode writes back real result
    .update_valid  (update_valid              ),
    .update_pc     (update_pc                 ),
    .update_target (update_target             ),//real target
    .update_type   (update_type               ),
    //取消取指和错误预测
    .update_cancel (flush | cacop_need_cancel )
);

wire        query_taken     [ISSUE-1:0];
wire        update_taken;
`ifdef SCHOOL_OOO
reg [4:0] training_rob;
reg [31:0] training_pc;
reg train_control;
always @* begin
    training_rob=0; training_pc=0; train_control=0;
    for(integer c=0; c<3; c=c+1) if(ooo_commit[c].valid && branch_ctl[ooo_commit[c].rob].is_branch) begin
        training_rob=ooo_commit[c].rob; training_pc=ooo_commit[c].pc; train_control=1;
    end
end
assign update_valid = train_control && ((branch_outcome[training_rob] != branch_ctl[training_rob].pred_taken) ||
                       (branch_outcome[training_rob] && branch_successor[training_rob] != branch_ctl[training_rob].pred_next));
assign update_pc = training_pc;
assign update_target = branch_ctl[training_rob].target;
assign update_type = branch_ctl[training_rob].kind;
assign update_taken = branch_outcome[training_rob];
assign bht_update_valid = train_control && branch_ctl[training_rob].kind == 0;
assign bht_update_pc = training_pc;
assign bht_update_taken = branch_outcome[training_rob];
assign bht_update_ghr = branch_ctl[training_rob].ghr;
`endif
wire        bht_update_valid;
wire [31:0] bht_update_pc;
wire        bht_update_taken;
//bht
bht u_bht(
    .clk           (clk                       ),
    .resetn        (resetn                    ),
    // query port
    .query_valid0  (query_valid[0]            ),
    .query_pc0     (query_pc[0]               ),//pc being predicted
    .query_taken0  (query_taken[0]            ),//predict taken

    .query_valid1  (query_valid[1]            ),
    .query_pc1     (query_pc[1]               ),//pc being predicted
    .query_taken1  (query_taken[1]            ),//predict taken
    .query_ghr_snap  (query_ghr_snap  ),
    .update_ghr_snap (bht_update_ghr  ),
    // update port
    .update_valid  (bht_update_valid          ),//update BHT
    .update_pc     (bht_update_pc             ),//branch pc
    .update_taken  (bht_update_taken          ),//real taken
    .update_cancel (flush | cacop_need_cancel )//取消取指和错误预测
);

//ras
wire        push_valid;
wire [31:0] push_target;
wire        pop_valid;
wire        ras_query_hit   [ISSUE-1:0];
wire [31:0] ras_query_target[ISSUE-1:0];
ras u_ras(
    .clk           (clk                 ),
    .resetn        (resetn              ),
    // frontend query
    .query_valid0  (query_valid[0]      ),
    .query_hit0    (ras_query_hit[0]    ),
    .query_target0 (ras_query_target[0] ),

    .query_valid1  (query_valid[1]      ),
    .query_hit1    (ras_query_hit[1]    ),
    .query_target1 (ras_query_target[1] ),
    // backend real call update
    .push_valid    (push_valid          ),
    .push_target   (push_target         ),
    // backend real return update
    .pop_valid     (pop_valid           )
);
//------------------------{branch prediction}end---------------------------//

//------------------------{预测输出与跳转信号处理}begin-------------------------//
wire        br_taken;
wire [31:0] br_target;

wire        br_afterpred_taken;
wire [31:0] br_afterpred_target;

reg         br_afterpred_taken_r;
reg  [31:0] br_afterpred_target_r;

// this is the br inst need to cancel the preIF IF ID
wire        need_br_cancel;

//cacop cancel
wire [31:0] cacop_pc;
//[NOTICE:学一下]CE出口寄存器 <= 选通,WNS会好一些
always @(posedge clk) begin
    if (!resetn) begin
        br_afterpred_taken_r  <= 1'b0;
        br_afterpred_target_r <= 32'b0;
    end
    else begin
        `ifdef SCHOOL_OOO
        br_afterpred_taken_r <= (ooo_recovery_accept && !ooo_recovery_event.exception) ||
                               ooo_store_fetch_resume || ooo_false_hit_fire;
        br_afterpred_target_r <= ooo_recovery_accept ? branch_successor[ooo_recovery_event.rob] :
                                 ooo_store_fetch_resume ? ooo_store_fetch_pc+32'd4 :
                                 ooo_false_hit_next;
`else
        br_afterpred_taken_r  <= (flush || cacop_need_cancel) ? 1'b0
                                 : br_afterpred_taken;

        br_afterpred_target_r <= br_afterpred_target;
`endif
    end
end

assign  br_taken       = br_afterpred_taken_r;
assign  br_target      = br_afterpred_target_r;
assign  need_br_cancel = br_afterpred_taken_r;
//------------------------{预测输出与跳转信号处理}end-------------------------//

//------------------------{i/dbar need cancel}begins-------------------------//
wire          ibar_cancel;
wire          dbar_cancel;
wire   [31:0] idbar_pc;

wire          preIF_IF_ID_need_cancel;
wire          EXE1_need_cancel;
wire          EXE2_need_cancel;
wire          MEM_need_cancel;
wire          WB_need_cancel;

assign        preIF_IF_ID_need_cancel =
`ifdef SCHOOL_OOO
                                        ooo_head_fault |
`endif
                                        flush | need_br_cancel    | cacop_need_cancel | ibar_cancel;
assign        EXE1_need_cancel        = flush | ibar_cancel       | cacop_need_cancel;
// cacop_need_cancel当出现了要清除 icache 的时候说明从 preIF1->EXE1 拿到的指令都是不可信的，需要重取
// 和 ibar 这种纯血 cancel 不同，他不应该取消 exe2
assign        EXE2_need_cancel        = flush | ibar_cancel;
assign        MEM_need_cancel         = flush;
assign        WB_need_cancel          = flush;
//------------------------{i/dbar need cancel}end-------------------------//

//------------------------{5 pipeline bus + inst ram control}begin-------------------------//
localparam  preIF1_preIF2_slot0_bus_width = 152; // 144+8
localparam  preIF1_preIF2_bus_width       = 150; // 142+8
localparam  preIF2_IF_bus_width           = 114; // 106+8
localparam  IF_ID_bus_width               = 156; // 148+8
localparam                                     ID_EXE1_bus_width             = 244; // +1: slot_valid
localparam                                     EXE1_EXE2_bus_width           = 279; // +1: EXE1_ex
localparam                                     EXE2_MEM_bus_width            = 199;
localparam                                     MEM_WB_bus_width              = 223;

wire       [preIF1_preIF2_slot0_bus_width-1:0] preIF1_preIF2_bus_slot0;
wire       [preIF1_preIF2_bus_width-1:0]       preIF1_preIF2_bus            [ISSUE-1:1];
wire       [preIF2_IF_bus_width-1:0]           preIF2_IF_bus                [ISSUE-1:0];
wire       [IF_ID_bus_width-1:0]               IF_ID_bus                    [ISSUE-1:0];
wire       [ID_EXE1_bus_width-1:0]             ID_EXE1_bus                  [ISSUE-1:0];
wire       [EXE1_EXE2_bus_width-1:0]           EXE1_EXE2_bus                [ISSUE-1:0];
wire       [EXE2_MEM_bus_width-1:0]            EXE2_MEM_bus                 [ISSUE-1:0];
wire       [MEM_WB_bus_width-1:0]              MEM_WB_bus                   [ISSUE-1:0];
//------------------------{5-stage pipeline bus + inst ram control}end------------------------//

//------------------------{csr_regfile}begin-------------------------//
wire   [13:0] csr_num;
wire   [31:0] csr_rvalue;
wire          csr_we;
wire   [31:0] csr_wdata;

wire   [31:0] csr_wmask;
wire          csr_re;
wire          wb_ex;
wire          ipi_int_in;
wire   [31:0] wb_pc;
wire   [31:0] wb_vaddr;
wire   [5:0]  wb_ecode;
wire   [8:0]  wb_esubcode;
`ifdef SCHOOL_OOO
assign debug_commit_ecode = ooo_head_fault ? ooo_recovery_event.code[5:0] : 0;
assign debug_commit_esubcode = 0;
`else
assign        debug_commit_ecode    = wb_ecode;
assign        debug_commit_esubcode = wb_esubcode;
`endif
wire          has_int;
wire          csr_tcfg_init0;
wire          csr_CRMD_DA;
wire          csr_CRMD_PG;
//tlbreload 重填传入CSR
wire          ex_tlb_reload;

//ERTN 更改 CRMD
wire          ertn_valid;
// 更新BADV
wire          csr_tlb_reload0;
wire          csr_tlb_plv0;
wire          csr_tlb_reload1; 
wire          csr_tlb_plv1;     
// 更新TLBEHI ex_tlb
wire          ex_tlb;
//mat:存储访问类型
wire   [1:0]  csr_CRMD_DATF;
wire   [1:0]  csr_CRMD_DATM;
wire   [1:0]  dmw_mat0             [ISSUE-1:0];
wire   [1:0]  dmw_mat1             [ISSUE-1:0];
//mat
wire   [1:0]  inst_mat;
wire   [1:0]  data_mat;

//LLbit
wire          LLbit_wb;
wire          LLbit_wdata;
wire          LLbit;

assign        ipi_int_in            = 1'h0;


//----------------Icache 相关信号-----------
assign  inst_uncache_valid = SCHOOL_RAM_PROFILE ? (inst_mat != 2'b01) : (inst_mat == 2'b00);
assign  inst_uncache_wr    = inst_wr;
//---------------------------------------------

//----------------Dcache 相关信号-----------
`ifdef SCHOOL_OOO
wire [1:0] request_data_mat = store_selected ? fifo_rows[fifo_head].mat : data_mat;
assign data_uncache_valid = SCHOOL_RAM_PROFILE ? (request_data_mat != 2'b01) :
                            store_selected ? (fifo_rows[fifo_head].mat == 2'b00) : (data_mat == 2'b00);
assign data_uncache_wr    = issue_fifo_write;
`else
assign  data_uncache_valid = (data_mat == 2'b00);
assign  data_uncache_wr    = data_wr;
`endif
//---------------------------------------------

csr_regfile #(
    .SCHOOL_RAM_PROFILE          (SCHOOL_RAM_PROFILE),
    .TLBNUM                 (TLBNUM                 ),
    .ISSUE                  (ISSUE                  )
)u_csr_regfile (
    .clk                    (clk                    ),
    .resetn                 (resetn                 ),
    .csr_num                (csr_num                ),
    .csr_we                 (csr_we                 ),
    .csr_wmask              (csr_wmask              ),
    .csr_wvalue             (csr_wdata              ),
    .csr_re                 (csr_re                 ),
    .csr_rvalue             (csr_rvalue             ),
    .wb_ex                  (wb_ex                  ),
    .wb_ecode               (wb_ecode               ),
    .wb_esubcode            (wb_esubcode            ),
    .hw_int_in              (hw_int_in              ),
    .ipi_int_in             (ipi_int_in             ),
    .wb_pc                  (wb_pc                  ),
    .wb_vaddr               (wb_vaddr               ),
    .has_int                (has_int                ),
    .csr_tcfg_init0         (csr_tcfg_init0         ),
    .coreid_in              (32'b0                  ),
    //TLB与csr接口
    .csr_TLBEHI             (csr_TLBEHI             ),
    .csr_TLBIDX             (csr_TLBIDX             ),
    .csr_CRMD_PLV           (csr_CRMD_PLV           ),
    //tlbrd读 read port,写csr
    .r_index                (r_index                ),
    .s0_asid                (s0_asid                ),
    .s1_asid_without_invtlb (s1_asid_without_invtlb ),
    .r_e                    (r_e                    ),
    .r_vppn                 (r_vppn                 ),
    .r_ps                   (r_ps                   ),
    .r_asid                 (r_asid                 ),
    .r_g                    (r_g                    ),
    .r_ppn0                 (r_ppn0                 ),
    .r_plv0                 (r_plv0                 ),
    .r_mat0                 (r_mat0                 ),
    .r_d0                   (r_d0                   ),
    .r_v0                   (r_v0                   ),
    .r_ppn1                 (r_ppn1                 ),
    .r_plv1                 (r_plv1                 ),
    .r_mat1                 (r_mat1                 ),
    .r_d1                   (r_d1                   ),
    .r_v1                   (r_v1                   ),
    // write port [csr-tlb]
    .w_index                (w_index_from_csr       ),
    .w_e                    (w_e                    ),
    .w_vppn                 (w_vppn                 ),
    .w_ps                   (w_ps                   ),
    .w_asid                 (w_asid                 ),
    .w_g                    (w_g                    ),
    .w_ppn0                 (w_ppn0                 ),
    .w_plv0                 (w_plv0                 ),
    .w_mat0                 (w_mat0                 ),
    .w_d0                   (w_d0                   ),
    .w_v0                   (w_v0                   ),
    .w_ppn1                 (w_ppn1                 ),
    .w_plv1                 (w_plv1                 ),
    .w_mat1                 (w_mat1                 ),
    .w_d1                   (w_d1                   ),
    .w_v1                   (w_v1                   ),
    //rlbrd
    .tlbrd_we               (tlbrd_we               ),
    .csr_CRMD_DA            (csr_CRMD_DA            ),
    .csr_CRMD_PG            (csr_CRMD_PG            ),
    //tlbreload 重填传入CSR
    .ex_tlb_reload          (ex_tlb_reload          ),
    //DMW
    .dmw_vseg0              (dmw_vseg0              ),
    .dmw_found0             (dmw_found0             ),
    .dmw_pseg0              (dmw_pseg0              ),
    .dmw_vseg1              (dmw_vseg1              ),
    .dmw_found1             (dmw_found1             ),
    .dmw_pseg1              (dmw_pseg1              ),
    //ERTN 更改 CRMD
    .ertn_valid             (ertn_valid             ),
    // 更新BADV
    .csr_tlb_reload0        (csr_tlb_reload0        ),
    .csr_tlb_plv0           (csr_tlb_plv0           ),
    .csr_tlb_reload1        (csr_tlb_reload1        ),  
    .csr_tlb_plv1           (csr_tlb_plv1           ),
    //ex_tlb TLBEHI
    .ex_tlb                 (ex_tlb                 ),
    //mat:存储访问类型
    .csr_CRMD_DATF          (csr_CRMD_DATF          ),
    .csr_CRMD_DATM          (csr_CRMD_DATM          ),
    .dmw_mat0               (dmw_mat0               ),
    .dmw_mat1               (dmw_mat1               ),
    //LLbit
    .LLbit_wb               (LLbit_wb               ),
    .LLbit_wdata            (LLbit_wdata            ),
    .LLbit                  (LLbit                  )
);
//------------------------{csr_regfile}end-------------------------//

//------------------------{5-stage pipeline instantiation}begin-------------------------//
pre_IF1 #(
    .SCHOOL_RAM_PROFILE          (SCHOOL_RAM_PROFILE),
    .slot0_outbus_width      (preIF1_preIF2_slot0_bus_width ),
    .outbus_width            (preIF1_preIF2_bus_width       ),
    .ISSUE                   (ISSUE                         )
) u_pre_IF1
(
`ifdef SCHOOL_WIDE
    .preIF1_wide_count(preIF1_wide_count),
`endif
    .clk                     (clk                           ),
    .resetn                  (resetn                        ),
    //control signal
    .valid_in                (valid_in                      ),
    .preIF1_allow_in         (preIF1_allow_in               ),
    .preIF1_valid            (preIF1_valid                  ),
    .preIF1_ready_go         (preIF1_ready_go               ),

    .preIF1_preIF2_bus_slot0 (preIF1_preIF2_bus_slot0       ),
    .preIF1_preIF2_bus       (preIF1_preIF2_bus             ),
    //cancel
    .preIF1_need_cancel      (preIF_IF_ID_need_cancel       ),
    //stall
    .need_stall              (need_stall                    ),
    .cancel_target           (cancel_target                 ),
    // search port 0 (for fetch the inst)
    .s0_vppn                 (s0_vppn                       ),
    .s0_va_bit12             (s0_va_bit12                   ),
    .s0_found                (s0_found                      ),
    .s0_index                (s0_index                      ), // 实际使用的index位宽为log2(TLBNUM)
    .s0_ppn                  (s0_ppn                        ),
    .s0_ps                   (s0_ps                         ),
    .s0_plv                  (s0_plv                        ),
    .s0_mat                  (s0_mat                        ),
    .s0_d                    (s0_d                          ),
    .s0_v                    (s0_v                          ),
    //tlb_ex
    .ex_tlb_reload0          (ex_tlb_reload0                ),//tlb重填异常
    .ex_tlb_preif_unvalid    (ex_tlb_preif_unvalid          ),//tlb取指页无效
    .ex_tlb_plv0             (ex_tlb_plv0                   ),//tlb的页权限上访
    .tlb_inst_req            (tlb_inst_req                  ),
    //DMW
    .dmw_vseg0               (dmw_vseg0                     ),
    .dmw_found0              (dmw_found0                    ),
    .dmw_pseg0               (dmw_pseg0                     ),
    //CRMD PG DA
    .csr_CRMD_DA             (csr_CRMD_DA                   ),
    .csr_CRMD_PG             (csr_CRMD_PG                   ),
    .csr_CRMD_DATF           (csr_CRMD_DATF                 ),
    .dmw_mat0                (dmw_mat0                      ),
    //branch prediction
    // query port: preIF lookup
    .query_valid             (query_valid                   ),
    .query_pc                (query_pc                      ),
    .btb_query_hit           (btb_query_hit                 ),//valid and tag match
    .btb_query_target        (btb_query_target              ),
    .ras_query_hit           (ras_query_hit                 ),//valid and tag match
    .ras_query_target        (ras_query_target              ),
    .query_type              (query_type                    ),
    .query_taken             (query_taken                   ),//predict taken

    .query_ghr_snap          (query_ghr_snap),

    //IDLE
    .preIF1_IDLE_stall       (preIF1_idle_block             )
);

pre_IF2 #(
    .SCHOOL_RAM_PROFILE          (SCHOOL_RAM_PROFILE),
    .slot0_inbus_width            (preIF1_preIF2_slot0_bus_width ),
    .inbus_width                  (preIF1_preIF2_bus_width       ),
    .outbus_width                 (preIF2_IF_bus_width           ),
    .ISSUE                        (ISSUE                         )
) u_pre_IF2
(
`ifdef SCHOOL_WIDE
    .preIF1_wide_count(preIF1_wide_count), .preIF2_wide_count(preIF2_wide_count),
`endif
    .clk                          (clk                           ),
    .resetn                       (resetn                        ),
    //control signal
    .preIF1_preIF2_valid          (preIF1_preIF2_valid           ),
    .preIF2_allow_in              (preIF2_allow_in               ),
    .preIF2_valid                 (preIF2_valid                  ),
    .preIF2_ready_go              (preIF2_ready_go               ),

    .preIF1_preIF2_bus_slot0      (preIF1_preIF2_bus_slot0       ),
    .preIF1_preIF2_bus            (preIF1_preIF2_bus             ),
    .preIF2_IF_bus                (preIF2_IF_bus                 ),
    //cancel
    .preIF2_need_cancel           (preIF_IF_ID_need_cancel       ),
    //stall
    .need_stall                   (need_stall                    ),
    //handshake
    .inst_sram_req                (inst_sram_req                 ),
    .inst_sram_wr                 (inst_sram_wr                  ), // 1表示write 0表示read
    .inst_sram_wstrb              (inst_sram_wstrb               ),// wstrb 对应原始数据的字节写使能
    .inst_sram_size               (inst_sram_size                ),
    .inst_sram_addr_without_cacop (inst_sram_addr_without_cacop  ),
    .inst_sram_wdata              (inst_sram_wdata               ),
    .inst_sram_addr_ok            (inst_sram_addr_ok             ),
    .IF_allow_in                  (IF_allow_in                   ),
    .inst_sram_data_ok            (inst_sram_data_ok             ),
    .req_to_dataok_trigger        (req_to_dataok_trigger         ),
    .inst_resp_discard            (inst_resp_discard             ),
    //CRMD
    .csr_CRMD_DA                  (csr_CRMD_DA                   ),
    .csr_CRMD_PG                  (csr_CRMD_PG                   ),
    //说明s1_mat是已经换算好的？
    .inst_mat                     (inst_mat                      ),
    .inst_wr                      (inst_wr                       )
);

fetch #(
    .inbus_width           (preIF2_IF_bus_width     ),
    .outbus_width          (IF_ID_bus_width         ),
    .ISSUE                 (ISSUE                   )
)u_fetch(
`ifdef SCHOOL_WIDE
    .preIF2_wide_count(preIF2_wide_count), .ooo_if_packet(ooo_if_packet), .ooo_if_count(ooo_if_count),
`endif
    .clk                   (clk                     ),
    .resetn                (resetn                  ),
    //control signal
    .preIF2_IF_valid       (preIF2_IF_valid         ),
    .IF_valid              (IF_valid                ),
    .IF_allow_in           (IF_allow_in             ),
    .IF_ready_go           (IF_ready_go             ),
    //bus
    .preIF2_IF_bus         (preIF2_IF_bus           ),
    .IF_ID_bus             (IF_ID_bus               ),
    //cancel
    .IF_need_cancel        (preIF_IF_ID_need_cancel ),
    //stall
    .need_stall            (need_stall              ),
    //handshake
    .inst_sram_data_ok     (inst_sram_data_ok       ),
    .inst_sram_rdata       (inst_sram_rdata         ),
    .ID_allow_in           (ID_allow_in             ),
    .inst_resp_discard     (inst_resp_discard       ),
    .req_to_dataok_trigger (req_to_dataok_trigger   ),
    //ID_can_accept_IF
    .ID_can_accept_IF      (ID_can_accept_IF        )
);

decode #(
    .inbus_width         (IF_ID_bus_width         ),
    .outbus_width        (ID_EXE1_bus_width       ),
    .ISSUE               (ISSUE                   )
)u_decode(
`ifdef SCHOOL_OOO
    .ooo_dispatch_count(ooo_dispatch_count), .ooo_dispatch(ooo_dispatch),
    .ooo_dispatch_take(ooo_dispatch_take), .ooo_allocation(ooo_allocation),
    .ooo_head_rob(ooo_head_rob), .ooo_phys_ready(ooo_phys_ready), .ooo_iq_free(ooo_iq_free),
    .ooo_load_can_start(ooo_load_can_start), .ooo_oldest_load_rob(ooo_oldest_load_rob),
    .ooo_store_can_start(ooo_store_can_start), .ooo_lsq_tail(load_tail),
    .ooo_dispatch_store(ooo_dispatch_store), .ooo_pick_store(ooo_pick_store), .ooo_pick_lsq(ooo_pick_lsq),
    .ooo_disp_is_branch(ooo_dispatch_ctl.is_branch),
    .ooo_disp_cmp(ooo_dispatch_ctl.cmp),
    .ooo_disp_kind(ooo_dispatch_ctl.kind),
    .ooo_disp_target(ooo_dispatch_ctl.target),
    .ooo_disp_pred_next(ooo_dispatch_ctl.pred_next),
    .ooo_disp_pred_taken(ooo_dispatch_ctl.pred_taken),
    .ooo_disp_pred_hit(ooo_dispatch_ctl.pred_hit),
    .ooo_disp_ghr(ooo_dispatch_ctl.ghr),
    .ooo_disp_fault(ooo_dispatch_ctl.fault),
    .ooo_disp_code(ooo_dispatch_ctl.code),
    .ooo_disp_info(ooo_dispatch_ctl.info), .ooo_recovery_event(ooo_recovery_event),
    .ooo_pick_load(ooo_pick_load), .ooo_recovery_clear(ooo_recovery_accept), .ooo_fault_halted(ooo_fault_halted),
    .ooo_pick_valid(ooo_pick_valid), .ooo_pick_id(ooo_pick_id), .ooo_start_fire(ooo_start_accept[0]),
    .ooo_src0_value(ooo_read_data[0]), .ooo_src1_value(ooo_read_data[1]),
`ifdef SCHOOL_WIDE
    .ooo_if_packet(ooo_if_packet), .ooo_if_count(ooo_if_count), .ooo_wide_control(ooo_wide_control),
    .ooo_store_serialize(!SCHOOL_RAM_PROFILE), .ooo_store_fetch_wait(ooo_store_fetch_wait),
    .ooo_fast_pick_valid(ooo_fast_pick_valid), .ooo_fast_pick_id(ooo_fast_pick_id),
    .ooo_fast_fire(ooo_start_accept[2:1]), .ooo_fast_src0(ooo_fast_src0), .ooo_fast_src1(ooo_fast_src1),
    .ooo_execute_ready(ooo_execute_ready), .ooo_issue_ready(ooo_issue_ready),
    .ooo_issue_valid(ooo_issue_valid), .ooo_issue_id(ooo_issue_id),
    .ooo_fast_op(ooo_fast_op), .ooo_fast_a(ooo_fast_a), .ooo_fast_b(ooo_fast_b),
`endif
`endif
    .clk                 (clk                     ),
    .resetn              (resetn                  ),
    //control signal
    .ID_valid            (ID_valid                ),
    .IF_ID_valid         (IF_ID_valid             ),
    .ID_allow_in         (ID_allow_in             ),
    .ID_ready_go         (ID_ready_go             ),
    
    .IF_ID_bus           (IF_ID_bus               ),//bus
    .ID_EXE1_bus         (ID_EXE1_bus             ),
    //br_prediction
    .br_afterpred_taken  (br_afterpred_taken      ),
    .br_afterpred_target (br_afterpred_target     ),

    .rf_raddr1           (rf_raddr1               ),//decode src1&2 address   ---- stall need use 
    .rf_raddr2           (rf_raddr2               ),
    .rf_raddr1_slot0_bank1 (rf_raddr1_slot0_bank1 ),
    .rf_raddr1_slot0_bank2 (rf_raddr1_slot0_bank2 ),
    .rf_raddr1_slot0_bank3 (rf_raddr1_slot0_bank3 ),
    .rf_raddr2_slot0_bank1 (rf_raddr2_slot0_bank1 ),
    .rf_raddr2_slot0_bank2 (rf_raddr2_slot0_bank2 ),
    .rf_raddr2_slot0_bank3 (rf_raddr2_slot0_bank3 ),
    .rf_rdata1           (front_push_rdata1       ),
    .rf_rdata2           (front_push_rdata2       ),//have been front_push 
    // br前递数据没有ld相关
    .br_rdata1           (front_push_br_rdata1    ),
    .br_rdata2           (front_push_br_rdata2    ),
    .br_use_rj           (br_use_rj               ),
    .br_use_rk           (br_use_rk               ),
    .ID_need_alu1_rj     (ID_need_alu1_rj         ),
    .ID_need_src2_withST (ID_need_src2_withST     ),
    .ID_need_alu2_rk     (ID_need_alu2_rk         ),
    //cancel
    .ID_need_cancel      (preIF_IF_ID_need_cancel ),
    //stall
    .need_stall          (need_stall              ),
    .need_stall_s1       (need_stall_s1           ),
    //中断
    .has_int             (has_int                 ),
    //branch prediction
    // update port: Decode writes back real result
`ifdef SCHOOL_OOO
    .update_valid        (),
    .bht_update_valid    (),
    .bht_update_pc       (),
    .bht_update_taken    (),
    .update_pc           (),
    .update_target       (),//real target
    .update_type         (),
    .update_taken        (),//real taken

    .bht_update_ghr (),
`else
    .update_valid        (update_valid            ),
    .bht_update_valid    (bht_update_valid        ),
    .bht_update_pc       (bht_update_pc           ),
    .bht_update_taken    (bht_update_taken        ),
    .update_pc           (update_pc               ),
    .update_target       (update_target           ),//real target
    .update_type         (update_type             ),
    .update_taken        (update_taken            ),//real taken

    .bht_update_ghr (bht_update_ghr),
`endif
    // backend real call update
    .push_valid          (push_valid              ),
    .push_target         (push_target             ),
    // backend real return update
    .pop_valid           (pop_valid               ),
    //PLV
    .csr_CRMD_PLV        (csr_CRMD_PLV            ),
    //ID_can_accept_IF
    .ID_can_accept_IF    (ID_can_accept_IF        )
);

exe1 #(
    .inbus_width        (ID_EXE1_bus_width   ),
    .outbus_width       (EXE1_EXE2_bus_width ),
    .ISSUE              (ISSUE               )
)u_exe1(
`ifdef SCHOOL_OOO
`ifdef SCHOOL_WIDE
    .ooo_fast_start(ooo_issue_valid[2:1]), .ooo_fast_start_ready(ooo_fast_start_ready),
    .ooo_fast_pick_id(ooo_fast_execute_id), .ooo_fast_op(ooo_fast_op), .ooo_fast_a(ooo_fast_a), .ooo_fast_b(ooo_fast_b),
    .ooo_fast_result_valid(ooo_fast_result_valid), .ooo_fast_result_id(ooo_fast_result_id),
    .ooo_fast_result(ooo_fast_result), .ooo_fast_result_accept(ooo_source_accept[4:3]),
`endif
    .ooo_compare(branch_ctl[tag_exe1.rob].cmp), .ooo_target(branch_ctl[tag_exe1.rob].target), .ooo_branch_taken(ooo_branch_taken), .ooo_branch_next(ooo_branch_next),
`endif
    .clk                (clk                 ),
    .resetn             (resetn              ),
    //control signal
    .EXE1_ready_go      (EXE1_ready_go       ),
    .EXE1_valid         (EXE1_valid          ),
    .ID_EXE1_valid      (ID_EXE1_valid       ),
    .EXE1_allow_in      (EXE1_allow_in       ),
    
    .ID_EXE1_bus        (ID_EXE1_bus         ),//bus
`ifdef SCHOOL_OOO
    .src1_capture_sel(ooo_no_forward),
    .src2_capture_sel(ooo_no_forward),
`else
    .src1_capture_sel   (src1_capture_sel     ),
    .src2_capture_sel   (src2_capture_sel     ),
`endif
    .ID_need_alu2_rk(ID_need_alu2_rk  ),
    .EXE1_EXE2_bus      (EXE1_EXE2_bus       ),
    //stall
    .EXE1_rf_dest       (EXE1_rf_dest        ),
    .EXE1_rf_gr_we      (EXE1_rf_gr_we       ),
    .EXE1_can_front   (EXE1_can_front    ),
    //cancel
    .EXE1_need_cancel   (EXE1_need_cancel    ),
    //stable counter
    .stable_counter     (stable_counter      ),
    // search port 1 (for load/store the data)
    .s1_vppn            (s1_vppn             ),
    .s1_va_bit12        (s1_va_bit12         ),
    .tlbinv_asid        (tlbinv_asid         ),
    .s1_found           (s1_found            ),
    .s1_index           (s1_index            ),
    .s1_ppn             (s1_ppn              ),
    .s1_ps              (s1_ps               ),
    .s1_plv             (s1_plv              ),
    .s1_mat             (s1_mat              ),
    .s1_d               (s1_d                ),
    .s1_v               (s1_v                ),
    .csr_TLBEHI         (csr_TLBEHI          ),
    //invtlb
    .invtlb_None_ex     (invtlb_None_ex      ),
    .invtlb_valid       (invtlb_valid        ),
    .invtlb_index       (invtlb_index        ),
    .invtlb_op          (invtlb_op           ),
    //CRMD PG DA
    .csr_CRMD_DA        (csr_CRMD_DA         ),
    .csr_CRMD_PG        (csr_CRMD_PG         ),
    //tlb_ex
    .ex_tlb_reload1     (ex_tlb_reload1      ),//tlb重填异常
    .ex_tlb_ld_unvalid  (ex_tlb_ld_unvalid   ),//tlb的load页无效
    .ex_tlb_st_unvalid  (ex_tlb_st_unvalid   ),//tlb的store页无效
    .ex_tlb_plv1        (ex_tlb_plv1         ),//tlb的页权限上访
    .ex_tlb_page_modify (ex_tlb_page_modify  ),//tlb页修改
    .tlb_data_req       (tlb_data_req        ),
    .tlb_load_req       (tlb_load_req        ),
    .tlb_store_req      (tlb_store_req       ),
    //DMW
    .dmw_vseg1          (dmw_vseg1           ),
    .dmw_found1         (dmw_found1          ),
    .dmw_pseg1          (dmw_pseg1           ),
    //mat:存储访问类型
    .csr_CRMD_DATM      (csr_CRMD_DATM       ),
    .dmw_mat1           (dmw_mat1            ),
    //from exe2 mem wb
    .older_ex_for_exe1  (older_ex_for_exe1   )
);

exe2 #(
    .inbus_width             (EXE1_EXE2_bus_width     ),
    .outbus_width            (EXE2_MEM_bus_width      ),
    .ISSUE                   (ISSUE                   )
)u_exe2(
    .clk                     (clk                     ),
    .resetn                  (resetn                  ),
    //control signal
    .EXE2_ready_go           (EXE2_ready_go           ),
    .EXE2_MEM_fire           (EXE2_MEM_fire           ),
    .EXE2_valid              (EXE2_valid              ),
    .EXE1_EXE2_valid         (EXE1_EXE2_valid         ),
    .EXE2_allow_in           (EXE2_allow_in           ),
    
    .EXE1_EXE2_bus           (EXE1_EXE2_bus           ),//bus
    .EXE2_MEM_bus            (EXE2_MEM_bus            ),
    //stall
    .EXE2_rf_dest            (EXE2_rf_dest            ),
    .need_stall_inst         (exe2_need_stall_inst    ),
    .need_stall_csr          (exe2_need_stall_csr     ),
    //front_push
    .exe2_front_data         (exe2_front_data         ),
    .exe2_front_addr         (exe2_front_addr         ),
    //can_not_front_push
    .exe2_can_not_front_push (exe2_can_not_front_push ),
    //cancel
    .EXE2_need_cancel        (EXE2_need_cancel        ),
    .flush                   (flush                   ),
    //ex
    .older_ex_for_exe2       (older_ex_for_exe2       ),
    .EXE2_ex                 (EXE2_ex                 ),
`ifdef SCHOOL_OOO
    .suppress_unoffered_load(suppress_unoffered_load), .ooo_exe2_load(ooo_exe2_load), .ooo_load_fault_code(ooo_load_fault_code),
    .ooo_exe2_store(ooo_exe2_store), .ooo_store_permitted(ooo_store_permitted),
    .ooo_load_vaddr(ooo_load_vaddr), .ooo_load_mmio_blocked(ooo_load_mmio_blocked),
`endif
    //handshake
`ifdef SCHOOL_OOO
    .data_sram_req           (ooo_agu_req),
    .data_sram_wr            (),
    .data_sram_wstrb         (ooo_agu_wstrb),
    .data_sram_size          (ooo_agu_size),
    .data_sram_addr          (ooo_agu_addr),
    .data_sram_wdata         (ooo_agu_wdata),
    .data_sram_addr_ok       (!store_selected && data_sram_addr_ok),
    .data_sram_data_ok       (ooo_load_rsp_fire),
`else
    .data_sram_req           (data_sram_req           ),
    .data_sram_wr            (data_sram_wr            ),
    .data_sram_wstrb         (data_sram_wstrb         ),
    .data_sram_size          (data_sram_size          ),
    .data_sram_addr          (data_sram_addr          ),
    .data_sram_wdata         (data_sram_wdata         ),
    .data_sram_addr_ok       (data_sram_addr_ok       ),
    .data_sram_data_ok       (data_sram_data_ok       ),
`endif
    .MEM_allow_in            (MEM_allow_in            ),
    //uncache
    .data_mat                (data_mat                ),
    .data_wr                 (data_wr                 ),
    //cacop
    .csr_CRMD_PLV            (csr_CRMD_PLV            ),
    .cache_code              (cache_code              ),
    .cacop_valid             (cacop_valid             ),
    .cacop_done              (cacop_done              ),
    .cacop_pc                (cacop_pc                ),
    //system inst_need_cancel
    .ibar_cancel             (ibar_cancel             ),
    .dbar_cancel             (dbar_cancel             ),
    .idbar_pc                (idbar_pc                ),
    .LLbit_wb                (LLbit_wb                ),
    .LLbit_wdata             (LLbit_wdata             ),
    .LLbit                   (LLbit                   )
);

mem #(
    .inbus_width            (EXE2_MEM_bus_width     ),
    .outbus_width           (MEM_WB_bus_width       ),
    .ISSUE                  (ISSUE                  )
)u_mem(
    .clk                    (clk                    ),
    .resetn                 (resetn                 ),
    //control signal
    .MEM_valid              (MEM_valid              ),
    .EXE2_MEM_valid         (EXE2_MEM_valid         ),
    .MEM_allow_in           (MEM_allow_in           ),
    .MEM_ready_go           (MEM_ready_go           ),
    .EXE2_MEM_bus           (EXE2_MEM_bus           ),//bus
    .MEM_WB_bus             (MEM_WB_bus             ),
    //stall
    .MEM_rf_dest            (MEM_rf_dest            ),
    .need_stall_inst        (mem_need_stall_inst    ),
    .need_stall_csr         (mem_need_stall_csr     ),
    //front_push
    .mem_front_data_nonld   (mem_front_data_nonld   ),
    .mem_front_data         (mem_front_data         ),
    .mem_front_addr         (mem_front_addr         ),
    //cancel
    .MEM_need_cancel        (MEM_need_cancel        ),
    .older_ex_for_mem       (older_ex_for_mem       ),
    //ex_front
    .MEM_ex                 (MEM_ex                 ),
    //handshake
    .data_sram_data_ok      (data_sram_data_ok      ),
    .data_sram_rdata        (data_sram_rdata        ),
    .WB_allow_in            (WB_allow_in            ),
     //can_not_front_push
    .mem_can_not_front_push (mem_can_not_front_push )
);

wb #(
    .inbus_width            (MEM_WB_bus_width       ),
    .ISSUE                  (ISSUE                  )
)u_wb(
    .clk                    (clk                    ),
    .resetn                 (resetn                 ),
    //control signal
    .WB_valid               (WB_valid               ),
    .MEM_WB_valid           (MEM_WB_valid           ),
    .WB_allow_in            (WB_allow_in            ),
    .WB_ready_go            (WB_ready_go            ),
    
    .MEM_WB_bus             (MEM_WB_bus             ),
`ifdef SCHOOL_OOO
    .debug_wb_pc(), .debug_wb_rf_wdata(), .debug_wb_rf_we(), .debug_wb_rf_wnum(),
    .debug_commit_valid(ooo_wb_valid), .debug_commit_exception(), .debug_commit_pc(),
    .debug_commit_rf_wen(), .debug_commit_rf_wnum(), .debug_commit_rf_wdata(),
    .rf_waddr(), .rf_wdata(ooo_wb_data), .rf_we(),
`else
    .debug_wb_pc            (debug_wb_pc            ),
    .debug_wb_rf_wdata      (debug_wb_rf_wdata      ),
    .debug_wb_rf_we         (debug_wb_rf_we         ),
    .debug_wb_rf_wnum       (debug_wb_rf_wnum       ),
    .debug_commit_valid     (debug_commit_valid     ),
    .debug_commit_exception (debug_commit_exception ),
    .debug_commit_pc        (debug_commit_pc        ),
    .debug_commit_rf_wen    (debug_commit_rf_wen    ),
    .debug_commit_rf_wnum   (debug_commit_rf_wnum   ),
    .debug_commit_rf_wdata  (debug_commit_rf_wdata  ),
    .rf_waddr               (rf_waddr               ),
    .rf_wdata               (rf_wdata               ),
    .rf_we                  (rf_we                  ),
`endif
    //stall
    .WB_rf_dest             (WB_rf_dest             ),
    .need_stall_csr         (wb_need_stall_csr      ),
    //front_push
    .wb_front_valid         (wb_front_valid         ),
    .wb_front_data          (wb_front_data          ),
    .wb_front_addr          (wb_front_addr          ),
     //can_not_front_push
    .wb_can_not_front_push  (wb_can_not_front_push  ),
    //csr   
    .csr_rvalue             (csr_rvalue             ),
    .csr_num                (csr_num                ),
    .csr_wdata              (csr_wdata              ),
    .csr_wmask              (csr_wmask              ),
    .csr_we                 (csr_we                 ),
    .csr_re                 (csr_re                 ),
    .flush_target           (flush_target           ),
    .flush                  (flush                  ),
    //cancel
    .WB_need_cancel         (WB_need_cancel         ),
    //wb接口
    .wb_pc                  (wb_pc                  ),
    .wb_ex                  (wb_ex                  ),
    .wb_vaddr               (wb_vaddr               ),
    .ecode                  (wb_ecode               ),
    .esubcode               (wb_esubcode            ),
    //ex_front
    .WB_ex                  (WB_ex                  ),
    //tlbrd
    .tlbrd_we               (tlbrd_we               ),
    .tlbwr_we               (tlbwr_we               ),
    .tlbfill_we             (tlbfill_we             ),
    //tlbidx
    .csr_TLBIDX             (csr_TLBIDX             ),
    //tlbreload 重填传入CSR
    .ex_tlb_reload          (ex_tlb_reload          ),
    //ERTN 更改 CRMD
    .ertn_valid             (ertn_valid             ),
    // 更新 csr_regfile 相关的 BADV
    .csr_tlb_reload0        (csr_tlb_reload0        ),
    .csr_tlb_plv0           (csr_tlb_plv0           ),
    .csr_tlb_reload1        (csr_tlb_reload1        ),  
    .csr_tlb_plv1           (csr_tlb_plv1           ),
    //ex_tlb TLBEHI
    .ex_tlb                 (ex_tlb                 ),
    //IDLE
    .csr_has_int            (has_int                ),
    .csr_tcfg_init0         (csr_tcfg_init0         ),
    .IDLE_stall             (IDLE_stall             )
);
//------------------------{5-stage pipeline instantiation}end-------------------------//

endmodule
