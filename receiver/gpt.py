"""Step 3 of the pipeline: one ChatGPT call, streamed, so the dashboard can show progress.

Usage: py gpt.py <job folder>
Reads   <folder>/job.json   {"system": ..., "user": ..., "model": optional}
Writes  <folder>/progress.json {"chars": n} while it streams, <folder>/out.md at the end.
Exit code 0 = success; on failure the reason is in <folder>/err.txt.

The key comes from the environment variable OPENAI_API_KEY, the same one the prompt-max skill uses.
The model: job.json "model", else the one set on line 1 of the prompt-max gen.py, else gpt-5.
No packages needed: only the Python standard library.
"""
import json
import os
import re
import sys
import time
import urllib.request
from pathlib import Path

GEN_PY = Path(os.environ.get("USERPROFILE", "~")) / ".claude" / "skills" / "prompt-max" / "gen.py"


def pick_model(job):
    if job.get("model"):
        return job["model"]
    try:
        first = GEN_PY.read_text(encoding="utf-8").splitlines()[0]
        m = re.search(r"""["']([A-Za-z0-9._:-]+)["']""", first)
        if m:
            return m.group(1)
    except Exception:
        pass
    return "gpt-5"


def main():
    folder = Path(sys.argv[1])
    job = json.loads((folder / "job.json").read_text(encoding="utf-8"))
    key = os.environ.get("OPENAI_API_KEY", "").strip()
    if not key:
        raise SystemExit("OPENAI_API_KEY is not set on this PC")
    base = os.environ.get("OPENAI_BASE_URL", "https://api.openai.com").rstrip("/")
    body = {
        "model": pick_model(job),
        "stream": True,
        "messages": [{"role": "system", "content": job["system"]}, {"role": "user", "content": job["user"]}],
    }
    req = urllib.request.Request(base + "/v1/chat/completions", data=json.dumps(body).encode("utf-8"),
                                 headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"})
    out, last = [], 0.0
    with urllib.request.urlopen(req, timeout=300) as res:
        for raw in res:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            try:
                delta = json.loads(data)["choices"][0]["delta"].get("content") or ""
            except (KeyError, IndexError, ValueError):
                continue
            out.append(delta)
            if time.time() - last > 1:
                (folder / "progress.json").write_text(json.dumps({"chars": sum(map(len, out))}), encoding="utf-8")
                last = time.time()
    text = "".join(out).strip()
    if not text:
        raise SystemExit("ChatGPT returned an empty answer")
    (folder / "out.md").write_text(text, encoding="utf-8")


if __name__ == "__main__":
    try:
        main()
    except SystemExit as e:
        Path(sys.argv[1], "err.txt").write_text(str(e), encoding="utf-8")
        sys.exit(1)
    except Exception as e:  # network, HTTP error, bad JSON
        msg = str(e)
        if hasattr(e, "read"):
            try:
                msg += " " + e.read().decode("utf-8", "replace")[:500]
            except Exception:
                pass
        Path(sys.argv[1], "err.txt").write_text(msg, encoding="utf-8")
        sys.exit(1)
