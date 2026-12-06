`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：mips_decode
// 说明  ：3 宽 18 指令无延迟槽 MIPS 译码器 + D1->RN 流水线寄存器
//         - 完全与后端乱序调度解耦，将 MIPS 编码归一为通用 decode_uop_t
//         - 未来迁移 LoongArch 时仅需替换本模块，后端全部复用
//         - 支持指令：ADDU, SUBU, AND, OR, XOR, SLT, SLL(含NOP), SRL,
//                     ADDIU, ANDI, ORI, XORI, LUI, LW, SW, BEQ, BNE, J
//         - 其余编码与非法保留位均标为精确异常 EX_INE
// ============================================================================
module mips_decode (
    input  wire              clk,
    input  wire              resetn,

    // ----------------{来自 ooo_frontend 的 Fetch Buffer 接口}----------------
    input  fetch_entry_t     fb_in [0:DECODE_W-1], // 最多 3 条取指项
    output wire [1:0]        fb_consume_cnt,       // 本拍从 Fetch Buffer 消费条数（0..3）

    // ----------------{冲刷与下游重命名反压控制}----------------
    input  wire              flush_valid,          // 后端冲刷，清空译码流水级
    input  wire [1:0]        rn_consume_cnt,       // 重命名级本拍实际派遣条数（0..3）

    // ----------------{输出给 ooo_rename 的已译码微操作（寄存输出）}----------------
    output decode_uop_t      dec_out [0:DECODE_W-1]
);

//------------------------{3 路组合 MIPS 译码}begin-------------------------//
decode_uop_t comb_uop [0:DECODE_W-1];

genvar l;
generate
    for (l = 0; l < DECODE_W; l = l + 1) begin : gen_mips_dec
        wire [31:0] inst     = fb_in[l].inst;
        wire [31:0] pc       = fb_in[l].pc;
        wire [5:0]  op       = inst[31:26];
        wire [4:0]  rs       = inst[25:21];
        wire [4:0]  rt       = inst[20:16];
        wire [4:0]  rd       = inst[15:11];
        wire [4:0]  shamt    = inst[10:6];
        wire [5:0]  funct    = inst[5:0];
        wire [15:0] imm16    = inst[15:0];
        wire [25:0] instr26  = inst[25:0];

        wire [31:0] sext16   = {{16{imm16[15]}}, imm16};
        wire [31:0] zext16   = {16'd0, imm16};
        wire [31:0] lui_imm  = {imm16, 16'd0};
        // 【优·时序】将 pc+4+(imm16<<2) 合并为单条 CARRY4 加法链（cin=1），省去串行 32 位加法器
        wire [30:0] br_sum_w = {pc[31:2], 1'b1} + {{{14{imm16[15]}}, imm16}, 1'b1};
        wire [31:0] br_tgt   = {br_sum_w[30:1], 2'b00};
        wire [3:0]  j_hi4    = pc[31:28] + {3'd0, &pc[27:2]};
        wire [31:0] j_tgt    = {j_hi4, instr26, 2'b00};

        wire        r_type   = (op == 6'h00);
        wire        r_bin    = r_type && (shamt == 5'd0);
        wire        r_shift  = r_type && (rs == 5'd0);

        wire is_addu  = r_bin   && (funct == 6'h21);
        wire is_subu  = r_bin   && (funct == 6'h23);
        wire is_and   = r_bin   && (funct == 6'h24);
        wire is_or    = r_bin   && (funct == 6'h25);
        wire is_xor   = r_bin   && (funct == 6'h26);
        wire is_slt   = r_bin   && (funct == 6'h2a);
        wire is_sll   = r_shift && (funct == 6'h00); // 包含 NOP (32'h0000_0000)
        wire is_srl   = r_shift && (funct == 6'h02);
        wire is_addiu = (op == 6'h09);
        wire is_andi  = (op == 6'h0c);
        wire is_ori   = (op == 6'h0d);
        wire is_xori  = (op == 6'h0e);
        wire is_lui   = (op == 6'h0f) && (rs == 5'd0);
        wire is_lw    = (op == 6'h23);
        wire is_sw    = (op == 6'h2b);
        wire is_beq   = (op == 6'h04);
        wire is_bne   = (op == 6'h05);
        wire is_j     = (op == 6'h02);

        wire legal_inst = is_addu  | is_subu | is_and  | is_or   | is_xor | is_slt |
                          is_sll   | is_srl  | is_addiu| is_andi | is_ori | is_xori|
                          is_lui   | is_lw   | is_sw   | is_beq  | is_bne | is_j;

        // 【优·时序】imm 仅由 6-bit op 独立多路选择，彻底脱离 legal_inst 译码树（省 3 级 LUT + 高扇出网）
        wire [31:0] dec_imm = (is_beq || is_bne)             ? br_tgt :
                              is_j                           ? j_tgt :
                              is_lui                         ? lui_imm :
                              r_type                         ? {27'd0, shamt} :
                              (is_andi || is_ori || is_xori) ? zext16 :
                                                               sext16;

        always @(*) begin
            comb_uop[l]             = '0;
            comb_uop[l].valid       = fb_in[l].valid;
            comb_uop[l].pc          = pc;
            comb_uop[l].pred_taken  = fb_in[l].pred_taken;
            comb_uop[l].pred_target = fb_in[l].pred_target;
            comb_uop[l].ghr_snap    = fb_in[l].ghr_snap;
            comb_uop[l].imm         = dec_imm;

            if (!fb_in[l].valid) begin
                comb_uop[l].valid    = 1'b0;
            end
            else if (fb_in[l].ex_adef) begin
                // 前端取指地址异常（ADE）
                comb_uop[l].fu_type  = FU_ALU;
                comb_uop[l].ex_valid = 1'b1;
                comb_uop[l].ex_code  = EX_ADE;
                comb_uop[l].ex_info  = pc;
            end
            else if (!legal_inst) begin
                // 非法指令异常（INE）
                comb_uop[l].fu_type  = FU_ALU;
                comb_uop[l].ex_valid = 1'b1;
                comb_uop[l].ex_code  = EX_INE;
                comb_uop[l].ex_info  = 32'd0;
            end
            else begin
                // 正常 18 指令译码
                if (is_lw) begin
                    comb_uop[l].fu_type   = FU_LOAD;
                    comb_uop[l].alu_op    = ALU_ADD;
                    comb_uop[l].src0_used = 1'b1;
                    comb_uop[l].src0_arch = rs;
                    comb_uop[l].dst_valid = (rt != 5'd0);
                    comb_uop[l].dst_arch  = rt;
                    comb_uop[l].use_imm   = 1'b1;
                end
                else if (is_sw) begin
                    comb_uop[l].fu_type   = FU_STORE;
                    comb_uop[l].alu_op    = ALU_ADD;
                    comb_uop[l].src0_used = 1'b1;
                    comb_uop[l].src0_arch = rs;
                    comb_uop[l].src1_used = 1'b1;
                    comb_uop[l].src1_arch = rt;
                    comb_uop[l].use_imm   = 1'b1;
                end
                else if (is_beq || is_bne) begin
                    comb_uop[l].fu_type    = FU_BR;
                    comb_uop[l].br_op      = is_beq ? BR_BEQ : BR_BNE;
                    comb_uop[l].src0_used  = 1'b1;
                    comb_uop[l].src0_arch  = rs;
                    comb_uop[l].src1_used  = 1'b1;
                    comb_uop[l].src1_arch  = rt;
                    comb_uop[l].is_branch  = 1'b1;
                    comb_uop[l].is_cond_br = 1'b1;
                end
                else if (is_j) begin
                    comb_uop[l].fu_type    = FU_BR;
                    comb_uop[l].br_op      = BR_JUMP;
                    comb_uop[l].is_branch  = 1'b1;
                    comb_uop[l].is_cond_br = 1'b0;
                end
                else if (is_sll || is_srl) begin
                    comb_uop[l].fu_type   = FU_ALU;
                    comb_uop[l].alu_op    = is_sll ? ALU_SLL : ALU_SRL;
                    comb_uop[l].src0_used = 1'b1;
                    comb_uop[l].src0_arch = rt;
                    comb_uop[l].dst_valid = (rd != 5'd0);
                    comb_uop[l].dst_arch  = rd;
                    comb_uop[l].use_imm   = 1'b1;
                end
                else if (is_lui) begin
                    comb_uop[l].fu_type   = FU_ALU;
                    comb_uop[l].alu_op    = ALU_LUI;
                    comb_uop[l].dst_valid = (rt != 5'd0);
                    comb_uop[l].dst_arch  = rt;
                    comb_uop[l].use_imm   = 1'b1;
                end
                else if (is_addiu || is_andi || is_ori || is_xori) begin
                    comb_uop[l].fu_type   = FU_ALU;
                    comb_uop[l].alu_op    = is_addiu ? ALU_ADD :
                                            is_andi  ? ALU_AND :
                                            is_ori   ? ALU_OR  :
                                                       ALU_XOR;
                    comb_uop[l].src0_used = 1'b1;
                    comb_uop[l].src0_arch = rs;
                    comb_uop[l].dst_valid = (rt != 5'd0);
                    comb_uop[l].dst_arch  = rt;
                    comb_uop[l].use_imm   = 1'b1;
                end
                else begin
                    // R-type 双寄存器 ALU：ADDU/SUBU/AND/OR/XOR/SLT
                    comb_uop[l].fu_type   = FU_ALU;
                    comb_uop[l].alu_op    = is_addu ? ALU_ADD :
                                            is_subu ? ALU_SUB :
                                            is_and  ? ALU_AND :
                                            is_or   ? ALU_OR  :
                                            is_xor  ? ALU_XOR :
                                                      ALU_SLT;
                    comb_uop[l].src0_used = 1'b1;
                    comb_uop[l].src0_arch = rs;
                    comb_uop[l].src1_used = 1'b1;
                    comb_uop[l].src1_arch = rt;
                    comb_uop[l].dst_valid = (rd != 5'd0);
                    comb_uop[l].dst_arch  = rd;
                    comb_uop[l].use_imm   = 1'b0;
                end
            end
        end
    end
endgenerate
//------------------------{3 路组合 MIPS 译码}end-------------------------//

//------------------------{D1 8 项 4-Bank 译码队列 + D2 3 槽零气泡输出寄存器}begin-------------------------//
// 【优·时序与 IPC】
// 1. D1(8 项 4-Bank)：仅根据自身空闲数 d1_free_r 从 Fetch Buffer 取指并译码入队，
//    彻底切断 rn_consume_cnt -> fb_consume_cnt -> FE 的跨模块长路径；
// 2. D2(dec_buf_r[0:2])：每拍根据 rn_consume_cnt 移位并立即从 D1 补齐至满 3 条，
//    既消除部分派遣后的单发气泡（显著提升 IPC），又保证送往 ooo_rename 为 0 级组合纯 FF 输出！
decode_uop_t d1_bank_r  [0:3][0:1];
reg  [2:0]   d1_head_r;
reg  [2:0]   d1_tail_r;
reg  [3:0]   d1_count_r;
reg  [3:0]   d1_free_r;

decode_uop_t dec_buf_r  [0:DECODE_W-1];
reg  [1:0]   dec_cnt_r;

// D1 入队：完全脱离 rn_consume_cnt
wire [1:0] fb_avail = fb_in[2].valid ? 2'd3 :
                      fb_in[1].valid ? 2'd2 :
                      fb_in[0].valid ? 2'd1 :
                                       2'd0;
wire [1:0] d1_push_cnt = flush_valid        ? 2'd0 :
                         (d1_free_r >= 4'd3) ? fb_avail :
                         (fb_avail < d1_free_r[1:0] ? fb_avail : d1_free_r[1:0]);

assign fb_consume_cnt = d1_push_cnt;

// D1 4-Bank 写入与 2:1 读出
genvar db;
decode_uop_t d1_bank_dout [0:3];
generate
    for (db = 0; db < 4; db = db + 1) begin : gen_d1_bank
        wire [1:0] w_off = db[1:0] - d1_tail_r[1:0];
        wire       w_en  = !flush_valid && (w_off < d1_push_cnt);
        wire [2:0] w_idx = d1_tail_r + {1'b0, w_off};

        wire [1:0] r_off = db[1:0] - d1_head_r[1:0];
        wire [2:0] r_idx = d1_head_r + {1'b0, r_off};

        always @(posedge clk) begin
            if (resetn && w_en) begin
                d1_bank_r[db][w_idx[2]] <= comb_uop[w_off];
            end
        end

        assign d1_bank_dout[db] = d1_bank_r[db][r_idx[2]];
    end
endgenerate

// D1 输出前 3 项给 D2 补齐
decode_uop_t d1_rd_uop [0:DECODE_W-1];
genvar dr;
generate
    for (dr = 0; dr < DECODE_W; dr = dr + 1) begin : gen_d1_rd
        wire [1:0] rb = d1_head_r[1:0] + dr[1:0];
        assign d1_rd_uop[dr] = d1_bank_dout[rb];
    end
endgenerate

// D2 移位补齐：每拍无缝维持满 3 槽
wire [1:0] rem_cnt    = dec_cnt_r - rn_consume_cnt;
wire [1:0] free_slots = 2'd3 - rem_cnt;
wire [1:0] d1_avail   = (d1_count_r >= 4'd3) ? 2'd3 : d1_count_r[1:0];
wire [1:0] d1_pop_cnt = flush_valid ? 2'd0 :
                        (d1_avail < free_slots ? d1_avail : free_slots);

// 【优·时序】仅在有效位上清零，不在空槽对宽结构体写 '0，彻底消除高扇出 FDRE/R 同步复位瓶颈
wire [2:0]   next_buf_v;
wire [1:0]   next_total = rem_cnt + d1_pop_cnt;
assign next_buf_v[0] = (next_total > 2'd0);
assign next_buf_v[1] = (next_total > 2'd1);
assign next_buf_v[2] = (next_total > 2'd2);

decode_uop_t next_buf [0:DECODE_W-1];
always @(*) begin
    next_buf[0] = (rem_cnt > 2'd0) ? dec_buf_r[rn_consume_cnt]        : d1_rd_uop[0];
    next_buf[1] = (rem_cnt > 2'd1) ? dec_buf_r[rn_consume_cnt + 2'd1] : d1_rd_uop[2'd1 - rem_cnt];
    next_buf[2] = (rem_cnt > 2'd2) ? dec_buf_r[2]                     : d1_rd_uop[2'd2 - rem_cnt];
    next_buf[0].valid = next_buf_v[0];
    next_buf[1].valid = next_buf_v[1];
    next_buf[2].valid = next_buf_v[2];
end

integer i;
always @(posedge clk) begin
    if (!resetn || flush_valid) begin
        d1_head_r  <= 3'd0;
        d1_tail_r  <= 3'd0;
        d1_count_r <= 4'd0;
        d1_free_r  <= 4'd8;
        dec_cnt_r  <= 2'd0;
        for (i = 0; i < DECODE_W; i = i + 1) begin
            dec_buf_r[i].valid <= 1'b0;
        end
    end
    else begin
        d1_tail_r  <= d1_tail_r  + {1'b0, d1_push_cnt};
        d1_head_r  <= d1_head_r  + {1'b0, d1_pop_cnt};
        d1_count_r <= d1_count_r + {2'd0, d1_push_cnt} - {2'd0, d1_pop_cnt};
        d1_free_r  <= d1_free_r  + {2'd0, d1_pop_cnt}  - {2'd0, d1_push_cnt};

        dec_cnt_r  <= next_total;
        for (i = 0; i < DECODE_W; i = i + 1) begin
            dec_buf_r[i] <= next_buf[i];
        end
    end
end

genvar o;
generate
    for (o = 0; o < DECODE_W; o = o + 1) begin : gen_dec_out
        assign dec_out[o] = dec_buf_r[o];
    end
endgenerate
//------------------------{D1 8 项 4-Bank 译码队列 + D2 3 槽零气泡输出寄存器}end-------------------------//

endmodule
