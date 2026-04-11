# RISC-V-MCPU

Passion project builted from stratch, starting out with basic single cycle processor, implemented a 5-stage pipelined core, now upgraded to 6-stage pipelined core, upcoming 7-stage???

# Overall Benchmark


| Workload | Metric | Old 5-stage core | New 6-stage predicted core | + store buffer core |
| --- | --- | ---: | ---: | ---: |
| `system_workload` | TB completion cycles | 1047 | 1034 | 1027 |
| `system_workload` | `flush_id` | 110 | 54 | 54 |
| `system_workload` | `flush_ex` | 131 | 111 | 111 |
| `system_workload_benchmark` | TB completion cycles | 1141 | 1113 | 1113 |
| `system_workload_benchmark` | benchmark-window cycle delta (`last_leds`) | 804 | 800 | 800 |
| `system_workload_benchmark` | `flush_id` | 116 | 56 | 56 |
| `system_workload_benchmark` | `flush_ex` | 160 | 124 | 124 |

Validation commands:
- `bash tools/run_regression.sh`
- `python3 tools/run_random_tests.py`


# Stage 3:
Added FIFO 4 way entry store-buffer

Store-buffer load hazard rules:
- Cacheable loads search buffered stores from youngest older entry to oldest.
- If the youngest overlapping store fully covers the requested bytes, the load forwards from that store.
- If the youngest overlapping store covers only part of the requested bytes, the load stalls until the ambiguous store drains.
- If no buffered store overlaps the load bytes, a D-cache hit may proceed normally.
- Cache misses and uncached/MMIO loads wait until all older buffered stores drain before using the memory side.
- Uncached/MMIO loads never forward from the store buffer.

Additional memory-behavior counters:
- `mhpmcounter12` (`0xB0C`): store-buffer enqueues
- `mhpmcounter13` (`0xB0D`): store-buffer full stall cycles
- `mhpmcounter14` (`0xB0E`): store-to-load forwards
- `mhpmcounter15` (`0xB0F`): load stall cycles on unresolved store overlap
- `mhpmcounter16` (`0xB10`): drained stores sent to memory
- `mhpmcounter17` (`0xB11`): `fence.i` wait cycles


# Stage 2:
Core upgrade completed:
- 6-stage RV32IM in-order core: `IF -> ID -> EX1 -> EX2 -> MEM -> WB`
- valid/stall/flush-based pipeline control
- forwarding + hazard logic redesigned around EX1 resolution
- correct EX1 control resolution for branches/jumps with full-pipe stall protection on load misses
- 2-bit branch predictor
- small BTB
- small RAS
- multi-entry store buffer with youngest-first store-to-load forwarding
- regression + randomized self-checking tests


# Stage 1:
Finishing up the current core: 
- performance counters the mcpu (cycle counts, retired instruction count, branch flushes/mispredict, load-use stall, icahce and dcache misses, prefetch hits, prefetch useless hits, trap count, M-extension busy/stall cycles)
- finish the system side: traps, exceptions, ecall, ebreak, mepc, mcause, mtvec, mstatus, mret, the rest of useful CSR instructions; prove that its right by 
	- ecall goes to trap handler
	- ebreak goes to trap handler
	- illegal opcode sets the right cause
	- mepc captures the right PC
	- mret returns correctly
- added fence.i
- random testing: Write small assembly tests for:
	•	ALU ops
	•	branches and jumps
	•	forwarding
	•	load-use hazards
	•	cache hits/misses
	•	RV32M ops
	•	CSR ops
	•	ecall, ebreak, illegal instruction
	•	mret
	•	fence.i

# Initials:
New added features:
- Smarter hazard handling
- Reducing branch penalties
- 2-way associative caches with LRU:
--- prefetch buffer for i-cache
--- one entry posted write buffer in FSM
- RV32M multiplication and division
- CSR system instructions
=> Passed all the testbench tests, using RISCV Assembly
