"""Print the final value of selected signals from a VCD (counterexample triage)."""
import re
import sys

TARGETS = re.compile(r"(dir_state|owner|sharers|pending_op|req_tile|rxq_empty|rx_msg|rx_src|l1_0_state|l1_1_state|dline|valid|unblk|data_rcvd)", re.I)

path = sys.argv[1]
scope = []
names = {}          # id -> full name
values = {}         # id -> last value
cur_time = 0

with open(path, errors="replace") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        if line.startswith("$scope"):
            scope.append(line.split()[2])
        elif line.startswith("$upscope"):
            if scope:
                scope.pop()
        elif line.startswith("$var"):
            p = line.split()
            wid, ref = p[3], p[4]
            names[wid] = ".".join(scope + [ref])
        elif line.startswith("#"):
            cur_time = int(line[1:])
        elif line.startswith("$"):
            continue
        elif line[0] == "b":
            val, wid = line[1:].split()
            values[wid] = val
        elif line[0] in "01xzXZ":
            values[line[1:]] = line[0]

print(f"# last timestamp: {cur_time}")
for wid, name in sorted(names.items(), key=lambda kv: kv[1]):
    if TARGETS.search(name) and wid in values:
        print(f"{name} = {values[wid]}")
