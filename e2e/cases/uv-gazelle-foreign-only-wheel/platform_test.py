import sys
from pathlib import Path

probes = {Path(arg).name: Path(arg).read_text().strip() for arg in sys.argv[1:]}

assert probes == {
    "indexing_probe.txt": "indexing",
    "exec_probe.txt": "not-indexing",
}, probes
