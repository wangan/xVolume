"""Signing policy tests. These do not prove OS profile acceptance or loading."""
import copy
import datetime
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

SCRIPTS_DIR = Path(__file__).parents[1]
spec = importlib.util.spec_from_file_location("driverkit_standalone", SCRIPTS_DIR / "build-driverkit-standalone.py")
standalone = importlib.util.module_from_spec(spec)
spec.loader.exec_module(standalone)

bench_spec = importlib.util.spec_from_file_location("generate_read_bench_tables", SCRIPTS_DIR / "generate-read-bench-tables.py")
bench_tables = importlib.util.module_from_spec(bench_spec)
bench_spec.loader.exec_module(bench_tables)


class DriverKitStandaloneSigningPolicyTests(unittest.TestCase):
    def setUp(self):
        self.team = "TEAM123456"
        self.cert = b"test fixture, not a certificate"
        self.pin = hashlib.sha1(self.cert).hexdigest()
        self.required = ["com.apple.developer.driverkit", "com.apple.developer.driverkit.family.scsicontroller", standalone.ALLOW_ANY]
        self.value = {
            "TeamIdentifier": [self.team],
            "Platform": ["OSX"],
            "ExpirationDate": datetime.datetime.now() + datetime.timedelta(days=1),
            "ProvisionedDevices": ["fixture-mac"], "DeveloperCertificates": [self.cert],
            "Entitlements": {standalone.APP_KEY: self.team + "." + standalone.DEXT_ID,
                             standalone.TEAM_KEY: self.team, "get-task-allow": True,
                             **{key: True for key in self.required}},
        }

    def validate(self, value, bundle_id=standalone.DEXT_ID, required=None):
        def output(argv):
            if argv[0] == "/usr/bin/security":
                return plistlib.dumps(value)
            return json.dumps({"SPHardwareDataType": [{"provisioning_UDID": "fixture-mac"}]}).encode()
        with patch.object(standalone.subprocess, "check_output", side_effect=output):
            return standalone.profile(Path("fixture.profile"), bundle_id, self.team, self.pin,
                                      self.required if required is None else required)

    def test_exact_development_dext_profile(self):
        self.assertTrue(self.validate(self.value)[standalone.ALLOW_ANY])

    def test_profile_mismatches_fail_closed(self):
        mutations = [
            lambda p: p.update(TeamIdentifier=["0000000000"]),
            lambda p: p.update(ExpirationDate=datetime.datetime.now() - datetime.timedelta(days=1)),
            lambda p: p.update(ProvisionedDevices=["another-mac"]),
            lambda p: p.update(DeveloperCertificates=[b"different certificate"]),
            lambda p: p.update(Platform=["iOS"]),
            lambda p: p.update(ProvisionsAllDevices=True),
            lambda p: p["Entitlements"].update({standalone.APP_KEY: self.team + ".*"}),
            lambda p: p["Entitlements"].update({standalone.TEAM_KEY: "0000000000"}),
            lambda p: p["Entitlements"].update({"application-identifier": "another.team.app"}),
            lambda p: p["Entitlements"].update({"get-task-allow": False}),
            lambda p: p["Entitlements"].update({standalone.ALLOW_ANY: 1}),
            lambda p: p["Entitlements"].pop(standalone.ALLOW_ANY),
            lambda p: p["Entitlements"].update({standalone.USER_ACCESS: [standalone.DEXT_ID]}),
            lambda p: p["Entitlements"].update({"com.apple.developer.driverkit.communicates-with-drivers": True}),
        ]
        for index, mutate in enumerate(mutations):
            with self.subTest(case=index):
                value = copy.deepcopy(self.value)
                mutate(value)
                with self.assertRaises(ValueError):
                    self.validate(value)

    def test_allow_any_on_client_is_rejected(self):
        self.value["Entitlements"][standalone.APP_KEY] = self.team + "." + standalone.CLIENT_ID
        with self.assertRaisesRegex(ValueError, "dext-only"):
            self.validate(self.value, standalone.CLIENT_ID)

    def test_device_bound_macos_client_can_omit_debugging_entitlement(self):
        self.value["Entitlements"] = {
            standalone.APP_KEY: self.team + "." + standalone.CLIENT_ID, standalone.TEAM_KEY: self.team,
        }
        self.assertEqual(self.validate(self.value, standalone.CLIENT_ID, [])[standalone.APP_KEY],
                         self.team + "." + standalone.CLIENT_ID)

    def test_transfer_overrides_validation(self):
        standalone.validate_transfer_overrides(None, None, None)
        for seg in [512, 4096, 16384, 65536]:
            standalone.validate_transfer_overrides(seg, None, None)
        for align in [1, 2, 512, 4096, 16384]:
            standalone.validate_transfer_overrides(None, align, None)
        for seg_cnt in [1, 2, 16, 256]:
            standalone.validate_transfer_overrides(None, None, seg_cnt)
        for bad_seg in [0, 256, 1000, 66048, 131072]:
            with self.assertRaises(ValueError):
                standalone.validate_transfer_overrides(bad_seg, None)
        for bad_align in [0, 3, 6, 4095, 32768]:
            with self.assertRaises(ValueError):
                standalone.validate_transfer_overrides(None, bad_align)
        for bad_cnt in [0, -1, 257, 1024]:
            with self.assertRaises(ValueError):
                standalone.validate_transfer_overrides(None, None, bad_cnt)

    def test_effective_controller_byte_limit(self):
        self.assertIsNone(standalone.effective_controller_byte_limit(False, None))
        self.assertEqual(standalone.effective_controller_byte_limit(True, None), 4096)
        self.assertEqual(standalone.effective_controller_byte_limit(True, 8192), 8192)
        self.assertEqual(standalone.effective_controller_byte_limit(False, 4096), 4096)

    def test_allow_27_2_databuffer_cli_flag(self):
        with patch("sys.argv", [
            "build-driverkit-standalone.py",
            "--out", "/tmp/nonexistent-xvolume-test-out",
            "--team-id", self.team,
            "--developer-dir", "/Library/Developer/CommandLineTools",
            "--allow-27-2-databuffer",
        ]):
            with patch.object(Path, "exists", return_value=True):
                with self.assertRaises(SystemExit) as ctx:
                    standalone.main()
                self.assertEqual(ctx.exception.code, 2)


class ScriptSafetyAndHygieneTests(unittest.TestCase):
    def test_vm_restore_baseline_requires_vm_host_before_touching_live_vm(self):
        script = SCRIPTS_DIR / "vm-restore-baseline.sh"
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            base_dir = tmp_path / "base.utm"
            live_dir = tmp_path / "live.utm"
            base_dir.mkdir()
            live_dir.mkdir()
            sentinel = live_dir / "sentinel.txt"
            sentinel.write_text("keep-alive", encoding="utf-8")

            env = {k: v for k, v in os.environ.items() if k not in ("VM_HOST", "VM_UUID")}
            env.update({
                "BASE": str(base_dir),
                "LIVE": str(live_dir),
                "UTM": "/usr/bin/true",
            })
            # Missing VM_UUID must fail before touching LIVE.
            res_uuid = subprocess.run(
                ["/bin/bash", str(script)],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_uuid.returncode, 0)
            self.assertIn("VM_UUID", res_uuid.stderr)
            self.assertNotIn("== stopping VM", res_uuid.stdout)
            self.assertTrue(sentinel.exists(), "LIVE VM directory was modified before VM_UUID validation")

            # With VM_UUID set, missing VM_HOST must still fail before touching LIVE.
            env["VM_UUID"] = "00000000-0000-0000-0000-000000000001"
            res = subprocess.run(
                ["/bin/bash", str(script)],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("VM_HOST", res.stderr)
            self.assertNotIn("== stopping VM", res.stdout)
            self.assertTrue(sentinel.exists(), "LIVE VM directory was modified before VM_HOST validation")

    def test_vm_flush_probe_requires_vmpass_before_wiping_lun(self):
        script = SCRIPTS_DIR / "vm-flush-probe.sh"
        with tempfile.TemporaryDirectory() as tmp:
            env = {k: v for k, v in os.environ.items() if k != "VMPASS"}
            env.update({
                "TARGET": "iqn.2026-08.test.example:disk0",
                "PORTAL": "127.0.0.1:3260",
                "VM_REPO_DIR": tmp,
                "CTL": "/usr/bin/true",
            })
            res = subprocess.run(
                ["/bin/bash", str(script)],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("VMPASS", res.stderr)
            self.assertNotIn("== wipe LUN", res.stdout)

    def test_generate_read_bench_tables_writes_summary_and_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            raw_dir = Path(tmp) / "raw"
            raw_dir.mkdir()
            sample = {
                "completedRequests": 100,
                "verifiedRequests": 100,
                "verifiedBytes": 409600,
                "totalBytesMoved": 409600,
                "verificationCoverageRatio": 1.0,
                "verifyErrorCount": 0,
                "verified": True,
                "elapsedSeconds": 30.5,
                "throughputMBps": 120.0,
                "iops": 30000.0,
                "cpuUtilizationPercent": 12.5,
                "maxRSSMiB": 24.0,
                "telemetry": {
                    "requestReadLatencyMs": {"p50Ms": 0.1, "p95Ms": 0.2, "p99Ms": 0.3},
                    "scsiReadCompletionLatencyMs": {"p50Ms": 0.08, "p95Ms": 0.15, "p99Ms": 0.25},
                    "schedulerWaitLatencyMs": {"p99Ms": 0.02},
                },
            }
            for wl in ("seq1m_qd1", "seq1m_qd8", "rand4k_qd8"):
                for tok in ("standard", "range-ordered"):
                    for r in (1, 2, 3):
                        (raw_dir / f"read_{wl}_{tok}_r{r}.json").write_text(
                            json.dumps(sample), encoding="utf-8"
                        )

            out_path = Path(tmp) / "summary.json"
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = bench_tables.main(["--raw-dir", str(raw_dir), "--output", str(out_path)])
            self.assertEqual(rc, 0)
            self.assertIn("=== AGGREGATE TABLE ===", buf.getvalue())
            payload = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["schemaVersion"], "1.1")
            self.assertEqual(set(payload["workloads"].keys()), {"seq1m_qd1", "seq1m_qd8", "rand4k_qd8"})

    def test_release_sh_accepts_team_id_cli_option(self):
        script = SCRIPTS_DIR / "release.sh"
        # Syntax check first.
        syntax = subprocess.run(["/bin/bash", "-n", str(script)], capture_output=True, text=True)
        self.assertEqual(syntax.returncode, 0, syntax.stderr)

        # Missing argument after --team-id must exit 2 with an explicit message.
        missing = subprocess.run(
            ["/bin/bash", str(script), "--team-id"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(missing.returncode, 2)
        self.assertIn("option requires an argument", missing.stderr)

        # Both `--team-id <id>` and `--team-id=<id>` must be parsed (never rejected
        # as "unknown option") and fail later at preflight (not option parsing).
        for argv in (
            ["/bin/bash", str(script), "--team-id", "TEST123456", "--skip-notarize"],
            ["/bin/bash", str(script), "--team-id=TEST123456", "--skip-notarize"],
        ):
            res = subprocess.run(
                argv,
                env={**os.environ, "DEVELOPER_DIR": "/nonexistent-xcode-dir"},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 2, res.stderr)
            self.assertNotIn("unknown option", res.stderr)
            self.assertIn("DEVELOPER_DIR does not exist", res.stderr)


if __name__ == "__main__":
    unittest.main()
