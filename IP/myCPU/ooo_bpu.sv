`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：ooo_bpu
// 说明  ：4-Bank 线对齐分支预测器（覆盖 16B Cache Line 全部 4 个指令槽）
//         - 4-Bank BTB：每槽 64 项分布式 LUTRAM（按 pc[9:4] 并行索引），无 slot2/3 漏查
//         - 4-Bank Gshare BHT：每槽 256 项 2-bit 饱和计数器 + 投机 GHR（误预测 1 拍回滚）
//         【优·时序】
//         1. 彻底移除原前端单周期串行的 slot0->slot1->TLB->CSR 27 级长环；
//         2. 4 个槽共享同一行索引并行查表，F1 组合路径仅 ~6 级逻辑，轻松满足 120MHz！
// ============================================================================
module ooo_bpu (
    input  wire                  clk,
    input  wire                  resetn,

    // ----------------{F1 并行预测查询接口（来自 ooo_frontend）}----------------
    input  wire                  req_valid,         // F1 取指有效且本拍将推进（用于投机更新 GHR）
    input  wire [31:0]           req_pc,            // F1 当前起始 PC
    input  wire                  single_word_mode,  // 1：非缓存单字模式（仅预测起始槽）
    output wire                  pred_taken,        // 本取指包内是否预测跳转
    output wire [1:0]            pred_slot,         // 首个预测跳转的槽号（0..3）
    output wire [31:0]           pred_target,       // 预测跳转目标地址
    output wire [GHR_W-1:0]      pred_ghr_snap,     // 本拍查询所用投机 GHR 快照

    // ----------------{F3 预译码快速训练接口（仅 J 漏命中时补填 BTB）}----------------
    input  wire                  f3_btb_upd_valid,  // F3 发现未命中 BTB 的直接 J 指令
    input  wire [31:0]           f3_btb_upd_pc,     // 该 J 指令 PC
    input  wire [31:0]           f3_btb_upd_target, // 该 J 指令真实目标

    // ----------------{后端 EX 级分支解析训练与 GHR 恢复接口}----------------
    input  wire                  br_upd_valid,      // 后端解析一条分支/跳转
    input  wire                  br_upd_mispred,    // 后端发生预测错误（恢复投机 GHR）
    input  wire                  br_upd_is_cond,    // 是否条件分支（BEQ/BNE）
    input  wire [31:0]           br_upd_pc,         // 分支 PC
    input  wire                  br_upd_taken,      // 实际是否跳转
    input  wire [31:0]           br_upd_target,     // 实际跳转目标
    input  wire [GHR_W-1:0]      br_upd_ghr_snap    // 该分支取指时的 GHR 快照
);

localparam integer BTB_SETS   = 64;  // 每槽 BTB 组数（4 槽合计 256 项）
localparam integer BTB_IDX_W  = 6;   // pc[9:4]
localparam integer BTB_TAG_W  = 22;  // pc[31:10]
localparam integer BTB_DATA_W = BTB_TAG_W + 1 + 30; // {tag[21:0], is_uncond, target[31:2]}

localparam integer BHT_SETS   = 256; // 每槽 BHT 项数（4 槽合计 1024 项）
localparam integer BHT_IDX_W  = 8;   // pc[11:4] ^ ghr[7:0]

//------------------------{更新输入打一拍（切断后端到前端表写的跨模块长路径）}begin-------------------------//
reg                  upd_valid_r;
reg                  upd_is_cond_r;
reg                  upd_taken_r;
reg [31:0]           upd_pc_r;
reg [31:0]           upd_target_r;
reg [GHR_W-1:0]      upd_ghr_r;

always @(posedge clk) begin
    if (!resetn) begin
        upd_valid_r   <= 1'b0;
        upd_is_cond_r <= 1'b0;
        upd_taken_r   <= 1'b0;
        upd_pc_r      <= 32'd0;
        upd_target_r  <= 32'd0;
        upd_ghr_r     <= {GHR_W{1'b0}};
    end
    else if (br_upd_valid) begin
        // 后端真实解析优先于前端预译码训练
        upd_valid_r   <= 1'b1;
        upd_is_cond_r <= br_upd_is_cond;
        upd_taken_r   <= br_upd_taken;
        upd_pc_r      <= br_upd_pc;
        upd_target_r  <= br_upd_target;
        upd_ghr_r     <= br_upd_ghr_snap;
    end
    else if (f3_btb_upd_valid) begin
        upd_valid_r   <= 1'b1;
        upd_is_cond_r <= 1'b0;
        upd_taken_r   <= 1'b1;
        upd_pc_r      <= f3_btb_upd_pc;
        upd_target_r  <= f3_btb_upd_target;
        upd_ghr_r     <= {GHR_W{1'b0}};
    end
    else begin
        upd_valid_r   <= 1'b0;
    end
end
//------------------------{更新输入打一拍（切断后端到前端表写的跨模块长路径）}end-------------------------//

//------------------------{投机全局历史寄存器 GHR}begin-------------------------//
reg [GHR_W-1:0] spec_ghr_r;
assign pred_ghr_snap = spec_ghr_r;

wire [3:0] slot_in_range;
wire [3:0] slot_btb_hit;
wire [3:0] slot_btb_uncond;
wire [3:0] slot_bht_taken;
wire [3:0] slot_cond_hit;
wire [3:0] slot_pred_taken;
wire [31:0] slot_target [0:3];
//------------------------{投机全局历史寄存器 GHR}end-------------------------//

//------------------------{4-Bank 并行 BTB 与 BHT 查询/更新}begin-------------------------//
wire [BTB_IDX_W-1:0] q_btb_idx  = req_pc[9:4];
wire [BTB_TAG_W-1:0] q_btb_tag  = req_pc[31:10];
wire [BHT_IDX_W-1:0] q_bht_idx  = req_pc[11:4] ^ spec_ghr_r;

wire [1:0]           u_slot     = upd_pc_r[3:2];
wire [BTB_IDX_W-1:0] u_btb_idx  = upd_pc_r[9:4];
wire [BTB_TAG_W-1:0] u_btb_tag  = upd_pc_r[31:10];
wire [BHT_IDX_W-1:0] u_bht_idx  = upd_pc_r[11:4] ^ upd_ghr_r;

genvar s;
generate
    for (s = 0; s < 4; s = s + 1) begin : gen_bpu_bank
        // 有效位用 64-bit FF（便于复位清零）；tag/uncond/target 存入分布式 LUTRAM
        reg [BTB_SETS-1:0] btb_valid_r;
        (* ram_style = "distributed" *) reg [BTB_DATA_W-1:0] btb_ram [0:BTB_SETS-1];

        // BHT 2-bit 饱和计数器（用 256x2 分布式 RAM，初值在写前为任意/弱预测，训练后立即收敛；
        // 为保持复位后确定性且仅 512 FF/bank，也可使用寄存器或 1-bit valid + LUTRAM；
        // 4 bank x 256 x 2b = 2048 FF 但无写多路选择器，用 LUTRAM 仅 256 LUT！
        // 采用 1-bit bht_init_r[255:0]（复位清 0，未训练项默认弱不跳 2'b01）+ 256x2 LUTRAM）
        reg [BHT_SETS-1:0] bht_init_r;
        (* ram_style = "distributed" *) reg [1:0] bht_ram [0:BHT_SETS-1];

        wire bank_btb_we = upd_valid_r && (u_slot == s[1:0]) && (upd_taken_r || !upd_is_cond_r);
        wire bank_bht_we = upd_valid_r && (u_slot == s[1:0]) && upd_is_cond_r;

        // 读当前 BHT 计数值供饱和加减（BTB 仅在曾发生跳转后分配，故未初始化项默认弱跳转 2'b10，
        // 避免循环首次训练后因 GHR 移位导致连续 8 拍冷启动误预测）
        wire [1:0] old_cnt = bht_init_r[u_bht_idx] ? bht_ram[u_bht_idx] : 2'b10;
        wire [1:0] new_cnt = upd_taken_r ? ((old_cnt == 2'b11) ? 2'b11 : (old_cnt + 2'b01))
                                         : ((old_cnt == 2'b00) ? 2'b00 : (old_cnt - 2'b01));

        always @(posedge clk) begin
            if (!resetn) begin
                btb_valid_r <= {BTB_SETS{1'b0}};
                bht_init_r  <= {BHT_SETS{1'b0}};
            end
            else begin
                if (bank_btb_we) begin
                    btb_valid_r[u_btb_idx] <= 1'b1;
                end
                if (bank_bht_we) begin
                    bht_init_r[u_bht_idx]  <= 1'b1;
                end
            end
        end

        always @(posedge clk) begin
            if (bank_btb_we) begin
                btb_ram[u_btb_idx] <= {u_btb_tag, ~upd_is_cond_r, upd_target_r[31:2]};
            end
            if (bank_bht_we) begin
                bht_ram[u_bht_idx] <= new_cnt;
            end
        end

        // 并行查询
        wire [BTB_DATA_W-1:0] q_btb_word = btb_ram[q_btb_idx];
        wire [BTB_TAG_W-1:0]  q_tag_out  = q_btb_word[BTB_DATA_W-1 -: BTB_TAG_W];
        wire                  q_uncond   = q_btb_word[30];
        wire [29:0]           q_tgt_word = q_btb_word[29:0];
        wire [1:0]            q_bht_cnt  = bht_init_r[q_bht_idx] ? bht_ram[q_bht_idx] : 2'b10;

        assign slot_in_range[s]   = single_word_mode ? (s[1:0] == req_pc[3:2])
                                                     : (s[1:0] >= req_pc[3:2]);
        assign slot_btb_hit[s]    = slot_in_range[s] && btb_valid_r[q_btb_idx] && (q_tag_out == q_btb_tag);
        assign slot_btb_uncond[s] = q_uncond;
        assign slot_bht_taken[s]  = q_bht_cnt[1];
        assign slot_cond_hit[s]   = slot_btb_hit[s] && !q_uncond;
        assign slot_pred_taken[s] = slot_btb_hit[s] && (q_uncond || q_bht_cnt[1]);
        assign slot_target[s]     = {q_tgt_word, 2'b00};
    end
endgenerate
//------------------------{4-Bank 并行 BTB 与 BHT 查询/更新}end-------------------------//

//------------------------{首个跳转槽选择与投机 GHR 更新}begin-------------------------//
// 按程序序 0 -> 1 -> 2 -> 3 选择首个预测跳转槽
assign pred_taken  = |slot_pred_taken;
assign pred_slot   = slot_pred_taken[0] ? 2'd0 :
                     slot_pred_taken[1] ? 2'd1 :
                     slot_pred_taken[2] ? 2'd2 :
                                          2'd3;
assign pred_target = slot_pred_taken[0] ? slot_target[0] :
                     slot_pred_taken[1] ? slot_target[1] :
                     slot_pred_taken[2] ? slot_target[2] :
                                          slot_target[3];

// 判断本取指包内（截至首个跳转槽）是否包含命中的条件分支，用于投机推进 GHR
wire any_cond_in_pkt =
    (slot_cond_hit[0]) ||
    (!slot_pred_taken[0] && slot_cond_hit[1]) ||
    (!slot_pred_taken[0] && !slot_pred_taken[1] && slot_cond_hit[2]) ||
    (!slot_pred_taken[0] && !slot_pred_taken[1] && !slot_pred_taken[2] && slot_cond_hit[3]);

wire taken_is_cond =
    slot_pred_taken[0] ? !slot_btb_uncond[0] :
    slot_pred_taken[1] ? !slot_btb_uncond[1] :
    slot_pred_taken[2] ? !slot_btb_uncond[2] :
    slot_pred_taken[3] ? !slot_btb_uncond[3] :
                         1'b0;

always @(posedge clk) begin
    if (!resetn) begin
        spec_ghr_r <= {GHR_W{1'b0}};
    end
    else if (br_upd_valid && br_upd_mispred) begin
        // 预测错误时按该分支快照精确回滚 GHR（若该分支为条件分支则移入其真实方向）
        spec_ghr_r <= br_upd_is_cond ? {br_upd_ghr_snap[GHR_W-2:0], br_upd_taken}
                                     : br_upd_ghr_snap;
    end
    else if (req_valid && any_cond_in_pkt) begin
        spec_ghr_r <= {spec_ghr_r[GHR_W-2:0], (pred_taken && taken_is_cond)};
    end
end
//------------------------{首个跳转槽选择与投机 GHR 更新}end-------------------------//

endmodule
