"""Reproducible A/B benchmark: Custom gfx1100 build vs Official installed Strata engine.

Runs deterministic temperature=0 prompts through Strata's serve.server on a temporary port
and reports decode tok/s, prompt tok/s, expert hit rate, WDDM free VRAM, and output parity.
"""
from __future__ import annotations

import argparse
import copy
import hashlib
import json
import re
import signal
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path
from typing import Any

CONTROL_ROOT = Path(r"C:\Users\Kryloth\AppData\Local\Strata\components\control")
DEFAULT_CONFIG = Path(r"D:\LLM\Models\qwen4-gsq-alesha\configs\strata-qwen4-gsq-iq3xxs-rx7900gre-uncensored-focused.json")
DEFAULT_CUSTOM_EXE = Path(r"D:\LLM\Strata\dist-hip\q4_lite\strata.exe")
PORT = 18091

WARMUP_PROMPT = (
    "Explain in 3 short bullet points why memory bandwidth matters more than raw TFLOPs "
    "during single-stream LLM token generation."
)
BENCH_PROMPTS = [
    (
        "code",
        "Write a clean, well-commented Python implementation of an LRU cache using a doubly linked list "
        "and a hash map (without using OrderedDict). Include get, put, capacity eviction, and a brief "
        "complexity analysis at the end.",
        320,
    ),
    (
        "prose",
        "Compare three real-world strategies for caching hot data across GPU VRAM, host RAM, and NVMe SSD "
        "in a local Mixture-of-Experts inference engine. Discuss eviction policies, PCIe transfer overlap, "
        "and Windows WDDM memory budgeting trade-offs in clear, structured paragraphs.",
        260,
    ),
]


def resolve_control_dir() -> Path:
    active = CONTROL_ROOT / "active.json"
    if active.is_file():
        folder = json.loads(active.read_text(encoding="utf-8")).get("folder")
        if folder and (CONTROL_ROOT / folder).is_dir():
            return CONTROL_ROOT / folder
    dirs = sorted((p for p in CONTROL_ROOT.iterdir() if p.is_dir() and (p / "strata.py").is_file()), reverse=True)
    if not dirs:
        raise FileNotFoundError(f"No Strata control directory in {CONTROL_ROOT}")
    return dirs[0]


def strip_flag(args: list[str], flag: str) -> list[str]:
    out: list[str] = []
    i = 0
    while i < len(args):
        if args[i] == flag:
            i += 1
            continue
        out.append(args[i])
        i += 1
    return out


def stop_proc(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    try:
        if sys.platform == "win32":
            proc.send_signal(signal.CTRL_BREAK_EVENT)
        else:
            proc.terminate()
        proc.wait(timeout=6)
    except Exception:
        pass
    if proc.poll() is None:
        if sys.platform == "win32":
            subprocess.run(["taskkill", "/T", "/F", "/PID", str(proc.pid)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else:
            proc.kill()
        try:
            proc.wait(timeout=5)
        except Exception:
            pass


def wait_ready(proc: subprocess.Popen, url: str, timeout_s: float = 150.0) -> bool:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return False
        try:
            with urllib.request.urlopen(f"{url}/health", timeout=2.0) as r:
                if r.status == 200:
                    return True
        except Exception:
            pass
        time.sleep(0.5)
    return False


def chat_completion(url: str, model: str, prompt: str, max_tokens: int) -> str:
    payload = json.dumps({
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "temperature": 0,
        "stream": False,
        "reasoning_effort": "off",
    }).encode("utf-8")
    req = urllib.request.Request(
        f"{url}/v1/chat/completions",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=180) as r:
        data = json.loads(r.read().decode("utf-8"))
    return data["choices"][0]["message"].get("content", "")


def run_arm(label: str, base_cfg: dict[str, Any], exe_override: Path | None, extra_env: dict[str, str], control_dir: Path) -> dict[str, Any]:
    py_exe = control_dir / "python" / "python.exe"
    with tempfile.TemporaryDirectory(prefix="strata_ab_") as td:
        td_path = Path(td)
        eng_log = td_path / "engine.log"
        srv_log = td_path / "server.log"
        cfg_file = td_path / "cfg.json"

        run_cfg = copy.deepcopy(base_cfg)
        run_cfg["port"] = PORT
        run_cfg["log"] = str(eng_log)
        run_cfg.pop("vision", None)
        run_cfg["args"] = strip_flag(list(run_cfg["args"]), "--vision")
        env = dict(run_cfg.get("env") or {})
        env.update(extra_env)
        run_cfg["env"] = env
        if exe_override is not None:
            run_cfg["exe"] = str(exe_override)
            rocm_bin = exe_override.parent / "rocm" / "bin"
            if rocm_bin.is_dir():
                run_cfg["lib_dirs"] = [str(rocm_bin)]

        cfg_file.write_text(json.dumps(run_cfg, indent=2), encoding="utf-8")
        url = f"http://127.0.0.1:{PORT}"
        cmd = [str(py_exe), "-m", "serve.server", "--engine", "strata", "--config", str(cfg_file), "--port", str(PORT)]
        cflags = subprocess.CREATE_NEW_PROCESS_GROUP if sys.platform == "win32" else 0

        outputs: list[str] = []
        with srv_log.open("wb") as lf:
            proc = subprocess.Popen(cmd, cwd=str(control_dir), stdout=lf, stderr=subprocess.STDOUT, creationflags=cflags)
        try:
            if not wait_ready(proc, url):
                tail = srv_log.read_text(encoding="utf-8", errors="replace")[-600:] if srv_log.is_file() else ""
                return {"label": label, "ok": False, "error": tail.strip()}
            model = run_cfg.get("model_name", "qwen4-35b-a3b-gsq-rco-uncensored")
            chat_completion(url, model, WARMUP_PROMPT, 80)
            for _name, prompt, max_tok in BENCH_PROMPTS:
                outputs.append(chat_completion(url, model, prompt, max_tok))
            time.sleep(0.3)
        except Exception as e:
            return {"label": label, "ok": False, "error": str(e)}
        finally:
            stop_proc(proc)
            time.sleep(1.5)

        log_text = eng_log.read_text(encoding="utf-8", errors="replace") if eng_log.is_file() else ""
        gens = re.findall(
            r"prompt\s+(\d+)\s+tokens\s*=\s*(\d+)\s+reused\s*\+\s*(\d+)\s+read\s+in\s+([\d.]+)\s+ms\s+\(([\d.]+)\s+tok/s\),\s*"
            r"(\d+)\s+generated\s+in\s+([\d.]+)\s+ms\s+\(([\d.]+)\s+tok/s\),\s*drafts accepted\s+(\d+)\s+of\s+(\d+)",
            log_text,
        )
        bench_gens = gens[1:] if len(gens) > 1 else gens
        tot_tok = sum(int(m[5]) for m in bench_gens)
        tot_ms = sum(float(m[6]) for m in bench_gens)
        hits = re.findall(r"decode expert cache hit rate:\s*([\d.]+)%", log_text)
        free_m = re.findall(r"(\d+)\s+MiB of VRAM free with everything loaded", log_text)
        uncovered = len(re.findall(r"strata expdec:.*not covered", log_text))
        return {
            "label": label,
            "ok": len(bench_gens) == len(BENCH_PROMPTS) and tot_ms > 0,
            "decode_tok_s": round(tot_tok / (tot_ms / 1000.0), 2) if tot_ms else 0.0,
            "per_prompt_tok_s": [round(float(m[7]), 2) for m in bench_gens],
            "prompt_tok_s": round(sum(float(m[4]) for m in bench_gens) / max(1, len(bench_gens)), 1),
            "expert_hit_pct": round(sum(float(x) for x in hits[1:]) / max(1, len(hits[1:])), 1) if len(hits) > 1 else 0.0,
            "vram_free_mib": int(free_m[-1]) if free_m else -1,
            "uncovered_expdec": uncovered,
            "hashes": [hashlib.sha256(o.encode("utf-8")).hexdigest()[:12] for o in outputs],
        }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    ap.add_argument("--custom-exe", type=Path, default=DEFAULT_CUSTOM_EXE)
    ap.add_argument("--custom-only", action="store_true")
    ap.add_argument("--env", action="append", default=[], help="Extra KEY=VAL env for custom arm")
    args = ap.parse_args()

    extra_env: dict[str, str] = {}
    for kv in args.env:
        if "=" in kv:
            k, v = kv.split("=", 1)
            extra_env[k] = v

    control_dir = resolve_control_dir()
    base_cfg = json.loads(args.config.read_text(encoding="utf-8"))

    arms: list[tuple[str, Path | None, dict[str, str]]] = []
    if not args.custom_only:
        arms.append(("stock_0.1.84", None, {}))
    arms.append(("custom_gfx1100", args.custom_exe, extra_env))

    results = []
    for label, exe_ov, env_ov in arms:
        print(f"Running {label} ...", flush=True)
        res = run_arm(label, base_cfg, exe_ov, env_ov, control_dir)
        results.append(res)
        print(json.dumps(res, indent=2), flush=True)

    if len(results) == 2 and all(r.get("ok") for r in results):
        s, c = results[0], results[1]
        delta = 100.0 * (c["decode_tok_s"] - s["decode_tok_s"]) / s["decode_tok_s"]
        parity = "EXACT" if s["hashes"] == c["hashes"] else "DIFFERS"
        print(f"\n=== SUMMARY: custom vs stock ===")
        print(f"  Stock : {s['decode_tok_s']:.2f} tok/s (code/prose={s['per_prompt_tok_s']}, vramFree={s['vram_free_mib']}M)")
        print(f"  Custom: {c['decode_tok_s']:.2f} tok/s (code/prose={c['per_prompt_tok_s']}, vramFree={c['vram_free_mib']}M)")
        print(f"  Delta : {delta:+.2f}%  |  Greedy parity: {parity}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
