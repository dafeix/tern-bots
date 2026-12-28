"""Exercise the local avatar generator with real macOS image decoding."""

import importlib.util
import json
from pathlib import Path
import stat
import struct
import sys
import tempfile
import unittest
import zlib

REPO = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("prepare_avatars", REPO / "scripts/prepare-activity-avatars.py")
avatars = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(avatars)


def png(rgba, width=120, height=90):
    def chunk(kind, data):
        payload = kind + data
        return struct.pack(">I", len(data)) + payload + struct.pack(">I", zlib.crc32(payload))

    if callable(rgba):
        rows = b"".join(b"\0" + b"".join(bytes(rgba(x, y)) for x in range(width)) for y in range(height))
    else:
        rows = (b"\0" + bytes(rgba) * width) * height
    return (avatars.PNG + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def read_pixels(output):
    return json.loads(output.read_bytes())["pixels"]


@unittest.skipUnless(sys.platform == "darwin", "macOS ImageIO is required")
class AvatarCacheTests(unittest.TestCase):
    def test_center_crop_row_order_alpha_and_replacement(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot = root / "bots" / '名\t"'
            bot.mkdir(parents=True)
            (bot / "SOUL.md").touch()
            default = bot / "avatar.png"
            first = png((210, 60, 80, 255))
            default.write_bytes(first)
            (bot / "bot.json").write_text("broken config", encoding="utf-8")
            (bot / ".bot.json.next").write_text(json.dumps({"avatarFile": "custom.PNG"}), encoding="utf-8")
            custom = bot / "custom.PNG"

            def photo(x, y):
                if x < 15 or x >= 105:
                    return (255, 255, 255, 255)
                return (50, 60, 180, 255) if y < 45 else (60, 180, 50, 128)

            custom.write_bytes(png(photo))
            output = root / avatars.PIXEL_FILE
            self.assertEqual(avatars.prepare(root / "bots", output), (1, 1))
            self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(output.parent.stat().st_mode), 0o700)
            rgba = bytes.fromhex(read_pixels(output)[bot.name])
            self.assertEqual(len(rgba), 30 * 30 * 4)

            def pixel(x, y):
                offset = (30 * y + x) * 4
                return tuple(rgba[offset:offset + 4])

            self.assertEqual(pixel(2, 6), (50, 60, 180, 255))
            self.assertEqual(pixel(27, 6), (50, 60, 180, 255))
            for actual, expected in zip(pixel(15, 24), (60, 180, 50, 128)):
                self.assertLessEqual(abs(actual - expected), 1)
            with output.open("rb") as before:
                old = before.read()
                custom.unlink()
                self.assertEqual(avatars.prepare(root / "bots", output), (1, 1))
                before.seek(0)
                self.assertEqual(before.read(), old, "existing reader saw a partial replacement")
            self.assertEqual(read_pixels(output), {bot.name: "d23c50ff" * 900})
            self.assertEqual(default.read_bytes(), first)
            default.unlink()
            self.assertEqual(avatars.prepare(root / "bots", output), (0, 1))
            self.assertEqual(read_pixels(output), {})

    def test_unsafe_and_invisible_images_are_absent(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "outsider.png"
            source.write_bytes(png((10, 20, 30, 255)))
            names = ("broken", "dimensions", "fifo", "linked", "oversize", "transparent", "traversal", "valid", "wrong-type")
            for name in names:
                bot = root / "bots" / name
                bot.mkdir(parents=True)
                (bot / "SOUL.md").touch()
                file = bot / "avatar.png"
                if name == "linked":
                    file.symlink_to(source)
                elif name == "fifo":
                    import os
                    os.mkfifo(file)
                elif name == "traversal":
                    (bot / "bot.json").write_text('{"avatarFile":"../../outsider.png"}')
                elif name == "broken":
                    file.write_bytes(avatars.PNG + b"broken")
                elif name == "dimensions":
                    file.write_bytes(png((10, 20, 30, 255), width=4097, height=1))
                elif name == "oversize":
                    with file.open("wb") as handle:
                        handle.truncate(avatars.MAX_INPUT + 1)
                elif name == "transparent":
                    file.write_bytes(png((20, 30, 40, 0)))
                elif name == "wrong-type":
                    file.write_text('<svg xmlns="http://www.w3.org/2000/svg"/>')
                else:
                    file.write_bytes(source.read_bytes())
            (root / "bots" / "alias").symlink_to(root / "bots" / "valid", target_is_directory=True)
            output = root / avatars.PIXEL_FILE
            self.assertEqual(avatars.prepare(root / "bots", output), (1, len(names)))
            self.assertEqual(read_pixels(output), {"valid": "0a141eff" * 900})

    def test_rejects_nonprivate_or_linked_cache_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / avatars.PIXEL_FILE
            other = root / "other"
            other.mkdir(mode=0o700)
            output.parent.parent.mkdir(parents=True)
            output.parent.symlink_to(other, target_is_directory=True)
            with self.assertRaises(ValueError):
                avatars.prepare(root / "bots", output)
            self.assertEqual(list(other.iterdir()), [])
            output.parent.unlink()
            output.parent.mkdir(mode=0o755)
            output.parent.chmod(0o755)
            with self.assertRaises(ValueError):
                avatars.prepare(root / "bots", output)
            self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
