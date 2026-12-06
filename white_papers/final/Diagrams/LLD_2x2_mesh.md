# Tile Datapath LLD — Cache-Coherent 2x2 Mesh Multi-core

> Extracted from [`LLD_2x2_mesh.pdf`](./LLD_2x2_mesh.pdf) for AI/code consumption. Signal names are illustrative; replace with RTL names.

## Overview

- **Scope**: Low Level Design (LLD) for one tile datapath; all four tiles of the 2x2 mesh use the identical module.
- **Data width**: 64-bit flits.
- **Memory**: One local memory port per tile.
- **Global signals**: `clk`, `rst_n`, `TILE_ID[1:0]` (static).

## Tile Block Diagram (Logical)

```text
CORE -> L1 CACHE -> INTRA-TILE MUX -> {DIR CONTROLLER+DTR, NIC}
NIC <-> 5-PORT XY ROUTER <-> MESH PORTS {N,E,S,W} <-> NEIGHBOUR ROUTERS
DIR CONTROLLER+DTR <-> DIRECTORY ARRAY
DIR CONTROLLER+DTR <-> BANK ARBITER <-> L2 BANK (home slice)
L2 BANK <-> MEMORY PORT INTERFACE <-> local MEMORY
```

Corner tie-offs (proposed): T0 N/E active; T1 S/E active; T2 N/W active; T3 S/W active.

## Blocks

| Block | Role / Details |
|---|---|
| **CORE (Stimulus/Processor)** | Issues load/store/flush. No fence/atomic. 1 outstanding miss. |
| **L1 CACHE (private)** | REQ/RSP/SNOOP channels. TAG array 4 sets x 4 ways: tag `addr[31:8]` 24b + MESI 2b. DATA array 1 KB = 16 x 64B. MESI FSM: 4 stable + 5 transient, tree-PLRU 3b/set. |
| **INTRA-TILE MUX** | Merges local<->home dir path and remote<->NIC path. REQ/EVICT/RESP merge. RX route by msg type: DATA -> L1 fill; INV/FWD/PUTACK -> L1 snoop; requests/acks -> Dir. Address decoder/home match: `home = addr[12:11]`; `home == TILE_ID ?` local to Dir, else to NIC. |
| **DIRECTORY CONTROLLER + DTR** | 8-state FSM: I, S, E, M + 4 transient (`MEM_WAIT`, `FWD_WAIT`, `INV_WAIT`, `EVICT`). DTR tracks pending op, requester, evict sub-state, victim, victim dirty. |
| **DIRECTORY ARRAY** | 32 entries x 32b (10b used, 22b pad): `V | sharers[4] | owner[2] | state[3]`. |
| **BANK ARBITER** | Queues: local req, remote req, mem fill/WB -> one L2 port. Select by `addr[12:11]`. |
| **L2 BANK (home slice)** | TAG 32 x 21b `{addr[31:13], addr[7:6]}`. DATA 2 KB = 32 x 64B (8 sets x 4 ways). tree-PLRU 3b/set. Fill/WB: L2 miss read, DIR_EVICT write-back. Single serialized port: `l2_req/l2_rdata`. |
| **MEMORY PORT INTERFACE** | RD/WR channels to local 1-cycle backing store, off the NoC path. |
| **NIC (Packetise/Decode)** | TX: msg class -> VC, FIFO per VC, header LEN, credit gate. RX: decode, VC check -> MUX. |
| **5-PORT XY ROUTER** | RC, VA, SA, ST pipeline. 4 VCs x 4 flits/port, credit 4b, wormhole. Arbitration: `RESP > INV > FWD > REQ`, age escape at 5 rounds (confirmed, ruling B1), round-robin per output. Local port = NIC. VC never rewritten. |
| **MESH PORT N/E/S/W INTERFACE** | Flit + credit both ways to neighbour routers. Corner ports tied off as per tile position. |

## Key Signals (per Interface)

| Interface | Signals |
|---|---|
| **Core - L1** | `req_valid, req_ready, req_type[1:0]` (load/store/flush), `req_addr[31:0], req_wdata[63:0]`; `rsp_valid, rsp_rdata[63:0], rsp_hit, rsp_ack` |
| **L1 - MUX** | `miss_valid/ready/type` (GETS, GETM)/`addr[31:0]`; `evict_valid/ready/type` (PUTS clean S/E, PUTM dirty)/`addr[31:0]/data[511:0]`; `fill_valid/ready, fill_data[511:0], fill_excl, UNBLOCK`; `snoop_valid/ready/type` (INV, FWD_GETS, FWD_GETM, PUTACK)/`addr[31:0]/src[1:0]`; `snoop_rsp_valid/ready/type` (INVACK, DATAFWD)/`addr[31:0]/data[511:0]` |
| **MUX - Dir** | `dir_req_valid/ready/msg[3:0]/src[1:0]/addr[31:0]/data[511:0]` (local + remote requests and acks); `dir_rsp_valid/ready/msg[3:0]/dst[1:0]/addr[31:0]/data[511:0]` |
| **MUX - NIC** | `tx_valid/ready, tx_msg[3:0], tx_dst[1:0], tx_addr[31:0], tx_data[511:0]`; `rx_valid/ready, rx_msg[3:0], rx_src[1:0], rx_addr[31:0], rx_data[511:0]` |
| **NIC - Router** | `flit[63:0], flit_valid, vc[1:0]` (set at source, never rewritten), `credit[3:0]` (each direction) |
| **Router - Neighbour** | per port: `flit_out/in[63:0], flit_out/in_vc[1:0], flit_out/in_valid, credit_in/out[3:0]` |
| **Dir - L2** | `l2_req_valid/ready/rw/addr[31:0], l2_wdata[511:0], l2_rdata[511:0], l2_hit` (through bank arbiter, one access at a time) |
| **L2 - Memory** | `mem_rd, mem_wr, mem_addr[31:0], mem_wdata[511:0], mem_rdata[511:0], mem_ready` |

## VCs / Packets

| VC | Class | Messages |
|---|---|---|
| VC0 | REQ | GETS, GETM, PUTS, PUTM |
| VC1 | FWD | FWD_GETS, FWD_GETM |
| VC2 | RESP | DATA, DATAFWD, INVACK, UNBLOCK, PUTACK |
| VC3 | INV | INV |

- Control packet = 1 flit.
- Data packet (PUTM, DATA, DATAFWD) = 9 flits (1 header + 8 x 64b); length carried in header LEN field.
- VC set at source, never rewritten.

## Address Map (32-bit)

| Bits | Field | Use |
|---|---|---|
| `[31:13]` | tag (19b) | L2 tag (with `[7:6]`) |
| `[12:11]` | home (2b) | Home tile: `00=T0 01=T1 10=T2 11=T3*` |
| `[10:8]` | L2 set (3b) | 8 sets in L2 bank |
| `[7:6]` | L1 set (2b) | 4 sets in L1 |
| `[5:0]` | offset (6b) | Byte in 64B line |

- Stored tags: L1 = `addr[31:8]` (24b); L2 = `{addr[31:13], addr[7:6]}` (21b). Home bits constant per bank, not stored.
- L1 set `[7:6]` and L2 set `[10:8]` are disjoint, so every L1 set can reach all 8 L2 sets.
- `home == TILE_ID`: request stays in tile (MUX -> Dir), no NIC/NoC traversal.
- `home != TILE_ID`: request goes MUX -> NIC -> Router -> mesh (XY).
- Each tile's memory port serves only lines homed here.
- `* TILE_ID[1] = X, TILE_ID[0] = Y`; every 2x2 tile is a corner, so exactly two mesh ports are active (T0: N,E | T1: S,E | T2: N,W | T3: S,W). Numbering proposed; match RTL.

## Working Flow (Summary)

1. Core issues load/store/flush to L1. A hit completes locally.
2. L1 miss (GETS/GETM) or eviction (PUTS/PUTM) goes to MUX with address and type.
3. Decoder compares `addr[12:11]` with `TILE_ID` to find the home tile.
4. Local home: MUX sends directly to Dir Controller. Remote home: MUX sends to NIC.
5. NIC packetises (header LEN), picks VC by message class, waits for credit.
6. Router (RC, VA, SA, ST) forwards flits by XY routing to home tile. VC never rewritten.
7. Home Dir reads entry and opens transaction (DTR); sends FWD/INV if needed, or accesses L2 bank through bank arbiter.
8. L2 bank read first; on bank miss local memory port read and line fills L2 (DIR_EVICT first if victim needed; dirty victims write back).
9. DATA returns via NIC and MUX; L1 installs line (E/S/M by exclusive bit); core completes.
10. L1 sends UNBLOCK (VC2) to release directory transient. Evictions released by PUTACK.
11. Remote INV/FWD reach L1 on snoop channel, serviced independently of outstanding miss; INVACK/DATAFWD go back to home Dir.
12. Limits: one miss per L1, one transaction per directory bank.

## Legend

- Request path: core req, miss, tx, mem write.
- Response path: rsp, fill, rx, mem read.
- Control/address signal.
- Internal control: decoder select.
- Mesh link: flit + credit (both ways).
- Interface block / Logic-control block / Decoder / Router / Storage (arrays, L2, memory).
