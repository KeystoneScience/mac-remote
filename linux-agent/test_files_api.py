"""Exercise file exchange entirely inside a temporary home directory."""
import base64
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import files_api


class FileExchangeTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "MacRemote Files"
        root = patch.object(files_api, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)

    def request(self, action, **body):
        return files_api.handle("POST", "/linux/files/" + action, {}, body)

    def test_round_trip(self):
        self.assertIsNone(files_api.handle("GET", "/linux/files/upload", {}, {}))
        self.assertIsNone(files_api.handle("POST", "/linux/other", {}, {}))
        self.assertEqual(self.request("list"), {"entries": [], "truncated": False})
        self.assertEqual(self.root.stat().st_mode & 0o777, 0o700)
        name = "résumé #1 + artwork.bin"
        data = bytes(range(256))
        path = ["Output & Reports"]
        self.request("mkdir", name=path[0])
        self.request("upload", path=path, name=name, data=base64.urlsafe_b64encode(data).decode())
        output = self.root / path[0] / name
        self.assertEqual(output.stat().st_mode & 0o777, 0o600)
        self.assertEqual(output.read_bytes(), data)
        item, = self.request("list", path=path)["entries"]
        self.assertEqual(item["name"], name)
        self.assertEqual(item["size"], len(data))
        self.assertEqual(base64.b64decode(self.request("download", path=path, name=name)["data"]), data)
        with self.assertRaisesRegex(ValueError, "already in use"):
            self.request("upload", path=path, name=name, data="")
        self.assertEqual(output.read_bytes(), data)

    def test_private_and_invalid_paths(self):
        self.request("list")
        for name in (".hidden", "id_ed25519", "token", "certificate.PEM", "my.env", "line\nbreak"):
            (self.root / name).touch()
        self.assertEqual(self.request("list")["entries"], [])
        for name in ("", "..", "/tmp", "a/b", "a\\b", ".hidden", "token", "certificate.pem", "x\0y",
                     "\ud800", "a" * 256, "a\u202eb", 123, None):
            for action in ("mkdir", "upload", "download"):
                with self.assertRaises(ValueError):
                    self.request(action, name=name, data="")
            with self.assertRaises(ValueError):
                self.request("list", path=[name])
        for path in ("/", 42, [".", ".."], ["folder"] * 33):
            with self.assertRaises(ValueError):
                self.request("list", path=path)

    def test_special_files_are_never_shared(self):
        self.request("list")
        external = self.root.parent / "other.txt"
        external.write_bytes(b"other")
        os.symlink(external, self.root / "alias")
        os.symlink(external.parent, self.root / "subfolder")
        os.link(external, self.root / "hardlink")
        os.mkfifo(self.root / "pipe")
        self.assertEqual(self.request("list")["entries"], [])
        for name in ("alias", "hardlink", "pipe", "subfolder"):
            with self.assertRaises(ValueError):
                self.request("download", name=name)
            with self.assertRaises(ValueError):
                self.request("upload", name=name, data="")
        with self.assertRaises(ValueError):
            self.request("list", path=["subfolder"])
        with self.assertRaises(ValueError):
            self.request("upload", path=["subfolder"], name="escape", data="")
        self.assertFalse((external.parent / "escape").exists())
        self.assertEqual(external.read_bytes(), b"other")

    def test_redirected_root_refused(self):
        os.symlink(self.root.parent, self.root)
        with self.assertRaises(ValueError):
            self.request("list")

    def test_limits(self):
        with patch.object(files_api, "MAX_BYTES", 2), patch.object(files_api, "MAX_ENTRIES", 1):
            self.request("upload", name="ok", data="YWI=")
            for data in ("YWJj", "broken", "****", "é", None):
                with self.assertRaises(ValueError):
                    self.request("upload", name="bad", data=data)
            self.assertFalse((self.root / "bad").exists())
            (self.root / "large").write_bytes(b"abc")
            with self.assertRaises(ValueError):
                self.request("download", name="large")
            self.assertTrue(self.request("list")["truncated"])

    def test_concurrent_uploads_do_not_overwrite(self):
        def save(data):
            try:
                self.request("upload", name="same", data=base64.b64encode(data).decode())
                return data
            except ValueError:
                return None
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(save, [bytes([i]) for i in range(16)]))
        winner, = [data for data in results if data is not None]
        self.assertEqual((self.root / "same").read_bytes(), winner)
        self.assertEqual(list(self.root.iterdir()), [self.root / "same"])
