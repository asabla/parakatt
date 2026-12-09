"""A real failing subprocess must leave its completed observations available."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class WorkerTests(unittest.TestCase):
    def test_native_thread_flags_cannot_mislabel_runtime_defaults(self):
        for backend in ("burnmetal", "burnvulkan", "nemometal"):
            with self.subTest(backend=backend):
                result = subprocess.run(
                    [
                        sys.executable,
                        str(ROOT / "scripts/benchmark.py"),
                        "--backend",
                        backend,
                        "--binary",
                        "unused",
                        "--model",
                        "unused",
                        "--model-manifest",
                        "unused",
                        "--threads",
                        "4",
                        "--output",
                        "unused",
                    ],
                    cwd=ROOT,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )
                self.assertEqual(result.returncode, 2)
                self.assertIn("runtime thread policy", result.stderr)

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "POSIX worker resource accounting")
    def test_worker_reports_memory_and_preserves_observations_on_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            payload = b"verified local fixture and model bytes"
            (folder / "input").write_bytes(payload)
            checksum = hashlib.sha256(payload).hexdigest()
            (folder / "model.json").write_text(
                json.dumps(
                    dict(
                        repo="test",
                        revision="test",
                        files=[dict(name="input", size=len(payload), sha256=checksum)],
                    )
                )
            )
            (folder / "fixtures.json").write_text(
                json.dumps(
                    dict(
                        revision="test",
                        samples=[
                            dict(
                                id="one",
                                language="en_us",
                                path=str(folder / "input"),
                                reference="word",
                                sha256=checksum,
                            )
                        ],
                    )
                )
            )
            worker = folder / "worker"
            worker.write_text(
                f"#!{sys.executable}\n"
                + "import json,sys\n"
                + "print(json.dumps(dict(backend='cpu', load_secs=0)), flush=True)\n"
                + "sys.stdin.readline()\n"
                + "print(json.dumps(dict(backend='cpu', text='word', inference_secs=.1, audio_secs=1)), flush=True)\n"
                + "sys.stdin.readline()\n"
                + "sys.exit(2)\n"
            )
            worker.chmod(0o755)
            arguments = [
                sys.executable,
                str(ROOT / "scripts/benchmark.py"),
                "--binary",
                str(worker),
                "--model",
                str(folder),
                "--model-manifest",
                str(folder / "model.json"),
                "--fixtures",
                str(folder / "fixtures.json"),
                "--subset",
                "--cold-runs",
                "0",
                "--warm-runs",
                "2",
                "--output",
                str(folder / "result.v1"),
            ]
            result = subprocess.run(
                arguments,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((folder / "result.v1.json").exists())
            rows = [
                json.loads(line)
                for line in (folder / "result.v1.observations.jsonl").read_text().splitlines()
            ]
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["id"], "one")
            self.assertEqual(rows[0]["errors"], 0)

            worker.write_text(worker.read_text().replace("sys.exit(2)", "sys.exit(0)"))
            arguments[arguments.index("--warm-runs") + 1] = "1"
            result = subprocess.run(arguments, cwd=ROOT, capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads((folder / "result.v1.json").read_text())
            self.assertGreater(report["loads"][0]["peak_memory_bytes"], 0)
            self.assertTrue(report["os_build"])
            self.assertTrue(report["hardware"])

            # An old/custom worker must not silently ignore a frontend request.
            result = subprocess.run(
                arguments + ["--frontend", "upstream"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("did not confirm", result.stderr)
            worker.write_text(
                worker.read_text().replace("load_secs=0", "load_secs=0, frontend=sys.argv[6]")
            )
            result = subprocess.run(
                arguments + ["--frontend", "upstream"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads((folder / "result.v1.json").read_text())
            self.assertEqual(report["frontend"], "upstream")
            self.assertEqual(report["loads"][0]["frontend"], "upstream")

            settings = folder / "hotwords.json"
            settings.write_text(json.dumps(dict(enabled=True, phrases=["Fichte"], strength=1.5)))
            hotword_args = arguments + ["--frontend", "upstream", "--hotwords", str(settings)]
            result = subprocess.run(
                hotword_args, cwd=ROOT, capture_output=True, text=True, timeout=20
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("did not confirm the requested hotword settings", result.stderr)
            worker.write_text(
                worker.read_text().replace(
                    "frontend=sys.argv[6]",
                    "frontend=sys.argv[6], hotwords_enabled=True, hotword_count=1, hotword_strength=1.5",
                )
            )
            result = subprocess.run(
                hotword_args, cwd=ROOT, capture_output=True, text=True, timeout=20
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads((folder / "result.v1.json").read_text())
            self.assertEqual(
                report["hotword_settings_sha256"], hashlib.sha256(settings.read_bytes()).hexdigest()
            )

            # A multilingual Unified worker receives each fixture's language in
            # JSON, and must confirm its exact mode/prompt before timing.
            manifest = json.loads((folder / "model.json").read_text())
            manifest["provider_type"] = "unified"
            (folder / "model.json").write_text(json.dumps(manifest))
            worker.write_text(
                worker.read_text().replace("frontend=sys.argv[6]", "frontend='legacy'")
            )
            result = subprocess.run(
                arguments + ["--unified-language", "auto"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("did not confirm the requested decode mode", result.stderr)
            worker.write_text(
                f"#!{sys.executable}\n"
                + "import json,sys\n"
                + "print(json.dumps(dict(backend='cpu', load_secs=0, decode_mode=sys.argv[4], language_prompt=sys.argv[5])), flush=True)\n"
                + "value=json.loads(sys.stdin.readline()); assert value['language']=='en_us'\n"
                + "print(json.dumps(dict(backend='cpu', text='word', inference_secs=.1, audio_secs=1)), flush=True)\n"
                + "sys.stdin.readline()\n"
            )
            result = subprocess.run(
                arguments + ["--unified-language", "auto"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads((folder / "result.v1.json").read_text())
            self.assertEqual(report["loads"][0]["language_prompt"], "auto")
            self.assertEqual(report["loads"][0]["decode_mode"], "offline")
            self.assertFalse(report["streaming"])


if __name__ == "__main__":
    unittest.main()
