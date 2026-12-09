"""Print the transition history of key coherence signals from a VCD."""
import re
import sys

KEYS = re.compile(r"^(?:fml_l1_dir|testbench\.UUT)\.(u_sva\.(dir_state|l1_0_state|l1_1_state|dir_pending_op|dir_req_tile|dir_rxq_empty|dir_rx_msg|dir_rx_src|unblk_pending|dir_sharers|dir_owner)|dir_0\.(h_msg|h_src|h_vc|pop)|rst_n)$")
PRINT = ("dir_state", "l1_0_state", "l1_1_state", "unblk_pending", "dir_pending_op", "dir_owner", "dir_sharers", "dir_req_tile", "dir_rxq_empty", "dir_rx_msg", "dir_rx_src", "h_msg", "h_src", "h_vc", "pop")

path = sys.argv[1]
scope = []
names = {}
values = {}
snaps = []
cur_time = 0

with open(path, errors="replace") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        if line.startswith("$scope"):
            scope.append(line.split()[2])
        elif line.startswith("$upscope"):
            scope.pop()
        elif line.startswith("$var"):
            p = line.split()
            names[p[3]] = ".".join(scope + [p[4]])
        elif line.startswith("#"):
            if any(KEYS.match(n) for n in names.values()):
                snaps.append((cur_time, {n: values[i] for i, n in names.items() if KEYS.match(n) and i in values}))
            cur_time = int(line[1:])
        elif line.startswith("$"):
            continue
        elif line[0] == "b":
            val, wid = line[1:].split()
            values[wid] = val
        elif line[0] in "01xzXZ":
            values[line[1:]] = line[0]

snaps.append((cur_time, {n: values[i] for i, n in names.items() if KEYS.match(n) and i in values}))

window = tuple(map(int, sys.argv[2:4])) if len(sys.argv) > 3 else None

prev = None
for t, s in snaps:
    cur = {k.split(".")[-1]: v for k, v in s.items()}
    if window is not None:
        if window[0] <= t <= window[1]:
            print(t, " ".join(f"{k}={cur.get(k, '-')}" for k in PRINT))
    elif prev is None or any(cur.get(k) != prev.get(k) for k in ("dir_state", "l1_0_state", "l1_1_state", "unblk_pending", "dir_owner")):
        print(t, " ".join(f"{k}={cur.get(k, '-')}" for k in PRINT))
    prev = cur
