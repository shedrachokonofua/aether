#!/usr/bin/env python3
"""Render the Apprise notification messages the way production builds them.

OpenTofu renders the real contact point template. amtool then executes each
resulting `message` with the Go notification template engine.

Needs tofu, amtool and yq on PATH:
  sh scripts/ci-nix-run.sh python3 opentofu prometheus-alertmanager yq-go -- \
    python3 scripts/test-grafana-notification-bodies.py
"""

import base64
import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

TEMPLATE = (
    Path(__file__).resolve().parents[1]
    / "tofu/k8s-platform/grafana_assets/alerting/contact-points.yml.tftpl"
)
TEMPLATE_VARS = {
    "cicada_grafana_webhook_enabled": True,
    "cicada_grafana_webhook_url": "http://cicada.invalid",
    "cicada_grafana_webhook_secret": "dummy",
    "inquest_v2_webhook_enabled": False,
    "inquest_v2_webhook_url": "http://inquest.invalid",
    "inquest_grafana_hmac_secret": "",
    "inquest_webhook_key": "dummy",
    "uptime_kuma_deadman_push_token": "dummy",
}
# Receiver uid -> value of the Apprise `tags` query parameter.
APPRISE_RECEIVERS = {
    "apprise-critical": "critical",
    "apprise-standard": "standard",
    "apprise-security": "security",
    "apprise-digest": "quiet",
}
MAX_BYTES = 4095


def run(*command, stdin=None):
    done = subprocess.run(command, input=stdin, capture_output=True, text=True, timeout=60)
    if done.returncode != 0:
        raise AssertionError(f"{command[0]} failed ({done.returncode}): {done.stderr}")
    return done.stdout


def alert(status, name, summary=None):
    return {
        "status": status,
        "labels": {"alertname": name},
        "annotations": {} if summary is None else {"summary": summary},
    }


def alerts(status, count):
    return [alert(status, f"{status}-{i}", f"summary {i}") for i in range(count)]


def lines(status, count):
    """The message lines expected for the first `count` alerts from `alerts`."""
    return [f"- [{status}] {status}-{i}: summary {i}" for i in range(count)]


class NotificationBodies(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        missing = [tool for tool in ("tofu", "amtool", "yq") if not shutil.which(tool)]
        if missing:
            raise AssertionError(f"required tools not on PATH: {', '.join(missing)}")

        workdir = tempfile.TemporaryDirectory()
        cls.addClassCleanup(workdir.cleanup)
        cls.data_file = Path(workdir.name) / "data.json"
        # amtool demands a template file even though the message is inline.
        cls.empty_template = Path(workdir.name) / "empty.tmpl"
        cls.empty_template.touch()

        # base64 keeps the console from re-quoting the multi-line result.
        expression = (
            f"base64encode(templatefile({json.dumps(str(TEMPLATE))}, "
            f"{json.dumps(TEMPLATE_VARS)}))\n"
        )
        encoded = json.loads(run("tofu", f"-chdir={workdir.name}", "console", stdin=expression))
        document = base64.b64decode(encoded).decode()
        provisioning = json.loads(run("yq", "-o=json", "explode(.)", stdin=document))
        cls.receivers = {
            receiver["uid"]: receiver
            for point in provisioning["contactPoints"]
            for receiver in point["receivers"]
        }

    def render(self, group):
        """Return the message all Apprise receivers send for this alert group."""
        self.data_file.write_text(json.dumps({"alerts": group}))
        messages = {self.receivers[uid]["settings"]["message"] for uid in APPRISE_RECEIVERS}
        self.assertEqual(len(messages), 1, "Apprise receivers must share one message")
        rendered = run(
            "amtool", "template", "render",
            f"--template.glob={self.empty_template}",
            f"--template.text={messages.pop()}",
            f"--template.data={self.data_file}",
        )
        self.assertLessEqual(len(rendered.encode()), MAX_BYTES)
        return rendered.rstrip("\n").split("\n")

    def test_webhook_delivery_settings(self):
        for uid, tag in APPRISE_RECEIVERS.items():
            with self.subTest(uid):
                receiver = self.receivers[uid]
                settings = receiver["settings"]
                self.assertEqual(
                    settings["url"],
                    f"https://apprise.home.shdr.ch/notify/aether?tags={tag}&:message=body",
                )
                self.assertEqual(settings["httpMethod"], "POST")
                self.assertNotIn("title", settings)
                self.assertIs(receiver["disableResolveMessage"], False)
                # Grafana expands `$` in provisioning values before templating.
                self.assertNotIn("$", settings["message"])

    def test_fewer_than_the_limits_without_resolved(self):
        self.assertEqual(
            self.render(alerts("firing", 3)),
            ["3 firing, 0 resolved", *lines("firing", 3)],
        )

    def test_exactly_the_limits(self):
        self.assertEqual(
            self.render(alerts("firing", 6) + alerts("resolved", 2)),
            ["6 firing, 2 resolved", *lines("firing", 6), *lines("resolved", 2)],
        )

    def test_one_above_the_limits(self):
        self.assertEqual(
            self.render(alerts("firing", 7) + alerts("resolved", 3)),
            [
                "7 firing, 3 resolved",
                *lines("firing", 6), "+1 more firing",
                *lines("resolved", 2), "+1 more resolved",
            ],
        )

    def test_large_firing_group(self):
        self.assertEqual(
            self.render(alerts("firing", 100)),
            ["100 firing, 0 resolved", *lines("firing", 6), "+94 more firing"],
        )

    def test_many_resolved_alerts_do_not_take_firing_slots(self):
        self.assertEqual(
            self.render(alerts("resolved", 50) + alerts("firing", 8)),
            [
                "8 firing, 50 resolved",
                *lines("firing", 6), "+2 more firing",
                *lines("resolved", 2), "+48 more resolved",
            ],
        )

    def test_resolved_only(self):
        self.assertEqual(
            self.render(alerts("resolved", 5)),
            ["0 firing, 5 resolved", *lines("resolved", 2), "+3 more resolved"],
        )

    def test_missing_summary_leaves_the_name_alone(self):
        self.assertEqual(
            self.render([alert("firing", "NodeDown"), alert("resolved", "DiskFull")]),
            ["1 firing, 1 resolved", "- [firing] NodeDown", "- [resolved] DiskFull"],
        )

    def test_long_multibyte_text_is_cut_by_characters(self):
        # Every name and summary is made of 4-byte characters: the worst case.
        name, summary = "\U0001f525" * 200, "\U0001f4a5" * 500
        group = [alert(status, name, summary) for status in ("firing", "resolved") for _ in range(1000)]
        cut = f"{name[:40]}: {summary[:70]}"
        self.assertEqual(
            self.render(group),
            [
                "1000 firing, 1000 resolved",
                *[f"- [firing] {cut}"] * 6, "+994 more firing",
                *[f"- [resolved] {cut}"] * 2, "+998 more resolved",
            ],
        )


if __name__ == "__main__":
    unittest.main()
