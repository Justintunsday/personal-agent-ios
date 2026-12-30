"""Linux host only. No pairing credentials, real endpoints or device operations."""
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PEERS = Path(os.environ.get("BRIDGE_CHECKOUTS", ROOT.parent)).resolve()
CONTROL = PEERS / "ios-control-bridge"
REMOTE = PEERS / "iOSRemoteBridge"
WRAPPER = PEERS / "opencode-ios/packaging/rootless/usr/bin/opencode-ios-bridge"


def rpc(i, method, **params):
    return dict(jsonrpc="2.0", id=i, method=method, params=params)


class OfflineContracts(unittest.TestCase):
    def test_preview_and_stdio_sessions(self):
        with tempfile.TemporaryDirectory(prefix="bridge test ") as tmp:
            config = Path(tmp, "empty.json")
            config.write_text("{}")
            config.chmod(0o600)
            target = Path(tmp, "opencode.jsonc")
            original = '// preserve this comment\n{"mcp":{}}'
            target.write_text(original)
            args = ["sh", WRAPPER, "--icb-root", CONTROL, "setup", "--bridge-root",
                    REMOTE, "--config", config, "--opencode-config", target]
            env = dict(os.environ, IOS_BRIDGE_PYTHON=sys.executable, HOME=tmp)
            preview = json.loads(subprocess.check_output(args, env=env, timeout=15))
            self.assertEqual(preview["action"], "preview")
            self.assertFalse(preview["device_connection_tested"])
            self.assertEqual(target.read_text(), original)
            cmd = preview["mcp"]["command"]
            self.assertEqual(cmd, [os.path.realpath(sys.executable), "-B", str(CONTROL / "bin/iosctl"),
                                   "iosremote", "--bridge-root", str(REMOTE),
                                   "--config", str(config), "--stdlib"])
            # Start a fresh process for each session. Never supply --control.
            for version in ("2024-11-05", "2025-11-25", "unknown"):
                messages = [
                    rpc(1, "tools/list"), rpc(2, "initialize", protocolVersion=version),
                    dict(jsonrpc="2.0", method="notifications/initialized"),
                    rpc(3, "tools/list"), rpc(4, "tools/call", name="get_connection_status"),
                    rpc(5, "tools/call", name="press_home"),
                    rpc(6, "tools/call", name="disconnect"),
                    rpc(7, "tools/call", name="get_connection_status")]
                wire = "".join(json.dumps(m) + "\n" for m in messages)
                raw = subprocess.check_output(cmd, input=wire, text=True, env=env, timeout=15)
                results = [json.loads(line) for line in raw.splitlines()]
                self.assertEqual([r["id"] for r in results], list(range(1, 8)))
                self.assertEqual(results[0]["error"]["code"], -32000)
                expected = "2025-11-25" if version == "unknown" else version
                self.assertEqual(results[1]["result"]["protocolVersion"], expected)
                self.assertIn("get_connection_status", [t["name"] for t in results[2]["result"]["tools"]])
                for index in (3, 5, 6):
                    result = results[index]["result"]
                    self.assertFalse(result["isError"])
                    state = json.loads(result["content"][0]["text"])
                    self.assertFalse(state["connected"])
                    if index != 5:
                        self.assertFalse(state["input_requested"])
                denied = results[4]["result"]
                self.assertTrue(denied["isError"])
                self.assertIn("input disabled", denied["content"][0]["text"])

    @unittest.skipUnless(sys.platform == "linux", "Linux host required")
    def test_swift_adapters(self):
        sys.path.insert(0, str(REMOTE))
        from automation import protocol as p
        headers = [base64.b64encode(p.Header(kind, flags, limit, 0xF0123456, 0x123456789).pack()).decode()
                   for kind, flags, limit in [(p.CONTROL, 0, p.MAX_CONTROL),
                                              (p.RESPONSE, p.BINARY_JPEG, p.MAX_RESPONSE),
                                              (p.VIDEO, 1, p.MAX_PAYLOAD)]]
        env = dict(os.environ, CONTRACT_IOSCTL=str(CONTROL / "bin/iosctl"),
                   CONTRACT_HEADERS=",".join(headers))
        subprocess.run(["swift", "test", "--filter", "OfflineBridgeContractTests"],
                       cwd=ROOT, check=True, env=env, timeout=600)


if __name__ == "__main__":
    unittest.main()
