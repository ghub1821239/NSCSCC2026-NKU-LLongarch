module fetch #(
    parameter  inbus_width  = 106,
    parameter  outbus_width = 148,
    parameter  ISSUE        = 2
)
(
    input  wire                    clk,
    input  wire                    resetn,
`ifdef SCHOOL_WIDE
    input  wire [2:0]              preIF2_wide_count,
    output wire [outbus_width-1:0] ooo_if_packet [0:3],
    output wire [2:0]              ooo_if_count,
`endif
    //control signal
    input  wire                    IF_allow_in,
    output reg                     IF_valid,
    output wire                    IF_ready_go,
    input  wire [inbus_width-1:0]  preIF2_IF_bus        [ISSUE - 1 : 0],
    input  wire                    preIF2_IF_valid,
    
    output wire [outbus_width-1:0] IF_ID_bus            [ISSUE - 1 : 0],
    //cancel
    input  wire                    IF_need_cancel,
    //stall
    input  wire                    need_stall,
    //handshake
    input  wire                    inst_sram_data_ok,
    input  wire [127:0]            inst_sram_rdata,
    input  wire                    ID_allow_in,
    input  wire                    inst_resp_discard,
    //req_to_dataok_trigger
    input  wire                    req_to_dataok_trigger,
    input  wire                    ID_can_accept_IF
);
//------------------------{缓存inst}begin-------------------------//
/*reg [31:0] inst_reg;
reg        inst_reg_valid;
always @ (posedge clk)begin
    if(!resetn)begin
        inst_reg       <= 32'b0;
        inst_reg_valid <= 1'b0;
    end
    else if(IF_need_cancel)begin
        inst_reg_valid <= 1'b0;
    end
    else if (inst_resp_valid & req_to_dataok_trigger & ~deliver_now) begin
        // 或：~ID_allow_in 时锁存
        inst_reg       <= inst_sram_rdata;
        inst_reg_valid <= 1'b1;
    end
    else if(ID_allow_in | preIF2_IF_valid)begin
        inst_reg_valid <= 1'b0;
    end
end*/
reg [127:0] inst_line_reg;//line的数据
reg         inst_line_reg_valid;//line数据是否有效

always @(posedge clk) begin
    if (!resetn) begin
        inst_line_reg_valid <= 1'b0;
    end
    else if (IF_need_cancel) begin
        inst_line_reg_valid <= 1'b0;
    end
    else if (inst_resp_valid & req_to_dataok_trigger & ~deliver_now) begin
        inst_line_reg       <= inst_sram_rdata;
        inst_line_reg_valid <= 1'b1;
    end
    else if (deliver_now) begin
        inst_line_reg_valid <= 1'b0;
    end
end

//------------------------{缓存inst}end-------------------------//

//------------------------{bus}begin-------------------------//
wire                      slot_valid          [ISSUE - 1 : 0];
wire    [31:0]            pc                  [ISSUE - 1 : 0];
wire                      ex_ADEF             [ISSUE - 1 : 0];
wire                      ex_tlb_reload0      [ISSUE - 1 : 0];//tlb重填例外
wire                      ex_tlb_preif_unvalid[ISSUE - 1 : 0];//tlb中取指页无效
wire                      ex_tlb_plv0         [ISSUE - 1 : 0];//tlb中页特权不合规
wire                      btb_query_hit       [ISSUE - 1 : 0];//valid且tag
wire    [31:0]            btb_query_target    [ISSUE - 1 : 0];        
wire                      ras_query_hit       [ISSUE - 1 : 0];//valid且tag
wire    [31:0]            ras_query_target    [ISSUE - 1 : 0];        
wire    [ 1:0]            query_type          [ISSUE - 1 : 0];              
wire                      query_taken         [ISSUE - 1 : 0];//预测是否跳转 

wire [7:0] ghr_snap [ISSUE-1:0];
        
reg     [inbus_width-1:0] bus                 [ISSUE - 1 : 0];
`ifdef SCHOOL_WIDE
reg [2:0] wide_word_count;
always @(posedge clk) begin
    if (!resetn || IF_need_cancel) wide_word_count <= 0;
    else if (preIF2_IF_valid && IF_allow_in)
        wide_word_count <= preIF2_wide_count;
end
assign ooo_if_count = IF_valid && !IF_need_cancel ? wide_word_count : 3'd0;
`endif
// 将原来共同驱动两路 IF bus 的高扇出 CE 拆成多个本地副本。
// 每个 LUT2 实现相同的 valid & allow_in，仅服务约 1/4 路 bus FF。
localparam integer IF_BUS_CE_GROUPS = 4;
genvar bus_lane;
genvar bus_group;
generate
    for (bus_lane = 0; bus_lane < ISSUE; bus_lane = bus_lane + 1) begin : gen_if_bus_lane
        for (bus_group = 0; bus_group < IF_BUS_CE_GROUPS; bus_group = bus_group + 1) begin : gen_if_bus_ce_group
            localparam integer GROUP_LO = (inbus_width * bus_group) / IF_BUS_CE_GROUPS;
            localparam integer GROUP_HI = (inbus_width * (bus_group + 1)) / IF_BUS_CE_GROUPS - 1;
            wire load_local;

            (* DONT_TOUCH = "TRUE" *) LUT2 #(.INIT(4'h8)) u_load_local (
                .O (load_local),
                .I0(preIF2_IF_valid),
                .I1(IF_allow_in)
            );

            always @(posedge clk) begin
                if(!resetn)begin
                    bus[bus_lane][GROUP_HI:GROUP_LO] <= {(GROUP_HI-GROUP_LO+1){1'b0}};
                end
                else if(load_local) begin
                    bus[bus_lane][GROUP_HI:GROUP_LO] <= preIF2_IF_bus[bus_lane][GROUP_HI:GROUP_LO];
                end
            end
        end
    end
endgenerate

genvar  i;
generate
    for (i = 0; i < ISSUE; i = i + 1) begin:gen_bus_unpack
        assign {slot_valid[i]          , pc[i]              , ex_ADEF[i], ex_tlb_reload0[i],
                ex_tlb_preif_unvalid[i], ex_tlb_plv0[i]     ,
                btb_query_hit[i]       , btb_query_target[i],
                ras_query_hit[i]       , ras_query_target[i],
                query_type[i]          , query_taken[i],
                ghr_snap[i]} = bus[i];
    end
endgenerate

//------------------------{bus}end-------------------------//

//------------------------{ready_go}begin-------------------------//
wire    inst_resp_valid = inst_sram_data_ok & ~inst_resp_discard;//request 是有效的,discard表示已经发起req但是被取消，那么其返回的data_ok应是无效的,所以用discard取消
wire    deliver_now     = IF_valid & IF_ready_go & ~IF_need_cancel & ID_allow_in & ID_can_accept_IF;
wire    slot0_has_ex    = ex_ADEF[0]              | ex_tlb_reload0[0] |
                          ex_tlb_preif_unvalid[0] | ex_tlb_plv0[0]   ;
// 与 Pre_IF2 一致：空槽 / 例外不访存
wire    no_need_mem     = (~slot_valid[0]) | slot0_has_ex;
// 正常取指：data_ok（本拍）或 line 已锁存
wire    mem_ready       = (inst_resp_valid & req_to_dataok_trigger) | inst_line_reg_valid;

assign  IF_ready_go     = IF_need_cancel ? 1'b0 :
                          no_need_mem                   ? 1'b1 :
                                                          mem_ready;
//------------------------{ready_go}end-------------------------//

always @(posedge clk) begin
    if(!resetn)begin
        IF_valid <= 1'b0;
    end
    else if (IF_need_cancel)begin
        IF_valid <= 1'b0;
    end  
    else if(IF_allow_in)begin
        IF_valid <= preIF2_IF_valid;
    end
end
//------------------------{ready_go}end-------------------------//

wire [127 : 0] inst_line_use  = inst_line_reg_valid ? inst_line_reg : inst_sram_rdata;
wire [31:0]    inst_from_line[ISSUE - 1 : 0];//从line中拿到的inst
wire [31:0]    inst_out      [ISSUE - 1 : 0];//从IF传递到ID的inst
wire [4:0]     pre_raddr1    [ISSUE - 1 : 0];
wire [4:0]     pre_raddr2    [ISSUE - 1 : 0];
generate
    for (i = 0; i < ISSUE; i = i + 1) begin :gen_inst_out
`ifdef MIPS_TEACHING
        wire [5:0] mips_op    = inst_out[i][31:26];
        wire [5:0] mips_fn    = inst_out[i][5:0];
        wire       mips_rform = (mips_op == 6'h00);
        wire       mips_shift = mips_rform && (inst_out[i][25:21] == 5'd0) &&
                                ((mips_fn == 6'h00) || (mips_fn == 6'h02));
        wire       mips_pair  = (mips_rform && (inst_out[i][10:6] == 5'd0) &&
                                ((mips_fn == 6'h21) || (mips_fn == 6'h23) ||
                                 (mips_fn == 6'h24) || (mips_fn == 6'h25) ||
                                 (mips_fn == 6'h26) || (mips_fn == 6'h2a))) ||
                                (mips_op == 6'h04) || (mips_op == 6'h05) ||
                                (mips_op == 6'h2b); // register ALU, BEQ/BNE, SW
        wire       mips_rs    = mips_pair || (mips_op == 6'h09) ||
                                (mips_op == 6'h0c) || (mips_op == 6'h0d) ||
                                (mips_op == 6'h0e) || (mips_op == 6'h23);
`else
        wire   [5:0] op_31_26           = inst_out[i][31:26];
        wire   [3:0] op_25_22           = inst_out[i][25:22];
        wire   [1:0] op_25_24           = inst_out[i][25:24];
        wire   [1:0] op_21_20           = inst_out[i][21:20];
        wire   [4:0] op_19_15           = inst_out[i][19:15];

        // 提前把要读取的位置给分好类
        // 【lu12i.w、pcaddu12i.w：】 0 0
        // 都不读取regfile & 编码由主 opcode 加 inst[25] 区分
        wire         class_lu12i_pcaddu = ((op_31_26 == 6'h05) | (op_31_26 == 6'h07)) & ~inst_out[i][25];
        // 【slli.w、srli.w、srai.w：】 rj 0
        // 都读取 rj，第二操作数是立即数，编码结构类似
        wire         class_shift_imm    = (op_31_26 == 6'h00) & (op_25_22 == 4'h1) & (op_21_20 == 2'h0) &
                                          ((op_19_15 == 5'h01) | (op_19_15 == 5'h09) | (op_19_15 == 5'h11));
        // 【addi.w/slti/sltui/andi/ori/xori：】rj 0
        // 都是 rj + 立即数 类型，不读取 rk
        wire         class_alu_imm      = (op_31_26 == 6'h00) &
                                          ((op_25_22 == 4'h8) | (op_25_22 == 4'h9) | (op_25_22 == 4'ha) |
                                          (op_25_22 == 4'hd)  | (op_25_22 == 4'he) | (op_25_22 == 4'hf));
        // 【ld家族 + preld】rj 0
        // 都只用 rj 作为地址基址，第二字段不是源寄存器
        wire         class_load_preld   = (op_31_26 == 6'h0a) &
                                          ((op_25_22 == 4'h0) | (op_25_22 == 4'h1) | (op_25_22 == 4'h2) |
                                          (op_25_22 == 4'h8)  | (op_25_22 == 4'h9) | (op_25_22 == 4'hb));
        // 【st家族】rj rd
        // rj 是地址基址，rd 是写入内存的数据
        wire         class_store        = (op_31_26 == 6'h0a) &
                                          ((op_25_22 == 4'h4) | (op_25_22 == 4'h5) | (op_25_22 == 4'h6));
        // 【beq/bne/blt/bge/bltu/bgeu】rj rd
        // 条件分支比较的两个寄存器固定来自 rj 和 rd
        wire         class_cond_branch  = (op_31_26 == 6'h16) | (op_31_26 == 6'h17) |
                                          (op_31_26 == 6'h18) | (op_31_26 == 6'h19) |
                                          (op_31_26 == 6'h1a) | (op_31_26 == 6'h1b );
        // 【csrwr/csrxchg】rj rd
        // 当前 RTL 中两者的第二个读取地址都是 rd；名字应明确包含 csrxchg
        wire         class_csr_write    = (op_31_26 == 6'h01) & (op_25_24 == 2'h0) & (inst_out[i][9:5] != 5'b0);
        // 【cacop】rj 0
        // 使用 rj 形成地址，不读取第二个寄存器
        wire         class_cacop        = (op_31_26 == 6'h01) & (op_25_22 == 4'h8);
        // 【ll.w】rj 0
        // rj 是地址基址，第二操作数是立即数
        wire         class_ll           = (op_31_26 == 6'h08) & (op_25_24 == 2'h0);
        // 【sc.w】rj rd
        // rj 是地址基址，rd 同时承载待存数据相关语义
        wire         class_sc           = (op_31_26 == 6'h08) & (op_25_24 == 2'h1);

        wire         src1_zero          = (op_31_26 == 6'h14) | (op_31_26 == 6'h15) | class_lu12i_pcaddu;
        wire         src2_zero          = (op_31_26 == 6'h13) | (op_31_26 == 6'h14) | (op_31_26 == 6'h15) |
                                           class_shift_imm    | class_alu_imm       | class_load_preld    | class_lu12i_pcaddu |
                                           class_cacop        | class_ll           ;
        wire         src2_is_rd         = class_cond_branch | class_store | class_csr_write | class_sc;
`endif

        assign       inst_from_line[i]  = (pc[i][3:2] == 2'b00) ? inst_line_use[31:0]  :
                                          (pc[i][3:2] == 2'b01) ? inst_line_use[63:32] :
                                          (pc[i][3:2] == 2'b10) ? inst_line_use[95:64] :
                                                                  inst_line_use[127:96];
        assign       inst_out[i]        = (no_need_mem | ~slot_valid[i]) ? 32'b0 : inst_from_line[i];
`ifdef MIPS_TEACHING
        // Shifts use rt as ALU source 1. Store/branch use rs and rt in order.
        assign pre_raddr1[i] = mips_shift ? inst_out[i][20:16] :
                               mips_rs    ? inst_out[i][25:21] : 5'd0;
        assign pre_raddr2[i] = mips_pair  ? inst_out[i][20:16] : 5'd0;
`else
        assign       pre_raddr1[i]      = src1_zero ? 5'b0 : inst_out[i][9:5];
        // 选择 0 rd rk
        assign       pre_raddr2[i]      = src2_zero  ? 5'b0             :
                                          src2_is_rd ? inst_out[i][4:0] : inst_out[i][14:10];
`endif

        assign       IF_ID_bus[i]       = slot_valid[i] ? {
                                          slot_valid[i],
                                          pc[i],
                                          inst_out[i],
                                          pre_raddr1[i],
                                          pre_raddr2[i],
                                          ex_ADEF[i],
                                          ex_tlb_reload0[i],
                                          ex_tlb_preif_unvalid[i],
                                          ex_tlb_plv0[i],
                                          btb_query_hit[i],
                                          btb_query_target[i],
                                          ras_query_hit[i],
                                          ras_query_target[i],
                                          query_type[i],
                                          query_taken[i],
                                          ghr_snap[i]
                                          } : {outbus_width{1'b0}};
    end
endgenerate

`ifdef SCHOOL_WIDE
// Slots 0/1 keep their real predictor snapshots, including noncontiguous taken
// successors. Slots 2/3 exist only in an authorized sequential line expansion.
// They have no BTB/RAS lookup, so advertise sequential prediction explicitly.
assign ooo_if_packet[0] = IF_ID_bus[0];
assign ooo_if_packet[1] = IF_ID_bus[1];
generate
    for (genvar extra=2; extra<4; extra=extra+1) begin: wide_extra_word
        wire word_valid = wide_word_count > extra && slot_valid[0] && !slot0_has_ex;
        wire [31:0] word_pc = pc[0] + 32'(extra*4);
        wire [31:0] instruction = word_valid ? inst_line_use[word_pc[3:2]*32 +: 32] : 32'd0;
        wire [5:0] op = instruction[31:26];
        wire [5:0] fn = instruction[5:0];
        wire shift_form = op == 0 && instruction[25:21] == 0 && (fn == 0 || fn == 2);
        wire pair_form = (op == 0 && instruction[10:6] == 0 &&
                          (fn == 6'h21 || fn == 6'h23 || fn == 6'h24 ||
                           fn == 6'h25 || fn == 6'h26 || fn == 6'h2a)) ||
                         op == 6'h04 || op == 6'h05 || op == 6'h2b;
        wire rs_form = pair_form || op == 6'h09 || op == 6'h0c || op == 6'h0d ||
                       op == 6'h0e || op == 6'h23;
        wire [4:0] src0 = shift_form ? instruction[20:16] : rs_form ? instruction[25:21] : 5'd0;
        wire [4:0] src1 = pair_form ? instruction[20:16] : 5'd0;
        assign ooo_if_packet[extra] = word_valid ?
            {1'b1, word_pc, instruction, src0, src1,
             4'b0000, 1'b0, 32'd0, 1'b0, 32'd0, 2'b00, 1'b0, ghr_snap[0]} :
            {outbus_width{1'b0}};
    end
endgenerate
// synthesis translate_off
always @(posedge clk) if (resetn && deliver_now) begin
    assert(wide_word_count <= 4 && (wide_word_count != 0 || !slot_valid[0]))
        else $fatal(1,"WIDE_FETCH_COUNT");
    if (wide_word_count > 2) begin
        assert(slot_valid[0] && slot_valid[1] && !slot0_has_ex &&
               pc[1] == pc[0] + 4 &&
               (wide_word_count == 3'd4 - {1'b0, pc[0][3:2]}))
            else $fatal(1,"WIDE_FETCH_LINE_OWNERSHIP");
    end
end
// synthesis translate_on
`endif

endmodule
