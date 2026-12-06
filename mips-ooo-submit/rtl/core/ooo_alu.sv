`timescale 1ns / 1ps
import ooo_pkg::*;

// ============================================================================
// 模块名：ooo_alu
// 说明  ：轻量纯整数单周期执行单元（可选使能分支比较逻辑）
//         【优·时序】完全剥离无用的 32 位硬件乘法 DSP 与除法器 IP，
//         保证 EX 级组合路径仅约 3~4 级逻辑（含 32 位 CARRY4 加法器）
// ============================================================================
module ooo_alu #(
    parameter bit ENABLE_BRANCH = 1'b0 // 1：例化分支比较与重定向判断（仅 Pipe0）
)(
    // ----------------{操作码与操作数输入}----------------
    input  alu_op_e          alu_op,        // ALU 操作类型
    input  br_op_e           br_op,         // 分支类型（ENABLE_BRANCH=1 时有效）
    input  wire [31:0]       src_a,         // 源操作数 A（寄存器值）
    input  wire [31:0]       src_b,         // 源操作数 B（寄存器值或立即数）
    input  wire [31:0]       br_src_b,      // 分支第二源寄存器值（用于 BEQ/BNE 比较）
    input  wire [31:0]       pc,            // 当前指令 PC
    input  wire [31:0]       br_target,     // 译码阶段计算好的分支/跳转目标地址
    input  wire              pred_taken,    // 前端预测方向
    input  wire [31:0]       pred_target,   // 前端预测目标地址

    // ----------------{运算与分支结果输出}----------------
    output logic [31:0]      alu_result,    // 32 位 ALU 运算结果
    output wire  [31:0]      add_result,    // 直出 32 位加法器结果（供 AGU 绕过 ALU 输出多路树）
    output logic             br_taken,      // 实际是否跳转
    output logic [31:0]      br_redirect,   // 正确下一条 PC（taken ? target : pc+4）
    output logic             br_mispred     // 是否发生分支预测错误
);

//------------------------{32位加减与有符号比较}begin-------------------------//
wire        is_sub_or_slt = (alu_op == ALU_SUB) || (alu_op == ALU_SLT);
wire [31:0] adder_b       = is_sub_or_slt ? ~src_b : src_b;
wire        adder_cin     = is_sub_or_slt ? 1'b1   : 1'b0;
wire [32:0] adder_sum     = {1'b0, src_a} + {1'b0, adder_b} + {32'd0, adder_cin};
wire [31:0] add_sub_res   = adder_sum[31:0];
assign      add_result    = add_sub_res;

// 有符号 SLT：同号看差值符号位，异号直接看 src_a 符号位，避免溢出误判
wire        slt_bit       = (src_a[31] & ~src_b[31]) |
                            ((src_a[31] ~^ src_b[31]) & add_sub_res[31]);
wire [31:0] slt_res       = {31'd0, slt_bit};
//------------------------{32位加减与有符号比较}end-------------------------//

//------------------------{按位逻辑与移位}begin-------------------------//
wire [31:0] and_res = src_a & src_b;
wire [31:0] or_res  = src_a | src_b;
wire [31:0] xor_res = src_a ^ src_b;
wire [31:0] sll_res = src_a << src_b[4:0];
wire [31:0] srl_res = src_a >> src_b[4:0];
//------------------------{按位逻辑与移位}end-------------------------//

//------------------------{ALU 结果多路选择}begin-------------------------//
always @(*) begin
    case (alu_op)
        ALU_ADD : alu_result = add_sub_res;
        ALU_SUB : alu_result = add_sub_res;
        ALU_SLT : alu_result = slt_res;
        ALU_AND : alu_result = and_res;
        ALU_OR  : alu_result = or_res;
        ALU_XOR : alu_result = xor_res;
        ALU_SLL : alu_result = sll_res;
        ALU_SRL : alu_result = srl_res;
        ALU_LUI : alu_result = src_b;
        default : alu_result = add_sub_res;
    endcase
end
//------------------------{ALU 结果多路选择}end-------------------------//

//------------------------{分支判定与误预测检测}begin-------------------------//
generate
    if (ENABLE_BRANCH) begin : gen_branch_unit
        wire        eq_flag      = (src_a == br_src_b);
        wire [31:0] pc_plus_4    = pc + 32'd4;
        wire        target_match = (pred_target == br_target);

        always @(*) begin
            case (br_op)
                BR_BEQ  : br_taken = eq_flag;
                BR_BNE  : br_taken = ~eq_flag;
                BR_JUMP : br_taken = 1'b1;
                default : br_taken = 1'b0;
            endcase
        end

        assign br_redirect = br_taken ? br_target : pc_plus_4;

        // 方向错误，或预测跳转但目标地址不一致，均判定为预测错误
        assign br_mispred  = (br_taken != pred_taken) ||
                             (br_taken && !target_match);
    end
    else begin : gen_no_branch
        assign br_taken    = 1'b0;
        assign br_redirect = 32'd0;
        assign br_mispred  = 1'b0;
    end
endgenerate
//------------------------{分支判定与误预测检测}end-------------------------//

endmodule
