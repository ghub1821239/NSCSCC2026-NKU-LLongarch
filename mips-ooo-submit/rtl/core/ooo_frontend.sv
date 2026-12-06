`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：ooo_frontend
// 说明  ：高性能 4 宽取指前端（F1 取指请求 -> F2 响应寄存 -> F3 预译码 -> 16 项 Fetch Buffer）
//         - 对接 ooo_bpu 实现全 4 槽并行分支预测
//         - F3 预译码自动捕获 BTB 未命中的无条件跳转 J 及假命中，1~2 拍前端快修，
//           避免把冷 J 或假命中拖到后端触发昂贵恢复
//         - 16 项循环 Fetch Buffer（单拍最多写 4 条、出 3 条给译码级），平滑 I-Cache 抖动
//         【优·时序】
//         1. inst_sram_addr 直接由 F1 寄存器 f1_pc_r 驱动（0 级组合延迟）；
//         2. I-Cache 返回的 128-bit 缓存行先打一拍进 F3 寄存器再做预译码与入队，
//            彻底切断 BRAM douta -> 预译码 -> Fetch Buffer 长路径；
//         3. 后端 flush 不进入 inst_sram_req 组合锥，同拍被接受的旧请求自动标 discard。
// ============================================================================
module ooo_frontend #(
    parameter bit SCHOOL_RAM_PROFILE = 1'b1 // 1：缓存 4 词行取指模式；0：教学非缓存单字模式
)(
    input  wire                  clk,
    input  wire                  resetn,

    // ----------------{指令 SRAM-like 接口（对接 u_Icache）}----------------
    output wire                  inst_sram_req,
    output wire                  inst_sram_wr,
    output wire [3:0]            inst_sram_wstrb,
    output wire [1:0]            inst_sram_size,
    output wire [31:0]           inst_sram_addr,
    output wire [31:0]           inst_sram_wdata,
    input  wire                  inst_sram_addr_ok,
    input  wire                  inst_sram_data_ok,
    input  wire [127:0]          inst_sram_rdata,
    output wire                  inst_uncache_valid,
    output wire                  inst_uncache_wr,

    // ----------------{分支预测器查询与 F3 训练接口（对接 u_bpu）}----------------
    output wire                  bpu_req_valid,
    output wire [31:0]           bpu_req_pc,
    output wire                  bpu_single_word,
    input  wire                  bpu_pred_taken,
    input  wire [1:0]            bpu_pred_slot,
    input  wire [31:0]           bpu_pred_target,
    input  wire [GHR_W-1:0]      bpu_pred_ghr_snap,
    output wire                  f3_btb_upd_valid,
    output wire [31:0]           f3_btb_upd_pc,
    output wire [31:0]           f3_btb_upd_target,

    // ----------------{后端冲刷与停机控制（来自 ooo_rob / Pipe0）}----------------
    input  wire                  be_flush_valid,   // 后端重定向/异常冲刷
    input  wire [31:0]           be_flush_pc,      // 后端重定向目标 PC
    input  wire                  core_halted,      // 精确异常后停机（不再发起新取指）
    input  wire                  store_fetch_hold, // 仅非缓存教学模式：等待 Store 响应后再取指

    // ----------------{Fetch Buffer 出队接口（去往 mips_decode）}----------------
    output fetch_entry_t         dec_fetch [0:DECODE_W-1], // 最多 3 条指令送往译码级
    input  wire [1:0]            dec_consume_cnt           // 译码级本拍实际接收条数（0..3）
);

//------------------------{F1 取指状态与 PC 生成}begin-------------------------//
reg  [31:0] f1_pc_r;
reg         f1_fault_sent_r; // 已向流水线注入一次取指异常，等待后端冲刷或复位

wire        f1_ex_adef  = (f1_pc_r[1:0] != 2'b00) ||
                          (SCHOOL_RAM_PROFILE && !is_ram_window(f1_pc_r));
wire [1:0]  f1_start_slot = f1_pc_r[3:2];
wire [1:0]  f1_last_slot  = (!SCHOOL_RAM_PROFILE) ? f1_start_slot :
                            bpu_pred_taken        ? bpu_pred_slot :
                                                    2'd3;
wire [31:0] f1_seq_next   = (!SCHOOL_RAM_PROFILE) ? (f1_pc_r + 32'd4) :
                                                    {f1_pc_r[31:4] + 28'd1, 4'b0000};
wire [31:0] f1_next_pc    = bpu_pred_taken ? bpu_pred_target : f1_seq_next;

// F2 在途 I-Cache 请求元数据
reg                  ic_inflight_r;
reg                  ic_discard_r;
reg  [31:0]          f2_pc_r;
reg  [1:0]           f2_start_slot_r;
reg  [1:0]           f2_last_slot_r;
reg                  f2_pred_taken_r;
reg  [1:0]           f2_pred_slot_r;
reg  [31:0]          f2_pred_target_r;
reg  [GHR_W-1:0]     f2_ghr_r;

// F3 寄存响应与预译码级
reg                  f3_valid_r;
reg                  f3_ex_adef_r;
reg  [31:0]          f3_pc_r;
reg  [3:0]           f3_pc_hi_next_r; // F2 预计算的 (f3_pc_r[31:4]+1)[31:28]，消除 F3 6 级 CARRY4
reg  [1:0]           f3_start_slot_r;
reg  [1:0]           f3_last_slot_r;
reg                  f3_pred_taken_r;
reg  [1:0]           f3_pred_slot_r;
reg  [31:0]          f3_pred_target_r;
reg  [GHR_W-1:0]     f3_ghr_r;
reg  [127:0]         f3_line_r;

// Fetch Buffer 指针与计数（4-Bank 交织 4x4=16 项，单写口/Bank + 预寄存行号与 Bank 选择，消除 fb_head_r 高扇出长路径）
fetch_entry_t        fb_bank_r     [0:3][0:3];
reg  [FB_W-1:0]      fb_head_r;
(* max_fanout = 24 *) reg  [1:0] fb_head_b0_r; // 预寄存 fb_head_r[1:0]+0，隔离输出 Bank 选择扇出
(* max_fanout = 24 *) reg  [1:0] fb_head_b1_r; // 预寄存 fb_head_r[1:0]+1
(* max_fanout = 24 *) reg  [1:0] fb_head_b2_r; // 预寄存 fb_head_r[1:0]+2
(* max_fanout = 24 *) reg  [1:0] fb_rd_row_r [0:3]; // 预寄存 4 个 Bank 的行读地址，彻底消除 r_idx 加法器
reg  [FB_W-1:0]      fb_tail_r;
reg  [FB_W:0]        fb_count_r;

// 信用制空间判断：确保 F3 + F2 + 新 F1 请求永不溢出 16 项 Fetch Buffer
wire [4:0] in_pipe_words = (f3_valid_r ? 5'd4 : 5'd0) +
                           ((ic_inflight_r && !ic_discard_r) ? 5'd4 : 5'd0);
wire       f1_has_space  = (fb_count_r + in_pipe_words) <= 5'd12;

// F3 预译码重定向信号（组合产生，在下方 F3 区定义）
wire        f3_redirect_valid;
wire [31:0] f3_redirect_pc;

// 在缓存模式下，u_Icache 仅在可接受新请求时拉高 addr_ok，无需把 data_ok 串回 req
wire        ic_req_gate   = SCHOOL_RAM_PROFILE ? 1'b1 : (!ic_inflight_r || inst_sram_data_ok);
wire        f1_can_req    = resetn && !core_halted && !store_fetch_hold &&
                            !f1_ex_adef && !f1_fault_sent_r &&
                            f1_has_space && ic_req_gate && !f3_redirect_valid;

assign inst_sram_req      = f1_can_req;
assign inst_sram_wr       = 1'b0;
assign inst_sram_wstrb    = 4'b0000;
assign inst_sram_size     = 2'b10;
assign inst_sram_addr     = f1_pc_r;
assign inst_sram_wdata    = 32'd0;
assign inst_uncache_valid = !SCHOOL_RAM_PROFILE;
assign inst_uncache_wr    = 1'b0;

wire   ic_req_fire        = inst_sram_req && inst_sram_addr_ok;
wire   ic_resp_fire       = ic_inflight_r && inst_sram_data_ok;

// BPU 查询连接
assign bpu_req_valid      = ic_req_fire && !be_flush_valid && !f3_redirect_valid;
assign bpu_req_pc         = f1_pc_r;
assign bpu_single_word    = !SCHOOL_RAM_PROFILE;

// 取指地址异常直接注入 F3（不向 I-Cache 发非法地址）
wire   f1_inject_fault    = resetn && !core_halted && !store_fetch_hold &&
                            !be_flush_valid && !f3_redirect_valid &&
                            f1_ex_adef && !f1_fault_sent_r &&
                            !ic_inflight_r && !f3_valid_r && f1_has_space;
//------------------------{F1 取指状态与 PC 生成}end-------------------------//

//------------------------{F1/F2/F3 流水控制时序更新}begin-------------------------//
always @(posedge clk) begin
    if (!resetn) begin
        f1_pc_r          <= 32'h0000_0000;
        f1_fault_sent_r  <= 1'b0;
        ic_inflight_r    <= 1'b0;
        ic_discard_r     <= 1'b0;
        f2_pc_r          <= 32'd0;
        f2_start_slot_r  <= 2'd0;
        f2_last_slot_r   <= 2'd0;
        f2_pred_taken_r  <= 1'b0;
        f2_pred_slot_r   <= 2'd0;
        f2_pred_target_r <= 32'd0;
        f2_ghr_r         <= {GHR_W{1'b0}};
        f3_valid_r       <= 1'b0;
        f3_ex_adef_r     <= 1'b0;
        f3_pc_r          <= 32'd0;
        f3_pc_hi_next_r  <= 4'd0;
        f3_start_slot_r  <= 2'd0;
        f3_last_slot_r   <= 2'd0;
        f3_pred_taken_r  <= 1'b0;
        f3_pred_slot_r   <= 2'd0;
        f3_pred_target_r <= 32'd0;
        f3_ghr_r         <= {GHR_W{1'b0}};
        f3_line_r        <= 128'd0;
    end
    else if (be_flush_valid) begin
        // 后端重定向优先级最高：立即切换 PC、清空 F3，并丢弃在途或同拍刚发出的旧取指
        f1_pc_r         <= be_flush_pc;
        f1_fault_sent_r <= 1'b0;
        f3_valid_r      <= 1'b0;
        f3_ex_adef_r    <= 1'b0;

        if (ic_req_fire) begin
            ic_inflight_r <= 1'b1;
            ic_discard_r  <= 1'b1;
        end
        else if (ic_resp_fire) begin
            ic_inflight_r <= 1'b0;
            ic_discard_r  <= 1'b0;
        end
        else if (ic_inflight_r) begin
            ic_discard_r  <= 1'b1;
        end
    end
    else begin
        // F1 PC 更新：F3 预译码重定向优先于正常取指推进
        if (f3_redirect_valid) begin
            f1_pc_r         <= f3_redirect_pc;
            f1_fault_sent_r <= 1'b0;
        end
        else if (ic_req_fire) begin
            f1_pc_r         <= f1_next_pc;
        end
        else if (f1_inject_fault) begin
            f1_fault_sent_r <= 1'b1;
        end

        // F2 在途跟踪
        if (f3_redirect_valid) begin
            // F3 重定向时丢弃年轻的 F2 在途请求（F1 已由 !f3_redirect_valid 门控不发新请求）
            if (ic_resp_fire) begin
                ic_inflight_r <= 1'b0;
                ic_discard_r  <= 1'b0;
            end
            else if (ic_inflight_r) begin
                ic_discard_r  <= 1'b1;
            end
        end
        else if (ic_req_fire) begin
            ic_inflight_r    <= 1'b1;
            ic_discard_r     <= 1'b0;
            f2_pc_r          <= f1_pc_r;
            f2_start_slot_r  <= f1_start_slot;
            f2_last_slot_r   <= f1_last_slot;
            f2_pred_taken_r  <= bpu_pred_taken;
            f2_pred_slot_r   <= bpu_pred_slot;
            f2_pred_target_r <= bpu_pred_target;
            f2_ghr_r         <= bpu_pred_ghr_snap;
        end
        else if (ic_resp_fire) begin
            ic_inflight_r    <= 1'b0;
            ic_discard_r     <= 1'b0;
        end

        // F3 响应锁存（来自 I-Cache 正常返回或 F1 异常注入）
        if (f3_redirect_valid) begin
            // 本拍 F3 的有效前缀已写入 Fetch Buffer，下一拍 F3 清空（同时丢弃同拍返回的年轻 F2）
            f3_valid_r   <= 1'b0;
            f3_ex_adef_r <= 1'b0;
        end
        else if (ic_resp_fire && !ic_discard_r) begin
            f3_valid_r       <= 1'b1;
            f3_ex_adef_r     <= 1'b0;
            f3_pc_r          <= f2_pc_r;
            f3_pc_hi_next_r  <= f2_pc_r[31:28] + {3'd0, &f2_pc_r[27:4]};
            f3_start_slot_r  <= f2_start_slot_r;
            f3_last_slot_r   <= f2_last_slot_r;
            f3_pred_taken_r  <= f2_pred_taken_r;
            f3_pred_slot_r   <= f2_pred_slot_r;
            f3_pred_target_r <= f2_pred_target_r;
            f3_ghr_r         <= f2_ghr_r;
            f3_line_r        <= inst_sram_rdata;
        end
        else if (f1_inject_fault) begin
            f3_valid_r       <= 1'b1;
            f3_ex_adef_r     <= 1'b1;
            f3_pc_r          <= f1_pc_r;
            f3_start_slot_r  <= f1_start_slot;
            f3_last_slot_r   <= f1_start_slot;
            f3_pred_taken_r  <= 1'b0;
            f3_pred_slot_r   <= f1_start_slot;
            f3_pred_target_r <= 32'd0;
            f3_ghr_r         <= {GHR_W{1'b0}};
            f3_line_r        <= 128'd0;
        end
        else begin
            f3_valid_r       <= 1'b0;
            f3_ex_adef_r     <= 1'b0;
        end
    end
end
//------------------------{F1/F2/F3 流水控制时序更新}end-------------------------//

//------------------------{F3 预译码：冷 J 快跳与假 BTB 命中修复}begin-------------------------//
wire [31:0] f3_word      [0:3];
wire [31:0] f3_word_pc   [0:3];
wire [31:0] f3_j_target  [0:3];
wire [3:0]  f3_in_range;
wire [3:0]  f3_is_j;
wire [3:0]  f3_is_ctrl;
wire [3:0]  f3_j_miss;
wire [3:0]  f3_false_hit;

genvar s;
generate
    for (s = 0; s < 4; s = s + 1) begin : gen_f3_predec
        wire [5:0] op_s;
        wire [3:0] pc_p4_hi_s;

        assign f3_word[s]     = f3_line_r[s*32 +: 32];
        assign f3_word_pc[s]  = {f3_pc_r[31:4], s[1:0], 2'b00};
        // 【优·时序】仅槽 3 的 pc+4 可能跨 16B 进位至 [31:28]，复用 F2 预计算寄存器消除 6 级 CARRY4
        assign pc_p4_hi_s     = (s == 3) ? f3_pc_hi_next_r : f3_pc_r[31:28];
        assign f3_j_target[s] = {pc_p4_hi_s, f3_word[s][25:0], 2'b00};
        assign op_s           = f3_word[s][31:26];

        assign f3_in_range[s] = (s[1:0] >= f3_start_slot_r) && (s[1:0] <= f3_last_slot_r);
        assign f3_is_j[s]     = (op_s == 6'h02);
        assign f3_is_ctrl[s]  = (op_s == 6'h02) || (op_s == 6'h04) || (op_s == 6'h05);

        // 命中一个 J 指令，但 BPU 没在该槽预测跳转（或目标错）
        assign f3_j_miss[s]   = f3_valid_r && !f3_ex_adef_r && f3_in_range[s] && f3_is_j[s] &&
                                (!(f3_pred_taken_r && (f3_pred_slot_r == s[1:0]) &&
                                   (f3_pred_target_r == f3_j_target[s])));

        // BPU 在该槽预测跳转，但该指令根本不是分支/跳转（BTB 别名假命中）
        assign f3_false_hit[s]= f3_valid_r && !f3_ex_adef_r && f3_in_range[s] &&
                                f3_pred_taken_r && (f3_pred_slot_r == s[1:0]) && !f3_is_ctrl[s];
    end
endgenerate

wire [3:0] f3_fix_mask = f3_j_miss | f3_false_hit;
wire       f3_has_fix  = |f3_fix_mask;
wire [1:0] f3_fix_slot = f3_fix_mask[0] ? 2'd0 :
                         f3_fix_mask[1] ? 2'd1 :
                         f3_fix_mask[2] ? 2'd2 :
                                          2'd3;
wire       f3_fix_is_j = f3_j_miss[f3_fix_slot];

assign f3_redirect_valid = f3_has_fix && !be_flush_valid;
assign f3_redirect_pc    = f3_fix_is_j ? f3_j_target[f3_fix_slot]
                                       : (f3_word_pc[f3_fix_slot] + 32'd4);

// 若预译码发现了未命中 BTB 的直接 J，立即补填 BTB
assign f3_btb_upd_valid  = f3_redirect_valid && f3_fix_is_j;
assign f3_btb_upd_pc     = f3_word_pc[f3_fix_slot];
assign f3_btb_upd_target = f3_j_target[f3_fix_slot];

// 计算最终推入 Fetch Buffer 的截断槽号与数量（0..4）
wire [1:0] f3_eff_last   = f3_has_fix ? f3_fix_slot : f3_last_slot_r;
wire [2:0] f3_push_cnt   = !f3_valid_r ? 3'd0 :
                           f3_ex_adef_r ? 3'd1 :
                           ({1'b0, f3_eff_last} - {1'b0, f3_start_slot_r} + 3'd1);

// 组装紧致对齐的 0..3 待入队项（w_en 已精确门控有效槽位，数据载荷不串入 f3_push_cnt 以缩短 F3->FB）
fetch_entry_t f3_push_entry [0:3];
integer p_i;
reg [1:0] src_slot;
always @(*) begin
    for (p_i = 0; p_i < 4; p_i = p_i + 1) begin
        src_slot = f3_start_slot_r + p_i[1:0];
        f3_push_entry[p_i].valid    = 1'b1;
        f3_push_entry[p_i].pc       = f3_ex_adef_r ? f3_pc_r : f3_word_pc[src_slot];
        f3_push_entry[p_i].inst     = f3_ex_adef_r ? 32'd0   : f3_word[src_slot];
        f3_push_entry[p_i].ex_adef  = f3_ex_adef_r;
        f3_push_entry[p_i].ghr_snap = f3_ghr_r;
        if (!f3_ex_adef_r && f3_has_fix && (src_slot == f3_fix_slot)) begin
            f3_push_entry[p_i].pred_taken  = f3_fix_is_j;
            f3_push_entry[p_i].pred_target = f3_fix_is_j ? f3_j_target[src_slot]
                                                         : (f3_word_pc[src_slot] + 32'd4);
        end
        else if (!f3_ex_adef_r && f3_pred_taken_r && (src_slot == f3_pred_slot_r)) begin
            f3_push_entry[p_i].pred_taken  = 1'b1;
            f3_push_entry[p_i].pred_target = f3_pred_target_r;
        end
        else begin
            f3_push_entry[p_i].pred_taken  = 1'b0;
            f3_push_entry[p_i].pred_target = f3_word_pc[src_slot] + 32'd4;
        end
    end
end
//------------------------{F3 预译码：冷 J 快跳与假 BTB 命中修复}end-------------------------//

//------------------------{16 项 4-Bank 交织 Fetch Buffer（4入3出）}begin-------------------------//
// 每个 Bank 仅 4 项、单写口单读口，且行地址 fb_rd_row_r 与 Bank 指针 fb_head_b0/1/2_r 全部预寄存！
genvar b;
fetch_entry_t fb_bank_dout [0:3];
wire [FB_W-1:0] fb_head_next = fb_head_r + {{(FB_W-2){1'b0}}, dec_consume_cnt};

generate
    for (b = 0; b < 4; b = b + 1) begin : gen_fb_bank
        wire [1:0]      w_off     = b[1:0] - fb_tail_r[1:0];
        wire            w_en      = !be_flush_valid && ({1'b0, w_off} < f3_push_cnt);
        wire [FB_W-1:0] w_idx     = fb_tail_r + {2'b00, w_off};

        wire [1:0]      nxt_r_off = b[1:0] - fb_head_next[1:0];
        wire [FB_W-1:0] nxt_r_idx = fb_head_next + {2'b00, nxt_r_off};

        always @(posedge clk) begin
            if (!resetn || be_flush_valid) begin
                fb_rd_row_r[b] <= 2'd0;
            end
            else begin
                fb_rd_row_r[b] <= nxt_r_idx[3:2];
            end
            if (resetn && w_en) begin
                fb_bank_r[b][w_idx[3:2]] <= f3_push_entry[w_off];
            end
        end

        assign fb_bank_dout[b] = fb_bank_r[b][fb_rd_row_r[b]];
    end
endgenerate

always @(posedge clk) begin
    if (!resetn || be_flush_valid) begin
        fb_head_r    <= {FB_W{1'b0}};
        fb_head_b0_r <= 2'd0;
        fb_head_b1_r <= 2'd1;
        fb_head_b2_r <= 2'd2;
        fb_tail_r    <= {FB_W{1'b0}};
        fb_count_r   <= {(FB_W+1){1'b0}};
    end
    else begin
        fb_tail_r    <= fb_tail_r  + {{(FB_W-3){1'b0}}, f3_push_cnt};
        fb_head_r    <= fb_head_next;
        fb_head_b0_r <= fb_head_next[1:0];
        fb_head_b1_r <= fb_head_next[1:0] + 2'd1;
        fb_head_b2_r <= fb_head_next[1:0] + 2'd2;
        fb_count_r   <= fb_count_r + {{(FB_W-2){1'b0}}, f3_push_cnt} - {{(FB_W-1){1'b0}}, dec_consume_cnt};
    end
end

// 输出最多 3 条指令给译码级（Bank 选择直接来自预寄存指针）
wire [1:0] fb_rd_bank [0:2];
assign fb_rd_bank[0] = fb_head_b0_r;
assign fb_rd_bank[1] = fb_head_b1_r;
assign fb_rd_bank[2] = fb_head_b2_r;

genvar d;
generate
    for (d = 0; d < DECODE_W; d = d + 1) begin : gen_fb_out
        always @(*) begin
            if (fb_count_r > d[FB_W:0]) begin
                dec_fetch[d] = fb_bank_dout[fb_rd_bank[d]];
            end
            else begin
                dec_fetch[d] = '0;
            end
        end
    end
endgenerate
//------------------------{16 项 4-Bank 交织 Fetch Buffer（4入3出）}end-------------------------//

// synthesis translate_off
always @(posedge clk) begin
    if (resetn && !be_flush_valid) begin
        assert (fb_count_r <= FB_ENTRIES)
            else $fatal(1, "OOO_FB_OVERFLOW");
        assert (dec_consume_cnt <= fb_count_r)
            else $fatal(1, "OOO_FB_UNDERFLOW");
    end
end
// synthesis translate_on

endmodule
