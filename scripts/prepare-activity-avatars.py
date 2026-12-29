#!/usr/bin/env python3
"""Generate the native activity rail's private local pixel cache on macOS."""

import argparse
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

PIXEL_FILE = Path("Library/Application Support/Tern Bots Local/activity-pixels-v1.json")
RASTER_EXTENSIONS = {".png", ".jpg", ".jpeg", ".gif", ".webp"}
DEFAULTS = ("avatar.png", "avatar.jpg", "avatar.jpeg", "avatar.webp", "avatar.gif", "avatar.svg")
PNG = b"\x89PNG\r\n\x1a\n"
MAX_INPUT = 2 * 1024 * 1024
MAX_IMAGES = 32
MAX_FRAMES = 256
MAX_OUTPUT = 6 * 1024 * 1024
EXPRESSION_FRAMES = ("blink", "work-1", "work-2", "wait-1", "wait-2", "done-1", "done-2", "talk", "error")
HELPER = Path(__file__).with_name("activity-avatar-pixels.swift")


def read_regular(path, limit):
    """Do not follow links or block on special files; read at most limit + 1."""
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as file:
        info = os.fstat(file.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            raise ValueError("not a bounded regular file")
        data = file.read(limit + 1)
        if len(data) > limit:
            raise ValueError("file exceeds size limit")
        return data


def configured_avatar(bot):
    for filename in ("bot.json", ".bot.json.next"):
        try:
            config = json.loads(read_regular(bot / filename, 64 * 1024))
        except (OSError, ValueError, RecursionError):
            continue
        if isinstance(config, dict):
            name = config.get("avatarFile")
            if (isinstance(name, str) and name and not any(c in name for c in "/\\\0\r\n")
                    and Path(name).suffix.lower() in RASTER_EXTENSIONS | {".svg"}):
                return name
            break
    return None


def avatar_source(bot):
    for name in (configured_avatar(bot), *DEFAULTS):
        if name is not None:
            file = bot / name
            try:
                file.lstat()
            except FileNotFoundError:
                continue
            return file
    return None


def expression_sources(bot):
    avatars_dir = bot / "avatars"
    try:
        info = avatars_dir.lstat()
    except FileNotFoundError:
        return []
    if not stat.S_ISDIR(info.st_mode):
        return []
    found = []
    for expr in EXPRESSION_FRAMES:
        file = avatars_dir / f"{expr}.png"
        try:
            file.lstat()
        except FileNotFoundError:
            continue
        found.append((expr, file))
    return found


def supported_raster(data):
    return (data.startswith((PNG, b"\xff\xd8\xff", b"GIF87a", b"GIF89a"))
            or data.startswith(b"RIFF") and data[8:12] == b"WEBP")


def valid_bot(entry):
    name = entry.name
    return (entry.is_dir() and not entry.is_symlink() and not name.startswith(".") and name.strip(" \t\v\f")
            and not any(c in name for c in "/\\:\0\r\n") and (entry / "SOUL.md").is_file())


def decode(batch):
    proc = subprocess.run(("/usr/bin/swift", HELPER, *(file for _, file in batch)),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True, timeout=60)
    lines = proc.stdout.decode("ascii").splitlines()
    if len(lines) != len(batch):
        raise ValueError("unexpected ImageIO decoder reply")
    return {key: hexes for (key, _), hexes in zip(batch, lines) if hexes}


def prepare(bots, output):
    parent = output.parent
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = parent.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) & 0o077:
        raise ValueError("cache directory must be a real directory owned by you and private (chmod 700)")
    entries = sorted(entry for entry in bots.iterdir() if valid_bot(entry)) if bots.exists() else []
    pixels = {}
    frames = {}
    frame_count = 0
    with tempfile.TemporaryDirectory(dir=parent) as work:
        scratch = Path(work)
        batch = []
        frame_batch = []
        # Decode base avatars first so expression frames never starve another Bot's static avatar.
        for bot in entries:
            try:
                source = avatar_source(bot)
                if source is None or source.suffix.lower() not in RASTER_EXTENSIONS:
                    continue
                data = read_regular(source, MAX_INPUT)
            except (OSError, ValueError):
                continue
            if not supported_raster(data):
                continue
            file = scratch / f"b{len(batch)}"
            file.write_bytes(data)
            batch.append((bot.name, file))
            if len(batch) == MAX_IMAGES - len(pixels):
                pixels.update(decode(batch))
                batch.clear()
                if len(pixels) == MAX_IMAGES:
                    break
        if batch:
            pixels.update(decode(batch))
        queued_frames = 0
        for bot in entries:
            if queued_frames >= MAX_FRAMES:
                break
            for expr, source in expression_sources(bot):
                if queued_frames >= MAX_FRAMES:
                    break
                try:
                    data = read_regular(source, MAX_INPUT)
                except (OSError, ValueError):
                    continue
                if not supported_raster(data):
                    continue
                file = scratch / f"f{queued_frames}"
                file.write_bytes(data)
                frame_batch.append(((bot.name, expr), file))
                queued_frames += 1
        if frame_batch:
            decoded_frames = decode(frame_batch)
            for (bot_name, expr), hexes in decoded_frames.items():
                frames.setdefault(bot_name, {})[expr] = hexes
                frame_count += 1
        data_out = {"pixels": pixels}
        if frames:
            data_out["frames"] = frames
        payload = json.dumps(data_out, ensure_ascii=True, separators=(",", ":")).encode("ascii")
        if len(payload) > MAX_OUTPUT:
            raise ValueError("pixel cache exceeds size limit")
        # The temporary file and destination live on the same filesystem.
        fd, temp = tempfile.mkstemp(dir=scratch)
        with os.fdopen(fd, "wb") as file:
            file.write(payload)
        os.replace(temp, output)
    return len(pixels), len(entries), frame_count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bots-dir", type=Path, default=Path.home() / "bots", help="local Bot home (default: ~/bots)")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("this generator requires macOS ImageIO and Xcode Command Line Tools")
    try:
        images, members, frame_count = prepare(args.bots_dir.expanduser(), Path.home() / PIXEL_FILE)
    except subprocess.SubprocessError:
        parser.exit(1, "Pixel cache not changed: Swift/ImageIO failed; check xcode-select and Xcode Command Line Tools.\n")
    except (OSError, ValueError) as error:
        parser.exit(1, f"Pixel cache not changed: {error}\n")
    print(f"Window-local cache: {images} avatars, {frame_count} frames, {members - images} fallbacks.")


if __name__ == "__main__":
    main()
