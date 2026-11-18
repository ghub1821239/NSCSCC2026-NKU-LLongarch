`ifdef SCHOOL_OOO
`include "csr_def.vh"
import ooo_contract::*;
`endif
module decode #(
    parameter  inbus_width  = 148,
    parameter  outbus_width = 244,
    parameter  ISSUE        = 2   
)(
`ifdef SCHOOL_WIDE
    input wire [inbus_width-1:0] ooo_if_packet[0:3],
    input wire [2:0] ooo_if_count,
    input wire ooo_store_serialize, ooo_store_fetch_wait,
    output school_control_t ooo_wide_control[0:2],
    output logic [1:0] ooo_fast_pick_valid,
    output allocation_t ooo_fast_pick_id[0:1],
    input wire [1:0] ooo_fast_fire,
    input wire [2:0] ooo_execute_ready,
    output wire [2:0] ooo_issue_ready,
    output reg [2:0] ooo_issue_valid,
    output allocation_t ooo_issue_id[0:2],
    input wire [31:0] ooo_fast_src0[0:1], ooo_fast_src1[0:1],
    output logic [18:0] ooo_fast_op[0:1],
    output logic [31:0] ooo_fast_a[0:1], ooo_fast_b[0:1],
`endif
`ifdef SCHOOL_OOO
    output wire [1:0]              ooo_dispatch_count,
    output candidate_t             ooo_dispatch[0:2],
    input wire [1:0]               ooo_dispatch_take,
    input allocation_t             ooo_allocation[0:2],
    input wire [4:0]               ooo_head_rob,
    input wire [63:0]              ooo_phys_ready,
    input wire                     ooo_load_can_start,
    input wire                     ooo_store_can_start,
    input wire [2:0]               ooo_lsq_tail,
    output wire                    ooo_dispatch_store,
    output logic                   ooo_pick_store,
    output wire [2:0]              ooo_pick_lsq,
    input wire [4:0]               ooo_oldest_load_rob,
    input wire                     ooo_recovery_clear, ooo_fault_halted,
    input recovery_t               ooo_recovery_event,
    output logic  ooo_disp_is_branch,
    output logic [2:0] ooo_disp_cmp,
    output logic [1:0] ooo_disp_kind,
    output logic [31:0] ooo_disp_target,
    output logic [31:0] ooo_disp_pred_next,
    output logic  ooo_disp_pred_taken,
    output logic  ooo_disp_pred_hit,
    output logic [7:0] ooo_disp_ghr,
    output logic  ooo_disp_fault,
    output logic [7:0] ooo_disp_code,
    output logic [31:0] ooo_disp_info,
    output logic                   ooo_pick_load,
    output logic [4:0]             ooo_iq_free,
    output logic                   ooo_pick_valid,
    output allocation_t            ooo_pick_id,
    input wire                     ooo_start_fire,
    input wire [31:0]              ooo_src0_value, ooo_src1_value,
`endif
    input  wire                    clk,
    input  wire                    resetn,
    //control signal
    input  wire                    IF_ID_valid,
    input  wire                    ID_allow_in,
    output reg                     ID_valid,
    output wire                    ID_ready_go,
    
    //bus
    input  wire [inbus_width-1:0]  IF_ID_bus          [ISSUE - 1 : 0],//bus
    output wire [outbus_width-1:0] ID_EXE1_bus        [ISSUE - 1 : 0],
    //regfile
        // addr
    output wire [4:0]              rf_raddr1          [ISSUE - 1 : 0],
    output wire [4:0]              rf_raddr2          [ISSUE - 1 : 0],
    output wire [2:0]              rf_raddr1_slot0_bank1,
    output wire [2:0]              rf_raddr1_slot0_bank2,
    output wire [2:0]              rf_raddr1_slot0_bank3,
    output wire [2:0]              rf_raddr2_slot0_bank1,
    output wire [2:0]              rf_raddr2_slot0_bank2,
    output wire [2:0]              rf_raddr2_slot0_bank3,
        // data
    input  wire [31:0]             rf_rdata1          [ISSUE - 1 : 0],
    input  wire [31:0]             rf_rdata2          [ISSUE - 1 : 0],
        // br相关使用的都是非ld前递的
    input  wire [31:0]             br_rdata1          [ISSUE - 1 : 0],
    input  wire [31:0]             br_rdata2          [ISSUE - 1 : 0],
    output wire                    br_use_rj          [ISSUE - 1 : 0],
    output wire                    br_use_rk          [ISSUE - 1 : 0],
    output wire                    ID_need_alu1_rj   [ISSUE - 1 : 0],
    output wire                    ID_need_src2_withST   [ISSUE - 1 : 0],
    output wire                    ID_need_alu2_rk[ISSUE - 1 : 0],

    //cancel control
    input  wire                    ID_need_cancel,
    //prediction
    output wire                    br_afterpred_taken,
    output wire [31:0]             br_afterpred_target,
    //stall
    input  wire                    need_stall,
    input  wire                    need_stall_s1,
    input  wire                    has_int,
    //branch prediction
    //更新端口：Decode确定真实跳转后更新BTB
    output wire                    update_valid,
    output wire                    bht_update_valid,
    output wire [31:0]             bht_update_pc,
    output wire                    bht_update_taken,
    output wire [31:0]             update_pc,
    output wire [31:0]             update_target,//真实目标地址
    output wire [1:0]              update_type,
    output wire                    update_taken,//真实是否跳转

    output wire [7:0]              bht_update_ghr,
    // 是不是 call 调用
    output wire                    push_valid,
    output wire [31:0]             push_target,
    // 是不是 return 返回
    output wire                    pop_valid,
    //PLV
    input  wire [1:0]              csr_CRMD_PLV,
    //ID_can_accept_IF
    output wire                    ID_can_accept_IF
);
localparam EXE_PAYLOAD_W = 243;

`ifdef SCHOOL_OOO
wire id_fire = 1'b0;  // Legacy positional redirects and issue are inactive.
`else
wire                    id_fire         = ID_valid & ID_ready_go & ~ID_need_cancel & ID_allow_in;
`endif
//------------------------{bus decode}begin-------------------------//
// bus 拆成 valid 状态与 payload 存储：redirect/cancel/consume 只驱动 valid FF，
// 不再进入 payload FF 的 CE（payload 仅在 reset/accept 时更新）
reg     [inbus_width-2:0] bus_payload [ISSUE - 1 : 0];
reg                       bus_valid_r [ISSUE - 1 : 0];
wire    [inbus_width-1:0] bus         [ISSUE - 1 : 0];
reg                       bus_has_inst;//bus中有未完成的IF的指令
`ifdef SCHOOL_OOO
`ifdef SCHOOL_WIDE
reg [inbus_width-1:0] wide_packet[0:7];
wire [inbus_width-1:0] dispatch_packet[0:1];
assign dispatch_packet[0]=wide_packet[0];
assign dispatch_packet[1]=wide_packet[1];
reg [3:0] packet_count;
`else
reg [inbus_width-1:0] dispatch_packet[0:1];
reg [1:0] packet_count;
`endif
wire simple_integer[ISSUE-1:0];
wire word_load[ISSUE-1:0], word_store[ISSUE-1:0];
wire school_branch[ISSUE-1:0];
wire [2:0] school_compare[ISSUE-1:0];
wire [31:0] school_target[ISSUE-1:0], school_prediction[ISSUE-1:0];
wire packet_pop = ooo_dispatch_take != 0;
`ifdef SCHOOL_WIDE
wire packet_room = packet_count - {2'b0,ooo_dispatch_take} <= 4;
`else
wire packet_room = packet_count == 0 || (packet_count == 1 && packet_pop);
`endif
wire unsupported_valid;
wire [31:0] unsupported_pc, unsupported_inst;
`endif

integer                   k;
// payload 存储：仅 reset/accept 更新；cancel/redirect/consume 不触碰 payload
always @(posedge clk)begin
    if(!resetn)begin
        for (k = 0; k < ISSUE; k = k + 1) begin
            bus_payload[k] <= {inbus_width-1{1'b0}};
        end
    end
    else if (accept_IF_in_bus) begin
        for (k = 0; k < ISSUE; k = k + 1) begin
            bus_payload[k] <= IF_ID_bus[k][inbus_width-2:0];
        end
    end
end
// valid 状态与 bus_has_inst：严格保持原优先级 reset > cancel > redirect > accept > consume
always @(posedge clk)begin
    if(!resetn)begin
        for (k = 0; k < ISSUE; k = k + 1) begin
            bus_valid_r[k] <= 1'b0;
        end
        bus_has_inst <= 1'b0;
    end
    else if (ID_need_cancel)begin
        for (k = 0; k < ISSUE; k = k + 1) begin
            bus_valid_r[k] <= 1'b0;
        end
        bus_has_inst <= 1'b0;
    end
    else if (id_fire & (redirect0 | redirect1))begin
        for (k = 0; k < ISSUE; k = k + 1) begin
            bus_valid_r[k] <= 1'b0;
        end
        bus_has_inst <= 1'b0;
    end
    else if (accept_IF_in_bus) begin
        for (k = 0; k < ISSUE; k = k + 1) begin
            bus_valid_r[k] <= IF_ID_bus[k][inbus_width-1];
        end
        bus_has_inst <= 1'b1;
    end
    else if(consume_bus) begin
        for (k = 0; k < ISSUE; k = k + 1) begin
            bus_valid_r[k] <= 1'b0;
        end
        bus_has_inst <= 1'b0;
    end
end
// 组合重建 bus（最高位 valid）
genvar  bk;
generate
    for (bk = 0; bk < ISSUE; bk = bk + 1) begin : gen_bus_rebuild
        assign  bus[bk] = {bus_valid_r[bk], bus_payload[bk]};
    end
endgenerate
wire        slot_valid          [ISSUE - 1 : 0];
wire [31:0] pc                  [ISSUE - 1 : 0];
wire [31:0] inst                [ISSUE - 1 : 0];
wire [ 4:0] pre_raddr1_eff      [ISSUE - 1 : 0];
wire [ 4:0] pre_raddr2_eff      [ISSUE - 1 : 0];
wire        ex_ADEF             [ISSUE - 1 : 0];
wire        ex_tlb_reload0      [ISSUE - 1 : 0];//tlb重填异常
wire        ex_tlb_preif_unvalid[ISSUE - 1 : 0];//tlb的取指页无效
wire        ex_tlb_plv0         [ISSUE - 1 : 0];//tlb的页权限非法

wire        btb_query_hit       [ISSUE - 1 : 0];//valid且tag
wire [31:0] btb_query_target    [ISSUE - 1 : 0];        
wire        ras_query_hit       [ISSUE - 1 : 0];//valid且tag
wire [31:0] ras_query_target    [ISSUE - 1 : 0];        
wire [ 1:0] query_type          [ISSUE - 1 : 0];              
wire        query_taken         [ISSUE - 1 : 0];//预测是否跳转 

wire [7:0] ghr_snap [ISSUE-1:0];

wire        bus0_valid           = bus[0][inbus_width-1];
wire        bus1_valid           = bus[1][inbus_width-1];

//-------------------------{hold}begin---------------------------------------------//
reg                        hold_valid;
reg    [inbus_width-1:0]   hold_bus;
wire   [inbus_width-1 : 0] bus_eff              [ISSUE - 1 : 0];//有效包，经过hold筛选后的bus
wire                       create_hold;//hold开始信号
wire                       update_hold;//hold更新信号
wire                       clear_hold;//hold清空信号
wire                       packed_mode;

//assign create_hold = id_fire & soft_kill_slot1 & slot_issue[0];
//assign drain_hold  = id_fire & hold_valid;//
//assign packed_mode = hold_valid & bus_has_inst;

wire                       create_hold_from_soft = id_fire & ~hold_valid & soft_kill_slot1;//无hold指令，soft kill只发出slot0到后端，slot1住hold
wire                       create_hold_from_tail = id_fire & hold_valid & bus_has_inst & slot_issue[0] & slot_issue[1] & bus1_valid;//重新拼包且双发成功，且原始包的slot1进hold
wire                       pack_soft_keep_bus    = id_fire & hold_valid & slot_issue[0] & ~slot_issue[1] & soft_kill_slot1;//hold与下一条指令重新拼包后soft kill,则hold指令下一条指令留在bus
wire                       consume_for_accept;

// hold_bus payload 专用写入控制（branch-independent，避免 branch redirect 进入 148 个 payload FF 的 CE）
// create_hold_from_soft 时 hold_valid=0，bus_eff[1]==bus[1]；create_hold_from_tail 原本就写 bus[1]
wire                       capture_hold_from_soft = id_fire & ~hold_valid & soft_kill_no_br;
wire                       capture_hold_from_tail = id_fire & hold_valid & bus_has_inst &
                                                     slot_issue[0] & slot_issue1_no_br & bus1_valid;
wire                       capture_hold_payload   = capture_hold_from_soft | capture_hold_from_tail;

wire                       consume_bus           = id_fire & bus_has_inst & ~pack_soft_keep_bus & (
                                                   //无hold指令并且发出slot0
                                                   (~hold_valid & slot_issue[0]) |
                                                   //重新拼包后next发出或者被hard丢弃
                                                   (hold_valid & (slot_issue[1] | hard_kill_slot1))
                                                   );
wire                       accept_IF_in_bus      = IF_ID_valid & ID_allow_in & (~bus_has_inst | consume_for_accept);

//output
`ifdef SCHOOL_OOO
assign ID_can_accept_IF = resetn && !ID_need_cancel && packet_room;
`else
assign                     ID_can_accept_IF      = (~bus_has_inst | consume_for_accept) &
                                                   ~(ID_need_cancel);
`endif

// 地址侧专用 hold_valid 副本：每个副本仅服务一条 rf_raddr 选择，降低地址选择锥的扇出与布线跨度
(* keep = "true" *) reg hold_valid_raddr1_slot0;
(* keep = "true" *) reg hold_valid_raddr2_slot0;
(* keep = "true" *) reg hold_valid_raddr1_slot1;
(* keep = "true" *) reg hold_valid_raddr2_slot1;
always @(posedge clk) begin
    if (!resetn) begin
        hold_valid <= 1'b0;
        hold_valid_raddr1_slot0 <= 1'b0;
        hold_valid_raddr2_slot0 <= 1'b0;
        hold_valid_raddr1_slot1 <= 1'b0;
        hold_valid_raddr2_slot1 <= 1'b0;
    end
    else if (ID_need_cancel) begin
        hold_valid <= 1'b0;
        hold_valid_raddr1_slot0 <= 1'b0;
        hold_valid_raddr2_slot0 <= 1'b0;
        hold_valid_raddr1_slot1 <= 1'b0;
        hold_valid_raddr2_slot1 <= 1'b0;
    end
    else if (id_fire & (redirect0 | redirect1)) begin
        hold_valid <= 1'b0;
        hold_valid_raddr1_slot0 <= 1'b0;
        hold_valid_raddr2_slot0 <= 1'b0;
        hold_valid_raddr1_slot1 <= 1'b0;
        hold_valid_raddr2_slot1 <= 1'b0;
    end
    else if (create_hold_from_soft | create_hold_from_tail) begin
        hold_valid <= 1'b1;
        hold_valid_raddr1_slot0 <= 1'b1;
        hold_valid_raddr2_slot0 <= 1'b1;
        hold_valid_raddr1_slot1 <= 1'b1;
        hold_valid_raddr2_slot1 <= 1'b1;
    end
    else if (id_fire & hold_valid & slot_issue[0]) begin
        hold_valid <= 1'b0;
        hold_valid_raddr1_slot0 <= 1'b0;
        hold_valid_raddr2_slot0 <= 1'b0;
        hold_valid_raddr1_slot1 <= 1'b0;
        hold_valid_raddr2_slot1 <= 1'b0;
    end
end

// hold_bus payload 独立更新：仅 branch-independent 的 capture 控制驱动
// 额外写入周期中下一拍 hold_valid 必为 0，payload 为 don't-care（见等价性证明）
always @(posedge clk) begin
    if (!resetn) begin
        hold_bus <= {inbus_width{1'b0}};
    end
    else if (capture_hold_payload) begin
        hold_bus <= bus[1];
    end
end

// 【决赛必须改】这里及下方 rf_raddr/LUT3 使用 IF_ID_bus 的硬编码位号。
// IF_ID_bus 增删字段时，必须同步修改 hold 捕获、四路 rf_raddr 和 18 个 LUT3 输入位号；
// 决赛前应改为由统一字段偏移 localparam 派生，避免总线扩展后静默读错寄存器地址。
// held slot0 的读地址独立寄存，使 hold_bus[90:81] 不再是 rf_raddr 的数据源
reg [4:0] hold_raddr1;
reg [4:0] hold_raddr2;
always @(posedge clk) begin
    if (!resetn) begin
        hold_raddr1 <= 5'b0;
        hold_raddr2 <= 5'b0;
    end
    else if (capture_hold_payload) begin
        hold_raddr1 <= bus[1][90:86];
        hold_raddr2 <= bus[1][85:81];
    end
end

//-------------------------{hold}end---------------------------------------------//
`ifdef SCHOOL_OOO
assign bus_eff[0] = packet_count == 0 ? '0 : dispatch_packet[0];
assign bus_eff[1] = '0;
`else
assign  bus_eff[0] = hold_valid ? hold_bus : bus[0];
assign  bus_eff[1] = hold_valid ? bus[0] : bus[1];
`endif
`ifdef SCHOOL_OOO
wire [outbus_width-1:0] issued_payload;
`endif
genvar  gi;
generate
    for (gi = 0; gi < ISSUE; gi = gi + 1) begin : gen_i 
         assign {
                 slot_valid[gi]          ,
                 pc[gi]                  ,
                 inst[gi]                ,
                 pre_raddr1_eff[gi]      ,
                 pre_raddr2_eff[gi]      ,
                 ex_ADEF[gi]             ,
                 ex_tlb_reload0[gi]      ,
                 ex_tlb_preif_unvalid[gi],
                 ex_tlb_plv0[gi]         ,
                 btb_query_hit[gi]       ,
                 btb_query_target[gi]    ,
                 ras_query_hit[gi]       ,
                 ras_query_target[gi]    ,
                 query_type[gi]          ,
                 query_taken[gi]         ,
                 ghr_snap[gi]
                } = bus_eff[gi];
    end 
endgenerate
// rf_raddr 按 hold 模式直接选择，避免 hold_bus[90:81] 进入 rf_raddr 组合锥（固定下标，须在 generate 之外）
// 每条地址选择使用独立的同值副本，使实现工具可将副本分别放在对应消费锥附近
assign  rf_raddr1[0] = hold_valid_raddr1_slot0 ? hold_raddr1     : bus[0][90:86];
assign  rf_raddr2[0] = hold_valid_raddr2_slot0 ? hold_raddr2     : bus[0][85:81];
assign  rf_raddr1[1] = hold_valid_raddr1_slot1 ? bus[0][90:86]  : bus[1][90:86];
assign  rf_raddr2[1] = hold_valid_raddr2_slot1 ? bus[0][85:81]  : bus[1][85:81];

// slot0 的低 3 位读地址按 regfile bank 显式复制 mux；bank0 继续使用 rf_raddr*[0][2:0]。
// 仅冻结这 18 个 LUT，防止综合器把等价 mux 再次合并成单个高扇出驱动。
wire [2:0] rf_raddr1_slot0_bank1_local;
wire [2:0] rf_raddr1_slot0_bank2_local;
wire [2:0] rf_raddr1_slot0_bank3_local;
wire [2:0] rf_raddr2_slot0_bank1_local;
wire [2:0] rf_raddr2_slot0_bank2_local;
wire [2:0] rf_raddr2_slot0_bank3_local;

genvar rbi;
generate
    for (rbi = 0; rbi < 3; rbi = rbi + 1) begin : gen_slot0_bank_addr_mux
        (* DONT_TOUCH = "TRUE" *) LUT3 #(.INIT(8'hCA)) u_raddr1_bank1_mux (
            .O(rf_raddr1_slot0_bank1_local[rbi]), .I0(bus[0][86+rbi]),
            .I1(hold_raddr1[rbi]), .I2(hold_valid_raddr1_slot0));
        (* DONT_TOUCH = "TRUE" *) LUT3 #(.INIT(8'hCA)) u_raddr1_bank2_mux (
            .O(rf_raddr1_slot0_bank2_local[rbi]), .I0(bus[0][86+rbi]),
            .I1(hold_raddr1[rbi]), .I2(hold_valid_raddr1_slot0));
        (* DONT_TOUCH = "TRUE" *) LUT3 #(.INIT(8'hCA)) u_raddr1_bank3_mux (
            .O(rf_raddr1_slot0_bank3_local[rbi]), .I0(bus[0][86+rbi]),
            .I1(hold_raddr1[rbi]), .I2(hold_valid_raddr1_slot0));
        (* DONT_TOUCH = "TRUE" *) LUT3 #(.INIT(8'hCA)) u_raddr2_bank1_mux (
            .O(rf_raddr2_slot0_bank1_local[rbi]), .I0(bus[0][81+rbi]),
            .I1(hold_raddr2[rbi]), .I2(hold_valid_raddr2_slot0));
        (* DONT_TOUCH = "TRUE" *) LUT3 #(.INIT(8'hCA)) u_raddr2_bank2_mux (
            .O(rf_raddr2_slot0_bank2_local[rbi]), .I0(bus[0][81+rbi]),
            .I1(hold_raddr2[rbi]), .I2(hold_valid_raddr2_slot0));
        (* DONT_TOUCH = "TRUE" *) LUT3 #(.INIT(8'hCA)) u_raddr2_bank3_mux (
            .O(rf_raddr2_slot0_bank3_local[rbi]), .I0(bus[0][81+rbi]),
            .I1(hold_raddr2[rbi]), .I2(hold_valid_raddr2_slot0));
    end
endgenerate

assign rf_raddr1_slot0_bank1 = rf_raddr1_slot0_bank1_local;
assign rf_raddr1_slot0_bank2 = rf_raddr1_slot0_bank2_local;
assign rf_raddr1_slot0_bank3 = rf_raddr1_slot0_bank3_local;
assign rf_raddr2_slot0_bank1 = rf_raddr2_slot0_bank1_local;
assign rf_raddr2_slot0_bank2 = rf_raddr2_slot0_bank2_local;
assign rf_raddr2_slot0_bank3 = rf_raddr2_slot0_bank3_local;

wire  pred_not_neighbor = slot_valid[0] & slot_valid[1] & (pc[1] != (pc[0] + 32'd4));
wire  pred_is_neighbor  = slot_valid[0] & slot_valid[1] & (pc[1] == (pc[0] + 32'd4));
//------------------------{bus decode}end-------------------------//

//------------------------{module}begin--------------------------//

wire [EXE_PAYLOAD_W-1:0]exe_payload    [ISSUE-1:0];
wire                    real_taken     [ISSUE-1:0];
wire [31:0]             real_target    [ISSUE-1:0];
wire                    target_not_seq [ISSUE-1:0];
wire                    pred_taken     [ISSUE-1:0];
wire                    pred_valid     [ISSUE-1:0];
wire                    pred_ok        [ISSUE-1:0];
wire                    redirect_lane  [ISSUE-1:0];
wire                    is_cond        [ISSUE-1:0];
wire                    is_call        [ISSUE-1:0];
wire                    is_ret         [ISSUE-1:0];
wire                    is_jump        [ISSUE-1:0];
wire                    is_br          [ISSUE-1:0];
wire                    is_mem         [ISSUE-1:0];
wire                    is_llsc        [ISSUE-1:0];
wire                    is_system_break[ISSUE-1:0];
wire                    is_csr_write   [ISSUE-1:0];
wire                    is_csr_read    [ISSUE-1:0];
wire                    is_tlb         [ISSUE-1:0];
wire [4:0]              rf_dest        [ISSUE-1:0];
wire                    rf_gr_we       [ISSUE-1:0];               

// 若按上面加了可选端口：
wire                    upd_need       [ISSUE-1:0];
wire                    bht_upd_need   [ISSUE-1:0];
wire                    push_need      [ISSUE-1:0];
wire                    pop_need       [ISSUE-1:0];
wire [1:0]              br_type        [ISSUE-1:0];
wire                    ex_INE         [ISSUE-1:0];
wire                    ex_IPE         [ISSUE-1:0];

generate
  for (gi = 0; gi < ISSUE; gi = gi + 1) begin : gen_alu_res
    inst_to_alu_resource #(
      .outbus_width         (EXE_PAYLOAD_W+1            )
    ) u_inst_to_alu (
`ifdef SCHOOL_OOO
        .simple_integer       (simple_integer[gi]),
      .word_load            (word_load[gi]),
      .word_store           (word_store[gi]),
            .school_branch(school_branch[gi]), .school_compare(school_compare[gi]),
            .school_target(school_target[gi]), .school_prediction(school_prediction[gi]),
`endif
      .pc                   (pc[gi]                     ),
      .inst                 (inst[gi]                   ),
      .slot_valid           (slot_valid[gi]             ),
      .ex_ADEF              (ex_ADEF[gi]                ),
      .ex_tlb_reload0       (ex_tlb_reload0[gi]         ),
      .ex_tlb_preif_unvalid (ex_tlb_preif_unvalid[gi]   ),
      .ex_tlb_plv0          (ex_tlb_plv0[gi]            ),
      .btb_query_hit        (btb_query_hit[gi]          ),
      .btb_query_target     (btb_query_target[gi]       ),
      .ras_query_hit        (ras_query_hit[gi]          ),
      .ras_query_target     (ras_query_target[gi]       ),
      .query_type           (query_type[gi]             ),
      .query_taken          (query_taken[gi]            ),

      .rf_rdata1            (rf_rdata1[gi]              ),
      .rf_rdata2            (rf_rdata2[gi]              ),
      .br_rdata1            (br_rdata1[gi]              ),
      .br_rdata2            (br_rdata2[gi]              ),
      .br_use_rj            (br_use_rj[gi]              ),
      .br_use_rk            (br_use_rk[gi]              ),
      .ID_need_alu1_rj      (ID_need_alu1_rj[gi]        ),
      .ID_need_src2_withST  (ID_need_src2_withST[gi]    ),
      .ID_need_alu2_rk      (ID_need_alu2_rk[gi]        ),

      .csr_CRMD_PLV         (csr_CRMD_PLV               ),
      .has_int              ((gi == 0) ? has_int : 1'b0 ),//只在slot0判中断
      //.id_fire              (id_fire & slot_valid[gi]), 
      .exe_payload          (exe_payload[gi]            ),
      .real_taken           (real_taken[gi]             ),
      .real_target          (real_target[gi]            ),
      .target_not_seq       (target_not_seq[gi]         ),
      .pred_taken           (pred_taken[gi]             ),
      .pred_valid           (pred_valid[gi]             ),
      .pred_ok              (pred_ok[gi]                ),
      .redirect             (redirect_lane[gi]          ),
      .is_cond              (is_cond[gi]                ),
      .is_call              (is_call[gi]                ),
      .is_ret               (is_ret[gi]                 ),
      .is_jump              (is_jump[gi]                ),
      .is_br                (is_br[gi]                  ),
      .is_mem               (is_mem[gi]                 ),
      .is_llsc              (is_llsc[gi]                ),
      .is_system_break      (is_system_break[gi]        ),  //system/break/ertn/idle/ibar/dbar/cacop
      .is_csr_write         (is_csr_write[gi]           ),    //csrwr/csrxchg
      .is_csr_read          (is_csr_read[gi]            ),     //csrrd/rdcntid/rdcntvl/rdcntdvh
      .is_tlb               (is_tlb[gi]                 ),          //tlbrd/tlbfill/tlbsrch/invtlb/tlbwr
      .rf_dest              (rf_dest[gi]                ),
      .rf_gr_we             (rf_gr_we[gi]               ),
      // .upd_need(upd_need[gi]), ...
      .upd_need             (upd_need[gi]               ),       // pred_valid & ~ex_ADEF & ~pred_ok
      .bht_upd_need         (bht_upd_need[gi]           ),   // is_cond & ~ex_ADEF
      .push_need            (push_need[gi]              ),
      .pop_need             (pop_need[gi]               ),
      .br_type              (br_type[gi]                ),         // COND/JUMP/CALL/RET
      .ex_INE               (ex_INE[gi]                 ),
      .ex_IPE               (ex_IPE[gi]                 )
    );
  end
endgenerate
//------------------------{module}end--------------------------//

//------------------------{issue}begin-----------------------------//
wire       RAW_s1_s0                 = slot_valid[0] & slot_valid[1] & rf_gr_we[0] & (rf_dest[0] != 5'b0) &
                                       ((rf_raddr1[1] == rf_dest[0]) | (rf_raddr2[1] == rf_dest[0]));//发生写后读事件
wire       WAW_s1_s0                 = slot_valid[0] & slot_valid[1] & rf_gr_we[0] & rf_gr_we[1] & (rf_dest[0] != 5'b0) & (rf_dest[0] == rf_dest[1]);//发生写后写事件
wire       struct_comflict           =  slot_valid[0] & slot_valid[1] & ((is_mem[0] & is_mem[1] & (is_llsc[0] | is_llsc[1])) |
                                       (is_system_break[0]                                       | is_system_break[1])         |
                                       ((is_csr_write[0]                                         | is_tlb[0]) & slot_valid[1]) |
                                       ((is_csr_write[1]                                         | is_tlb[1]) & slot_valid[0]) |
                                       (is_csr_read[0]                                           | is_csr_read[1])             |
                                       (slot_valid[0] & (is_csr_read[0]                          | is_csr_write[0]             | is_tlb[0]) & slot_valid[1] & (is_csr_read[1] | is_csr_write[1] | is_tlb[1])));

wire       pred_not_neighbor_kill_s1 = pred_not_neighbor & (~real_taken[0] | redirect_lane[0]);//不是邻居，并且要么不是真跳转，要么要更新，即第一个跳转是错的
wire       pred_is_neighbor_kill_s1  = pred_is_neighbor  & (real_taken[0] & target_not_seq[0] | redirect_lane[0]);//是邻居，但是要跳转或者更新
wire       slot0_trap                = slot_valid[0] & (ex_ADEF[0] | ex_tlb_reload0[0] |
                                       ex_tlb_preif_unvalid[0]     | ex_tlb_plv0[0]    |
                                       ex_INE[0]                   | ex_IPE[0]         | has_int);//会让slot1被杀的情况，名字叫slot0陷阱
wire       hard_kill_slot1           = slot0_trap | pred_not_neighbor_kill_s1 | pred_is_neighbor_kill_s1;//直接不要slot1,这里的逻辑是如果预测正确则至多soft kill,只有预测错误或者异常才会是hard kill被直接丢弃
wire       soft_kill_slot1           = slot_valid[0] & slot_valid[1] & ~hard_kill_slot1 & (
                                      (RAW_s1_s0) | WAW_s1_s0 | struct_comflict | (is_br[0] & is_br[1]) |
                                      need_stall_s1);//slot1只是暂时发不了，不能丢弃
wire       kill_slot1                = hard_kill_slot1 | soft_kill_slot1;
wire [1:0] slot_issue                = {slot_valid[1] & ~kill_slot1, slot_valid[0]};

// slot0有异常，强制杀
wire       hard_kill_no_br           = slot0_trap;
// slot0是st/ld/cacop这种我们不让发
wire       soft_kill_no_br           = slot_valid[0] & slot_valid[1] & ~hard_kill_no_br & (
                                      (RAW_s1_s0) | WAW_s1_s0 | struct_comflict | (is_br[0] & is_br[1]) |
                                      need_stall_s1);
// 以上两种都不是就可以发
wire       slot_issue1_no_br         = slot_valid[1] & ~hard_kill_no_br & ~soft_kill_no_br;
// hold_valid 时，effective slot0 来自 hold_bus；
// slot0 发射，但 effective slot1（原 bus[0]）因 soft kill 未发射，
// 因此原 bus 必须保留。
wire       pack_keep_no_br           = id_fire & hold_valid & slot_issue[0] & ~slot_issue1_no_br & soft_kill_no_br;
// bus这拍结束后能不能换成新包
assign     consume_for_accept        = id_fire & bus_has_inst & ~pack_keep_no_br & (
                                       (~hold_valid & slot_issue[0]) |
                                       (hold_valid & (slot_issue1_no_br | hard_kill_no_br))
                                       );
//------------------------{issue}end-----------------------------//

//------------------------{pred_update}begin--------------------------------------//
wire    redirect0           = redirect_lane[0];//inst_to_alu_resource中会保证valid的
wire    redirect1           = slot_issue[1] & redirect_lane[1] & ~redirect0;//禁止双分支

assign  br_afterpred_taken  = (redirect0 | redirect1) & id_fire;
assign  br_afterpred_target = redirect0 ? (real_taken[0] ? real_target[0] : (pc[0] + 32'd4)) :
                              redirect1 ? (real_taken[1] ? real_target[1] : (pc[1] + 32'd4)) :
                                          32'b0;

wire    take_update0        = slot_issue[0] & upd_need[0];//真正要更新slot0
wire    take_update1        = slot_issue[1] & upd_need[1] & ~take_update0;//真正要更新slot1

assign  update_valid        = id_fire & (take_update0 | take_update1);
assign  update_pc           = take_update0 ? pc[0]          : pc[1];
assign  update_target       = take_update0 ? real_target[0] : real_target[1];
assign  update_taken        = take_update0 ? real_taken[0]  : real_taken[1];
assign  update_type         = take_update0 ? br_type[0]     : br_type[1];

wire    take_bht0           = slot_issue[0] & bht_upd_need[0];
wire    take_bht1           = slot_issue[1] & bht_upd_need[1] & ~take_bht0;
assign  bht_update_valid    = id_fire & (take_bht0 | take_bht1);
assign  bht_update_pc       = take_bht0 ? pc[0]         : pc[1];
assign  bht_update_taken    = take_bht0 ? real_taken[0] : real_taken[1];

assign  bht_update_ghr      = take_bht0 ? ghr_snap[0] : ghr_snap[1];

wire    take_push0          = slot_issue[0] & push_need[0];
wire    take_push1          = slot_issue[1] & push_need[1] & ~take_push0;

assign  push_valid          = id_fire & (take_push0 | take_push1);
assign  push_target         = take_push0 ? (pc[0] + 32'd4) :
                              take_push1 ? (pc[1] + 32'd4) :
                                           32'b0;
assign  pop_valid           = id_fire       & (slot_issue[0] & pop_need[0] |
                              slot_issue[1] & pop_need[1] & ~pop_need[0]);
//------------------------{pred_update}end--------------------------------------//

//------------------------{bus}begin-------------------------//

//try to minimize the bus_size
generate
    for (gi = 0; gi < ISSUE; gi = gi + 1) begin : gen_id_exe
        // 无效槽总线全零，保持原 ID→EXE1 接口语义
`ifdef SCHOOL_OOO
        assign ID_EXE1_bus[gi] = gi == 0 ? issued_payload : '0;
`else
        assign ID_EXE1_bus[gi] = slot_issue[gi] ? {1'b1, exe_payload[gi]} : {outbus_width{1'b0}};
`endif
    end
endgenerate
//------------------------{bus}end-------------------------//

//------------------------{ready_go}begin-------------------------//
// 槽0 有效：只等槽0（部分发射）。01 包：槽1 就是最老的，必须挡住。
assign  ID_ready_go = (slot_valid[0] ? need_stall
                                    : (slot_valid[1] & need_stall_s1)) ? 1'b0 : 1'b1;

always @(posedge clk) begin
    if(!resetn)begin
        ID_valid <= 1'b0;
    end
    else if(ID_need_cancel)begin
        ID_valid <= 1'b0;
    end
    else if(ID_allow_in)begin
        if (id_fire & (redirect0 | redirect1)) begin
            ID_valid <= 1'b0;
        end
        else begin
            ID_valid <= (create_hold_from_soft | create_hold_from_tail) |
                        (hold_valid & ~(id_fire & slot_issue[0] & ~create_hold_from_tail)) |
                        (accept_IF_in_bus) |
                        (bus_has_inst & ~consume_bus) |
                        (IF_ID_valid & ~accept_IF_in_bus & ~bus_has_inst &
                        ~(hold_valid | create_hold_from_soft | create_hold_from_tail));
        end
    end
end
//------------------------{ready_go}end-------------------------//
`ifdef SCHOOL_OOO
// Dispatch one oldest instruction. Keep the second word of an accepted packet
// until it is renamed; a stalled IQ must not lose or double-consume that word.
wire incoming0 = IF_ID_bus[0][inbus_width-1];
wire incoming1 = IF_ID_bus[1][inbus_width-1];
always @(posedge clk) begin
    if (!resetn || ID_need_cancel || ooo_recovery_clear || ooo_fault_halted) begin
        packet_count <= 0;
`ifdef SCHOOL_WIDE
    end else begin
        for(integer q=0; q<8; q=q+1)
            if(q+int'(ooo_dispatch_take)<8) wide_packet[q]<=wide_packet[q+int'(ooo_dispatch_take)];
        if(IF_ID_valid && ID_can_accept_IF) begin
            for(integer q=0; q<4; q=q+1)
                if(q<int'(ooo_if_count)) wide_packet[int'(packet_count)-int'(ooo_dispatch_take)+q]<=ooo_if_packet[q];
            packet_count<=packet_count-{2'b0,ooo_dispatch_take}+{1'b0,ooo_if_count};
        end else packet_count<=packet_count-{2'b0,ooo_dispatch_take};
`else
    end else if (IF_ID_valid && ID_can_accept_IF) begin
        dispatch_packet[0] <= incoming0 ? IF_ID_bus[0] : IF_ID_bus[1];
        dispatch_packet[1] <= IF_ID_bus[1];
        packet_count <= {1'b0, incoming0} + {1'b0, incoming1};
    end else if (packet_pop) begin
        dispatch_packet[0] <= dispatch_packet[1];
        packet_count <= packet_count - 1'b1;
`endif
    end
end

wire address_fault = ex_ADEF[0] || ex_tlb_preif_unvalid[0] || ex_tlb_plv0[0] || ex_tlb_reload0[0];
wire dispatch_fault = address_fault || ex_INE[0] || ex_IPE[0] || has_int;
wire dispatch_supported = simple_integer[0] || word_load[0] || word_store[0] || school_branch[0] || dispatch_fault;
always @* begin
    ooo_disp_is_branch = school_branch[0];
    ooo_disp_cmp = school_compare[0];
    ooo_disp_kind = br_type[0];
    ooo_disp_target = school_target[0];
    ooo_disp_pred_next = school_prediction[0];
    ooo_disp_pred_taken = pred_taken[0];
    ooo_disp_pred_hit = btb_query_hit[0];
    ooo_disp_ghr = ghr_snap[0];
    ooo_disp_fault = dispatch_fault;
    ooo_disp_code = has_int ? {2'b0,`ECODE_INT} :
                            ex_ADEF[0] ? {2'b0,`ECODE_ADE} :
                            ex_tlb_preif_unvalid[0] ? {2'b0,`ECODE_PIF} :
                            ex_tlb_plv0[0] ? {2'b0,`ECODE_PPI} :
                            ex_tlb_reload0[0] ? {2'b0,`ECODE_TLBR} :
                            ex_INE[0] ? {2'b0,`ECODE_INE} :
                            ex_IPE[0] ? {2'b0,`ECODE_IPE} : 8'b0;
    ooo_disp_info = address_fault && !has_int ? pc[0] : 0;
end
`ifndef SCHOOL_WIDE
assign ooo_dispatch_store = word_store[0];
assign unsupported_valid = packet_count != 0 && !dispatch_supported;
assign unsupported_pc = pc[0];
assign unsupported_inst = inst[0];
assign ooo_dispatch_count = resetn && !ID_need_cancel &&
                            !ooo_fault_halted && packet_count != 0 && dispatch_supported ? 1 : 0;
always @* begin
    ooo_dispatch[0] = '0;
    ooo_dispatch[0].pc = pc[0];
    ooo_dispatch[0].is_branch = school_branch[0];
    ooo_dispatch[0].src_use = dispatch_fault ? 2'b00 :
        school_branch[0] ? {br_use_rk[0],br_use_rj[0]} : {ID_need_src2_withST[0],ID_need_alu1_rj[0]};
    ooo_dispatch[0].src0 = pre_raddr1_eff[0];
    ooo_dispatch[0].src1 = pre_raddr2_eff[0];
    ooo_dispatch[0].dst_write = rf_gr_we[0] && !dispatch_fault;
    ooo_dispatch[0].dst = rf_dest[0];
    ooo_dispatch[0].needs_lsq = word_load[0] || word_store[0];
    ooo_dispatch[1] = '0;
    ooo_dispatch[2] = '0;
end
`endif

`ifdef SCHOOL_WIDE
wire [31:0] wide_pc[0:2], wide_inst[0:2];
wire [4:0] wide_src0[0:2], wide_src1[0:2], wide_dst[0:2];
wire [31:0] wide_target[0:2], wide_prediction[0:2];
wire [EXE_PAYLOAD_W-1:0] wide_payload[0:2];
wire [2:0] wide_compare[0:2];
wire [1:0] wide_kind[0:2], wide_register_operands[0:2];
wire [2:0] wide_simple, wide_load, wide_store, wide_branch, wide_fault, wide_write;
wire [2:0] wide_use0, wide_use1, wide_br_use0, wide_br_use1;
wire [2:0] wide_ade, wide_refill, wide_pif, wide_ppi, wide_ine, wide_ipe, wide_pred_taken;
wire [7:0] wide_ghr[0:2];
wire [2:0] wide_btb_hit;
wire [2:0] wide_supported;
wire [2:0] wide_false_hit;
reg [1:0] wide_offer;
reg wide_prefix, wide_memory_seen;
reg wide_selected_store;
assign ooo_dispatch_count=wide_offer;
assign ooo_dispatch_store=wide_selected_store;
assign unsupported_valid=packet_count!=0 && !wide_supported[0];
assign unsupported_pc=wide_pc[0];
assign unsupported_inst=wide_inst[0];
generate for(genvar d=0; d<3; d=d+1) begin: wide_decode
    wire present;
    wire [31:0] btb_target, ras_target;
    wire ras_hit, query_direction;
    wire [1:0] query_kind;
    wire imm_register;
    assign {present,wide_pc[d],wide_inst[d],wide_src0[d],wide_src1[d],
        wide_ade[d],wide_refill[d],wide_pif[d],wide_ppi[d],
        wide_btb_hit[d],btb_target,ras_hit,ras_target,query_kind,query_direction,wide_ghr[d]}=wide_packet[d];
    inst_to_alu_resource #(.outbus_width(EXE_PAYLOAD_W+1)) u_inst_to_alu(
        .pc(wide_pc[d]),.inst(wide_inst[d]),.slot_valid(packet_count>d && present),
        .ex_ADEF(wide_ade[d]),.ex_tlb_reload0(wide_refill[d]),
        .ex_tlb_preif_unvalid(wide_pif[d]),.ex_tlb_plv0(wide_ppi[d]),
        .btb_query_hit(wide_btb_hit[d]),.btb_query_target(btb_target),
        .ras_query_hit(ras_hit),.ras_query_target(ras_target),
        .query_type(query_kind),.query_taken(query_direction),
        .rf_rdata1(32'b0),.rf_rdata2(32'b0),.br_rdata1(32'b0),.br_rdata2(32'b0),
        .csr_CRMD_PLV(csr_CRMD_PLV),.has_int(d==0 && has_int),
        .simple_integer(wide_simple[d]),.word_load(wide_load[d]),.word_store(wide_store[d]),
        .school_branch(wide_branch[d]),.school_compare(wide_compare[d]),
        .school_target(wide_target[d]),.school_prediction(wide_prediction[d]),
        .br_use_rj(wide_br_use0[d]),.br_use_rk(wide_br_use1[d]),
        .ID_need_alu1_rj(wide_use0[d]),.ID_need_src2_withST(wide_use1[d]),.ID_need_alu2_rk(imm_register),
        .exe_payload(wide_payload[d]),.rf_dest(wide_dst[d]),.rf_gr_we(wide_write[d]),
        .br_type(wide_kind[d]),.pred_taken(wide_pred_taken[d]),.ex_INE(wide_ine[d]),.ex_IPE(wide_ipe[d]));
    assign wide_register_operands[d]={imm_register,wide_use0[d]};
    assign wide_fault[d]=wide_ade[d] || wide_refill[d] || wide_pif[d] || wide_ppi[d] ||
                         wide_ine[d] || wide_ipe[d] || (d==0 && has_int);
    assign wide_supported[d]=wide_simple[d] || wide_load[d] || wide_store[d] || wide_branch[d] || wide_fault[d];
    assign wide_false_hit[d]=!wide_branch[d] && !wide_fault[d] && wide_prediction[d]!=wide_pc[d]+32'd4;
    always @* begin
        ooo_wide_control[d]='0;
        ooo_wide_control[d].is_branch=wide_branch[d];
        ooo_wide_control[d].cmp=wide_compare[d];
        ooo_wide_control[d].kind=wide_kind[d];
        ooo_wide_control[d].target=wide_target[d];
        ooo_wide_control[d].pred_next=wide_prediction[d];
        ooo_wide_control[d].pred_taken=wide_pred_taken[d];
        ooo_wide_control[d].pred_hit=wide_btb_hit[d];
        ooo_wide_control[d].ghr=wide_ghr[d];
        ooo_wide_control[d].fault=wide_fault[d];
        ooo_wide_control[d].code=d==0 && has_int ? {2'b0,`ECODE_INT} :
            wide_ade[d] ? {2'b0,`ECODE_ADE} : wide_pif[d] ? {2'b0,`ECODE_PIF} :
            wide_ppi[d] ? {2'b0,`ECODE_PPI} : wide_refill[d] ? {2'b0,`ECODE_TLBR} :
            wide_ine[d] ? {2'b0,`ECODE_INE} : wide_ipe[d] ? {2'b0,`ECODE_IPE} : 8'b0;
        ooo_wide_control[d].info=!(d==0 && has_int) &&
            (wide_ade[d] || wide_refill[d] || wide_pif[d] || wide_ppi[d]) ? wide_pc[d] : 0;
        ooo_dispatch[d]='0;
        ooo_dispatch[d].pc=wide_pc[d];
        ooo_dispatch[d].is_branch=wide_branch[d];
        ooo_dispatch[d].src_use=wide_fault[d] ? 0 : wide_branch[d] ?
            {wide_br_use1[d],wide_br_use0[d]} : {wide_use1[d],wide_use0[d]};
        ooo_dispatch[d].src0=wide_src0[d];
        ooo_dispatch[d].src1=wide_src1[d];
        ooo_dispatch[d].dst_write=wide_write[d] && !wide_fault[d];
        ooo_dispatch[d].dst=wide_dst[d];
        ooo_dispatch[d].needs_lsq=wide_load[d] || wide_store[d];
    end
end endgenerate
always @* begin
    wide_offer=0; wide_prefix=resetn && !ID_need_cancel && !ooo_fault_halted && !ooo_store_fetch_wait;
    wide_memory_seen=0; wide_selected_store=0;
    for(integer d=0; d<3; d=d+1) begin
        if(d<int'(packet_count) && wide_prefix) begin
            if(!wide_supported[d] || (wide_memory_seen && (wide_load[d] || wide_store[d]))) wide_prefix=0;
            else begin
                wide_offer=wide_offer+1'b1;
                if(wide_load[d] || wide_store[d]) wide_memory_seen=1;
                if(d<int'(ooo_dispatch_take) && wide_store[d]) wide_selected_store=1;
                // The actual ROB prefix may be shorter; no younger word is
                // allocated beyond a false prediction or fault boundary.
                if(wide_false_hit[d] || wide_fault[d]) wide_prefix=0;
                // Uncached instruction memory observes a Store only after its
                // real response. Do not allocate any younger stale word.
                if(ooo_store_serialize && wide_store[d]) wide_prefix=0;
            end
        end
    end
end
reg [3:0] wide_free_row[0:2];
reg [15:0] wide_reserved;
reg wide_found;
always @* begin
    wide_reserved=iq_valid;
    for(integer d=0; d<3; d=d+1) begin
        wide_free_row[d]=0; wide_found=0;
        for(integer q=0; q<16; q=q+1) if(!wide_reserved[q] && !wide_found) begin
            wide_free_row[d]=q[3:0]; wide_found=1;
        end
        if(wide_found) wide_reserved[wide_free_row[d]]=1;
    end
end
`endif

reg [15:0] iq_valid, iq_is_load, iq_is_store;
`ifdef SCHOOL_WIDE
reg [15:0] iq_simple;
wire [4:0] selection[0:2];
wire [4:0] iq_age[0:15];
wire [15:0] issue_eligible, simple_eligible, oldest_any;
wire [15:0] older_row[0:15];
wire [15:0] simple_rank[0:2];
wire [2:0] simple_count_tree[0:15][0:30];
wire [15:0] rank_choice[0:3];
wire [4:0] encode_tree[0:3][0:30];
wire [4:0] ranked_pick[0:3];
wire p0_uses_simple;
// All three candidates are ranked in parallel. A ready simple row is also
// eligible for P0; therefore P0 either removes simple rank zero, or leaves
// the simple order intact. Port ready/accept deliberately does not rank rows.
generate for(genvar q=0; q<16; q=q+1) begin: age_tags
    assign iq_age[q] = iq_identity[q].rob - ooo_head_rob;
    wire sources_ready = ooo_phys_ready[iq_identity[q].src0] &&
                         ooo_phys_ready[iq_identity[q].src1];
    assign issue_eligible[q] = iq_valid[q] && sources_ready &&
        (!iq_is_load[q] || (ooo_load_can_start && iq_rob[q]==ooo_oldest_load_rob)) &&
        (!iq_is_store[q] || ooo_store_can_start);
    assign simple_eligible[q] = iq_valid[q] && sources_ready && iq_simple[q];
    for(genvar j=0; j<16; j=j+1) begin: row_order
        // Share one comparison per pair. Equal ages favor the lower IQ row.
        if(j==q) assign older_row[q][j] = 1'b0;
        else if(j<q) assign older_row[q][j] = iq_age[j] <= iq_age[q];
        else assign older_row[q][j] = !older_row[j][q];
        wire older_simple = older_row[q][j] && simple_eligible[j];
        assign simple_count_tree[q][j+15] = {1'b0,older_simple,!older_simple};
    end
    assign oldest_any[q] = issue_eligible[q] && !(|(older_row[q] & issue_eligible));
    // Each node records exactly zero/one/two older simple rows. Counts above
    // two map to 000. Four balanced levels replace a serial running count.
    for(genvar n=0; n<15; n=n+1) begin: merge_counts
        wire [2:0] a=simple_count_tree[q][2*n+1], b=simple_count_tree[q][2*n+2];
        assign simple_count_tree[q][n][0] = a[0] && b[0];
        assign simple_count_tree[q][n][1] = (a[1] && b[0]) || (a[0] && b[1]);
        assign simple_count_tree[q][n][2] = (a[2] && b[0]) || (a[1] && b[1]) || (a[0] && b[2]);
    end
    for(genvar r=0; r<3; r=r+1) begin: rank_flags
        assign simple_rank[r][q] = simple_eligible[q] && simple_count_tree[q][0][r];
    end
end
assign rank_choice[0] = oldest_any;
for(genvar r=0; r<3; r=r+1) begin: simple_choices
    assign rank_choice[r+1] = simple_rank[r];
end
for(genvar p=0; p<4; p=p+1) begin: encode_choices
    for(genvar q=0; q<16; q=q+1) begin: leaves
        assign encode_tree[p][q+15] = rank_choice[p][q] ? {1'b1,4'(q)} : 5'b0;
    end
    for(genvar n=0; n<15; n=n+1) begin: merge_rows
        assign encode_tree[p][n] = encode_tree[p][2*n+1] | encode_tree[p][2*n+2];
    end
    // The original tournament returned row 15 for an empty set. Keep even
    // this invalid-row convention; only a valid accepted pick may execute.
    assign ranked_pick[p] = encode_tree[p][0][4] ? encode_tree[p][0] : 5'b01111;
end endgenerate
assign p0_uses_simple = |(oldest_any & iq_simple);
assign selection[0] = ranked_pick[0];
assign selection[1] = p0_uses_simple ? ranked_pick[2] : ranked_pick[1];
assign selection[2] = p0_uses_simple ? ranked_pick[3] : ranked_pick[2];
always @* begin
    for(integer f=0; f<2; f=f+1) begin
        ooo_fast_pick_valid[f]=selection[f+1][4];
        ooo_fast_pick_id[f]=iq_identity[selection[f+1][3:0]];
        ooo_fast_op[f]=issue_control[f+1][178:160];
        ooo_fast_a[f]=issue_register_operands[f+1][0] ?
                     ooo_fast_src0[f] : issue_control[f+1][159:128];
        ooo_fast_b[f]=issue_register_operands[f+1][1] ?
                     ooo_fast_src1[f] : issue_control[f+1][127:96];
    end
end
`endif
reg [2:0] iq_lsq[0:15];
allocation_t iq_identity[0:15];
wire [4:0] iq_rob[0:15];
reg [EXE_PAYLOAD_W-1:0] iq_control[0:15];
reg [1:0] iq_register_operands[0:15];

`ifdef SCHOOL_WIDE
// IQ acceptance owns the ROB token before any PRF read. Accepted operations
// drain through this stage even after recovery; the ROB rejects cancelled
// writes and cannot reuse their identities until the tokens have completed.
reg [EXE_PAYLOAD_W-1:0] issue_control[0:2];
reg [1:0] issue_register_operands[0:2];
wire [2:0] issue_capture = {ooo_fast_fire,ooo_start_fire};
generate for(genvar p=0; p<3; p=p+1) begin: issue_pipeline
    assign ooo_issue_ready[p] = !ooo_issue_valid[p] || ooo_execute_ready[p];
    always @(posedge clk) begin
        if(!resetn) begin
            ooo_issue_valid[p] <= 0;
            ooo_issue_id[p] <= '0;
        end else if(ooo_issue_ready[p]) begin
            ooo_issue_valid[p] <= issue_capture[p];
            if(issue_capture[p]) begin
                ooo_issue_id[p] <= iq_identity[selection[p][3:0]];
                issue_control[p] <= iq_control[selection[p][3:0]];
                issue_register_operands[p] <= iq_register_operands[selection[p][3:0]];
            end
        end
    end
end endgenerate
`endif
genvar row;
generate for(row=0;row<16;row=row+1) begin: iq_tags
    assign iq_rob[row] = iq_identity[row].rob;
end endgenerate
reg [3:0] free_row, issue_row;
assign ooo_pick_lsq = iq_lsq[issue_row];
reg [4:0] oldest_age;
function automatic [4:0] rob_age(input [4:0] tag, input [4:0] head);
    rob_age = tag - head;
endfunction

always @* begin
    ooo_iq_free = 0;
    free_row = 0;
    issue_row = 0;
    oldest_age = 0;
    ooo_pick_valid = 0;
    for (integer q=0; q<16; q=q+1) begin
        if (!iq_valid[q]) begin
            if (ooo_iq_free == 0) free_row = q[3:0];
            ooo_iq_free = ooo_iq_free + 1'b1;
        end
`ifndef SCHOOL_WIDE
        else if (ooo_phys_ready[iq_identity[q].src0] &&
                     ooo_phys_ready[iq_identity[q].src1] &&
                     (!iq_is_load[q] || (ooo_load_can_start && iq_rob[q] == ooo_oldest_load_rob)) &&
                     (!iq_is_store[q] || ooo_store_can_start) &&
                     (!ooo_pick_valid || rob_age(iq_rob[q],ooo_head_rob) < oldest_age)) begin
            ooo_pick_valid = 1;
            issue_row = q[3:0];
            oldest_age = rob_age(iq_rob[q],ooo_head_rob);
        end
`endif
    end
`ifdef SCHOOL_WIDE
    ooo_pick_valid=selection[0][4];
    issue_row=selection[0][3:0];
    oldest_age=iq_age[selection[0][3:0]];
`endif
end
always @* begin
    ooo_pick_load = ooo_pick_valid && iq_is_load[issue_row];
    ooo_pick_store = ooo_pick_valid && iq_is_store[issue_row];
    ooo_pick_id = '0;
    if (ooo_pick_valid) ooo_pick_id = iq_identity[issue_row];
end
always @(posedge clk) begin
    if (!resetn) begin
        iq_valid <= 0;
    end else if (ooo_recovery_clear) begin
        for (integer q=0; q<16; q=q+1)
            if (ooo_recovery_event.exception ||
                rob_age(iq_rob[q],ooo_head_rob) > rob_age(ooo_recovery_event.rob,ooo_head_rob))
                iq_valid[q] <= 0;
    end else begin
        if (ooo_start_fire) iq_valid[issue_row] <= 1'b0;
`ifdef SCHOOL_WIDE
        for(integer f=0; f<2; f=f+1)
            if(ooo_fast_fire[f]) iq_valid[selection[f+1][3:0]]<=0;
`endif
`ifdef SCHOOL_WIDE
        for(integer d=0; d<3; d=d+1) if(d<int'(ooo_dispatch_take)) begin
            iq_valid[wide_free_row[d]]<=1;
            iq_identity[wide_free_row[d]]<=ooo_allocation[d];
            iq_is_load[wide_free_row[d]]<=wide_load[d];
            iq_is_store[wide_free_row[d]]<=wide_store[d];
            iq_lsq[wide_free_row[d]]<=ooo_lsq_tail;
            iq_simple[wide_free_row[d]]<=wide_simple[d] && !wide_fault[d] && !wide_branch[d];
            iq_control[wide_free_row[d]]<=wide_fault[d] ? {wide_pc[d],{(EXE_PAYLOAD_W-32){1'b0}}} : wide_payload[d];
            iq_register_operands[wide_free_row[d]]<=wide_register_operands[d];
        end
`else
        if (packet_pop) begin
            iq_valid[free_row] <= 1'b1;
            iq_identity[free_row] <= ooo_allocation[0];
            iq_is_load[free_row] <= word_load[0];
            iq_is_store[free_row] <= word_store[0];
            iq_lsq[free_row] <= ooo_lsq_tail;
            // Faults complete through the ordinary token path without enabling legacy WB exceptions.
            iq_control[free_row] <= dispatch_fault ? {pc[0],{(EXE_PAYLOAD_W-32){1'b0}}} : exe_payload[0];
            iq_register_operands[free_row] <= {ID_need_alu2_rk[0], ID_need_alu1_rj[0]};
        end
`endif
    end
end

// The original EXE1 slot layout is shared with its existing capture mux.
// Rewrite only the architectural read operands; immediates stay decoded.
reg [outbus_width-1:0] operand_packet;
always @* begin
    operand_packet = '0;
`ifdef SCHOOL_WIDE
    if (ooo_issue_valid[0]) begin
        operand_packet = {1'b1, issue_control[0]};
        operand_packet[210:179] = ooo_src1_value;
        operand_packet[56:25]   = ooo_src0_value;
        if (issue_register_operands[0][0]) operand_packet[159:128] = ooo_src0_value;
        if (issue_register_operands[0][1]) operand_packet[127:96] = ooo_src1_value;
    end
`else
    if (ooo_pick_valid) begin
        operand_packet = {1'b1, iq_control[issue_row]};
        operand_packet[210:179] = ooo_src1_value;
        operand_packet[56:25]   = ooo_src0_value;
        if (iq_register_operands[issue_row][0]) operand_packet[159:128] = ooo_src0_value;
        if (iq_register_operands[issue_row][1]) operand_packet[127:96] = ooo_src1_value;
    end
`endif
end
assign issued_payload = operand_packet;
`ifdef SCHOOL_WIDE
// synthesis translate_off
always @(posedge clk) if(resetn) begin
    for(integer q=0; q<16; q=q+1) if(iq_valid[q]) begin
        assert(!(iq_simple[q] && (iq_is_load[q] || iq_is_store[q])))
            else $fatal(1,"WIDE_SIMPLE_MEMORY_CLASS");
    end
    if(ooo_store_fetch_wait) assert(ooo_dispatch_take==0)
        else $fatal(1,"STORE_FETCH_YOUNGER_DISPATCH");
    for(integer d=0; d<3; d=d+1)
        if(ooo_store_serialize && d<int'(ooo_dispatch_take) && wide_store[d])
            assert(int'(ooo_dispatch_take)==d+1) else $fatal(1,"STORE_FETCH_PREFIX");
    assert(packet_count<=8 && ooo_dispatch_take<=packet_count)
        else $fatal(1,"WIDE_PACKET_CAPACITY");
    if(IF_ID_valid && ID_can_accept_IF) begin
        assert(ooo_if_count<=4 && packet_count-ooo_dispatch_take+ooo_if_count<=8)
            else $fatal(1,"WIDE_PACKET_ACCEPT_CREDIT");
        for(integer q=0; q<4; q=q+1) if(q<int'(ooo_if_count))
            assert(ooo_if_packet[q][inbus_width-1]) else $fatal(1,"WIDE_PACKET_PREFIX");
    end
    for(integer d=0; d<3; d=d+1) if(d<int'(ooo_dispatch_take))
        assert(!iq_valid[wide_free_row[d]]) else $fatal(1,"WIDE_IQ_ALLOC_OVERWRITE");
    for(integer f=0; f<2; f=f+1) if(ooo_fast_fire[f]) begin
        assert(ooo_fast_pick_valid[f] && iq_simple[selection[f+1][3:0]] && iq_control[selection[f+1][3:0]][178:172]==0)
            else $fatal(1,"WIDE_SIMPLE_PORT_CLASS");
        if(ooo_start_fire) assert(selection[f+1][3:0]!=issue_row) else $fatal(1,"WIDE_DUPLICATE_IQ_ISSUE");
    end
    if(&ooo_fast_fire) assert(selection[1][3:0]!=selection[2][3:0]) else $fatal(1,"WIDE_DUPLICATE_FAST_ISSUE");
    assert((issue_capture & ~ooo_issue_ready)==0)
        else $fatal(1,"WIDE_ISSUE_PIPE_OVERWRITE");
end
// synthesis translate_on
`endif
`endif

endmodule
