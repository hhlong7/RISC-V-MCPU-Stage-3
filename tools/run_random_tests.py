#!/usr/bin/env python3
"""Generate and run deterministic randomized self-checking RV32IM tests."""

from __future__ import annotations

import pathlib
import random
import subprocess
import sys
import tempfile


ROOT = pathlib.Path(__file__).resolve().parents[1]
SIM = pathlib.Path("/tmp/otter_random_sim")
STOREBUF_SIM = pathlib.Path("/tmp/otter_storebuf_random_sim")
PASS_BASE = 600
FAIL_BASE = 900
SEEDS = [3, 11, 29, 47]
OPS_PER_TEST = 80

SIM_SOURCES = [
    "ALU.sv",
    "BAG.sv",
    "BCG.sv",
    "BranchPredictor.sv",
    "BranchGenerator.sv",
    "CSR_FILE.sv",
    "CU_DCDR.sv",
    "FourMux.sv",
    "Hazard.sv",
    "ImmediateGenerator.sv",
    "PC.sv",
    "PC_MUX.sv",
    "PC_REG.sv",
    "REG_FILE.sv",
    "StoreBuffer.sv",
    "ThreeMux.sv",
    "TwoMux.sv",
    "cache.sv",
    "cachefsm.sv",
    "datacache.sv",
    "datacachefsm.sv",
    "imem.sv",
    "otter_memory_v1_07.sv",
    "otter_mcu_pipeline_template_v2.sv",
    "tb_core.sv",
]

STOREBUF_SOURCES = [
    "StoreBuffer.sv",
    "tb_store_buffer.sv",
]

REGS = [
    ("t1", 6),
    ("t2", 7),
    ("t3", 28),
    ("t4", 29),
    ("t5", 30),
    ("t6", 31),
    ("a0", 10),
    ("a1", 11),
    ("a2", 12),
    ("a3", 13),
    ("a4", 14),
    ("a5", 15),
    ("s2", 18),
    ("s3", 19),
]
TMP_REG = "a6"
CHK_REG = "a7"
SCRATCH_BASE = "s1"
SSEG_REG = "s0"


def u32(value: int) -> int:
    return value & 0xFFFF_FFFF


def s32(value: int) -> int:
    value &= 0xFFFF_FFFF
    return value if value < 0x8000_0000 else value - 0x1_0000_0000


def riscv_div(a: int, b: int) -> int:
    sa = s32(a)
    sb = s32(b)
    if sb == 0:
        return 0xFFFF_FFFF
    if sa == -0x8000_0000 and sb == -1:
        return 0x8000_0000
    return u32(int(sa / sb))


def riscv_divu(a: int, b: int) -> int:
    if b == 0:
        return 0xFFFF_FFFF
    return u32((a & 0xFFFF_FFFF) // (b & 0xFFFF_FFFF))


def riscv_rem(a: int, b: int) -> int:
    sa = s32(a)
    sb = s32(b)
    if sb == 0:
        return u32(sa)
    if sa == -0x8000_0000 and sb == -1:
        return 0
    return u32(sa - int(sa / sb) * sb)


def riscv_remu(a: int, b: int) -> int:
    if b == 0:
        return u32(a)
    return u32((a & 0xFFFF_FFFF) % (b & 0xFFFF_FFFF))


def emit_check(lines: list[str], reg: str, expected: int, fail_code: int) -> None:
    lines.append(f"    li {CHK_REG}, {s32(expected)}")
    lines.append(f"    bne {reg}, {CHK_REG}, fail_{fail_code}")


def build_program(seed: int, pass_code: int, fail_base: int) -> str:
    rng = random.Random(seed)
    reg_state = {idx: 0 for _, idx in REGS}
    scratch = [0] * 16
    lines = [
        ".eqv SSEG 0x11000040",
        "",
        ".data",
        "    .align 2",
        "scratch:",
        "    .space 64",
        "",
        ".text",
        ".globl main",
        "",
        "main:",
        f"    li {SSEG_REG}, SSEG",
        f"    la {SCRATCH_BASE}, scratch",
    ]

    fail_code = fail_base

    def choose_reg() -> tuple[str, int]:
        return rng.choice(REGS)

    for _ in range(OPS_PER_TEST):
        kind = rng.choice(["load_imm", "alu", "alui", "muldiv", "storeload", "branch"])

        if kind == "load_imm":
            rd_name, rd_idx = choose_reg()
            imm = rng.randrange(-2048, 2048)
            reg_state[rd_idx] = u32(imm)
            lines.append(f"    li {rd_name}, {imm}")
            emit_check(lines, rd_name, reg_state[rd_idx], fail_code)
            fail_code += 1
            continue

        if kind == "alu":
            rd_name, rd_idx = choose_reg()
            rs1_name, rs1_idx = choose_reg()
            rs2_name, rs2_idx = choose_reg()
            op = rng.choice(["add", "sub", "xor", "or", "and", "sll", "srl", "sra", "slt", "sltu"])
            a = reg_state[rs1_idx]
            b = reg_state[rs2_idx]
            if op == "add":
                result = u32(a + b)
            elif op == "sub":
                result = u32(a - b)
            elif op == "xor":
                result = u32(a ^ b)
            elif op == "or":
                result = u32(a | b)
            elif op == "and":
                result = u32(a & b)
            elif op == "sll":
                result = u32(a << (b & 0x1F))
            elif op == "srl":
                result = u32((a & 0xFFFF_FFFF) >> (b & 0x1F))
            elif op == "sra":
                result = u32(s32(a) >> (b & 0x1F))
            elif op == "slt":
                result = 1 if s32(a) < s32(b) else 0
            else:
                result = 1 if (a & 0xFFFF_FFFF) < (b & 0xFFFF_FFFF) else 0
            reg_state[rd_idx] = u32(result)
            lines.append(f"    {op} {rd_name}, {rs1_name}, {rs2_name}")
            emit_check(lines, rd_name, reg_state[rd_idx], fail_code)
            fail_code += 1
            continue

        if kind == "alui":
            rd_name, rd_idx = choose_reg()
            rs1_name, rs1_idx = choose_reg()
            op = rng.choice(["addi", "xori", "ori", "andi", "slli", "srli", "srai"])
            if op in {"slli", "srli", "srai"}:
                imm = rng.randrange(0, 32)
            else:
                imm = rng.randrange(-2048, 2048)
            a = reg_state[rs1_idx]
            if op == "addi":
                result = u32(a + imm)
            elif op == "xori":
                result = u32(a ^ imm)
            elif op == "ori":
                result = u32(a | imm)
            elif op == "andi":
                result = u32(a & imm)
            elif op == "slli":
                result = u32(a << imm)
            elif op == "srli":
                result = u32((a & 0xFFFF_FFFF) >> imm)
            else:
                result = u32(s32(a) >> imm)
            reg_state[rd_idx] = u32(result)
            lines.append(f"    {op} {rd_name}, {rs1_name}, {imm}")
            emit_check(lines, rd_name, reg_state[rd_idx], fail_code)
            fail_code += 1
            continue

        if kind == "muldiv":
            rd_name, rd_idx = choose_reg()
            rs1_name, rs1_idx = choose_reg()
            rs2_name, rs2_idx = choose_reg()
            op = rng.choice(["mul", "div", "divu", "rem", "remu"])
            a = reg_state[rs1_idx]
            b = reg_state[rs2_idx]
            if op == "mul":
                result = u32(s32(a) * s32(b))
            elif op == "div":
                result = riscv_div(a, b)
            elif op == "divu":
                result = riscv_divu(a, b)
            elif op == "rem":
                result = riscv_rem(a, b)
            else:
                result = riscv_remu(a, b)
            reg_state[rd_idx] = u32(result)
            lines.append(f"    {op} {rd_name}, {rs1_name}, {rs2_name}")
            emit_check(lines, rd_name, reg_state[rd_idx], fail_code)
            fail_code += 1
            continue

        if kind == "storeload":
            rs_name, rs_idx = choose_reg()
            rd_name, rd_idx = choose_reg()
            slot = rng.randrange(0, len(scratch))
            offset = slot * 4
            scratch[slot] = reg_state[rs_idx]
            reg_state[rd_idx] = scratch[slot]
            lines.append(f"    sw {rs_name}, {offset}({SCRATCH_BASE})")
            lines.append(f"    lw {rd_name}, {offset}({SCRATCH_BASE})")
            emit_check(lines, rd_name, reg_state[rd_idx], fail_code)
            fail_code += 1
            continue

        rs1_name, rs1_idx = choose_reg()
        rs2_name, rs2_idx = choose_reg()
        lhs = reg_state[rs1_idx]
        rhs = reg_state[rs2_idx]
        br = rng.choice(["beq", "bne", "blt", "bge", "bltu", "bgeu"])
        if br == "beq":
            taken = lhs == rhs
        elif br == "bne":
            taken = lhs != rhs
        elif br == "blt":
            taken = s32(lhs) < s32(rhs)
        elif br == "bge":
            taken = s32(lhs) >= s32(rhs)
        elif br == "bltu":
            taken = (lhs & 0xFFFF_FFFF) < (rhs & 0xFFFF_FFFF)
        else:
            taken = (lhs & 0xFFFF_FFFF) >= (rhs & 0xFFFF_FFFF)
        if taken:
            lines.append(f"    {br} {rs1_name}, {rs2_name}, branch_ok_{fail_code}")
            lines.append(f"    j fail_{fail_code}")
            lines.append(f"branch_ok_{fail_code}:")
        else:
            lines.append(f"    {br} {rs1_name}, {rs2_name}, fail_{fail_code}")
        fail_code += 1

    lines.extend(
        [
            "",
            "pass:",
            f"    li t0, {pass_code}",
            f"    sw t0, 0({SSEG_REG})",
            "",
            "pass_loop:",
            "    j pass_loop",
            "",
        ]
    )

    for code in range(fail_base, fail_code):
        lines.extend(
            [
                f"fail_{code}:",
                f"    li t0, {code}",
                f"    sw t0, 0({SSEG_REG})",
                "fail_loop:",
                "    j fail_loop",
                "",
            ]
        )

    return "\n".join(lines)


def run(cmd: list[str], cwd: pathlib.Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, cwd=cwd, text=True, capture_output=True, check=False)


def compile_sim() -> None:
    cmd = ["iverilog", "-g2012", "-o", str(SIM), *SIM_SOURCES]
    result = run(cmd, ROOT)
    if result.returncode != 0:
        sys.stderr.write(result.stdout)
        sys.stderr.write(result.stderr)
        raise SystemExit(result.returncode)


def run_store_buffer_random_tb() -> None:
    compile_tb = run(["iverilog", "-g2012", "-o", str(STOREBUF_SIM), *STOREBUF_SOURCES], ROOT)
    if compile_tb.returncode != 0:
        sys.stderr.write(compile_tb.stdout)
        sys.stderr.write(compile_tb.stderr)
        raise SystemExit(compile_tb.returncode)

    sim = run(["vvp", str(STOREBUF_SIM)], ROOT)
    if sim.returncode != 0:
        sys.stderr.write(sim.stdout)
        sys.stderr.write(sim.stderr)
        raise SystemExit(sim.returncode)
    if "TB_STORE_BUFFER PASS" not in sim.stdout:
        sys.stderr.write(sim.stdout)
        sys.stderr.write(sim.stderr)
        raise SystemExit(1)
    print(next(line for line in sim.stdout.splitlines() if line.startswith("TB_STORE_BUFFER PASS")))


def main() -> int:
    run_store_buffer_random_tb()
    compile_sim()

    with tempfile.TemporaryDirectory(prefix="otter_random_") as tmpdir:
        tmp = pathlib.Path(tmpdir)
        for idx, seed in enumerate(SEEDS):
            pass_code = PASS_BASE + idx
            fail_base = FAIL_BASE + idx * 100
            asm_path = tmp / f"random_{seed}.s"
            mem_path = tmp / f"random_{seed}.mem"
            asm_path.write_text(build_program(seed, pass_code, fail_base), encoding="ascii")

            assemble = run(
                [
                    sys.executable,
                    "tools/assemble_tests.py",
                    str(asm_path),
                    "--out-dir",
                    str(tmp),
                ],
                ROOT,
            )
            if assemble.returncode != 0:
                sys.stderr.write(assemble.stdout)
                sys.stderr.write(assemble.stderr)
                return assemble.returncode

            generated_mem = tmp / f"{asm_path.stem}.mem"
            if not generated_mem.exists():
                raise FileNotFoundError(generated_mem)
            mem_path.write_text(generated_mem.read_text(encoding="ascii"), encoding="ascii")

            test_all = ROOT / "Test_All.mem"
            test_all.write_text(mem_path.read_text(encoding="ascii"), encoding="ascii")

            sim = run(
                [
                    "vvp",
                    str(SIM),
                    f"+PASS_SSEG={pass_code}",
                    "+FAIL_SSEG=-1",
                    "+MAX_CYCLES=20000",
                ],
                ROOT,
            )
            if sim.returncode != 0:
                sys.stderr.write(sim.stdout)
                sys.stderr.write(sim.stderr)
                return sim.returncode

            if f"TB PASS matched pass_sseg={pass_code}" not in sim.stdout:
                sys.stderr.write(sim.stdout)
                sys.stderr.write(sim.stderr)
                return 1

            final_line = next((line for line in sim.stdout.splitlines() if line.startswith("TB FINAL")), "")
            print(f"seed={seed} pass_code={pass_code} {final_line}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
