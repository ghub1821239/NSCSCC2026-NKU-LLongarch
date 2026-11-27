`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：ooo_iq
// 说明  ：8 项分布式乱序发射队列（支持最多 2 路入队 + 1 路最老就绪选发）
//         - 在顶层例化为 3 条并行队列：u_iq0 (ALU0+BR), u_iq1 (ALU1), u_iq2 (ALU2+AGU)
//         - 采用“寄存器年龄矩阵 older_r[8][8]”：
//           最老就绪选择仅需 2 级 LUT6，彻底消除旧 decode.sv 的 16x16 比较与 15 级计数树！
//         - 支持 4 路唤醒广播（3 路 ALU 发射当拍投机唤醒 + 1 路 Load 完成唤醒），
//           实现 1 拍背靠背 ALU 依赖延迟，同时唤醒不串入当拍选发组合路径！
// ============================================================================
module ooo_iq #(
    parameter integer DEPTH = IQ_ENTRIES // 队列深度（默认 8）
)(
    input  wire                  clk,
    input  wire                  resetn,

    // ----------------{来自 ooo_rename 的派遣入队接口（最多 2 路/拍）}----------------
    input  wire [1:0]            alloc_valid,          // 2-bit 入队有效（支持 00/01/11，slot0 严格老于 slot1）
    input  iq_uop_t              alloc_uop   [0:1],    // 入队紧凑微操作载荷
    input  wire [1:0]            alloc_src0_rdy,       // 入队时源 0 已就绪（含同拍唤醒旁路）
    input  wire [1:0]            alloc_src1_rdy,       // 入队时源 1 已就绪（含同拍唤醒旁路）
    output wire [3:0]            iq_free_cnt,          // 当前空闲项数（0..8，供 Rename 反压）

    // ----------------{4 路物理标签唤醒广播（来自 IS 级 3 路 ALU + LSQ Load）}----------------
    input  wire [3:0]            wk_valid,             // 唤醒有效
    input  wire [PREG_W-1:0]     wk_preg     [0:3],    // 被唤醒的物理寄存器号

    // ----------------{冲刷接口（来自 ROB 精确异常或 Pipe0 分支误预测）}----------------
    input  wire                  flush_valid,          // 冲刷有效
    input  wire                  flush_all,            // 1：清空全队列（异常）；0：仅清比 flush_rob 更年轻项
    input  wire [ROB_W-1:0]      flush_rob,            // 触发冲刷的分支 ROB 项号
    input  wire [ROB_W-1:0]      rob_head,             // 当前 ROB 头指针（用于环形年龄比较）

    // ----------------{选发出队接口（去往 RF 级）}----------------
    input  wire                  issue_block_alu,      // 1：本拍禁止发射 ALU（仅 IQ2 用于给 Load WB 让写口）
    input  wire                  issue_ready,          // 下游 RF 级可接收（通常恒为 1）
    output wire                  issue_valid,          // 本拍成功选发一条指令
    output iq_uop_t              issue_uop,            // 被选发指令的微操作载荷
    output wire                  issue_wk_valid,       // 直出独热唤醒有效（跳过 grant_idx 二次编码，省 2 级 LUT）
    output wire [PREG_W-1:0]     issue_wk_preg         // 直出独热唤醒物理寄存器号
);

//------------------------{队列存储状态}begin-------------------------//
reg  [DEPTH-1:0] valid_r;
reg  [3:0]       free_cnt_r; // 寄存空闲项数，消除每拍 8-bit 组合 popcount 以缩短 IQ->Rename->Decode 路径
reg  [DEPTH-1:0] src0_rdy_r;
reg  [DEPTH-1:0] src1_rdy_r;
reg  [DEPTH-1:0] alu_dst_r; // 预寄存 (fu_type==FU_ALU && dst_valid)，加速唤醒广播有效位生成
iq_uop_t         uop_r   [0:DEPTH-1];
// 寄存器年龄矩阵：older_r[i][j]=1 表示有效项 j 严格老于有效项 i
reg  [DEPTH-1:0] older_r [0:DEPTH-1];
//------------------------{队列存储状态}end-------------------------//

//------------------------{空闲槽位并行分配（最低空位与最高空位）}begin-------------------------//
wire [DEPTH-1:0] free_mask = ~valid_r;
assign iq_free_cnt = free_cnt_r;

// 最低空槽与最高空槽并行编码（支持 DEPTH=12，空闲 >= 2 时必然互不相同）
reg [IQ_W-1:0] free_idx0;
reg [IQ_W-1:0] free_idx1;
integer fi0, fi1;
always @(*) begin
    free_idx0 = {IQ_W{1'b0}};
    for (fi0 = DEPTH - 1; fi0 >= 0; fi0 = fi0 - 1) begin
        if (free_mask[fi0]) free_idx0 = fi0[IQ_W-1:0];
    end
    free_idx1 = {IQ_W{1'b0}};
    for (fi1 = 0; fi1 < DEPTH; fi1 = fi1 + 1) begin
        if (free_mask[fi1]) free_idx1 = fi1[IQ_W-1:0];
    end
end
//------------------------{空闲槽位并行分配（最低空位与最高空位）}end-------------------------//

//------------------------{最老就绪选发（基于寄存器年龄矩阵，2 级 LUT6）}begin-------------------------//
wire [DEPTH-1:0] entry_ready;
wire [DEPTH-1:0] oldest_grant;

genvar q;
generate
    for (q = 0; q < DEPTH; q = q + 1) begin : gen_iq_select
        wire alu_blocked = issue_block_alu && (uop_r[q].fu_type == FU_ALU);
        assign entry_ready[q] = valid_r[q] && src0_rdy_r[q] && src1_rdy_r[q] && !alu_blocked;
        // 【优·时序】显式 4x3 平衡归约树（严格 2 级 LUT6），避免综合器把 12 项拆为 3 级串行树
        wire [DEPTH-1:0] older_hit = older_r[q] & entry_ready;
        wire oh_g0 = |older_hit[2:0];
        wire oh_g1 = |older_hit[5:3];
        wire oh_g2 = |older_hit[8:6];
        wire oh_g3 = |older_hit[DEPTH-1:9];
        assign oldest_grant[q] = entry_ready[q] && !(oh_g0 || oh_g1 || oh_g2 || oh_g3);
    end
endgenerate

wire        has_ready = |entry_ready;
wire        fire_issue = has_ready && issue_ready && !flush_valid;

// one-hot 编码到索引并选出载荷（参数化支持 DEPTH=12）
reg [IQ_W-1:0] grant_idx;
integer gi;
always @(*) begin
    grant_idx = {IQ_W{1'b0}};
    for (gi = 0; gi < DEPTH; gi = gi + 1) begin
        if (oldest_grant[gi]) grant_idx = gi[IQ_W-1:0];
    end
end

assign issue_valid = fire_issue;
assign issue_uop   = uop_r[grant_idx];

// 【优·时序】显式 2 级 4x3 平衡 OR-AND 树生成 wk_preg_oh（严格 2 级 LUT，替代 4 级串行 for-loop！）
wire [DEPTH-1:0] grant_alu_dst = oldest_grant & alu_dst_r;
wire             wk_v_g0       = |grant_alu_dst[2:0];
wire             wk_v_g1       = |grant_alu_dst[5:3];
wire             wk_v_g2       = |grant_alu_dst[8:6];
wire             wk_v_g3       = |grant_alu_dst[DEPTH-1:9];

(* max_fanout = 24 *) wire [PREG_W-1:0] wk_preg_oh;
genvar wb, we;
generate
    for (wb = 0; wb < PREG_W; wb = wb + 1) begin : gen_wk_bit
        wire [DEPTH-1:0] bit_hit;
        for (we = 0; we < DEPTH; we = we + 1) begin : gen_wk_e
            assign bit_hit[we] = oldest_grant[we] & uop_r[we].dst_preg[wb];
        end
        wire bg0 = |bit_hit[2:0];
        wire bg1 = |bit_hit[5:3];
        wire bg2 = |bit_hit[8:6];
        wire bg3 = |bit_hit[DEPTH-1:9];
        assign wk_preg_oh[wb] = bg0 || bg1 || bg2 || bg3;
    end
endgenerate
assign issue_wk_valid = (wk_v_g0 || wk_v_g1 || wk_v_g2 || wk_v_g3) && issue_ready && !flush_valid;
assign issue_wk_preg  = wk_preg_oh;
//------------------------{最老就绪选发（基于寄存器年龄矩阵，2 级 LUT6）}end-------------------------//

//------------------------{唤醒匹配与冲刷掩码}begin-------------------------//
wire [DEPTH-1:0] kill_mask;
wire [DEPTH-1:0] wake_s0;
wire [DEPTH-1:0] wake_s1;
// 【优·时序】Rename 保证有效目的寄存器恒非 p0 且源 p0 入队即就绪，故省去冗余 (wk_preg!=0) 比较（减 2 级 LUT）
wire [1:0]       alloc_wake_s0;
wire [1:0]       alloc_wake_s1;

genvar as;
generate
    for (as = 0; as < 2; as = as + 1) begin : gen_alloc_wake
        assign alloc_wake_s0[as] = (wk_valid[0] && (wk_preg[0] == alloc_uop[as].src0_preg)) ||
                                   (wk_valid[1] && (wk_preg[1] == alloc_uop[as].src0_preg)) ||
                                   (wk_valid[2] && (wk_preg[2] == alloc_uop[as].src0_preg)) ||
                                   (wk_valid[3] && (wk_preg[3] == alloc_uop[as].src0_preg));
        assign alloc_wake_s1[as] = (wk_valid[0] && (wk_preg[0] == alloc_uop[as].src1_preg)) ||
                                   (wk_valid[1] && (wk_preg[1] == alloc_uop[as].src1_preg)) ||
                                   (wk_valid[2] && (wk_preg[2] == alloc_uop[as].src1_preg)) ||
                                   (wk_valid[3] && (wk_preg[3] == alloc_uop[as].src1_preg));
    end
endgenerate

generate
    for (q = 0; q < DEPTH; q = q + 1) begin : gen_iq_wake_kill
        assign kill_mask[q] = flush_valid && valid_r[q] &&
                              (flush_all || is_strictly_younger(uop_r[q].rob_idx, flush_rob, rob_head));

        assign wake_s0[q] = (wk_valid[0] && (wk_preg[0] == uop_r[q].src0_preg)) ||
                            (wk_valid[1] && (wk_preg[1] == uop_r[q].src0_preg)) ||
                            (wk_valid[2] && (wk_preg[2] == uop_r[q].src0_preg)) ||
                            (wk_valid[3] && (wk_preg[3] == uop_r[q].src0_preg));

        assign wake_s1[q] = (wk_valid[0] && (wk_preg[0] == uop_r[q].src1_preg)) ||
                            (wk_valid[1] && (wk_preg[1] == uop_r[q].src1_preg)) ||
                            (wk_valid[2] && (wk_preg[2] == uop_r[q].src1_preg)) ||
                            (wk_valid[3] && (wk_preg[3] == uop_r[q].src1_preg));
    end
endgenerate
//------------------------{唤醒匹配与冲刷掩码}end-------------------------//

//------------------------{时序更新：出队、冲刷、唤醒与入队}begin-------------------------//
wire [DEPTH-1:0] issued_mask  = fire_issue ? oldest_grant : {DEPTH{1'b0}};
wire [DEPTH-1:0] alive_mask   = valid_r & ~issued_mask & ~kill_mask;
wire [DEPTH-1:0] alloc0_oh    = (!flush_valid && alloc_valid[0]) ? ({{(DEPTH-1){1'b0}}, 1'b1} << free_idx0) : {DEPTH{1'b0}};
wire [DEPTH-1:0] alloc1_oh    = (!flush_valid && alloc_valid[1]) ? ({{(DEPTH-1){1'b0}}, 1'b1} << free_idx1) : {DEPTH{1'b0}};
wire [DEPTH-1:0] alloc_any_oh = alloc0_oh | alloc1_oh;
wire [1:0]       alloc_cnt    = flush_valid ? 2'd0 : ({1'b0, alloc_valid[0]} + {1'b0, alloc_valid[1]});

// 冲刷周期精确统计空闲项数（仅在冲刷时使用，不进入正常派遣关键路径）
reg  [3:0] flush_free_sum;
integer fk_i;
always @(*) begin
    flush_free_sum = 4'd0;
    for (fk_i = 0; fk_i < DEPTH; fk_i = fk_i + 1) begin
        if (!alive_mask[fk_i]) flush_free_sum = flush_free_sum + 4'd1;
    end
end

integer e;
always @(posedge clk) begin
    if (!resetn) begin
        valid_r    <= {DEPTH{1'b0}};
        free_cnt_r <= DEPTH[3:0];
        src0_rdy_r <= {DEPTH{1'b0}};
        src1_rdy_r <= {DEPTH{1'b0}};
        alu_dst_r  <= {DEPTH{1'b0}};
        for (e = 0; e < DEPTH; e = e + 1) begin
            older_r[e] <= {DEPTH{1'b0}};
        end
    end
    else begin
        if (flush_valid) begin
            free_cnt_r <= flush_all ? DEPTH[3:0] : flush_free_sum;
        end
        else begin
            free_cnt_r <= free_cnt_r + {3'd0, fire_issue} - {2'd0, alloc_cnt};
        end
        for (e = 0; e < DEPTH; e = e + 1) begin
            if (!flush_valid && alloc_valid[0] && (e[IQ_W-1:0] == free_idx0)) begin
                valid_r[e]    <= 1'b1;
                uop_r[e]      <= alloc_uop[0];
                src0_rdy_r[e] <= alloc_src0_rdy[0] | alloc_wake_s0[0];
                src1_rdy_r[e] <= alloc_src1_rdy[0] | alloc_wake_s1[0];
                alu_dst_r[e]  <= (alloc_uop[0].fu_type == FU_ALU) && alloc_uop[0].dst_valid;
                older_r[e]    <= alive_mask;
            end
            else if (!flush_valid && alloc_valid[1] && (e[IQ_W-1:0] == free_idx1)) begin
                valid_r[e]    <= 1'b1;
                uop_r[e]      <= alloc_uop[1];
                src0_rdy_r[e] <= alloc_src0_rdy[1] | alloc_wake_s0[1];
                src1_rdy_r[e] <= alloc_src1_rdy[1] | alloc_wake_s1[1];
                alu_dst_r[e]  <= (alloc_uop[1].fu_type == FU_ALU) && alloc_uop[1].dst_valid;
                older_r[e]    <= alive_mask | alloc0_oh;
            end
            else begin
                valid_r[e]    <= alive_mask[e];
                if (alive_mask[e]) begin
                    src0_rdy_r[e] <= src0_rdy_r[e] | wake_s0[e];
                    src1_rdy_r[e] <= src1_rdy_r[e] | wake_s1[e];
                    older_r[e]    <= older_r[e] & alive_mask & ~alloc_any_oh;
                end
                else begin
                    older_r[e]    <= {DEPTH{1'b0}};
                end
            end
        end
    end
end
//------------------------{时序更新：出队、冲刷、唤醒与入队}end-------------------------//

// synthesis translate_off
always @(posedge clk) begin
    if (resetn && !flush_valid) begin
        if (alloc_valid[0]) begin
            assert (!valid_r[free_idx0]) else $fatal(1, "OOO_IQ_ALLOC0_OVERWRITE");
        end
        if (alloc_valid[1]) begin
            assert (alloc_valid[0] && !valid_r[free_idx1] && (free_idx1 != free_idx0))
                else $fatal(1, "OOO_IQ_ALLOC1_OVERWRITE");
        end
    end
end
// synthesis translate_on

endmodule
