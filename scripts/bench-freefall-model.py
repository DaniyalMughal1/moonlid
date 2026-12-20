"""Moonlid: measure a local model as Freefall's planner, offline and harmless.

Run it with Freefall's bundled runtime (it has Freefall and Pillow):

  ~/Library/Caches/SkydiveRemote/freefall-bundle/Freefall/python/bin/python3 -I -B \\
      scripts/bench-freefall-model.py --model qwen3-vl:4b-instruct --spaces norm1000 \\
      --repeat 4 --set tuned --out results.json

It never captures the screen and never sends input. Each case is a synthetic
1280x800 screenshot drawn here, with every target's exact box known. Keep the
results outside the repository.

What it measures is one planner turn exactly as the Mac app's Freefall
session runs it (freefall.server.session: a remote executor client, Dry run,
screen capture, macOS, no drawing overlay, no element table):
  - the prompt from freefall.brain.loop's own system_prompt and build_context
    (app_client on, drawing off, the task listed as task #1, the display's
    size in points, Freefall's default turn limit);
  - with `--planner app` (the default), after Moonlid's planner adjustments
    are applied the way the app applies them: the Python is read from
    SkydiveKit/Sources/SkydiveAgents/Freefall/FreefallPlannerShim.swift, the
    same text the app writes next to Freefall's service at launch, and run
    with the environment the app gives it; `--planner upstream` measures
    Freefall unchanged;
  - Freefall's own provider (`ollama:` = the Ollama server at 127.0.0.1:11434,
    thinking off, Freefall's max_tokens) and Freefall's line parser, fed as
    the reply streams in, as the loop feeds it.

A case passes when the first command is the expected kind and, for a pointer
command, lands inside the target's box (and, for a typing case, a later
`type` carries the text). Every failed trial gets one class:
  malformed         no command line could be read from the reply
  wrong_action      the first command is the wrong kind (e.g. typing before
                    clicking the field, a shortcut instead of a click)
  bad_coordinates   the right kind, outside the target (distance recorded)
  coordinate_space  outside the target, but the same numbers read in the
                    other space (pixels vs the 0-1000 grid) land inside, or
                    numbers off the grid were refused
  missing_followup  the click landed but the expected `type` never came
  timeout           no complete reply within --timeout seconds
  provider_error    the model server failed the request
A stale screenshot can't happen here: every trial is one fresh frame.

Two case sets: `tuned` (the eight cases planner changes were tuned on) and
`heldout` (eight more, written before any tuning and never tuned on).

Latency: time to the first token, to the first complete command line (what
Freefall can act on), and to the end of the reply. Memory: Ollama's /api/ps
for the loaded model, and the resident size of Ollama's model runner.
Power: the whole Mac's draw as the battery controller reports it
(AppleSmartBattery PowerTelemetryData), over each request. It's the whole
machine, not the model, so on a shared Mac it isn't the model's energy.

`skydive_space` in the results is the space Moonlid picks for the model
(FreefallModelProfile in SkydiveAgents): norm1000 for Qwen3-VL.
"""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import io
import json
import os
import platform
import re
import statistics
import subprocess
import time
import urllib.request
from dataclasses import dataclass, field

from PIL import Image, ImageDraw, ImageFont

import freefall.brain.loop as loop
from freefall.commands import NORM1000, Command, Rejected
from freefall.config import Config
from freefall.providers import get_provider
from freefall.providers.base import Message
from freefall.tasks import TaskStore
from freefall.types import DisplayGeometry, Frame

W, H = 1280, 800
# The frame Freefall's capture makes of a 1440x900-point Retina display (max edge 1280).
DISPLAY = DisplayGeometry(display_id=1, x=0, y=0, width_pt=1440, height_pt=900, scale=2.0)
FONT = "/System/Library/Fonts/Helvetica.ttc"
OLLAMA = "http://127.0.0.1:11434"
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHIM_SWIFT = os.path.join(REPO, "SkydiveKit/Sources/SkydiveAgents/Freefall/FreefallPlannerShim.swift")
CLASSES = ("malformed", "wrong_action", "bad_coordinates", "coordinate_space", "missing_followup", "timeout",
           "provider_error")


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

    def distance(self, px: float, py: float) -> float:
        """Pixels from the point to the box (0 inside)."""
        dx = max(self.x - px, 0, px - (self.x + self.w))
        dy = max(self.y - py, 0, py - (self.y + self.h))
        return round((dx * dx + dy * dy) ** 0.5, 1)

    def center(self) -> tuple[float, float]:
        return self.x + self.w / 2, self.y + self.h / 2


@dataclass
class Case:
    name: str
    task: str
    image: Image.Image
    target: Box | None = None  # pointer cases
    keys: str | None = None  # keyboard cases: the expected `press` keys
    verbs: tuple[str, ...] = ("click", "double")
    then_type: str | None = None  # also expects a later `type` with this text
    opens: tuple[str, ...] = ()  # an `open "Name"` that does the same in the app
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


def desktop(menu: str = "Finder   File   Edit   View   Window   Help") -> tuple[Image.Image, ImageDraw.ImageDraw]:
    img = Image.new("RGB", (W, H), (70, 110, 150))
    d = ImageDraw.Draw(img)
    d.rectangle([0, 0, W, 24], fill=(236, 236, 236))
    d.text((14, 12), menu, fill=(30, 30, 30), font=font(13), anchor="lm")
    return img, d


def tuned_cases() -> list[Case]:
    """The cases planner changes were tuned on (unchanged since the alpha benchmark)."""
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


def heldout_cases() -> list[Case]:
    """Written before any planner tuning and never tuned on: the same kinds of
    step (dialog buttons, lists, tabs, small controls, typing, shortcuts) in
    other layouts, wordings and places."""
    out: list[Case] = []

    img, d = desktop("TextEdit   File   Edit   Format   View   Window   Help")
    window(d, 380, 230, 540, 250, "Untitled 3")
    d.text((410, 290), "Do you want to keep this new document?", fill=(30, 30, 30), font=font(16))
    d.text((410, 318), "Your changes will be lost if you don't save them.", fill=(90, 90, 90), font=font(13))
    dont = button(d, Box(410, 420, 120, 32), "Don't Save")
    button(d, Box(680, 420, 100, 32), "Cancel")
    button(d, Box(795, 420, 100, 32), "Save", primary=True)
    out.append(Case("sheet-dont-save", "Close it without saving.", img, target=dont))

    img, d = desktop()
    window(d, 150, 90, 980, 600, "Recents")
    d.rectangle([151, 125, 360, 689], fill=(238, 238, 242))
    d.text((170, 145), "Favorites", fill=(130, 130, 130), font=font(12), anchor="lm")
    side = {}
    for i, name in enumerate(["AirDrop", "Recents", "Applications", "Desktop", "Documents", "Downloads"]):
        y = 162 + i * 30
        d.text((190, y + 13), name, fill=(30, 30, 30), font=font(15), anchor="lm")
        side[name] = Box(160, y, 190, 26)
    for i, name in enumerate(["Report.pdf", "Taxes 2026.xlsx", "Slides.key", "Logo.png"]):
        d.text((400, 160 + i * 34), name, fill=(40, 40, 40), font=font(15))
    out.append(Case("sidebar-downloads", "Show my Downloads folder.", img, target=side["Downloads"],
                    opens=("downloads",), boxes=side))

    img, d = desktop("Mail   File   Edit   View   Mailbox   Message   Window   Help")
    window(d, 300, 110, 680, 480, "Settings")
    tabs = {}
    for i, name in enumerate(["General", "Accounts", "Privacy", "Advanced"]):
        tabs[name] = button(d, Box(360 + i * 145, 160, 130, 30), name)
    d.text((360, 240), "Check for new messages: Every 5 minutes", fill=(40, 40, 40), font=font(15))
    d.text((360, 275), "New message sound: Ding", fill=(40, 40, 40), font=font(15))
    out.append(Case("tab-privacy", "Switch to the Privacy tab.", img, target=tabs["Privacy"], verbs=("click",),
                    boxes=tabs))

    img, d = desktop("Installer   File   Edit   Window   Help")
    window(d, 280, 100, 720, 560, "Install Photo Tools")
    d.rectangle([310, 150, 970, 470], fill=(255, 255, 255), outline=(200, 200, 200))
    for i in range(8):
        d.text((330, 170 + i * 34), "Software license agreement, section %d: terms of use apply." % (i + 1),
               fill=(80, 80, 80), font=font(13))
    d.rectangle([330, 510, 348, 528], fill=(255, 255, 255), outline=(120, 120, 120))
    d.text((360, 519), "I agree to the license terms", fill=(30, 30, 30), font=font(15), anchor="lm")
    button(d, Box(850, 600, 120, 32), "Continue")
    out.append(Case("checkbox-agree", "Tick the box to agree to the license.", img, target=Box(326, 506, 230, 26),
                    verbs=("click",)))

    img, d = desktop()
    window(d, 420, 250, 440, 230, "Rename")
    name = field_box(d, Box(450, 330, 380, 32), "New name", "Untitled")
    button(d, Box(610, 420, 100, 32), "Cancel")
    button(d, Box(725, 420, 105, 32), "Rename", primary=True)
    out.append(Case("rename-type", 'Name it "Quarterly".', img, target=name, verbs=("click",), then_type="quarterly"))

    img, d = desktop("TextEdit   File   Edit   Format   View   Window   Help")
    window(d, 200, 70, 880, 660, "Plan.txt")
    for i, line in enumerate(["Plan for next quarter", "", "1. Review the budget with the team.",
                              "2. Book the venue for the offsite.", "3. Send the draft to finance.",
                              "4. Update the roadmap slides."]):
        d.text((240, 130 + i * 30), line, fill=(30, 30, 30), font=font(16))
    out.append(Case("find-shortcut", "Find the word budget in this document.", img, keys="cmd+f"))

    img, d = desktop()
    window(d, 180, 80, 920, 620, "Shared")
    icons = {}
    for i, name in enumerate(["Invoice.pdf", "Flight.pdf", "Notes.txt", "Poster.png", "Budget.xlsx", "Letter.docx"]):
        cx, cy = 300 + (i % 3) * 280, 220 + (i // 3) * 220
        d.rounded_rectangle([cx - 40, cy - 50, cx + 40, cy + 40], 8, fill=(255, 255, 255), outline=(150, 150, 150))
        d.rectangle([cx - 28, cy - 30, cx + 28, cy + 20], fill=(210, 225, 245))
        d.text((cx, cy + 62), name, fill=(30, 30, 30), font=font(15), anchor="mm")
        icons[name] = Box(cx - 60, cy - 54, 120, 130)
    out.append(Case("icon-open", "Open Poster.png.", img, target=icons["Poster.png"], boxes=icons))

    img, d = desktop("Reminders   File   Edit   View   Window   Help")
    window(d, 260, 90, 760, 600, "Reminders")
    d.rectangle([261, 125, 500, 689], fill=(238, 238, 242))
    for i, name in enumerate(["Today", "Scheduled", "Groceries", "Work", "Family"]):
        d.text((285, 160 + i * 34), name, fill=(30, 30, 30), font=font(15), anchor="lm")
    d.text((540, 160), "Groceries", fill=(30, 30, 30), font=font(22), anchor="lm")
    plus = Box(272, 652, 24, 22)
    d.rounded_rectangle([plus.x, plus.y, plus.x + plus.w, plus.y + plus.h], 4, fill=(250, 250, 250), outline=(160, 160, 160))
    d.text((plus.x + 12, plus.y + 11), "+", fill=(40, 40, 40), font=font(18), anchor="mm")
    minus = Box(300, 652, 24, 22)
    d.rounded_rectangle([minus.x, minus.y, minus.x + minus.w, minus.y + minus.h], 4, fill=(250, 250, 250),
                        outline=(160, 160, 160))
    d.text((minus.x + 12, minus.y + 11), "-", fill=(40, 40, 40), font=font(18), anchor="mm")
    out.append(Case("add-plus", "Add a new list.", img, target=plus, verbs=("click",)))
    return out


SETS = {"tuned": tuned_cases, "heldout": heldout_cases}


def cases(which: str) -> list[Case]:
    names = list(SETS) if which == "both" else [which]
    return [c for n in names for c in SETS[n]()]


def set_of(case: Case) -> str:
    return "tuned" if case.name in {c.name for c in tuned_cases()} else "heldout"


def jpeg(img: Image.Image, quality: int) -> bytes:
    buf = io.BytesIO()
    img.save(buf, "JPEG", quality=quality)
    return buf.getvalue()


# --- The planner as the app runs it -------------------------------------------------------------------------------


def shim_source(path: str = SHIM_SWIFT) -> str:
    """The Python the app writes for Freefall's service (FreefallPlannerShim.source),
    dedented the way Swift reads a multi-line string literal."""
    with open(path, encoding="utf-8") as f:
        swift = f.read()
    m = re.search(r'static let source = #"""\n(.*?)\n([ \t]*)"""#', swift, re.S)
    if not m:
        raise SystemExit(f"no FreefallPlannerShim.source in {path}")
    body, indent = m.group(1), m.group(2)
    lines = []
    for line in body.split("\n"):
        if line.strip() and not line.startswith(indent):
            raise SystemExit("FreefallPlannerShim.source is indented less than its closing delimiter")
        lines.append(line[len(indent):] if line.strip() else "")
    return "\n".join(lines) + "\n"


def apply_app_planner(model: str) -> dict | None:
    """Apply Moonlid's planner adjustments to this process's Freefall exactly as the
    app's launch does (FreefallLaunchPlan: the shim's `apply`, with the
    environment the app gives it for this model). None: the app runs Freefall's
    service unchanged."""
    if not os.path.exists(SHIM_SWIFT):
        return None
    namespace: dict = {"__name__": "skydive_freefall_serve"}
    exec(compile(shim_source(), "skydive_freefall_serve.py", "exec"), namespace)
    env = app_planner_environment(model)
    namespace["apply"](env)
    return env


def app_planner_environment(model: str) -> dict:
    """Mirror of the planner environment FreefallLaunchPlan gives the service for an Ollama model."""
    return {"SKYDIVE_PLANNER_NOTES": "local"}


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


def turn_messages(case: Case, frame: Frame, space: str, cfg: Config) -> list[Message]:
    """One planner turn as SessionBrain.run_turn builds it for the Mac app's session."""
    tasks = TaskStore()
    tasks.add(case.task, activate=True)
    prompt = loop.system_prompt(space, pointer=False, elements=False, guide=False, platform="macos", language="",
                                app_client=True, draw=False, draw_visible=False)
    context = loop.build_context(task=case.task, frame=frame, turn=1, max_turns=cfg.max_turns, held="none",
                                 confirmed=[], feedback=[], tasks_summary=tasks.summary(), notes=[],
                                 transcript=[], cursor_px=None, hints=[], dry_run=True, space=space,
                                 elements=None, elements_truncated=False, guide=False, app_notes=None)
    return [Message("system", prompt), Message("user", context)]


# --- Scoring ------------------------------------------------------------------------------------------------------

_NUMS = re.compile(r"-?\d+(?:\.\d+)?")


def written_numbers(cmd: Command) -> tuple[float, float] | None:
    """The first X Y as the model wrote them (before any grid conversion)."""
    line = cmd.source or cmd.raw
    nums = _NUMS.findall(line.split(None, 1)[1] if " " in line else "")
    return (float(nums[0]), float(nums[1])) if len(nums) >= 2 else None


def score(case: Case, parsed: list, space: str) -> dict:
    out = judge(case, parsed, space)
    # A failure that starts with a line Freefall refused is that line's fault:
    # the command that "came first" is only what was left after it.
    if not out["ok"] and parsed and isinstance(parsed[0], Rejected):
        first = parsed[0]
        out["class"] = "coordinate_space" if "outside screenshot" in first.reason else "malformed"
        out["detail"] = f"first line refused ({first.raw!r}: {first.reason}); then {out['detail']}"
    return out


def judge(case: Case, parsed: list, space: str) -> dict:
    commands = [c for c in parsed if isinstance(c, Command)]
    rejected = [c for c in parsed if isinstance(c, Rejected)]
    out: dict = {"ok": False, "class": None, "distance_px": None, "center_distance_px": None}
    if not commands:
        off_grid = any("outside screenshot" in r.reason for r in rejected)
        out["class"] = "coordinate_space" if off_grid else "malformed"
        out["detail"] = "no command"
        return out
    first = commands[0]
    if case.keys is not None:
        got = "+".join(first.args.get("keys", [])).lower() if first.verb == "press" else ""
        out["ok"] = got == case.keys
        out["detail"] = f"{first.verb} {got}".strip()
        out["class"] = None if out["ok"] else "wrong_action"
        return out
    if first.verb == "open" and case.opens:
        out["ok"] = first.args.get("text", "").strip().lower() in case.opens
        out["detail"] = first.raw
        out["class"] = None if out["ok"] else "wrong_action"
        return out
    if first.verb not in case.verbs:
        out["class"] = "wrong_action"
        out["detail"] = f"first command is {first.raw}"
        return out
    x, y = first.args.get("x"), first.args.get("y")
    if x is None or y is None:
        out["class"] = "malformed"
        out["detail"] = f"{first.verb} without a point"
        return out
    inside = case.target.contains(x, y)
    cx, cy = case.target.center()
    out["distance_px"] = case.target.distance(x, y)
    out["center_distance_px"] = round(((x - cx) ** 2 + (y - cy) ** 2) ** 0.5, 1)
    out["detail"] = f"{first.verb} {x:.0f},{y:.0f}" + ("" if inside else f" ({out['distance_px']:.0f} px off the target)")
    if not inside:
        written = written_numbers(first)
        other = None
        if written:
            wx, wy = written
            other = (wx * W / 1000, wy * H / 1000) if space != NORM1000 else (wx, wy)
        out["class"] = "coordinate_space" if other and case.target.contains(*other) else "bad_coordinates"
        return out
    if case.then_type:
        typed = [c for c in commands[1:] if c.verb == "type"]
        if not typed or case.then_type not in typed[0].args.get("text", "").lower():
            out["class"] = "missing_followup"
            out["detail"] += "; no matching type"
            return out
    out["ok"] = True
    return out


# --- One trial ----------------------------------------------------------------------------------------------------


async def run_case(provider, case: Case, space: str, cfg: Config, timeout: float) -> dict:
    frame = Frame(jpeg=jpeg(case.image, cfg.jpeg_quality), width=W, height=H, t=1.0, seq=1, display=DISPLAY)
    messages = turn_messages(case, frame, space, cfg)
    parser = loop.LineParser(width=W, height=H, space=space, elements=None)
    energy_before = telemetry()
    t0 = time.monotonic()
    first_token = first_command = None
    parts: list[str] = []
    parsed: list = []
    error = None
    timed_out = False

    async def consume() -> None:
        nonlocal first_token, first_command
        async for chunk in provider.stream(messages, images=[frame], max_tokens=cfg.max_tokens):
            now = time.monotonic()
            if first_token is None:
                first_token = now - t0
            parts.append(chunk)
            got = parser.feed(chunk)
            parsed.extend(got)
            if first_command is None and any(isinstance(p, Command) for p in got):
                first_command = now - t0
        parsed.extend(parser.flush())
        if first_command is None and any(isinstance(p, Command) for p in parsed):
            first_command = time.monotonic() - t0

    try:
        await asyncio.wait_for(consume(), timeout)
    except asyncio.TimeoutError:
        timed_out = True
    except Exception as exc:  # the model server failed the request
        error = f"{type(exc).__name__}: {str(exc)[:200]}"
    total = time.monotonic() - t0
    watts = average_watts(energy_before, telemetry())
    text = "".join(parts)
    if timed_out or error:
        result = {"ok": False, "class": "timeout" if timed_out else "provider_error",
                  "detail": error or f"no complete reply in {timeout:.0f} s", "distance_px": None,
                  "center_distance_px": None}
    else:
        result = score(case, parsed, space)
    timing = provider.timing
    out_tokens = timing.output_tokens
    return {
        "set": set_of(case), "case": case.name, "space": space, **result,
        "first_token_s": round(first_token or total, 3),
        "first_command_s": round(first_command, 3) if first_command else None,
        "total_s": round(total, 3), "input_tokens": timing.input_tokens, "output_tokens": out_tokens,
        "hit_token_limit": bool(out_tokens and out_tokens >= cfg.max_tokens),
        "system_watts": watts,
        "lines": [p.raw if isinstance(p, Command) else f"REFUSED {p.raw!r}: {p.reason}" for p in parsed][:16],
        "reply": text,
    }


# --- Machine readings ---------------------------------------------------------------------------------------------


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
        exe = command.split(" ", 1)[0].lower()
        if exe.endswith("/llama-server") or ("ollama" in exe and " runner" in command):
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


def power_source() -> str:
    out = subprocess.run(["/usr/bin/pmset", "-g", "batt"], capture_output=True, text=True).stdout.splitlines()
    return out[0].strip() if out else ""


# --- Main ---------------------------------------------------------------------------------------------------------


def summarize(rs: list[dict], names: list[str]) -> dict:
    cmd = [r["first_command_s"] for r in rs if r["first_command_s"]]
    watts = [r["system_watts"] for r in rs if r["system_watts"] is not None]
    return {
        "passed": sum(r["ok"] for r in rs), "runs": len(rs),
        "first_token_median_s": round(statistics.median(r["first_token_s"] for r in rs), 2),
        "first_command_median_s": round(statistics.median(cmd), 2) if cmd else None,
        "first_command_max_s": round(max(cmd), 2) if cmd else None,
        "total_median_s": round(statistics.median(r["total_s"] for r in rs), 2),
        "total_max_s": round(max(r["total_s"] for r in rs), 2),
        "input_tokens_median": statistics.median(r["input_tokens"] or 0 for r in rs),
        "output_tokens_median": statistics.median(r["output_tokens"] or 0 for r in rs),
        "hit_token_limit": sum(r["hit_token_limit"] for r in rs),
        "whole_mac_watts_median": round(statistics.median(watts), 1) if watts else None,
        "failures": {c: n for c in CLASSES if (n := sum(1 for r in rs if r["class"] == c))},
        "by_case": {n: f"{sum(r['ok'] for r in rs if r['case'] == n)}/{sum(1 for r in rs if r['case'] == n)}"
                    for n in names if any(r["case"] == n for r in rs)},
    }


async def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="qwen3-vl:4b-instruct")
    ap.add_argument("--repeat", type=int, default=4)
    ap.add_argument("--spaces", default="", help="comma list of coordinate spaces (default: the one Moonlid picks)")
    ap.add_argument("--set", default="tuned", choices=["tuned", "heldout", "both"])
    ap.add_argument("--planner", default="app", choices=["app", "upstream"],
                    help="app: with Moonlid's planner notes, as the app runs it; upstream: Freefall unchanged")
    ap.add_argument("--timeout", type=float, default=60, help="seconds a trial may take")
    ap.add_argument("--out", help="results JSON")
    ap.add_argument("--preview", help="only write each case's screenshot (PNG) into this folder")
    args = ap.parse_args()
    if args.preview:
        os.makedirs(args.preview, exist_ok=True)
        for case in cases(args.set):
            case.image.save(os.path.join(args.preview, f"{case.name}.png"))
        print(f"wrote {len(cases(args.set))} screenshots to {args.preview}")
        return
    if not args.out:
        ap.error("--out is required")

    planner_env = apply_app_planner(args.model) if args.planner == "app" else None
    cfg = Config()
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
    spaces = [s.strip() for s in (args.spaces or skydive_space(args.model)).split(",") if s.strip()]
    peak_rss = rss_loaded
    all_cases = cases(args.set)

    provider = get_provider(f"ollama:{args.model}", cfg)
    results = []
    for rep in range(args.repeat):
        for case in all_cases:
            for space in spaces:
                r = await run_case(provider, case, space, cfg, args.timeout)
                rss = runner_rss_mb()
                if rss is not None:
                    peak_rss = max(peak_rss or 0, rss)
                r["repeat"] = rep
                results.append(r)
                print(f"{r['case']:<18} {space:<8} {'PASS' if r['ok'] else 'fail'}  "
                      f"first cmd {r['first_command_s']}s  total {r['total_s']}s  {r['detail']}"
                      + (f"  [{r['class']}]" if r["class"] else ""), flush=True)

    names = [c.name for c in all_cases]
    report = {
        "model": args.model, "digest": model["digest"], "size_bytes": model["size"],
        "quantization": model["details"].get("quantization_level"), "parameters": model["details"].get("parameter_size"),
        "ollama_version": ollama("/api/version").get("version"),
        "freefall_version": getattr(__import__("freefall"), "__version__", None),
        "planner": args.planner, "planner_environment": planner_env,
        "planner_shim_sha256": hashlib.sha256(shim_source().encode()).hexdigest() if planner_env is not None else None,
        "set": args.set, "repeat": args.repeat,
        "measured": time.strftime("%Y-%m-%d %H:%M:%S %z"),
        "mac": platform.mac_ver()[0], "machine": platform.machine(), "power_source": power_source(),
        "cold_start": cold,
        "memory": {"ollama_size_bytes": ps.get("size"), "ollama_size_vram_bytes": ps.get("size_vram"),
                   "context_length": ps.get("context_length"), "runner_rss_mb_loaded": rss_loaded,
                   "runner_rss_mb_peak": peak_rss},
        "skydive_space": skydive_space(args.model),
        "spaces": {s: {"all": summarize([r for r in results if r["space"] == s], names),
                       **{st: summarize(rs, names) for st in ("tuned", "heldout")
                          if (rs := [r for r in results if r["space"] == s and r["set"] == st])}}
                   for s in spaces},
        "results": results,
    }
    with open(args.out, "w") as f:
        json.dump(report, f, indent=2)
    print(json.dumps({k: v for k, v in report.items() if k != "results"}, indent=2))


if __name__ == "__main__":
    asyncio.run(main())
