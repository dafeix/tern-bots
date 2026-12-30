"""Expanded Bots panel regression on a private Tern daemon/window (Tern 1.0.7+)."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import time
import zlib

REPO = Path(__file__).resolve().parents[1]
BINARY = Path(shutil.which("tern") or "tern").resolve(strict=True)
RED = (238, 39, 71)
BLUE = (24, 92, 242)
WIDTH = 1000
HEIGHT = 1400
SAMPLES = (.27, .38, .5, .62, .73)


def until(read, description, seconds=6):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = read()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError(description)


def png(rgb):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    size = 30
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress((b"\0" + bytes(rgb) * size) * size)) + chunk(b"IEND", b""))


class Window:
    def __init__(self, root, plugin=REPO):
        self.root = root
        self.control = root / "c.sock"
        config = root / "config"
        (config / "plugins").mkdir(parents=True)
        (config / "omp").mkdir()
        (config / "omp" / "state.json").write_text('{"offered":true}')
        (config / "settings.json").write_text('{"auto_update":false}')
        (config / "welcomed").touch()
        (config / "plugins" / "tern-bots.path").write_text(str(plugin) + "\n")
        self.env = dict(HOME=str(root), USER=os.environ["USER"], LOGNAME=os.environ["LOGNAME"],
                        PATH="/usr/bin:/bin:/usr/sbin:/sbin", ZDOTDIR=str(root),
                        TERN_CONFIG_DIR=str(config), TERN_DAEMON_SOCKET=str(root / "d.sock"),
                        STENCIL_LOG_DIR=str(root / "logs"))
        self.log = root / "window.log"
        self.argv = [BINARY]

    def run(self, *args):
        return subprocess.check_output([*self.argv, *args], cwd=self.root, env=self.env, text=True, timeout=5)

    def ctl(self, *args):
        raw = self.run("ctl", "--control", self.control, *args)
        value = json.loads(raw)
        assert not isinstance(value, dict) or value.get("ok") is not False, (args, value)
        return value

    def __enter__(self):
        with self.log.open("w") as log:
            self.proc = subprocess.Popen([BINARY, "serve", "--control", self.control, "--out", self.root,
                                          "--dir", self.root], env=self.env, cwd=self.root,
                                         stdout=log, stderr=log, start_new_session=True)
        try:
            until(lambda: self.control.exists() or self.proc.poll() is not None, "private Tern did not start")
            assert self.proc.poll() is None, self.log.read_text()
        except BaseException:
            self.__exit__(None, None, None)
            raise
        return self

    def __exit__(self, error_type, *_):
        if error_type is not None and self.log.exists():
            print(self.log.read_text()[-5000:])
        try:
            if self.control.exists() and self.proc.poll() is None:
                self.ctl("quit")
        finally:
            if self.proc.poll() is None:
                self.proc.terminate()
                self.proc.wait(timeout=5)

    def nodes(self, selector):
        return self.ctl("tree", selector)["nodes"]

    def ensure_panel(self):
        if not self.nodes(".tb-nav"):
            self.ctl("plugins", "run", "plugin.tern-bots.sidebar")
        until(lambda: self.nodes(".tb-bot"), "expanded panel did not render the Bots")
        self.ctl("wait", "500")

    def color(self, selector):
        nodes = self.nodes(selector)
        assert len(nodes) == 1, (selector, nodes)
        x, y, w, h = nodes[0]["rect"]
        screenshot = self.ctl("shot", "avatar")
        image = Bitmap(self.root, Path(screenshot["png"]))
        scale = image.width / WIDTH
        return image.pixel((x + w / 2) * scale, (y + h / 2) * scale)

    def expect_color(self, selector, expected):
        actual = self.color(selector)
        assert max(abs(a - b) for a, b in zip(actual, expected, strict=True)) <= 45, (selector, actual, expected)


def synthetic():
    with tempfile.TemporaryDirectory(prefix="tb-avatar-", dir="/tmp") as tmp:
        root = Path(tmp)
        bot = root / "bots" / "Redbot"
        bot.mkdir(parents=True)
        (bot / "SOUL.md").write_text("Synthetic test bot")
        avatar = bot / "avatar.png"
        avatar.write_bytes(png(RED))
        no_photo = root / "bots" / "Zedbot"
        no_photo.mkdir()
        (no_photo / "SOUL.md").write_text("Synthetic Bot without a photo")
        window = Window(root)
        with window:
            window.ctl("plugins", "load", REPO)
            window.ctl("size", "1000", "780", "1")
            window.ctl("reduce-motion", "on")
            window.ctl("session", "rename", "work")
            face = '.tb-bot .tb-row .tb-av-stage .sf-avatar[title="Redbot"]'
            window.ensure_panel()
            window.expect_color(face, RED)
            window.ctl("session", "new", "other")
            window.ensure_panel()
            window.expect_color(face, RED)
            window.ctl("session", "switch", "work")
            window.ctl("wait", "500")
            window.expect_color(face, RED)
            avatar.write_bytes(b"")
            window.ctl("click", '.tb-nav [title="刷新"]')
            window.ctl("wait", "500")
            window.expect_color(face, RED)
            avatar.write_bytes(png(BLUE))
            window.ctl("click", '.tb-nav [title="刷新"]')
            window.ctl("wait", "500")
            window.expect_color(face, BLUE)
            fallback = selector("Zedbot") + " .av-face"
            assert window.nodes(fallback)[0]["text"] == "Ze", "Bot without photo lost its initials"
            window.ctl("click", fallback)
            until(lambda: window.nodes('.tb-row.sel .sf-avatar[title="Zedbot"]'), "fallback row not selected")
            window.ctl("click", face)
            until(lambda: window.nodes('.tb-row.sel .sf-avatar[title="Redbot"]'), "photo intercepted the row click")
            assert not window.ctl("state").get("lightbox"), "avatar click opened an image preview"
        print("expanded panel: cross-session pixels, last-good read, photo replacement, initials and row clicks")


class Bitmap:
    def __init__(self, root, source, resize=()):
        target = root / "sample.bmp"
        subprocess.run(["/usr/bin/sips", *resize, "-s", "format", "bmp", source, "--out", target], check=True,
                       capture_output=True)
        self.data = target.read_bytes()
        self.offset, self.width, height = struct.unpack_from("<I4xii", self.data, 10)
        self.height = abs(height)
        self.bottom_up = height > 0
        bits, = struct.unpack_from("<H", self.data, 28)
        assert bits in (24, 32), bits
        self.stride = (self.width * bits + 31) // 32 * 4
        self.step = bits // 8

    def pixel(self, x, y):
        col, row = int(x), int(y)
        assert 0 <= col < self.width and 0 <= row < self.height, (col, row, self.width, self.height)
        offset = self.offset + (self.height - 1 - row if self.bottom_up else row) * self.stride + col * self.step
        return tuple(reversed(self.data[offset:offset + 3]))

    def patch(self, rect, scale=1):
        x, y, w, h = rect
        return [channel for v in SAMPLES for u in SAMPLES
                for channel in self.pixel((x + w * u) * scale, (y + h * v) * scale)]


def distance(actual, expected):
    # Normalize contrast: the native window composites offline faces and theme color.
    def center(values):
        mean = sum(values) / len(values)
        return [value - mean for value in values]
    a, b = center(actual), center(expected)
    norm = math.sqrt(sum(x * x for x in a) * sum(y * y for y in b))
    return 1 - sum(x * y for x, y in zip(a, b, strict=True)) / norm if norm else 1


def selector(name, state=""):
    return f'.tb-row .tb-av-wrap{state} .tb-av-stage .sf-avatar[title={json.dumps(name, ensure_ascii=False)}]'


@contextmanager
def native_process(window, socket, *args):
    with window.log.open("a") as log:
        process = subprocess.Popen([*window.argv, *args], env=window.env, cwd=window.root,
                                   stdout=log, stderr=log, start_new_session=True)
    try:
        until(lambda: socket.exists() or process.poll() is not None, f"No private Tern {socket.name}")
        assert process.poll() is None, window.log.read_text()
        yield process
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)


def stage_real_bots(root, source):
    cache = root / "Library/Caches/Tern/blobs"
    cache.mkdir(parents=True)
    expected = {}
    for original in sorted(source.glob("*/avatar.png")):
        bot = root / "bots" / original.parent.name
        bot.mkdir(parents=True)
        (bot / "SOUL.md").write_text("Offline avatar QA")
        metadata = json.loads((original.parent / "bot.json").read_text())
        (bot / "bot.json").write_text(json.dumps({
            k: metadata[k] for k in ("name", "role", "agent", "model", "seed", "icon", "avatarFile", "avatarBlob")
            if k in metadata
        }, ensure_ascii=False))
        expected[bot.name] = {}
        for asset in (original, *sorted((original.parent / "avatars").glob("*.png"))):
            copy = bot / asset.relative_to(original.parent)
            copy.parent.mkdir(exist_ok=True)
            data = asset.read_bytes()
            copy.write_bytes(data)
            (cache / hashlib.sha256(data).hexdigest()).write_bytes(data)
            image = Bitmap(root, copy, ("-z", "28", "28"))
            expected[bot.name][asset.stem] = image.patch((0, 0, image.width, image.height))
    assert len(expected) == 10 and all({"work-1", "work-2"} <= assets.keys() for assets in expected.values()), (
        "Need ten real Bot directories with static avatars and work frames"
    )
    return expected


def attach(window):
    def ready():
        focused = window.ctl("state").get("focused", {}).get("id")
        daemon = json.loads(window.run("inspect", "--json"))
        return any(b["id"] == focused and b.get("live")
                   for s in daemon["sessions"] for t in s["tabs"] for b in t["blocks"])
    until(ready, "GUI did not attach to the private daemon")
    window.ctl("size", str(WIDTH), str(HEIGHT), "1")
    window.ctl("reduce-motion", "on")
    window.ensure_panel()


def screenshot(window):
    shot = window.ctl("shot", "avatar")
    return Bitmap(window.root, Path(shot["png"]))


def face_rect(window, face):
    nodes = window.nodes(face)
    assert len(nodes) == 1, (face, len(nodes))
    return nodes[0]["rect"]


def in_view(rect, height):
    return 70 < rect[1] < height - rect[3] - 35


def reveal_face(window, face, height):
    rect = face_rect(window, face)
    if not in_view(rect, height):
        x, y, w, _ = rect
        window.ctl("move", str(round(x + w / 2)), str(round(height / 2)))
        window.ctl("wheel", "0", str(round(y - height / 2)))
        window.ctl("move", str(WIDTH // 2), str(round(height / 2)))
        window.ctl("wait", "220")
        rect = face_rect(window, face)
    assert in_view(rect, height), ("avatar not in viewport", face, rect)


def frame_patch(window, face):
    rect = face_rect(window, face)
    image = screenshot(window)
    return image.patch(rect, image.width / WIDTH)


def active(window, name, assets):
    face = selector(name, ".working")
    until(lambda: window.nodes(face), "private chat did not register as a working Bot")
    frames = ".tb-row .tb-av-wrap.working .tb-av-stage .sf-img-frame"
    until(lambda: len(window.nodes(frames)) == 3, "base and both working photos were not decoded")
    reveal_face(window, face, window.ctl("state")["viewport"][1])
    scores = []
    seen = set()
    window.ctl("reduce-motion", "off")
    start = time.monotonic()
    try:
        def sample():
            patch = frame_patch(window, face)
            a, b = (distance(patch, assets[f"work-{n}"]) for n in (1, 2))
            scores.append((round(a, 2), round(b, 2)))
            assert min(a, b) < .7, ("working avatar fell back to text or wrong pixels", scores)
            if abs(a - b) > .04:
                seen.add(1 if a < b else 2)
            return len(seen) == 2 and time.monotonic() - start >= 2.4
        try:
            until(sample, "both working PNGs were not seen in the native animation", seconds=4)
        except AssertionError as e:
            raise AssertionError(str(e), scores) from e
    finally:
        window.ctl("reduce-motion", "on")
    print(f"working Bot: both real image frames painted across {len(scores)} samples, throughout a full cycle",
          flush=True)


def offline(window, expected, phase, reference=None):
    faces = {name: selector(name, ".offline") for name in expected}
    ready = window.nodes(".tb-row .tb-av-wrap.offline .tb-av-stage :is(.sf-img-frame, .av-face img)")
    assert len(ready) == len(expected), (phase, "decoded portraits", len(ready), len(expected))
    height = window.ctl("state")["viewport"][1]
    patches = {}
    pending = set(faces)
    while pending:
        reveal_face(window, min(faces[name] for name in pending), height)
        rects = {name: face_rect(window, faces[name]) for name in sorted(pending)}
        image = screenshot(window)
        for name, rect in rects.items():
            if in_view(rect, height):
                patches[name] = image.patch(rect, image.width / WIDTH)
                pending.remove(name)
    if reference is None:
        # A 28 px native mipmapped thumbnail is not a byte-for-byte resize.
        reference = {name: assets["avatar"] for name, assets in expected.items()}
        limit = .7
    else:
        limit = .15
    worst = max(distance(patch, reference[name]) for name, patch in patches.items())
    assert worst < limit, (phase, "wrong static avatar pixels", round(worst, 2))
    print(f"{phase}: {len(patches)}/{len(expected)} offline avatars (min correlation {1 - worst:.2f})", flush=True)
    return patches


def desktop(source, plugin):
    with tempfile.TemporaryDirectory(prefix="tb-avatars-", dir="/tmp") as tmp:
        root = Path(tmp).resolve()
        expected = stage_real_bots(root, source)
        window = Window(root, plugin)
        profile = root / "local.sb"
        private = (Path.home() / "Library/Caches/Tern", Path.home() / "Library/Application Support/Tern",
                   Path.home() / ".config/tern")
        def paths_rule(access, paths):
            filters = " ".join(f"(subpath {json.dumps(str(p), ensure_ascii=False)})" for p in paths)
            return f"(deny {access} {filters})\n"
        profile.write_text('(version 1)\n(allow default)\n(deny network*)\n'
                           '(allow network* (local unix-socket) (remote unix-socket))\n'
                           '(deny process-exec (literal "/usr/bin/git"))\n'
                           + paths_rule("file-read* file-write*", private)
                           + paths_rule("file-write*", (source, plugin)))
        window.argv = ["/usr/bin/sandbox-exec", "-f", profile, BINARY]
        window.env.update(TMPDIR=str(root), XDG_CACHE_HOME=str(root / "xdg-cache"))
        daemon = Path(window.env["TERN_DAEMON_SOCKET"])
        gui = ("--control", window.control, "--out", root, "--dir", root)
        shell = ("--", "/bin/bash", "--noprofile", "--norc")
        with native_process(window, daemon, "daemon", "--socket", daemon):
            window.run("new", "session", "offline", "--cwd", root, *shell)
            window.run("new", "session", "other", "--cwd", root, *shell)
            with native_process(window, window.control, *gui) as desktop_process:
                attach(window)
                reference = offline(window, expected, "cold desktop with pre-existing disk cache")
                window.ctl("session", "switch", "offline")
                window.ensure_panel()
                offline(window, expected, "second daemon session", reference)
                window.run("plugin", "reload", "tern-bots", "--json")
                window.ensure_panel()
                offline(window, expected, "plugin hot reload", reference)
                window.ctl("quit")
                desktop_process.wait(timeout=5)
            with native_process(window, window.control, *gui) as desktop_process:
                attach(window)
                offline(window, expected, "new desktop attached to existing daemon", reference)
                name, assets = max(expected.items(), key=lambda item: distance(
                    item[1]["work-1"], item[1]["work-2"]))
                chat = json.dumps({"id": "qa-chat", "mode": "inline", "chat": True, "title": "Avatar QA"})
                script = ("printf '\\033_tsp;o;%s\\033\\\\' \"$1\"; "
                          "while [ ! -f \"$2\" ]; do printf '\\033]7501;state=working\\007'; sleep .2; done")
                stop = root / "stop-chat"
                window.run("new", "session", "active", "--cwd", root / "bots" / name, *shell,
                           "-c", script, "avatar-qa", chat, stop)
                window.ctl("session", "switch", "active")
                window.ensure_panel()
                active(window, name, assets)
                stop.touch()
                until(lambda: window.nodes(selector(name, ".exited")) or window.nodes(selector(name, ".offline")),
                      "private Bot did not leave working state")
                window.ctl("session", "switch", "offline")
                window.ensure_panel()
                offline(window, expected, "working Bot back in offline session", reference)
                window.ctl("quit")
                desktop_process.wait(timeout=5)


if __name__ == "__main__":
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--bots-dir", type=Path, help="read-only real Bot fixtures for the native desktop regression")
    args.add_argument("--plugin", type=Path, default=REPO, help="plugin root for native before/after comparisons")
    options = args.parse_args()
    if options.bots_dir:
        desktop(options.bots_dir.resolve(strict=True), options.plugin.resolve(strict=True))
    else:
        synthetic()
