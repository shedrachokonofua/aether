"""Offline checks for the profile converter, 0.167.0 image pin, and publication boundary."""

import contextlib
import io
import json
from pathlib import Path
import re
import runpy
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
pilot = runpy.run_path(str(Path(__file__).with_name("profile-kubelet.py")))


def sample_otlp_profile(include_mapping_table=True):
    # Index zero in each OTLP dictionary table is reserved for the empty entry.
    profiles = [
        {"sampleType": {"typeStrindex": 1, "unitStrindex": 2}, "samples": [
            {"stackIndex": 1, "values": ["750000000"]}, {"stackIndex": 2, "values": ["250000000"]},
        ]},
        {"sampleType": {"typeStrindex": 5, "unitStrindex": 6},
         "samples": [{"stackIndex": 2, "values": ["100"]}]},
    ]
    resource = {"resource": {}, "scopeProfiles": [{"profiles": profiles}]}
    dictionary = {
        "stringTable": ["", "cpu", "nanoseconds", "caller", "child", "samples", "count"],
        "linkTable": [{}], "attributeTable": [{}],
        "functionTable": [{}, {"nameStrindex": 3}, {"nameStrindex": 4}],
        "locationTable": [{}, {"lines": [{"functionIndex": 1}]}, {"lines": [{"functionIndex": 2}]}],
        "stackTable": [{}, {"locationIndices": [2, 1, 1]}, {"locationIndices": [1]}],
    }
    if include_mapping_table:
        dictionary["mappingTable"] = [{}]
    return {"resourceProfiles": [resource], "dictionary": dictionary}


class ProfileTest(unittest.TestCase):
    def test_cpu_only_with_reserved_indices_and_recursive_calls(self):
        data = sample_otlp_profile()
        resource = data["resourceProfiles"][0]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            pilot["summarize"](data, "talos-mouse")
        self.assertIn("1.00 CPU seconds", output.getvalue())
        self.assertIn("100.0%  caller", output.getvalue())
        self.assertIn("75.0%  child", output.getvalue())
        attrs = {a["key"]: a["value"]["stringValue"] for a in resource["resource"]["attributes"]}
        self.assertEqual(attrs["service.name"], "kubelet")
        self.assertEqual(attrs["k8s.node.name"], "talos-mouse")

    def test_validate_otlp_profile_rejects_legacy_0166_without_mapping_table(self):
        pilot["validate_otlp_profile"](sample_otlp_profile(include_mapping_table=True))
        with self.assertRaisesRegex(ValueError, "mappingTable"):
            pilot["validate_otlp_profile"](sample_otlp_profile(include_mapping_table=False))

    def test_image_pin_is_0167_with_sha256_digest(self):
        image = (ROOT / "config/otel-collector-image.txt").read_text().strip()
        self.assertRegex(
            image,
            r"^docker\.io/otel/opentelemetry-collector-contrib:0\.167\.0@sha256:[0-9a-f]{64}$",
        )

    @patch("subprocess.check_output", return_value=b'{"partialSuccess":{"rejectedProfiles":"1"}}')
    def test_partial_rejection_fails(self, ssh):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "capture.json"
            path.write_text(json.dumps(sample_otlp_profile()))
            with self.assertRaisesRegex(RuntimeError, "rejected"):
                pilot["publish"](path, {"admin": "test", "ip": "localhost"})
        ssh.assert_called_once()

    @patch("subprocess.check_output", return_value=b"{}")
    def test_publish_accepts_valid_payload_and_uses_loopback_14318(self, ssh):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "capture.json"
            path.write_text(json.dumps(sample_otlp_profile()))
            with contextlib.redirect_stdout(io.StringIO()) as output:
                pilot["publish"](path, {"admin": "test", "ip": "localhost"})
        self.assertIn("otel_private.otel_profiles", output.getvalue())
        cmd = ssh.call_args[0][0]
        self.assertIn("http://127.0.0.1:14318/v1development/profiles", cmd[-1])

    @patch("subprocess.check_output")
    def test_publish_rejects_legacy_payload_before_ssh(self, ssh):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "legacy.json"
            path.write_text(json.dumps(sample_otlp_profile(include_mapping_table=False)))
            with self.assertRaisesRegex(ValueError, "mappingTable"):
                pilot["publish"](path, {"admin": "test", "ip": "localhost"})
        ssh.assert_not_called()

    @patch("subprocess.check_output", side_effect=[b'{"talos_mouse":{"name":"talos-mouse"}}', "wrong"])
    def test_wrong_context_never_captures(self, commands):
        with patch("sys.argv", ["profile-kubelet", "talos-mouse"]), contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                pilot["main"]()
        self.assertEqual(commands.call_count, 2)


if __name__ == "__main__":
    unittest.main()
