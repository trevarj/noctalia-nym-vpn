#!/usr/bin/env python3
"""Run the production Luau entries in separate environments without a desktop."""

import json
from pathlib import Path
import subprocess
import tempfile


root = Path(__file__).resolve().parents[1] / "nym-vpn"
with tempfile.TemporaryDirectory(prefix="nym-ui-") as temp:
    script = Path(temp) / "run.luau"
    with script.open("w") as out:
        print("local sources = {}", file=out)
        for path in sorted(root.rglob("*.luau")):
            name = json.dumps("./" + path.relative_to(root).as_posix())
            value = json.dumps(path.read_text(), ensure_ascii=False)
            print(f"sources[{name}] = {value}", file=out)
        print(Path(__file__).with_suffix(".luau").read_text(), file=out)
    subprocess.run(["luau", str(script)], check=True)
