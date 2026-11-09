`ifndef OOO_CONTRACT_SVH
`define OOO_CONTRACT_SVH
`timescale 1ns/1ps
package ooo_contract;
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
    } school_control_t;
    typedef struct packed {
        logic [31:0] pc;
        logic [1:0] src_use;
        logic [4:0] src0, src1;
        logic dst_write;
        logic [4:0] dst;
        logic is_branch, needs_lsq;
    } candidate_t;
    typedef struct packed {
        logic valid;
        logic [4:0] rob;
        logic [5:0] src0, src1;
        logic dst_valid;
        logic [5:0] pnew, pold;
        logic checkpoint_valid;
        logic [1:0] checkpoint;
    } allocation_t;
    typedef struct packed {
        logic [4:0] rob;
        logic dst_valid;
        logic [5:0] pdst;
        logic [31:0] value;
        logic exception;
        logic [7:0] code;
        logic [31:0] info;
    } completion_t;
    typedef struct packed {
        logic valid;
        logic [31:0] pc;
        logic [4:0] rob;
        logic dst_valid;
        logic [4:0] dst;
        logic [5:0] pnew, pold;
    } retire_t;
    typedef struct packed {
        logic exception;
        logic [4:0] rob;
        logic [31:0] pc;
        logic [7:0] code;
        logic [31:0] info;
    } recovery_t;
    typedef struct packed {
        candidate_t instruction;
        allocation_t identity;
        logic valid, done, token, cancelled, exception;
        logic [7:0] code;
        logic [31:0] info;
    } rob_entry_t;
endpackage
`endif
