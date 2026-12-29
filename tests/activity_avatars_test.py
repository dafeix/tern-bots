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


def read_cache(output):
    return json.loads(output.read_bytes())


def read_pixels(output):
    return read_cache(output)["pixels"]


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
            self.assertEqual(avatars.prepare(root / "bots", output), (1, 1, 0))
            self.assertEqual(stat.S_IMODE(output.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(output.parent.stat().st_mode), 0o700)
            rgba = bytes.fromhex(read_pixels(output)[bot.name])
            self.assertEqual(len(rgba), 42 * 42 * 4)

            def pixel(x, y):
                offset = (42 * y + x) * 4
                return tuple(rgba[offset:offset + 4])

            self.assertEqual(pixel(3, 8), (50, 60, 180, 255))
            self.assertEqual(pixel(38, 8), (50, 60, 180, 255))
            for actual, expected in zip(pixel(21, 34), (60, 180, 50, 128)):
                self.assertLessEqual(abs(actual - expected), 1)
            with output.open("rb") as before:
                old = before.read()
                custom.unlink()
                self.assertEqual(avatars.prepare(root / "bots", output), (1, 1, 0))
                before.seek(0)
                self.assertEqual(before.read(), old, "existing reader saw a partial replacement")
            self.assertEqual(read_pixels(output), {bot.name: "d23c50ff" * 1764})
            self.assertEqual(default.read_bytes(), first)
            default.unlink()
            self.assertEqual(avatars.prepare(root / "bots", output), (0, 1, 0))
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
            self.assertEqual(avatars.prepare(root / "bots", output), (1, len(names), 0))
            self.assertEqual(read_pixels(output), {"valid": "0a141eff" * 1764})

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

    def test_expression_frames_ten_bots_and_unsafe_frame_fallback(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bots_dir = root / "bots"
            outsider = root / "outsider.png"
            outsider.write_bytes(png((1, 2, 3, 255)))
            frame_bytes = {
                expr: png((idx * 20, 90, 150, 255))
                for idx, expr in enumerate(avatars.EXPRESSION_FRAMES)
            }
            for i in range(10):
                bot = bots_dir / f"bot-{i:02d}"
                expr_dir = bot / "avatars"
                expr_dir.mkdir(parents=True)
                (bot / "SOUL.md").touch()
                (bot / "avatar.png").write_bytes(png((200, 100, i * 20, 255)))
                for expr, data in frame_bytes.items():
                    (expr_dir / f"{expr}.png").write_bytes(data)
            # Bot with unsafe/broken/unknown expression frames falls back cleanly.
            unsafe = bots_dir / "unsafe"
            unsafe_dir = unsafe / "avatars"
            unsafe_dir.mkdir(parents=True)
            (unsafe / "SOUL.md").touch()
            (unsafe / "avatar.png").write_bytes(png((10, 20, 30, 255)))
            (unsafe_dir / "blink.png").symlink_to(outsider)
            (unsafe_dir / "work-1.png").write_bytes(avatars.PNG + b"broken")
            (unsafe_dir / "work-2.png").write_text('<svg xmlns="http://www.w3.org/2000/svg"/>')
            (unsafe_dir / "unknown.png").write_bytes(outsider.read_bytes())
            # Bot whose avatars/ directory itself is a symlink is ignored for frames.
            linked_dir_bot = bots_dir / "linked-dir"
            linked_dir_bot.mkdir(parents=True)
            (linked_dir_bot / "SOUL.md").touch()
            (linked_dir_bot / "avatar.png").write_bytes(png((30, 40, 50, 255)))
            real_frames = root / "real-frames"
            real_frames.mkdir()
            (real_frames / "blink.png").write_bytes(outsider.read_bytes())
            (linked_dir_bot / "avatars").symlink_to(real_frames, target_is_directory=True)

            output = root / avatars.PIXEL_FILE
            images, members, frame_count = avatars.prepare(bots_dir, output)
            self.assertEqual((images, members, frame_count), (12, 12, 90))
            self.assertLessEqual(output.stat().st_size, avatars.MAX_OUTPUT)
            cache = read_cache(output)
            self.assertEqual(len(cache["pixels"]), 12)
            self.assertEqual(len(cache["frames"]), 10)
            for i in range(10):
                entry = cache["frames"][f"bot-{i:02d}"]
                self.assertEqual(set(entry.keys()), set(avatars.EXPRESSION_FRAMES))
                for expr, hex_val in entry.items():
                    self.assertEqual(len(hex_val), 42 * 42 * 8)
            self.assertNotIn("unsafe", cache["frames"])
            self.assertNotIn("linked-dir", cache["frames"])
            self.assertIn("unsafe", cache["pixels"])
            self.assertIn("linked-dir", cache["pixels"])

    def test_preserves_42x42_high_frequency_detail(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot = root / "bots" / "detail"
            bot.mkdir(parents=True)
            (bot / "SOUL.md").touch()
            # 42x42 1px alternating red/green vertical stripes would collapse if downsampled to 30x30.
            (bot / "avatar.png").write_bytes(
                png(lambda x, _y: (255, 0, 0, 255) if x % 2 == 0 else (0, 255, 0, 255), width=42, height=42)
            )
            output = root / avatars.PIXEL_FILE
            self.assertEqual(avatars.prepare(root / "bots", output), (1, 1, 0))
            rgba = bytes.fromhex(read_pixels(output)["detail"])
            self.assertEqual(len(rgba), 42 * 42 * 4)
            # Check center row alternates cleanly between red-dominant and green-dominant pixels.
            for x in range(42):
                offset = (42 * 21 + x) * 4
                r, g, b, a = rgba[offset:offset + 4]
                self.assertEqual(a, 255)
                if x % 2 == 0:
                    self.assertGreater(r, 200)
                    self.assertLess(g, 55)
                else:
                    self.assertGreater(g, 200)
                    self.assertLess(r, 55)
                self.assertLess(b, 55)


if __name__ == "__main__":
    unittest.main()
