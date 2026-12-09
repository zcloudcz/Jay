#!/usr/bin/env python3
"""S23 spike: does Claude Code consume a second stream-json user message
written to stdin while the first turn is still running, INSIDE that turn?

Usage: python3 claude_steer_spike.py <out.json> [model]  (uses the signed-in
`claude` on PATH and one short real run). A version belongs in
`ClaudeCliProvider.verifiedNativeSteer` only when `firstResultHasBanana` is
true and `results` is 1; then trim the output into
`test/fixtures/steer/claude-<version>-native.json` (no session ids) and
name it in the list's comment. See docs/superpowers/specs/2026-12-09-spaces/
arch-steering-model.md section 3.3.

Run with --include-partial-messages so M2 is written while M1 streams.

Writes M1, waits for the first assistant/stream event, writes M2, then keeps
stdin open until the first `result` arrives, then waits up to 60 s more for a
second `result` and closes stdin. Records every stdout line.
"""
import json, subprocess, sys, time, threading, os

out_path = sys.argv[1]
model = sys.argv[2] if len(sys.argv) > 2 else "haiku"
cmd = ["claude", "-p", "--input-format", "stream-json", "--output-format",
       "stream-json", "--verbose", "--include-partial-messages", "--model", model, "--max-turns", "1"]
p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.PIPE, text=True, cwd=os.path.dirname(out_path))

def msg(text):
    return json.dumps({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": text}]}}) + "\n"

lines = []
results = []
first_event = threading.Event()
first_result = threading.Event()
second_result = threading.Event()

def reader():
    for line in p.stdout:
        t = time.time()
        lines.append({"t": t, "line": line.rstrip("\n")})
        try:
            ev = json.loads(line)
        except Exception:
            continue
        if ev.get("type") in ("assistant", "stream_event"):
            first_event.set()
        if ev.get("type") == "result":
            results.append(ev)
            if len(results) == 1:
                first_result.set()
            else:
                second_result.set()

th = threading.Thread(target=reader, daemon=True)
th.start()
start = time.time()
p.stdin.write(msg("Write the numbers from 1 to 300, one per line, nothing else."))
p.stdin.flush()
lines.append({"t": time.time(), "line": "<<M1 written>>"})
first_event.wait(90)
p.stdin.write(msg("Additional instruction for the same task: after the numbers, write the single word BANANA."))
p.stdin.flush()
lines.append({"t": time.time(), "line": "<<M2 written>>"})
first_result.wait(120)
second_result.wait(60)
p.stdin.close()
p.wait(30)
th.join(5)
summary = {
    "version": subprocess.run(["claude", "--version"], capture_output=True, text=True).stdout.strip(),
    "results": len(results),
    "firstResultHasBanana": bool(results) and "BANANA" in json.dumps(results[0].get("result", "")),
    "secondResultHasBanana": len(results) > 1 and "BANANA" in json.dumps(results[1].get("result", "")),
    "exit": p.returncode,
    "seconds": round(time.time() - start, 1),
}
with open(out_path, "w") as f:
    json.dump({"summary": summary, "cmd": cmd, "lines": lines}, f, indent=1)
print(json.dumps(summary))
