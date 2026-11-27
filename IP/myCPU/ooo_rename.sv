`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：ooo_rename
// 说明  ：两级流水重命名与派遣单元（RN 重命名级 -> DP 派遣入队级）
//         - RN 级：并行 3-LUT 队列路由 + 64 项环形 FIFO FreeList + 3 路 RAT 与组内 RAW/WAW 旁路
//                  + 4 槽分支检查点快照，将打包好的微操作寄存进 dp_*_r 寄存器
//         - DP 级：直接由 dp_*_r 寄存器驱动 ROB / LSQ / 3 条 IQ，并仅在 DP 级并行查表
//                  preg_ready_r | wk_hit 生成初始就绪位
//         【优·时序】
//         1. 彻底移除原 3 路串行 4-bit 减法/比较负载均衡环（原 15 级 / -3.74 ns），
//            改为并行 3 级 LUT 静态无冲突分配 + 信用制余量门控；
//         2. 插入 1 级 RN->DP 流水寄存器，将 Rename->IQ/LSQ/ROB 与 IQ->wk->Rename->IQ
//            全部拆半至 ~6~8 级 LUT，稳态 3 宽吞吐零损失！
// ============================================================================
module ooo_rename #(
    parameter bit SCHOOL_RAM_PROFILE = 1'b1
)(
    input  wire                  clk,
    input  wire                  resetn,

    // ----------------{来自 mips_decode 的译码微操作}----------------
    input  decode_uop_t          dec_in         [0:DECODE_W-1],
    output wire [1:0]            rn_consume_cnt,               // RN 级本拍实际接收条数（0..3）

    // ----------------{来自各下游队列的空闲余量与指针（反压与标签分配）}----------------
    input  wire [ROB_W:0]        rob_free_cnt,                 // ROB 空闲项数（0..ROB_ENTRIES）
    input  wire [ROB_W-1:0]      rob_tail,                     // ROB 当前尾指针
    input  wire [ROB_W-1:0]      rob_head,                     // ROB 当前头指针（年龄比较用）
    input  wire [3:0]            iq0_free_cnt,                 // IQ0 (ALU0+BR) 空闲项数
    input  wire [3:0]            iq1_free_cnt,                 // IQ1 (ALU1) 空闲项数
    input  wire [3:0]            iq2_free_cnt,                 // IQ2 (ALU2+AGU) 空闲项数
    input  wire [LSQ_W:0]        lsq_free_cnt,                 // LSQ 空闲项数（0..LSQ_ENTRIES）
    input  wire [LSQ_W-1:0]      lsq_tail,                     // LSQ 当前尾指针
    input  wire                  core_halted,                  // 异常停机标志
    input  wire                  store_fetch_hold,             // 非缓存教学模式：等 Store 响应

    // ----------------{4 路物理寄存器唤醒广播（维护 preg_ready_r）}----------------
    input  wire [3:0]            wk_valid,
    input  wire [PREG_W-1:0]     wk_preg        [0:3],

    // ----------------{来自 ooo_rob 的退休释放与冲刷恢复接口}----------------
    input  retire_pkt_t          retire_in      [0:RETIRE_W-1],// 3 路顺序退休（归还 pold、释放检查点）
    input  wire                  flush_valid,                  // 冲刷有效（来自 ROB 寄存输出，1 拍恢复）
    input  wire                  flush_all,                    // 1：精确异常冲刷；0：分支误预测冲刷
    input  wire [ROB_W-1:0]      flush_rob,                    // 触发冲刷的分支 ROB 号
    input  wire [CP_W-1:0]       flush_cp_idx,                 // 分支对应的检查点编号
    output wire [LSQ_W-1:0]      flush_lsq_tail,               // 恢复后的 LSQ 尾指针（送往 ooo_lsq）

    // ----------------{去往 ooo_rob 的 3 路派遣分配（由 DP 级寄存器直接输出）}----------------
    output wire [1:0]            rob_alloc_cnt,
    output wire [31:0]           rob_alloc_pc        [0:DECODE_W-1],
    output wire [2:0]            rob_alloc_dst_valid,
    output wire [4:0]            rob_alloc_dst_arch  [0:DECODE_W-1],
    output wire [PREG_W-1:0]     rob_alloc_pnew      [0:DECODE_W-1],
    output wire [PREG_W-1:0]     rob_alloc_pold      [0:DECODE_W-1],
    output wire [2:0]            rob_alloc_is_store,
    output wire [2:0]            rob_alloc_is_mem,
    output wire [LSQ_W-1:0]      rob_alloc_lsq_idx   [0:DECODE_W-1],
    output wire [2:0]            rob_alloc_cp_valid,
    output wire [CP_W-1:0]       rob_alloc_cp_idx    [0:DECODE_W-1],
    output wire [2:0]            rob_alloc_ex_valid,
    output wire [7:0]            rob_alloc_ex_code   [0:DECODE_W-1],
    output wire [31:0]           rob_alloc_ex_info   [0:DECODE_W-1],

    // ----------------{去往 3 条分布式发射队列（u_iq0/u_iq1/u_iq2）的派遣接口}----------------
    output wire [1:0]            iq0_alloc_valid,
    output iq_uop_t              iq0_alloc_uop       [0:1],
    output wire [1:0]            iq0_alloc_src0_rdy,
    output wire [1:0]            iq0_alloc_src1_rdy,

    output wire [1:0]            iq1_alloc_valid,
    output iq_uop_t              iq1_alloc_uop       [0:1],
    output wire [1:0]            iq1_alloc_src0_rdy,
    output wire [1:0]            iq1_alloc_src1_rdy,

    output wire [1:0]            iq2_alloc_valid,
    output iq_uop_t              iq2_alloc_uop       [0:1],
    output wire [1:0]            iq2_alloc_src0_rdy,
    output wire [1:0]            iq2_alloc_src1_rdy,

    // ----------------{去往 ooo_lsq 的访存队列分配接口（最多 2 路/拍）}----------------
    output wire [1:0]            lsq_alloc_valid,
    output wire [1:0]            lsq_alloc_is_store,
    output wire [ROB_W-1:0]      lsq_alloc_rob       [0:1],
    output wire [1:0]            lsq_alloc_dst_valid,
    output wire [PREG_W-1:0]     lsq_alloc_dst_preg  [0:1],
    output wire [31:0]           lsq_alloc_pc        [0:1]
);

//------------------------{核心架构状态：RAT、环形 FreeList、检查点、就绪表}begin-------------------------//
// 推测重命名表 RAT（32 x 6-bit = 192 FF）
reg  [PREG_W-1:0] rat_r       [0:31];

// 64 项 4-Bank 环形 FIFO FreeList（每 Bank 16 项，单写口 + 16:1 轻读口，大幅降面积与延迟）
reg  [PREG_W-1:0] freelist_bank_r [0:3][0:15];
reg  [PREG_W-1:0] fl_head_r;
reg  [1:0]        fl_head_b1_r;
reg  [1:0]        fl_head_b2_r;
reg  [PREG_W-1:0] fl_tail_r;
wire [PREG_W-1:0] fl_free_cnt = fl_tail_r - fl_head_r;

// 1-bit 寄存 IQ 路由提示（彻底切断 iq*_free_cnt -> iq_sel[0..2] -> rn_consume_cnt 串行路径）
reg               iq0_pref_r;
reg               iq2_busy_r;
reg               iq0_ge2_r;
reg               iq1_ge2_r;

// 物理寄存器就绪位表（p0 恒为 1）
reg  [PRF_ENTRIES-1:0] preg_ready_r;

// 4 槽分支检查点：支持 1 拍同时恢复 RAT + FreeList 头指针 + LSQ 尾指针
reg  [CP_ENTRIES-1:0] cp_valid_r;
reg  [ROB_W-1:0]      cp_rob_r      [0:CP_ENTRIES-1];
reg  [PREG_W-1:0]     cp_fl_head_r  [0:CP_ENTRIES-1];
reg  [LSQ_W-1:0]      cp_lsq_tail_r [0:CP_ENTRIES-1];
reg  [PREG_W-1:0]     cp_rat_r      [0:CP_ENTRIES-1][0:31];

assign flush_lsq_tail = cp_lsq_tail_r[flush_cp_idx];

wire [CP_ENTRIES-1:0] cp_free_mask = ~cp_valid_r;
wire                  cp_has_free  = |cp_free_mask;
wire [CP_W-1:0]       cp_free_idx  = cp_free_mask[0] ? 2'd0 :
                                     cp_free_mask[1] ? 2'd1 :
                                     cp_free_mask[2] ? 2'd2 :
                                                       2'd3;
//------------------------{核心架构状态：RAT、环形 FreeList、检查点、就绪表}end-------------------------//

//------------------------{RN -> DP 级间流水寄存器（消除 Rename->IQ/LSQ/ROB 跨模块长路径）}begin-------------------------//
reg  [1:0]        dp_cnt_r;
reg  [1:0]        dp_mem_cnt_r;
reg  [1:0]        dp_iq0_cnt_r;
reg  [1:0]        dp_iq1_cnt_r;
reg  [1:0]        dp_iq2_cnt_r;
reg               dp_has_store_unc_r;

// 去往 ROB 的寄存载荷
reg  [31:0]       dp_rob_pc_r        [0:DECODE_W-1];
reg  [2:0]        dp_rob_dst_valid_r;
reg  [4:0]        dp_rob_dst_arch_r  [0:DECODE_W-1];
reg  [PREG_W-1:0] dp_rob_pnew_r      [0:DECODE_W-1];
reg  [PREG_W-1:0] dp_rob_pold_r      [0:DECODE_W-1];
reg  [2:0]        dp_rob_is_store_r;
reg  [2:0]        dp_rob_is_mem_r;
reg  [LSQ_W-1:0]  dp_rob_lsq_idx_r   [0:DECODE_W-1];
reg  [2:0]        dp_rob_cp_valid_r;
reg  [CP_W-1:0]   dp_rob_cp_idx_r    [0:DECODE_W-1];
reg  [2:0]        dp_rob_ex_valid_r;
reg  [7:0]        dp_rob_ex_code_r   [0:DECODE_W-1];
reg  [31:0]       dp_rob_ex_info_r   [0:DECODE_W-1];

// 去往 IQ0/1/2 的已打包寄存载荷
reg  [1:0]        dp_iq0_valid_r;
iq_uop_t          dp_iq0_uop_r       [0:1];
reg  [1:0]        dp_iq0_s0_used_r;
reg  [1:0]        dp_iq0_s1_used_r;

reg  [1:0]        dp_iq1_valid_r;
iq_uop_t          dp_iq1_uop_r       [0:1];
reg  [1:0]        dp_iq1_s0_used_r;
reg  [1:0]        dp_iq1_s1_used_r;

reg  [1:0]        dp_iq2_valid_r;
iq_uop_t          dp_iq2_uop_r       [0:1];
reg  [1:0]        dp_iq2_s0_used_r;
reg  [1:0]        dp_iq2_s1_used_r;

// 去往 LSQ 的已打包寄存载荷
reg  [1:0]        dp_lsq_valid_r;
reg  [1:0]        dp_lsq_is_store_r;
reg  [ROB_W-1:0]  dp_lsq_rob_r       [0:1];
reg  [1:0]        dp_lsq_dst_valid_r;
reg  [PREG_W-1:0] dp_lsq_dst_preg_r  [0:1];
reg  [31:0]       dp_lsq_pc_r        [0:1];
//------------------------{RN -> DP 级间流水寄存器（消除 Rename->IQ/LSQ/ROB 跨模块长路径）}end-------------------------//

//------------------------{RN 级：并行信用检查与 3 级 LUT 无冲突队列路由}begin-------------------------//
// 扣除 DP 级尚未入队项后的可用余量（完全并行，仅 1~2 级 LUT）
wire [ROB_W:0] rob_eff_free = rob_free_cnt - {{(ROB_W-1){1'b0}}, dp_cnt_r};
wire [LSQ_W:0] lsq_eff_free = lsq_free_cnt - {{(LSQ_W-1){1'b0}}, dp_mem_cnt_r};
wire [3:0] iq0_eff_free = iq0_free_cnt - {2'd0, dp_iq0_cnt_r};
wire [3:0] iq1_eff_free = iq1_free_cnt - {2'd0, dp_iq1_cnt_r};
wire [3:0] iq2_eff_free = iq2_free_cnt - {2'd0, dp_iq2_cnt_r};

wire rob_ok1 = (rob_eff_free >= {{ROB_W{1'b0}}, 1'b1});
wire rob_ok2 = (rob_eff_free >= {{(ROB_W-1){1'b0}}, 2'd2});
wire rob_ok3 = (rob_eff_free >= {{(ROB_W-1){1'b0}}, 2'd3});
wire lsq_ok1 = (lsq_eff_free >= {{LSQ_W{1'b0}}, 1'b1});
wire iq0_ok1 = (iq0_eff_free >= 4'd1);
wire iq1_ok1 = (iq1_eff_free >= 4'd1);
wire iq2_ok1 = (iq2_eff_free >= 4'd1);
wire fl_ok1  = (fl_free_cnt  >= 6'd1);
wire fl_ok2  = (fl_free_cnt  >= 6'd2);
wire fl_ok3  = (fl_free_cnt  >= 6'd3);

// 静态指令属性提取（3 路并行）
wire [2:0] is_ex;
wire [2:0] is_mem;
wire [2:0] is_store;
wire [2:0] is_br;
wire [2:0] is_alu;
wire [2:0] is_fl;
wire [2:0] is_cp;

genvar g;
generate
    for (g = 0; g < DECODE_W; g = g + 1) begin : gen_dec_attr
        assign is_ex[g]    = dec_in[g].ex_valid;
        assign is_mem[g]   = !dec_in[g].ex_valid &&
                             ((dec_in[g].fu_type == FU_LOAD) || (dec_in[g].fu_type == FU_STORE));
        assign is_store[g] = !dec_in[g].ex_valid && (dec_in[g].fu_type == FU_STORE);
        assign is_br[g]    = !dec_in[g].ex_valid && (dec_in[g].fu_type == FU_BR);
        assign is_alu[g]   = !dec_in[g].ex_valid && (dec_in[g].fu_type == FU_ALU);
        assign is_fl[g]    = !dec_in[g].ex_valid && dec_in[g].dst_valid && (dec_in[g].dst_arch != 5'd0);
        assign is_cp[g]    = !dec_in[g].ex_valid && dec_in[g].is_cond_br;
    end
endgenerate

// 【优·时序与 IPC】并行 3 路均衡 IQ 路由（全部路由提示来自 1-bit FF，零 iq*_free_cnt 组合穿透）：
// - 分支固定去 IQ0，访存（Load / Store STA）固定去 IQ2
// - 纯 ALU 与 Store STD 在 IQ0 / IQ1 间按寄存提示均衡，槽 2 纯 ALU 优先去 IQ2 并在 iq2_busy_r 时分流
wire [1:0] iq_sel     [0:2];
wire [1:0] std_iq_sel [0:2];

assign iq_sel[0]     = is_ex[0]   ? 2'd3 :
                       is_br[0]   ? 2'd0 :
                       is_mem[0]  ? 2'd2 :
                       iq0_pref_r ? 2'd0 :
                                    2'd1;
assign std_iq_sel[0] = !is_store[0] ? 2'd3 : (iq0_pref_r ? 2'd0 : 2'd1);

wire l0_to_iq1       = (iq_sel[0] == 2'd1) || (std_iq_sel[0] == 2'd1);
wire l0_to_iq0       = (iq_sel[0] == 2'd0) || (std_iq_sel[0] == 2'd0);

assign iq_sel[1]     = is_ex[1]   ? 2'd3 :
                       is_br[1]   ? 2'd0 :
                       is_mem[1]  ? 2'd2 :
                       l0_to_iq1  ? 2'd0 :
                       l0_to_iq0  ? 2'd1 :
                       iq0_pref_r ? 2'd0 :
                                    2'd1;
assign std_iq_sel[1] = !is_store[1] ? 2'd3 : (l0_to_iq0 ? 2'd1 : 2'd0);

wire l01_use_iq1     = l0_to_iq1 || (iq_sel[1] == 2'd1) || (std_iq_sel[1] == 2'd1);
wire l01_both_iq1    = l0_to_iq1 && ((iq_sel[1] == 2'd1) || (std_iq_sel[1] == 2'd1));
wire l01_both_iq0    = l0_to_iq0 && ((iq_sel[1] == 2'd0) || (std_iq_sel[1] == 2'd0));

assign iq_sel[2]     = is_ex[2]  ? 2'd3 :
                       is_br[2]  ? 2'd0 :
                       is_mem[2] ? 2'd2 :
                       ((is_mem[0] && is_mem[1]) || iq2_busy_r) ?
                           ((!l01_both_iq1 && iq1_ge2_r && (!l01_use_iq1 || l01_both_iq0)) ? 2'd1 :
                            (!l01_both_iq0 && iq0_ge2_r)                                   ? 2'd0 :
                                                                                             2'd2) :
                           2'd2;
assign std_iq_sel[2] = !is_store[2] ? 2'd3 : (l01_both_iq1 ? 2'd0 : l01_both_iq0 ? 2'd1 : (iq0_pref_r ? 2'd0 : 2'd1));

// 各 IQ 单拍写口占用检测（并行精确计算 2 路与 3 路实际需求量，杜绝保守误停顿）
wire [2:0] w_iq0 = { (iq_sel[2] == 2'd0) || (std_iq_sel[2] == 2'd0),
                     (iq_sel[1] == 2'd0) || (std_iq_sel[1] == 2'd0),
                     (iq_sel[0] == 2'd0) || (std_iq_sel[0] == 2'd0) };
wire [2:0] w_iq1 = { (iq_sel[2] == 2'd1) || (std_iq_sel[2] == 2'd1),
                     (iq_sel[1] == 2'd1) || (std_iq_sel[1] == 2'd1),
                     (iq_sel[0] == 2'd1) || (std_iq_sel[0] == 2'd1) };
wire [2:0] w_iq2 = { (iq_sel[2] == 2'd2),
                     (iq_sel[1] == 2'd2),
                     (iq_sel[0] == 2'd2) };

wire [1:0] n2_iq0 = {1'b0, w_iq0[0]}  + {1'b0, w_iq0[1]};
wire [1:0] n2_iq1 = {1'b0, w_iq1[0]}  + {1'b0, w_iq1[1]};
wire [1:0] n2_iq2 = {1'b0, w_iq2[0]}  + {1'b0, w_iq2[1]};
wire [1:0] n2_mem = {1'b0, is_mem[0]} + {1'b0, is_mem[1]};

wire [1:0] n3_iq0 = {1'b0, w_iq0[0]}  + {1'b0, w_iq0[1]}  + {1'b0, w_iq0[2]};
wire [1:0] n3_iq1 = {1'b0, w_iq1[0]}  + {1'b0, w_iq1[1]}  + {1'b0, w_iq1[2]};
wire [1:0] n3_iq2 = {1'b0, w_iq2[0]}  + {1'b0, w_iq2[1]}  + {1'b0, w_iq2[2]};
wire [1:0] n3_mem = {1'b0, is_mem[0]} + {1'b0, is_mem[1]} + {1'b0, is_mem[2]};

wire rn_open    = resetn && !flush_valid && !core_halted && !store_fetch_hold && !dp_has_store_unc_r;
wire l0_res_ok  = rob_ok1 &&
                  (!is_fl[0]  || fl_ok1) &&
                  (!is_cp[0]  || cp_has_free) &&
                  (!is_mem[0] || lsq_ok1) &&
                  (!w_iq0[0]  || iq0_ok1) &&
                  (!w_iq1[0]  || iq1_ok1) &&
                  (!w_iq2[0]  || iq2_ok1);

wire l01_res_ok = rob_ok2 && fl_ok2 &&
                  (iq0_eff_free >= {2'd0, n2_iq0}) &&
                  (iq1_eff_free >= {2'd0, n2_iq1}) &&
                  (iq2_eff_free >= {2'd0, n2_iq2}) &&
                  (lsq_eff_free >= {{(LSQ_W-1){1'b0}}, n2_mem}) &&
                  (!is_cp[1] || cp_has_free);

wire l012_res_ok = rob_ok3 && fl_ok3 &&
                   (iq0_eff_free >= {2'd0, n3_iq0}) &&
                   (iq1_eff_free >= {2'd0, n3_iq1}) &&
                   (iq2_eff_free >= {2'd0, n3_iq2}) &&
                   (lsq_eff_free >= {{(LSQ_W-1){1'b0}}, n3_mem}) &&
                   (!is_cp[2] || cp_has_free);

wire [2:0] lane_ok;
assign lane_ok[0] = rn_open && dec_in[0].valid && l0_res_ok;
assign lane_ok[1] = lane_ok[0] && l01_res_ok && dec_in[1].valid &&
                    !is_ex[0] && !(!SCHOOL_RAM_PROFILE && is_store[0]) &&
                    !(is_cp[0] && is_cp[1]);
assign lane_ok[2] = lane_ok[1] && l012_res_ok && dec_in[2].valid &&
                    !is_ex[1] && !(!SCHOOL_RAM_PROFILE && is_store[1]) &&
                    !((is_cp[0] || is_cp[1]) && is_cp[2]) &&
                    !(is_mem[0] && is_mem[1] && is_mem[2]) &&
                    !(&w_iq0) && !(&w_iq1) && !(&w_iq2);

wire [1:0] dispatch_cnt = lane_ok[2] ? 2'd3 :
                          lane_ok[1] ? 2'd2 :
                          lane_ok[0] ? 2'd1 :
                                       2'd0;

assign rn_consume_cnt = dispatch_cnt;

wire [2:0] lane_alloc_fl  = lane_ok & is_fl;
wire [2:0] lane_alloc_cp  = lane_ok & is_cp;
wire [2:0] lane_alloc_mem = lane_ok & is_mem;

wire [1:0] lane_fl_off0  = 2'd0;
wire [1:0] lane_fl_off1  = {1'b0, lane_alloc_fl[0]};
wire [1:0] lane_fl_off2  = {1'b0, lane_alloc_fl[0]} + {1'b0, lane_alloc_fl[1]};
wire [1:0] fl_used       = {1'b0, lane_alloc_fl[0]} + {1'b0, lane_alloc_fl[1]} + {1'b0, lane_alloc_fl[2]};

wire [1:0] lane_mem_off0 = 2'd0;
wire [1:0] lane_mem_off1 = {1'b0, lane_alloc_mem[0]};
wire [1:0] lane_mem_off2 = {1'b0, lane_alloc_mem[0]} + {1'b0, lane_alloc_mem[1]};
wire [1:0] mem_used      = {1'b0, lane_alloc_mem[0]} + {1'b0, lane_alloc_mem[1]} + {1'b0, lane_alloc_mem[2]};
//------------------------{RN 级：并行信用检查与 3 级 LUT 无冲突队列路由}end-------------------------//

//------------------------{RN 级：3 路 RAT 查找、4-Bank FreeList 出队与组内 RAW/WAW 旁路}begin-------------------------//
wire [PREG_W-1:0] fl_bank_dout [0:3];
genvar fb_g;
generate
    for (fb_g = 0; fb_g < 4; fb_g = fb_g + 1) begin : gen_fl_rd
        wire [1:0]        fl_r_off = fb_g[1:0] - fl_head_r[1:0];
        wire [PREG_W-1:0] fl_r_idx = fl_head_r + {4'd0, fl_r_off};
        assign fl_bank_dout[fb_g]  = freelist_bank_r[fb_g][fl_r_idx[5:2]];
    end
endgenerate

wire [PREG_W-1:0] fl_pop_reg [0:2];
assign fl_pop_reg[0] = fl_bank_dout[fl_head_r[1:0]];
assign fl_pop_reg[1] = fl_bank_dout[fl_head_b1_r];
assign fl_pop_reg[2] = fl_bank_dout[fl_head_b2_r];

wire [PREG_W-1:0] raw_src0 [0:2];
wire [PREG_W-1:0] raw_src1 [0:2];
wire [PREG_W-1:0] raw_pold [0:2];
generate
    for (g = 0; g < DECODE_W; g = g + 1) begin : gen_rat_read
        assign raw_src0[g] = dec_in[g].src0_used ? rat_r[dec_in[g].src0_arch] : 6'd0;
        assign raw_src1[g] = dec_in[g].src1_used ? rat_r[dec_in[g].src1_arch] : 6'd0;
        assign raw_pold[g] = lane_alloc_fl[g]    ? rat_r[dec_in[g].dst_arch]  : 6'd0;
    end
endgenerate

wire [PREG_W-1:0] pnew [0:2];
assign pnew[0] = lane_alloc_fl[0] ? fl_pop_reg[lane_fl_off0] : 6'd0;
assign pnew[1] = lane_alloc_fl[1] ? fl_pop_reg[lane_fl_off1] : 6'd0;
assign pnew[2] = lane_alloc_fl[2] ? fl_pop_reg[lane_fl_off2] : 6'd0;

wire l0_wr = lane_alloc_fl[0];
wire l1_wr = lane_alloc_fl[1];
wire l2_wr = lane_alloc_fl[2];

wire [PREG_W-1:0] ren_src0 [0:2];
wire [PREG_W-1:0] ren_src1 [0:2];
wire [PREG_W-1:0] ren_pold [0:2];

assign ren_src0[0] = raw_src0[0];
assign ren_src1[0] = raw_src1[0];
assign ren_pold[0] = raw_pold[0];

assign ren_src0[1] = !dec_in[1].src0_used ? 6'd0 :
                     (l0_wr && (dec_in[1].src0_arch == dec_in[0].dst_arch)) ? pnew[0] :
                                                                              raw_src0[1];
assign ren_src1[1] = !dec_in[1].src1_used ? 6'd0 :
                     (l0_wr && (dec_in[1].src1_arch == dec_in[0].dst_arch)) ? pnew[0] :
                                                                              raw_src1[1];
assign ren_pold[1] = !lane_alloc_fl[1] ? 6'd0 :
                     (l0_wr && (dec_in[1].dst_arch  == dec_in[0].dst_arch)) ? pnew[0] :
                                                                              raw_pold[1];

assign ren_src0[2] = !dec_in[2].src0_used ? 6'd0 :
                     (l1_wr && (dec_in[2].src0_arch == dec_in[1].dst_arch)) ? pnew[1] :
                     (l0_wr && (dec_in[2].src0_arch == dec_in[0].dst_arch)) ? pnew[0] :
                                                                              raw_src0[2];
assign ren_src1[2] = !dec_in[2].src1_used ? 6'd0 :
                     (l1_wr && (dec_in[2].src1_arch == dec_in[1].dst_arch)) ? pnew[1] :
                     (l0_wr && (dec_in[2].src1_arch == dec_in[0].dst_arch)) ? pnew[0] :
                                                                              raw_src1[2];
assign ren_pold[2] = !lane_alloc_fl[2] ? 6'd0 :
                     (l1_wr && (dec_in[2].dst_arch  == dec_in[1].dst_arch)) ? pnew[1] :
                     (l0_wr && (dec_in[2].dst_arch  == dec_in[0].dst_arch)) ? pnew[0] :
                                                                              raw_pold[2];
//------------------------{RN 级：3 路 RAT 查找、FreeList 出队与组内 RAW/WAW 旁路}end-------------------------//

//------------------------{RN 级：预打包 ROB/IQ/LSQ 载荷准备写入 DP 级寄存器}begin-------------------------//
// ROB/LSQ 在本拍末将推进 dp_cnt_r / dp_mem_cnt_r，故 RN 级本拍微操作的精确编号提前算好
wire [ROB_W-1:0] rn_rob_base = rob_tail + {{(ROB_W-2){1'b0}}, dp_cnt_r};
wire [LSQ_W-1:0] rn_lsq_base = lsq_tail + {{(LSQ_W-2){1'b0}}, dp_mem_cnt_r};

wire [1:0] lane_mem_off [0:2];
assign lane_mem_off[0] = lane_mem_off0;
assign lane_mem_off[1] = lane_mem_off1;
assign lane_mem_off[2] = lane_mem_off2;

wire [1:0] lane_fl_off [0:2];
assign lane_fl_off[0] = lane_fl_off0;
assign lane_fl_off[1] = lane_fl_off1;
assign lane_fl_off[2] = lane_fl_off2;

iq_uop_t rn_main_uop [0:DECODE_W-1];
iq_uop_t rn_std_uop  [0:DECODE_W-1];

generate
    for (g = 0; g < DECODE_W; g = g + 1) begin : gen_rn_uop
        wire [ROB_W-1:0] g_rob = rn_rob_base + g[ROB_W-1:0];
        wire [LSQ_W-1:0] g_lsq = rn_lsq_base + {{(LSQ_W-2){1'b0}}, lane_mem_off[g]};

        always @(*) begin
            rn_main_uop[g]             = '0;
            rn_main_uop[g].fu_type     = dec_in[g].fu_type;
            rn_main_uop[g].alu_op      = dec_in[g].alu_op;
            rn_main_uop[g].br_op       = dec_in[g].br_op;
            rn_main_uop[g].src0_preg   = ren_src0[g];
            rn_main_uop[g].src1_preg   = (dec_in[g].fu_type == FU_STORE) ? 6'd0 : ren_src1[g];
            rn_main_uop[g].dst_valid   = lane_alloc_fl[g];
            rn_main_uop[g].dst_preg    = pnew[g];
            rn_main_uop[g].use_imm     = dec_in[g].use_imm;
            rn_main_uop[g].imm         = dec_in[g].imm;
            rn_main_uop[g].pc          = dec_in[g].pc;
            rn_main_uop[g].pred_taken  = dec_in[g].pred_taken;
            rn_main_uop[g].pred_target = dec_in[g].pred_target;
            rn_main_uop[g].ghr_snap    = dec_in[g].ghr_snap;
            rn_main_uop[g].rob_idx     = g_rob;
            rn_main_uop[g].lsq_idx     = g_lsq;
            rn_main_uop[g].cp_valid    = lane_alloc_cp[g];
            rn_main_uop[g].cp_idx      = cp_free_idx;

            rn_std_uop[g]              = '0;
            rn_std_uop[g].fu_type      = FU_STD;
            rn_std_uop[g].src0_preg    = ren_src1[g];
            rn_std_uop[g].src1_preg    = 6'd0;
            rn_std_uop[g].dst_valid    = 1'b0;
            rn_std_uop[g].pc           = dec_in[g].pc;
            rn_std_uop[g].rob_idx      = g_rob;
            rn_std_uop[g].lsq_idx      = g_lsq;
        end
    end
endgenerate

reg  [1:0]        pk_iq0_valid, pk_iq0_s0_used, pk_iq0_s1_used;
reg  [1:0]        pk_iq1_valid, pk_iq1_s0_used, pk_iq1_s1_used;
reg  [1:0]        pk_iq2_valid, pk_iq2_s0_used, pk_iq2_s1_used;
iq_uop_t          pk_iq0_uop [0:1];
iq_uop_t          pk_iq1_uop [0:1];
iq_uop_t          pk_iq2_uop [0:1];
reg  [1:0]        pk_lsq_valid, pk_lsq_is_store, pk_lsq_dst_valid;
reg  [ROB_W-1:0]  pk_lsq_rob      [0:1];
reg  [PREG_W-1:0] pk_lsq_dst_preg [0:1];
reg  [31:0]       pk_lsq_pc       [0:1];
reg  [1:0]        pk_c0, pk_c1, pk_c2, pk_cm;

integer pk;
always @(*) begin
    pk_iq0_valid = 2'b00; pk_iq0_s0_used = 2'b00; pk_iq0_s1_used = 2'b00;
    pk_iq1_valid = 2'b00; pk_iq1_s0_used = 2'b00; pk_iq1_s1_used = 2'b00;
    pk_iq2_valid = 2'b00; pk_iq2_s0_used = 2'b00; pk_iq2_s1_used = 2'b00;
    pk_lsq_valid = 2'b00; pk_lsq_is_store = 2'b00; pk_lsq_dst_valid = 2'b00;
    for (pk = 0; pk < 2; pk = pk + 1) begin
        pk_iq0_uop[pk]      = '0;
        pk_iq1_uop[pk]      = '0;
        pk_iq2_uop[pk]      = '0;
        pk_lsq_rob[pk]      = {ROB_W{1'b0}};
        pk_lsq_dst_preg[pk] = {PREG_W{1'b0}};
        pk_lsq_pc[pk]       = 32'd0;
    end

    pk_c0 = 2'd0; pk_c1 = 2'd0; pk_c2 = 2'd0; pk_cm = 2'd0;
    for (pk = 0; pk < DECODE_W; pk = pk + 1) begin
        if (lane_ok[pk]) begin
            if (iq_sel[pk] == 2'd0) begin
                pk_iq0_valid[pk_c0[0]]   = 1'b1;
                pk_iq0_uop[pk_c0[0]]     = rn_main_uop[pk];
                pk_iq0_s0_used[pk_c0[0]] = dec_in[pk].src0_used;
                pk_iq0_s1_used[pk_c0[0]] = dec_in[pk].src1_used;
                pk_c0 = pk_c0 + 2'd1;
            end
            else if (iq_sel[pk] == 2'd1) begin
                pk_iq1_valid[pk_c1[0]]   = 1'b1;
                pk_iq1_uop[pk_c1[0]]     = rn_main_uop[pk];
                pk_iq1_s0_used[pk_c1[0]] = dec_in[pk].src0_used;
                pk_iq1_s1_used[pk_c1[0]] = dec_in[pk].src1_used;
                pk_c1 = pk_c1 + 2'd1;
            end
            else if (iq_sel[pk] == 2'd2) begin
                pk_iq2_valid[pk_c2[0]]   = 1'b1;
                pk_iq2_uop[pk_c2[0]]     = rn_main_uop[pk];
                pk_iq2_s0_used[pk_c2[0]] = dec_in[pk].src0_used;
                pk_iq2_s1_used[pk_c2[0]] = is_store[pk] ? 1'b0 : dec_in[pk].src1_used;
                pk_c2 = pk_c2 + 2'd1;
            end

            if (std_iq_sel[pk] == 2'd0) begin
                pk_iq0_valid[pk_c0[0]]   = 1'b1;
                pk_iq0_uop[pk_c0[0]]     = rn_std_uop[pk];
                pk_iq0_s0_used[pk_c0[0]] = dec_in[pk].src1_used;
                pk_iq0_s1_used[pk_c0[0]] = 1'b0;
                pk_c0 = pk_c0 + 2'd1;
            end
            else if (std_iq_sel[pk] == 2'd1) begin
                pk_iq1_valid[pk_c1[0]]   = 1'b1;
                pk_iq1_uop[pk_c1[0]]     = rn_std_uop[pk];
                pk_iq1_s0_used[pk_c1[0]] = dec_in[pk].src1_used;
                pk_iq1_s1_used[pk_c1[0]] = 1'b0;
                pk_c1 = pk_c1 + 2'd1;
            end

            if (lane_alloc_mem[pk]) begin
                pk_lsq_valid[pk_cm[0]]     = 1'b1;
                pk_lsq_is_store[pk_cm[0]]  = is_store[pk];
                pk_lsq_rob[pk_cm[0]]       = rn_rob_base + pk[ROB_W-1:0];
                pk_lsq_dst_valid[pk_cm[0]] = lane_alloc_fl[pk];
                pk_lsq_dst_preg[pk_cm[0]]  = pnew[pk];
                pk_lsq_pc[pk_cm[0]]        = dec_in[pk].pc;
                pk_cm = pk_cm + 2'd1;
            end
        end
    end
end
//------------------------{RN 级：预打包 ROB/IQ/LSQ 载荷准备写入 DP 级寄存器}end-------------------------//

//------------------------{DP 级：由寄存器直接输出至 ROB / LSQ / 3 条 IQ 并查就绪表}begin-------------------------//
assign rob_alloc_cnt       = flush_valid ? 2'd0 : dp_cnt_r;
assign rob_alloc_dst_valid = dp_rob_dst_valid_r;
assign rob_alloc_is_store  = dp_rob_is_store_r;
assign rob_alloc_is_mem    = dp_rob_is_mem_r;
assign rob_alloc_cp_valid  = dp_rob_cp_valid_r;
assign rob_alloc_ex_valid  = dp_rob_ex_valid_r;

generate
    for (g = 0; g < DECODE_W; g = g + 1) begin : gen_dp_rob_out
        assign rob_alloc_pc[g]       = dp_rob_pc_r[g];
        assign rob_alloc_dst_arch[g] = dp_rob_dst_arch_r[g];
        assign rob_alloc_pnew[g]     = dp_rob_pnew_r[g];
        assign rob_alloc_pold[g]     = dp_rob_pold_r[g];
        assign rob_alloc_lsq_idx[g]  = dp_rob_lsq_idx_r[g];
        assign rob_alloc_cp_idx[g]   = dp_rob_cp_idx_r[g];
        assign rob_alloc_ex_code[g]  = dp_rob_ex_code_r[g];
        assign rob_alloc_ex_info[g]  = dp_rob_ex_info_r[g];
    end
endgenerate

assign lsq_alloc_valid     = flush_valid ? 2'b00 : dp_lsq_valid_r;
assign lsq_alloc_is_store  = dp_lsq_is_store_r;
assign lsq_alloc_dst_valid = dp_lsq_dst_valid_r;
assign lsq_alloc_rob[0]      = dp_lsq_rob_r[0];
assign lsq_alloc_rob[1]      = dp_lsq_rob_r[1];
assign lsq_alloc_dst_preg[0] = dp_lsq_dst_preg_r[0];
assign lsq_alloc_dst_preg[1] = dp_lsq_dst_preg_r[1];
assign lsq_alloc_pc[0]       = dp_lsq_pc_r[0];
assign lsq_alloc_pc[1]       = dp_lsq_pc_r[1];

assign iq0_alloc_valid = flush_valid ? 2'b00 : dp_iq0_valid_r;
assign iq1_alloc_valid = flush_valid ? 2'b00 : dp_iq1_valid_r;
assign iq2_alloc_valid = flush_valid ? 2'b00 : dp_iq2_valid_r;

genvar s;
generate
    for (s = 0; s < 2; s = s + 1) begin : gen_dp_iq_out
        assign iq0_alloc_uop[s] = dp_iq0_uop_r[s];
        assign iq1_alloc_uop[s] = dp_iq1_uop_r[s];
        assign iq2_alloc_uop[s] = dp_iq2_uop_r[s];

        // 【优·时序】DP 级仅查本地 preg_ready_r，4 路同拍唤醒匹配下沉至各 IQ 本地，彻底消除 IQ->Rename->IQ 绕路
        assign iq0_alloc_src0_rdy[s] = !dp_iq0_s0_used_r[s] || (dp_iq0_uop_r[s].src0_preg == 6'd0) ||
                                       preg_ready_r[dp_iq0_uop_r[s].src0_preg];
        assign iq0_alloc_src1_rdy[s] = !dp_iq0_s1_used_r[s] || (dp_iq0_uop_r[s].src1_preg == 6'd0) ||
                                       preg_ready_r[dp_iq0_uop_r[s].src1_preg];

        assign iq1_alloc_src0_rdy[s] = !dp_iq1_s0_used_r[s] || (dp_iq1_uop_r[s].src0_preg == 6'd0) ||
                                       preg_ready_r[dp_iq1_uop_r[s].src0_preg];
        assign iq1_alloc_src1_rdy[s] = !dp_iq1_s1_used_r[s] || (dp_iq1_uop_r[s].src1_preg == 6'd0) ||
                                       preg_ready_r[dp_iq1_uop_r[s].src1_preg];

        assign iq2_alloc_src0_rdy[s] = !dp_iq2_s0_used_r[s] || (dp_iq2_uop_r[s].src0_preg == 6'd0) ||
                                       preg_ready_r[dp_iq2_uop_r[s].src0_preg];
        assign iq2_alloc_src1_rdy[s] = !dp_iq2_s1_used_r[s] || (dp_iq2_uop_r[s].src1_preg == 6'd0) ||
                                       preg_ready_r[dp_iq2_uop_r[s].src1_preg];
    end
endgenerate
//------------------------{DP 级：由寄存器直接输出至 ROB / LSQ / 3 条 IQ 并查就绪表}end-------------------------//

//------------------------{检查点快照与退休 FreeList 归还}begin-------------------------//
wire [1:0] br_lane_idx = lane_alloc_cp[0] ? 2'd0 :
                         lane_alloc_cp[1] ? 2'd1 :
                                            2'd2;
wire       has_br_cp   = |lane_alloc_cp;

wire [PREG_W-1:0] cp_snap_fl_head  = fl_head_r   + {4'd0, lane_fl_off[br_lane_idx]};
wire [LSQ_W-1:0]  cp_snap_lsq_tail = rn_lsq_base + {{(LSQ_W-2){1'b0}}, lane_mem_off[br_lane_idx]};
wire [ROB_W-1:0]  cp_snap_rob      = rn_rob_base + {{(ROB_W-2){1'b0}}, br_lane_idx};

wire [2:0]        ret_free_v;
wire [PREG_W-1:0] ret_free_p [0:2];
assign ret_free_v[0] = retire_in[0].valid && retire_in[0].dst_valid && (retire_in[0].pold != 6'd0);
assign ret_free_v[1] = retire_in[1].valid && retire_in[1].dst_valid && (retire_in[1].pold != 6'd0);
assign ret_free_v[2] = retire_in[2].valid && retire_in[2].dst_valid && (retire_in[2].pold != 6'd0);
assign ret_free_p[0] = retire_in[0].pold;
assign ret_free_p[1] = retire_in[1].pold;
assign ret_free_p[2] = retire_in[2].pold;

wire [1:0]        ret_push_cnt = {1'b0, ret_free_v[0]} + {1'b0, ret_free_v[1]} + {1'b0, ret_free_v[2]};
wire [PREG_W-1:0] ret_pack_p0  = ret_free_v[0] ? ret_free_p[0] :
                                 ret_free_v[1] ? ret_free_p[1] :
                                                 ret_free_p[2];
wire [PREG_W-1:0] ret_pack_p1  = (ret_free_v[0] && ret_free_v[1]) ? ret_free_p[1] :
                                                                    ret_free_p[2];
wire [PREG_W-1:0] ret_pack_p2  = ret_free_p[2];

wire [1:0]        fl_w_off [0:3];
wire [3:0]        fl_w_en;
wire [PREG_W-1:0] fl_w_idx [0:3];
generate
    for (fb_g = 0; fb_g < 4; fb_g = fb_g + 1) begin : gen_fl_wr
        assign fl_w_off[fb_g] = fb_g[1:0] - fl_tail_r[1:0];
        assign fl_w_en[fb_g]  = ({1'b0, fl_w_off[fb_g]} < {1'b0, ret_push_cnt});
        assign fl_w_idx[fb_g] = fl_tail_r + {4'd0, fl_w_off[fb_g]};
    end
endgenerate

wire [PREG_W-1:0] fl_head_next = fl_head_r + {4'd0, fl_used};
//------------------------{检查点快照与退休 FreeList 归还}end-------------------------//

//------------------------{时序更新：RAT、4-Bank FreeList、检查点、就绪表与 DP 寄存器}begin-------------------------//
integer a, c, w, d_i, fb, fr;
always @(posedge clk) begin
    if (!resetn) begin
        for (a = 0; a < 32; a = a + 1) begin
            rat_r[a] <= 6'd0;
        end
        for (fb = 0; fb < 4; fb = fb + 1) begin
            for (fr = 0; fr < 16; fr = fr + 1) begin
                if ({fr[3:0], fb[1:0]} < (PRF_ENTRIES - 1)) begin
                    freelist_bank_r[fb][fr] <= {fr[3:0], fb[1:0]} + 6'd1;
                end
                else begin
                    freelist_bank_r[fb][fr] <= 6'd0;
                end
            end
        end
        fl_head_r          <= 6'd0;
        fl_head_b1_r       <= 2'd1;
        fl_head_b2_r       <= 2'd2;
        fl_tail_r          <= 6'd63;
        iq0_pref_r         <= 1'b1;
        iq2_busy_r         <= 1'b0;
        iq0_ge2_r          <= 1'b1;
        iq1_ge2_r          <= 1'b1;
        preg_ready_r       <= 64'h0000_0000_0000_0001;
        cp_valid_r         <= {CP_ENTRIES{1'b0}};
        for (c = 0; c < CP_ENTRIES; c = c + 1) begin
            cp_rob_r[c]      <= {ROB_W{1'b0}};
            cp_fl_head_r[c]  <= {PREG_W{1'b0}};
            cp_lsq_tail_r[c] <= {LSQ_W{1'b0}};
            for (a = 0; a < 32; a = a + 1) begin
                cp_rat_r[c][a] <= 6'd0;
            end
        end

        dp_cnt_r           <= 2'd0;
        dp_mem_cnt_r       <= 2'd0;
        dp_iq0_cnt_r       <= 2'd0;
        dp_iq1_cnt_r       <= 2'd0;
        dp_iq2_cnt_r       <= 2'd0;
        dp_has_store_unc_r <= 1'b0;
        dp_rob_dst_valid_r <= 3'b000;
        dp_rob_is_store_r  <= 3'b000;
        dp_rob_is_mem_r    <= 3'b000;
        dp_rob_cp_valid_r  <= 3'b000;
        dp_rob_ex_valid_r  <= 3'b000;
        dp_iq0_valid_r     <= 2'b00;
        dp_iq1_valid_r     <= 2'b00;
        dp_iq2_valid_r     <= 2'b00;
        dp_lsq_valid_r     <= 2'b00;
    end
    else begin
        // 1. 唤醒更新物理寄存器就绪表 + 更新下拍 1-bit IQ 路由提示
        iq0_pref_r <= (iq0_eff_free >= iq1_eff_free);
        iq2_busy_r <= (iq2_eff_free <= 4'd3);
        iq0_ge2_r  <= (iq0_eff_free >= 4'd2);
        iq1_ge2_r  <= (iq1_eff_free >= 4'd2);
        for (w = 0; w < 4; w = w + 1) begin
            if (wk_valid[w]) begin
                preg_ready_r[wk_preg[w]] <= 1'b1;
            end
        end
        preg_ready_r[0] <= 1'b1;

        if (flush_valid) begin
            // 2a. 冲刷：清空 DP 级流水寄存器，并 1 拍恢复 RAT 与 FreeList
            dp_cnt_r           <= 2'd0;
            dp_mem_cnt_r       <= 2'd0;
            dp_iq0_cnt_r       <= 2'd0;
            dp_iq1_cnt_r       <= 2'd0;
            dp_iq2_cnt_r       <= 2'd0;
            dp_has_store_unc_r <= 1'b0;
            dp_iq0_valid_r     <= 2'b00;
            dp_iq1_valid_r     <= 2'b00;
            dp_iq2_valid_r     <= 2'b00;
            dp_lsq_valid_r     <= 2'b00;

            if (!flush_all) begin
                for (a = 0; a < 32; a = a + 1) begin
                    rat_r[a] <= cp_rat_r[flush_cp_idx][a];
                end
                fl_head_r    <= cp_fl_head_r[flush_cp_idx];
                fl_head_b1_r <= cp_fl_head_r[flush_cp_idx][1:0] + 2'd1;
                fl_head_b2_r <= cp_fl_head_r[flush_cp_idx][1:0] + 2'd2;
                for (c = 0; c < CP_ENTRIES; c = c + 1) begin
                    if (cp_valid_r[c] &&
                        ((c[CP_W-1:0] == flush_cp_idx) ||
                         is_strictly_younger(cp_rob_r[c], flush_rob, rob_head))) begin
                        cp_valid_r[c] <= 1'b0;
                    end
                end
            end
            else begin
                cp_valid_r <= {CP_ENTRIES{1'b0}};
            end
        end
        else begin
            // 2b. 退休归还 pold 到 4-Bank FreeList 尾部并释放检查点
            for (fb = 0; fb < 4; fb = fb + 1) begin
                if (fl_w_en[fb]) begin
                    freelist_bank_r[fb][fl_w_idx[fb][5:2]] <= (fl_w_off[fb] == 2'd0) ? ret_pack_p0 :
                                                              (fl_w_off[fb] == 2'd1) ? ret_pack_p1 :
                                                                                       ret_pack_p2;
                end
            end
            fl_tail_r <= fl_tail_r + {4'd0, ret_push_cnt};

            for (c = 0; c < RETIRE_W; c = c + 1) begin
                if (retire_in[c].valid && retire_in[c].cp_valid) begin
                    cp_valid_r[retire_in[c].cp_idx] <= 1'b0;
                end
            end

            // 2c. RN 级更新 FreeList head、RAT、preg_ready_r 与检查点
            fl_head_r    <= fl_head_next;
            fl_head_b1_r <= fl_head_next[1:0] + 2'd1;
            fl_head_b2_r <= fl_head_next[1:0] + 2'd2;

            if (l0_wr) begin
                rat_r[dec_in[0].dst_arch] <= pnew[0];
                preg_ready_r[pnew[0]]     <= 1'b0;
            end
            if (l1_wr) begin
                rat_r[dec_in[1].dst_arch] <= pnew[1];
                preg_ready_r[pnew[1]]     <= 1'b0;
            end
            if (l2_wr) begin
                rat_r[dec_in[2].dst_arch] <= pnew[2];
                preg_ready_r[pnew[2]]     <= 1'b0;
            end
            rat_r[0] <= 6'd0;

            if (has_br_cp) begin
                cp_valid_r[cp_free_idx]    <= 1'b1;
                cp_rob_r[cp_free_idx]      <= cp_snap_rob;
                cp_fl_head_r[cp_free_idx]  <= cp_snap_fl_head;
                cp_lsq_tail_r[cp_free_idx] <= cp_snap_lsq_tail;
                for (a = 0; a < 32; a = a + 1) begin
                    if ((br_lane_idx > 2'd1) && l1_wr && (dec_in[1].dst_arch == a[4:0])) begin
                        cp_rat_r[cp_free_idx][a] <= pnew[1];
                    end
                    else if ((br_lane_idx > 2'd0) && l0_wr && (dec_in[0].dst_arch == a[4:0])) begin
                        cp_rat_r[cp_free_idx][a] <= pnew[0];
                    end
                    else begin
                        cp_rat_r[cp_free_idx][a] <= rat_r[a];
                    end
                end
                cp_rat_r[cp_free_idx][0] <= 6'd0;
            end

            // 2d. 寄存至 DP 级（下拍直接无逻辑送入 ROB / IQ0~2 / LSQ）
            dp_cnt_r           <= dispatch_cnt;
            dp_mem_cnt_r       <= mem_used;
            dp_iq0_cnt_r       <= pk_c0;
            dp_iq1_cnt_r       <= pk_c1;
            dp_iq2_cnt_r       <= pk_c2;
            dp_has_store_unc_r <= !SCHOOL_RAM_PROFILE && |(lane_ok & is_store);

            dp_rob_dst_valid_r <= lane_alloc_fl;
            dp_rob_is_store_r  <= lane_alloc_mem & is_store;
            dp_rob_is_mem_r    <= lane_alloc_mem;
            dp_rob_cp_valid_r  <= lane_alloc_cp;
            dp_rob_ex_valid_r  <= lane_ok & is_ex;
            for (d_i = 0; d_i < DECODE_W; d_i = d_i + 1) begin
                dp_rob_pc_r[d_i]       <= dec_in[d_i].pc;
                dp_rob_dst_arch_r[d_i] <= dec_in[d_i].dst_arch;
                dp_rob_pnew_r[d_i]     <= pnew[d_i];
                dp_rob_pold_r[d_i]     <= ren_pold[d_i];
                dp_rob_lsq_idx_r[d_i]  <= rn_lsq_base + {{(LSQ_W-2){1'b0}}, lane_mem_off[d_i]};
                dp_rob_cp_idx_r[d_i]   <= cp_free_idx;
                dp_rob_ex_code_r[d_i]  <= dec_in[d_i].ex_code;
                dp_rob_ex_info_r[d_i]  <= dec_in[d_i].ex_info;
            end

            dp_iq0_valid_r     <= pk_iq0_valid;
            dp_iq0_s0_used_r   <= pk_iq0_s0_used;
            dp_iq0_s1_used_r   <= pk_iq0_s1_used;
            dp_iq1_valid_r     <= pk_iq1_valid;
            dp_iq1_s0_used_r   <= pk_iq1_s0_used;
            dp_iq1_s1_used_r   <= pk_iq1_s1_used;
            dp_iq2_valid_r     <= pk_iq2_valid;
            dp_iq2_s0_used_r   <= pk_iq2_s0_used;
            dp_iq2_s1_used_r   <= pk_iq2_s1_used;
            dp_lsq_valid_r     <= pk_lsq_valid;
            dp_lsq_is_store_r  <= pk_lsq_is_store;
            dp_lsq_dst_valid_r <= pk_lsq_dst_valid;
            for (d_i = 0; d_i < 2; d_i = d_i + 1) begin
                dp_iq0_uop_r[d_i]      <= pk_iq0_uop[d_i];
                dp_iq1_uop_r[d_i]      <= pk_iq1_uop[d_i];
                dp_iq2_uop_r[d_i]      <= pk_iq2_uop[d_i];
                dp_lsq_rob_r[d_i]      <= pk_lsq_rob[d_i];
                dp_lsq_dst_preg_r[d_i] <= pk_lsq_dst_preg[d_i];
                dp_lsq_pc_r[d_i]       <= pk_lsq_pc[d_i];
            end
        end
    end
end
//------------------------{时序更新：RAT、FreeList、检查点、就绪表与 DP 寄存器}end-------------------------//

// synthesis translate_off
always @(posedge clk) begin
    if (resetn) begin
        assert (rat_r[0] == 6'd0 && preg_ready_r[0] == 1'b1)
            else $fatal(1, "OOO_RENAME_ZERO_INVARIANT");
    end
end
// synthesis translate_on

endmodule
