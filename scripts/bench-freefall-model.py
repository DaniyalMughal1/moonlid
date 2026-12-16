"""Skydive Remote: measure a local model as Freefall's planner, offline and harmless.

Run it with Freefall's bundled runtime (it has Freefall and Pillow):

  ~/Library/Caches/SkydiveRemote/freefall-bundle/Freefall/python/bin/python3 -I -B \\
      scripts/bench-freefall-model.py --model qwen3-vl:4b --out results.json

It never captures the screen and never sends input. Each case is a synthetic
1280x800 screenshot drawn here, with every target's exact box known. The model
gets the prompt Freefall's planner sends on a turn (freefall.brain.prompt:
system_prompt and build_context, dry run, macOS) through Freefall's own
provider (freefall.providers, `ollama:` = the Ollama server at
127.0.0.1:11434, thinking off as Freefall sets it). Freefall's parser reads the
reply (freefall.commands.parse_all). A case passes when the first command is
the expected kind and, for a pointer command, lands inside the target's box.
Each case runs in both coordinate spaces Freefall supports: pixels (its default
for this model) and norm1000 (its 0-1000 grid, a config option).

Latency: time to the first token, to the first complete command line (what
Freefall can act on), and to the end of the reply. Memory: Ollama's /api/ps
for the loaded model, and the resident size of Ollama's model runner.
Power: the whole Mac's draw as the battery controller reports it
(AppleSmartBattery PowerTelemetryData: SystemLoad, averaged from its own
accumulators, so no samples are missed). It excludes battery charging. It's
measured over each request and over an idle stretch with the model loaded;
on battery the controller may not report it.

`skydive_space` in the results is the space Skydive Remote picks for the model
(FreefallModelProfile in SkydiveAgents): norm1000 for Qwen3-VL.
"""

from __future__ import annotations

import argparse
import asyncio
import io
import json
import platform
import re
import statistics
import subprocess
import time
import urllib.request
from dataclasses import dataclass, field

from PIL import Image, ImageDraw, ImageFont

from freefall.brain.prompt import build_context, system_prompt
from freefall.commands import Command, parse_all
from freefall.config import Config
from freefall.providers import get_provider
from freefall.providers.base import Message
from freefall.types import Frame

W, H = 1280, 800
FONT = "/System/Library/Fonts/Helvetica.ttc"
OLLAMA = "http://127.0.0.1:11434"


def font(size: int) -> ImageFont.FreeTypeFont:
    return ImageFont.truetype(FONT, size)


@dataclass
class Box:
    x: int
    y: int
    w: int
    h: int

    def contains(self, px: float, py: float, slack: int = 4) -> bool:
        return self.x - slack <= px <= self.x + self.w + slack and self.y - slack <= py <= self.y + self.h + slack


@dataclass
class Case:
    name: str
    task: str
    image: Image.Image
    target: Box | None = None  # pointer cases
    keys: str | None = None  # keyboard cases: the expected `press` keys
    verbs: tuple[str, ...] = ("click", "double")
    then_type: str | None = None  # also expects a later `type` with this text
    boxes: dict[str, Box] = field(default_factory=dict)


def window(d: ImageDraw.ImageDraw, x: int, y: int, w: int, h: int, title: str) -> None:
    d.rounded_rectangle([x, y, x + w, y + h], 12, fill=(250, 250, 250), outline=(190, 190, 190))
    d.rectangle([x + 1, y + 1, x + w - 1, y + 34], fill=(232, 232, 232))
    for i, c in enumerate([(255, 95, 87), (255, 189, 46), (40, 200, 64)]):
        d.ellipse([x + 14 + i * 20, y + 11, x + 26 + i * 20, y + 23], fill=c)
    d.text((x + w // 2, y + 17), title, fill=(60, 60, 60), font=font(15), anchor="mm")


def button(d: ImageDraw.ImageDraw, box: Box, label: str, primary: bool = False) -> Box:
    fill = (10, 122, 255) if primary else (255, 255, 255)
    d.rounded_rectangle([box.x, box.y, box.x + box.w, box.y + box.h], 7, fill=fill, outline=(170, 170, 170))
    d.text((box.x + box.w // 2, box.y + box.h // 2), label, fill=(255, 255, 255) if primary else (30, 30, 30),
           font=font(15), anchor="mm")
    return box


def field_box(d: ImageDraw.ImageDraw, box: Box, label: str, placeholder: str = "") -> Box:
    d.text((box.x, box.y - 22), label, fill=(70, 70, 70), font=font(14))
    d.rounded_rectangle([box.x, box.y, box.x + box.w, box.y + box.h], 6, fill=(255, 255, 255), outline=(160, 160, 160))
    if placeholder:
        d.text((box.x + 10, box.y + box.h // 2), placeholder, fill=(170, 170, 170), font=font(14), anchor="lm")
    return box


def desktop() -> tuple[Image.Image, ImageDraw.ImageDraw]:
    img = Image.new("RGB", (W, H), (70, 110, 150))
    d = ImageDraw.Draw(img)
    d.rectangle([0, 0, W, 24], fill=(236, 236, 236))
    d.text((14, 12), "Finder   File   Edit   View   Window   Help", fill=(30, 30, 30), font=font(13), anchor="lm")
    return img, d


def cases() -> list[Case]:
    out: list[Case] = []

    img, d = desktop()
    window(d, 390, 250, 500, 260, "Untitled")
    d.text((420, 310), "Do you want to save the changes to this document?", fill=(30, 30, 30), font=font(16))
    button(d, Box(560, 440, 120, 32), "Cancel")
    save = button(d, Box(700, 440, 120, 32), "Save", primary=True)
    out.append(Case("dialog-save", "Save this document.", img, target=save))

    img, d = desktop()
    window(d, 140, 80, 1000, 640, "Notes")
    labels = ["Bold", "Italic", "Underline", "Strikethrough", "Highlight"]
    boxes = {lab: button(d, Box(170 + i * 150, 130, 130, 30), lab) for i, lab in enumerate(labels)}
    d.text((180, 200), "Meeting notes for Thursday", fill=(30, 30, 30), font=font(18))
    out.append(Case("toolbar-italic", "Click the Italic button in the toolbar.", img, target=boxes["Italic"], boxes=boxes))

    img, d = desktop()
    window(d, 330, 120, 620, 520, "New Contact")
    field_box(d, Box(370, 220, 540, 34), "Name", "Full name")
    email = field_box(d, Box(370, 310, 540, 34), "Email", "name@example.com")
    field_box(d, Box(370, 400, 540, 34), "Phone", "+1 555 0100")
    out.append(Case("form-email", "Put the cursor in the Email field.", img, target=email, verbs=("click",)))

    img, d = desktop()
    window(d, 200, 100, 880, 560, "Documents")
    rows = ["Notes.txt", "Budget 2027.numbers", "Holiday photo.jpg", "Recipes.pdf", "Ideas.md"]
    row_boxes = {}
    for i, name in enumerate(rows):
        y = 160 + i * 44
        d.rectangle([210, y, 1070, y + 40], fill=(255, 255, 255) if i % 2 else (244, 246, 250))
        d.text((240, y + 20), name, fill=(30, 30, 30), font=font(16), anchor="lm")
        d.text((900, y + 20), f"{12 + i * 7} KB", fill=(120, 120, 120), font=font(14), anchor="lm")
        row_boxes[name] = Box(210, y, 860, 40)
    out.append(Case("list-open", "Open the file Recipes.pdf.", img, target=row_boxes["Recipes.pdf"], boxes=row_boxes))

    img, d = desktop()
    window(d, 360, 140, 560, 420, "Settings")
    toggles = {}
    for i, name in enumerate(["Notifications", "Dark mode", "Auto-update", "Sounds"]):
        y = 210 + i * 70
        d.text((400, y + 15), name, fill=(30, 30, 30), font=font(17), anchor="lm")
        sw = Box(820, y, 56, 30)
        d.rounded_rectangle([sw.x, sw.y, sw.x + sw.w, sw.y + sw.h], 15, fill=(200, 200, 200))
        d.ellipse([sw.x + 3, sw.y + 3, sw.x + 27, sw.y + 27], fill=(255, 255, 255))
        toggles[name] = sw
    dark = toggles["Dark mode"]
    out.append(Case("toggle-dark", "Turn on Dark mode.", img, target=Box(400, dark.y - 5, 476, 40), boxes=toggles))

    img, d = desktop()
    window(d, 60, 60, 1160, 700, "Browser")
    d.rounded_rectangle([300, 110, 980, 140], 8, fill=(255, 255, 255), outline=(180, 180, 180))
    d.text((320, 125), "example.com", fill=(80, 80, 80), font=font(14), anchor="lm")
    out.append(Case("browser-new-tab", "Open a new tab in this browser.", img, keys="cmd+t"))

    img, d = desktop()
    window(d, 240, 120, 800, 520, "Library")
    search = field_box(d, Box(280, 200, 420, 34), "Search", "Search titles")
    for i, t in enumerate(["The Long Walk", "Rivers of Light", "Quiet Harbour"]):
        d.text((290, 290 + i * 40), t, fill=(40, 40, 40), font=font(16))
    out.append(Case("search-type", 'Search the library for "harbour".', img, target=search, verbs=("click",),
                    then_type="harbour"))

    img, d = desktop()
    window(d, 520, 420, 700, 340, "Export")
    d.text((550, 480), "Export 3 photos as JPEG at full size.", fill=(30, 30, 30), font=font(16))
    button(d, Box(930, 700, 120, 32), "Cancel")
    export = button(d, Box(1070, 700, 120, 32), "Export", primary=True)
    out.append(Case("corner-export", "Start the export.", img, target=export))
    return out


def jpeg(img: Image.Image) -> bytes:
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=80)
    return buf.getvalue()


def score(case: Case, cmds: list) -> tuple[bool, str]:
    commands = [c for c in cmds if isinstance(c, Command)]
    if not commands:
        return False, "no command"
    first = commands[0]
    if case.keys is not None:
        got = "+".join(first.args.get("keys", [])).lower() if first.verb == "press" else ""
        ok = got == case.keys
        return ok, f"{first.verb} {got}".strip()
    if first.verb not in case.verbs:
        return False, f"first command is {first.verb}"
    x, y = first.args.get("x"), first.args.get("y")
    if x is None or y is None:
        return False, f"{first.verb} without a point"
    inside = case.target.contains(x, y)
    detail = f"{first.verb} {x:.0f},{y:.0f}" + ("" if inside else " (outside the target)")
    if inside and case.then_type:
        typed = [c for c in commands[1:] if c.verb == "type"]
        if not typed or case.then_type not in typed[0].args.get("text", "").lower():
            return False, detail + "; no matching type"
    return inside, detail


async def run_case(provider, case: Case, space: str) -> dict:
    frame = Frame(jpeg=jpeg(case.image), width=W, height=H, t=1.0, seq=1)
    prompt = system_prompt(space, platform="macos")
    energy_before = telemetry()
    context = build_context(task=case.task, frame=frame, turn=1, max_turns=12, held="none", confirmed=[],
                            feedback=[], dry_run=True, space=space)
    t0 = time.monotonic()
    first_token = first_command = None
    text = ""
    async for chunk in provider.stream([Message("system", prompt), Message("user", context)], images=[frame],
                                       max_tokens=600):
        now = time.monotonic()
        if first_token is None:
            first_token = now - t0
        text += chunk
        if first_command is None and "\n" in text:
            complete = text[: text.rindex("\n")]
            if any(isinstance(c, Command) for c in parse_all(complete, width=W, height=H, space=space)):
                first_command = now - t0
    total = time.monotonic() - t0
    watts = average_watts(energy_before, telemetry())
    cmds = parse_all(text, width=W, height=H, space=space)
    if first_command is None and any(isinstance(c, Command) for c in cmds):
        first_command = total
    ok, detail = score(case, cmds)
    timing = provider.timing
    return {
        "case": case.name, "space": space, "ok": ok, "detail": detail,
        "first_token_s": round(first_token or total, 3), "first_command_s": round(first_command, 3) if first_command else None,
        "total_s": round(total, 3), "input_tokens": timing.input_tokens, "output_tokens": timing.output_tokens,
        "system_watts": watts, "energy_wh": round(watts * total / 3600, 4) if watts is not None else None,
        "reply": text.strip()[:300],
    }


def ollama(path: str, body: dict | None = None) -> dict:
    req = urllib.request.Request(OLLAMA + path, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=600) as r:
        return json.loads(r.read())


def runner_rss_mb() -> float | None:
    """Resident size of Ollama's model runner (the process it starts per loaded model)."""
    out = subprocess.run(["/bin/ps", "-axo", "rss=,command="], capture_output=True, text=True).stdout
    sizes = []
    for line in out.splitlines():
        rss, _, command = line.strip().partition(" ")
        if "ollama" in command.lower() and " runner" in command:
            sizes.append(int(rss))
    return round(max(sizes) / 1024, 1) if sizes else None


def telemetry() -> tuple[int, int] | None:
    """(accumulated system load in mW·samples, sample count), or None."""
    out = subprocess.run(["/usr/sbin/ioreg", "-rw0", "-c", "AppleSmartBattery"], capture_output=True, text=True).stdout
    acc = re.search(r'"AccumulatedSystemLoad"=(\d+)', out)
    count = re.search(r'"SystemLoadAccumulatorCount"=(\d+)', out)
    return (int(acc.group(1)), int(count.group(1))) if acc and count else None


def average_watts(before, after) -> float | None:
    if not before or not after or after[1] <= before[1]:
        return None
    return round((after[0] - before[0]) / (after[1] - before[1]) / 1000, 2)


def skydive_space(model: str) -> str:
    """Mirror of FreefallModelProfile.profile(for:).coordinateSpace."""
    name = model.lower()
    base = name.split("/")[-1]
    family = base.split(":", 1)[0]
    if family == "qwen3-vl" or family.startswith("qwen3-vl-"):
        return "norm1000"
    if family.startswith("qwen2.5vl") or family.startswith("qwen2.5-vl"):
        return "pixels"
    return "norm1000" if "gemini" in name else "pixels"


def power() -> str:
    out = subprocess.run(["/usr/bin/pmset", "-g", "batt"], capture_output=True, text=True).stdout.splitlines()
    return " ".join(" ".join(out).split())[:160]


async def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="qwen3-vl:4b")
    ap.add_argument("--repeat", type=int, default=2)
    ap.add_argument("--spaces", default="pixels,norm1000", help="comma list of coordinate spaces to run")
    ap.add_argument("--idle", type=float, default=20, help="seconds of idle power to measure with the model loaded")
    ap.add_argument("--out", help="results JSON")
    ap.add_argument("--preview", help="only write each case's screenshot (PNG) into this folder")
    args = ap.parse_args()
    if args.preview:
        import os
        os.makedirs(args.preview, exist_ok=True)
        for case in cases():
            case.image.save(os.path.join(args.preview, f"{case.name}.png"))
        print(f"wrote {len(cases())} screenshots to {args.preview}")
        return
    if not args.out:
        ap.error("--out is required")

    tags = {m["name"]: m for m in ollama("/api/tags")["models"]}
    model = tags[args.model]
    loaded_before = any(m["name"] == args.model for m in ollama("/api/ps").get("models", []))
    # Cold start: a one-token native request reports Ollama's own load time.
    t0 = time.monotonic()
    warm = ollama("/api/generate", {"model": args.model, "prompt": "ok", "stream": False, "think": False,
                                    "options": {"num_predict": 1}})
    cold = {"wall_s": round(time.monotonic() - t0, 2), "load_s": round(warm.get("load_duration", 0) / 1e9, 2),
            "was_loaded": loaded_before}
    ps = next((m for m in ollama("/api/ps").get("models", []) if m["name"] == args.model), {})
    rss_loaded = runner_rss_mb()
    before = telemetry()
    time.sleep(args.idle)
    idle_watts = average_watts(before, telemetry())
    spaces = [s.strip() for s in args.spaces.split(",") if s.strip()]
    peak_rss = rss_loaded

    provider = get_provider(f"ollama:{args.model}", Config())
    results = []
    for rep in range(args.repeat):
        for case in cases():
            for space in spaces:
                r = await run_case(provider, case, space)
                rss = runner_rss_mb()
                if rss is not None:
                    peak_rss = max(peak_rss or 0, rss)
                r["repeat"] = rep
                results.append(r)
                print(f"{r['case']:<16} {space:<8} {'PASS' if r['ok'] else 'fail'}  "
                      f"first cmd {r['first_command_s']}s  total {r['total_s']}s  {r['detail']}", flush=True)

    def summary(space: str) -> dict:
        rs = [r for r in results if r["space"] == space]
        cmd = [r["first_command_s"] for r in rs if r["first_command_s"]]
        watts = [r["system_watts"] for r in rs if r["system_watts"] is not None]
        energy = [r["energy_wh"] for r in rs if r["energy_wh"] is not None]
        return {
            "passed": sum(r["ok"] for r in rs), "runs": len(rs),
            "first_token_median_s": round(statistics.median(r["first_token_s"] for r in rs), 2),
            "first_command_median_s": round(statistics.median(cmd), 2) if cmd else None,
            "total_median_s": round(statistics.median(r["total_s"] for r in rs), 2),
            "total_max_s": round(max(r["total_s"] for r in rs), 2),
            "input_tokens_median": statistics.median(r["input_tokens"] or 0 for r in rs),
            "output_tokens_median": statistics.median(r["output_tokens"] or 0 for r in rs),
            "commands_returned": sum(1 for r in rs if r["first_command_s"]),
            "system_watts_median": round(statistics.median(watts), 1) if watts else None,
            "energy_wh_per_request_median": round(statistics.median(energy), 4) if energy else None,
            "by_case": {c.name: f"{sum(r['ok'] for r in rs if r['case'] == c.name)}/{sum(1 for r in rs if r['case'] == c.name)}"
                        for c in cases()},
        }

    report = {
        "model": args.model, "digest": model["digest"], "size_bytes": model["size"],
        "quantization": model["details"].get("quantization_level"), "parameters": model["details"].get("parameter_size"),
        "ollama_version": ollama("/api/version").get("version"),
        "mac": platform.mac_ver()[0], "machine": platform.machine(), "power": power(),
        "cold_start": cold,
        "memory": {"ollama_size_bytes": ps.get("size"), "ollama_size_vram_bytes": ps.get("size_vram"),
                   "context_length": ps.get("context_length"), "runner_rss_mb_loaded": rss_loaded,
                   "runner_rss_mb_peak": peak_rss},
        "power": {"idle_watts_model_loaded": idle_watts, "idle_seconds": args.idle},
        "skydive_space": skydive_space(args.model),
        "spaces": {s: summary(s) for s in spaces},
        "results": results,
    }
    with open(args.out, "w") as f:
        json.dump(report, f, indent=2)
    print(json.dumps({k: v for k, v in report.items() if k != "results"}, indent=2))


asyncio.run(main())
