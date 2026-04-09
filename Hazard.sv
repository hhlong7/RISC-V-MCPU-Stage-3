`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: California Polytechnic University, San Luis Obispo
// Engineer: Long Ho
// Create Date: 02/23/2023 09:39:49 AM
// Module Name: Hazard
//////////////////////////////////////////////////////////////////////////////////

module Hazard(
    // IF/ID stage sources (the instruction that may need to stall in decode)
    input  logic       valid_if_id,
    input  logic [6:0] opcode_if_id,
    input  logic [2:0] funct3_if_id,
    input  logic [4:0] rs1_if_id,
    input  logic [4:0] rs2_if_id,
    input  logic       csrRead_if_id,
    input  logic [11:0] csrAddr_if_id,
    input  logic       machineCtrl_if_id,

    // ID/EX1 stage info (one instruction ahead of decode)
    input  logic       valid_id_ex,
    input  logic [4:0] rs1_id_ex,
    input  logic [4:0] rs2_id_ex,
    input  logic [4:0] rd_id_ex,
    input  logic       regWrite_id_ex,
    input  logic       memRead_id_ex,
    input  logic       csrWrite_id_ex,
    input  logic [11:0] csrAddr_id_ex,

    // EX1/EX2 stage info (two instructions ahead of decode)
    input  logic       valid_ex1_ex2,
    input  logic [4:0] rd_ex1_ex2,
    input  logic       regWrite_ex1_ex2,
    input  logic       memRead_ex1_ex2,
    input  logic       csrWrite_ex1_ex2,
    input  logic [11:0] csrAddr_ex1_ex2,

    // EX2/MEM stage info (three instructions ahead of decode)
    input  logic       valid_ex_mem,
    input  logic [4:0] rd_ex_mem,
    input  logic       regWrite_ex_mem,
    input  logic       memRead_ex_mem,
    input  logic       csrWrite_ex_mem,
    input  logic [11:0] csrAddr_ex_mem,

    // MEM/WB stage info (architectural commit point)
    input  logic       valid_mem_wb,
    input  logic [4:0] rd_mem_wb,
    input  logic       regWrite_mem_wb,
    input  logic       csrWrite_mem_wb,
    input  logic [11:0] csrAddr_mem_wb,

    output logic stallIF,
    output logic stallID,
    output logic flushEX,
    output logic loadUseStall,

    // Forwarding selects for the EX1 stage.
    // 00 = use id_ex register value
    // 01 = forward from mem_wb
    // 10 = forward from ex_mem
    // 11 = forward from ex1_ex2
    output logic [1:0] forwardA_ex1,
    output logic [1:0] forwardB_ex1
);

    // This hazard unit is sized for the six-stage IF/ID/EX1/EX2/MEM/WB core.
    // Decode-side stalls protect consumers that still need architectural state
    // from older instructions, while EX1 forwarding covers the common
    // single-cycle ALU/store/branch operand dependencies.

    // Decode just enough of the IF/ID instruction to know whether each source
    // register is architecturally consumed. This keeps the load/use detector
    // from stalling on instructions like JAL or LUI that do not actually read
    // one or both register operands.
    logic uses_rs1_if_id;
    logic uses_rs2_if_id;

    always_comb begin
        uses_rs1_if_id = 1'b0;
        uses_rs2_if_id = 1'b0;

        unique case (opcode_if_id)
            7'b0110011: begin // R-type
                uses_rs1_if_id = 1'b1;
                uses_rs2_if_id = 1'b1;
            end
            7'b0010011, // I-type ALU
            7'b0000011, // loads
            7'b1100111: begin // JALR
                uses_rs1_if_id = 1'b1;
            end
            7'b0100011, // stores
            7'b1100011: begin // branches
                uses_rs1_if_id = 1'b1;
                uses_rs2_if_id = 1'b1;
            end
            7'b1110011: begin // CSR/system
                uses_rs1_if_id = (funct3_if_id != 3'b000) && ~funct3_if_id[2];
            end
            default: begin
                uses_rs1_if_id = 1'b0;
                uses_rs2_if_id = 1'b0;
            end
        endcase
    end

    always_comb begin
        stallIF = 1'b0;
        stallID = 1'b0;
        flushEX = 1'b0;
        loadUseStall = 1'b0;

        forwardA_ex1 = 2'b00;
        forwardB_ex1 = 2'b00;

        // In the six-stage pipe, a load in ID/EX1 will not have usable data
        // until it reaches MEM. We therefore bubble EX1 for one cycle, keep the
        // consumer parked in decode, and then rely on MEM->EX1 forwarding.
        if (valid_if_id && valid_id_ex && memRead_id_ex && (rd_id_ex != 5'd0) &&
            ((uses_rs1_if_id && (rs1_if_id == rd_id_ex)) ||
             (uses_rs2_if_id && (rs2_if_id == rd_id_ex)))) begin
            stallIF = 1'b1;
            stallID = 1'b1;
            flushEX = 1'b1;
            loadUseStall = 1'b1;
        end

        // CSR reads happen in decode, so they must wait until any older matching
        // CSR write has retired and updated the CSR file.
        if (valid_if_id && csrRead_if_id &&
            ((valid_id_ex && csrWrite_id_ex && (csrAddr_if_id == csrAddr_id_ex)) ||
             (valid_ex1_ex2 && csrWrite_ex1_ex2 && (csrAddr_if_id == csrAddr_ex1_ex2)) ||
             (valid_ex_mem && csrWrite_ex_mem && (csrAddr_if_id == csrAddr_ex_mem)) ||
             (valid_mem_wb && csrWrite_mem_wb && (csrAddr_if_id == csrAddr_mem_wb)))) begin
            stallIF = 1'b1;
            stallID = 1'b1;
            flushEX = 1'b1;
        end

        // Trap and mret consume mtvec/mepc/mstatus in EX1, but the architectural
        // values are still read out of the CSR file in ID for hazard detection.
        if (valid_if_id && machineCtrl_if_id &&
            ((valid_id_ex && csrWrite_id_ex &&
              ((csrAddr_id_ex == 12'h300) || (csrAddr_id_ex == 12'h305) || (csrAddr_id_ex == 12'h341))) ||
             (valid_ex1_ex2 && csrWrite_ex1_ex2 &&
              ((csrAddr_ex1_ex2 == 12'h300) || (csrAddr_ex1_ex2 == 12'h305) || (csrAddr_ex1_ex2 == 12'h341))) ||
             (valid_ex_mem && csrWrite_ex_mem &&
              ((csrAddr_ex_mem == 12'h300) || (csrAddr_ex_mem == 12'h305) || (csrAddr_ex_mem == 12'h341))) ||
             (valid_mem_wb && csrWrite_mem_wb &&
              ((csrAddr_mem_wb == 12'h300) || (csrAddr_mem_wb == 12'h305) || (csrAddr_mem_wb == 12'h341))))) begin
            stallIF = 1'b1;
            stallID = 1'b1;
            flushEX = 1'b1;
        end

        // EX1 is now the single place where ALU ops, stores, branches, and JALR
        // consume their operands, so every data bypass funnels into this mux
        // tree. Priority always goes to the youngest older producer.
        if (valid_id_ex && valid_ex1_ex2 && regWrite_ex1_ex2 && ~memRead_ex1_ex2 &&
            (rd_ex1_ex2 != 5'd0) && (rd_ex1_ex2 == rs1_id_ex))
            forwardA_ex1 = 2'b11;
        else if (valid_id_ex && valid_ex_mem && regWrite_ex_mem &&
                 (rd_ex_mem != 5'd0) && (rd_ex_mem == rs1_id_ex))
            forwardA_ex1 = 2'b10;
        else if (valid_id_ex && valid_mem_wb && regWrite_mem_wb &&
                 (rd_mem_wb != 5'd0) && (rd_mem_wb == rs1_id_ex))
            forwardA_ex1 = 2'b01;

        if (valid_id_ex && valid_ex1_ex2 && regWrite_ex1_ex2 && ~memRead_ex1_ex2 &&
            (rd_ex1_ex2 != 5'd0) && (rd_ex1_ex2 == rs2_id_ex))
            forwardB_ex1 = 2'b11;
        else if (valid_id_ex && valid_ex_mem && regWrite_ex_mem &&
                 (rd_ex_mem != 5'd0) && (rd_ex_mem == rs2_id_ex))
            forwardB_ex1 = 2'b10;
        else if (valid_id_ex && valid_mem_wb && regWrite_mem_wb &&
                 (rd_mem_wb != 5'd0) && (rd_mem_wb == rs2_id_ex))
            forwardB_ex1 = 2'b01;
    end
endmodule
// i love cpe333
