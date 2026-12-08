"""Regression tests for the SSM-only launcher flows.

These cover Obsidian forwarding, reconnect, the missing Session Manager
plugin case, the age-key bootstrap, Claude Remote Control and the ticket
commands. They also assert that no Tailscale code path survives.

Every flow is driven through Launcher.run(), the launcher's only public
method, with fakes for AWS, the AWS resources and the remote host, and a
real StateStore in a temporary directory.
"""
from __future__ import annotations

import io
import json
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

MODULE_ROOT = Path(__file__).resolve().parents[1]
if str(MODULE_ROOT) not in sys.path:
    sys.path.insert(0, str(MODULE_ROOT))

from kirocrew_ec2 import launcher as launcher_module
from kirocrew_ec2.cli import parse_arguments
from kirocrew_ec2.launcher import Launcher
from kirocrew_ec2.models import (
    OBSIDIAN_PORT,
    AwsIdentity,
    InstanceState,
    LauncherError,
    StateStore,
)


def ok(command: str, out: str = "", code: int = 0) -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(command, code, out, "")


class FakeRemote:
    """Simulates the instance side of every launch-ec2 command.

    `logged_in` / `trusted` are the claude-remote state; the interactive login
    and trust sessions set them unless `login_creates` / `trust_accepts` is
    False. The restart script answers "untrusted" until trusted, then
    "running". `age_keys` lists the age-key paths already on the box.
    """

    instance_id = "i-test"

    def __init__(
        self,
        *,
        logged_in: bool = True,
        trusted: bool = True,
        login_creates: bool = True,
        trust_accepts: bool = True,
        enabled: bool = True,
        crashes: bool = False,
        analysis: bool = False,
        sync_report: str = "",
        age_keys: set[str] | None = None,
    ) -> None:
        self.logged_in = logged_in
        self.trusted = trusted
        self.login_creates = login_creates
        self.trust_accepts = trust_accepts
        self.enabled = enabled
        self.crashes = crashes
        self.analysis = analysis
        self.sync_report = sync_report
        self.age_keys = age_keys or set()
        self.commands: list[str] = []
        self.writes: list[tuple[str, str]] = []
        self.uploads: list[tuple[str, bytes]] = []
        self.interactive_calls: list[tuple[str, str]] = []
        self.portal_calls: list[tuple[str, str | None]] = []
        # Each portal() call pops the next outcome; an empty list means Ctrl+C.
        self.portal_outcomes: list[Exception | None] = []

    @property
    def restarts(self) -> int:
        return sum("systemctl restart claude-remote" in c for c in self.commands)

    def run(self, user, command, capture=False, check=True, input_text=None, stdin=None):
        self.commands.append(command)
        if input_text is not None:
            self.writes.append((command, input_text))
        if stdin is not None:
            self.uploads.append((command, stdin.read()))
        if command.startswith("test -s "):
            return ok(command, "yes\n" if command.split()[2] in self.age_keys else "no\n")
        if command.startswith("test -e ") and command.endswith("/analysis.md"):
            return ok(command, code=0 if self.analysis else 1)
        if "claude auth status" in command:
            return ok(command, code=0 if self.logged_in else 1)
        if "systemctl start repo-fetch.service" in command:
            return ok(command, self.sync_report)
        if "systemctl restart claude-remote" in command:
            if not self.trusted:
                return ok(command, "untrusted\n")
            if not self.enabled:
                return ok(command, "enable\n")
            if self.crashes:
                return ok(command, "failed\nMain process exited, code=exited, status=1/FAILURE\n")
            return ok(command, "running\nhttps://claude.ai/code/session_x\n")
        return ok(command)

    def interactive(self, user, command):
        self.interactive_calls.append((user, command))
        if "auth login" in command:
            if self.login_creates:
                self.logged_in = True
        elif "remote-control" in command:
            self.enabled = True
        elif self.trust_accepts:
            self.trusted = True

    def portal(self, port: str, local_port: str | None = None) -> None:
        self.portal_calls.append((port, local_port))
        outcome = self.portal_outcomes.pop(0) if self.portal_outcomes else KeyboardInterrupt()
        if outcome is not None:
            raise outcome

    def nix_ssh_options(self) -> str:
        return ""


class FakeAws:
    profile = "test"
    region = "eu-north-1"

    def run(self, *arguments, **kwargs):
        return ok(" ".join(arguments))


class FakeResources:
    """A running instance whose AWS-side resources already exist."""

    def bind_identity(self, state):
        return state

    def instance_state(self, instance_id):
        return "running"

    def wait_for_ssm(self, instance_id):
        pass

    def ensure_iam(self):
        pass

    def ensure_key_pair(self):
        return "key-test", "fp-test"

    def ensure_security_group(self):
        return "sg-test"

    def attach_security_group(self, instance_id, security_group_id):
        pass


class FakeRunner:
    def __init__(self) -> None:
        self.commands: list[list[str]] = []

    def run(self, command, **kwargs):
        self.commands.append(list(command))
        return ok(" ".join(command))


class LauncherTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.printed = self.enterContext(mock.patch("builtins.print"))
        self.enterContext(mock.patch.object(launcher_module.time, "sleep"))
        self.store = StateStore(self.tmp / "state.json")
        self.store.save(InstanceState(instance_id="i-test", region="eu-north-1", profile="test"))

    def run_launcher(self, argv: list[str], remote: FakeRemote) -> None:
        Launcher(
            parse_arguments(argv),
            MODULE_ROOT,
            store=self.store,
            saved_state=self.store.load(),
            defaults={},
            runner=FakeRunner(),  # type: ignore[arg-type]
            aws=FakeAws(),  # type: ignore[arg-type]
            identity=AwsIdentity("123456789012", "arn:aws:iam::123456789012:user/test"),
            resources=FakeResources(),  # type: ignore[arg-type]
            key_file=self.tmp / "key.pem",
            remote_for=lambda instance_id: remote,  # type: ignore[arg-type,return-value]
        ).run()


class TailscaleRemovalTests(unittest.TestCase):
    def test_no_tailscale_symbols_remain(self):
        # The removed helpers/constants must be gone from the modules.
        self.assertFalse(hasattr(Launcher, "_tailscale_reachable"))
        self.assertFalse(hasattr(Launcher, "_port_reachable"))
        from kirocrew_ec2.runtime import RemoteHost

        self.assertFalse(hasattr(RemoteHost, "tailscale_ip"))
        from kirocrew_ec2 import models

        self.assertFalse(hasattr(models, "TTYD_PORT"))

    def test_source_has_no_tailscale_references(self):
        for name in ("launcher.py", "runtime.py", "models.py"):
            text = (MODULE_ROOT / "kirocrew_ec2" / name).read_text()
            self.assertNotIn("tailscale", text.lower(), name)
            self.assertNotIn("ttyd", text.lower(), name)
            self.assertNotIn("7681", text, name)


class ObsidianTests(LauncherTestCase):
    def setUp(self):
        super().setUp()
        self.opened = self.enterContext(mock.patch("webbrowser.open", return_value=True))
        self.which = self.enterContext(
            mock.patch.object(launcher_module.shutil, "which", return_value="/usr/bin/smp")
        )

    def test_forwards_the_obsidian_port_and_opens_the_browser(self):
        remote = FakeRemote()
        with self.assertRaises(KeyboardInterrupt):
            self.run_launcher(["obsidian"], remote)
        self.assertEqual(remote.portal_calls, [(OBSIDIAN_PORT, OBSIDIAN_PORT)])
        self.opened.assert_called_once_with(f"https://127.0.0.1:{OBSIDIAN_PORT}/")

    def test_requires_session_manager_plugin(self):
        self.which.return_value = None
        remote = FakeRemote()
        with self.assertRaises(LauncherError):
            self.run_launcher(["obsidian"], remote)
        self.assertEqual(remote.portal_calls, [])

    def test_reconnects_after_each_drop_until_ctrl_c(self):
        remote = FakeRemote()
        remote.portal_outcomes = [None, None]
        with self.assertRaises(KeyboardInterrupt):
            self.run_launcher(["obsidian"], remote)
        self.assertEqual(remote.portal_calls, [(OBSIDIAN_PORT, OBSIDIAN_PORT)] * 3)

    def test_reconnect_survives_a_launcher_error(self):
        remote = FakeRemote()
        remote.portal_outcomes = [LauncherError("transient SSM failure")]
        with self.assertRaises(KeyboardInterrupt):
            self.run_launcher(["obsidian"], remote)
        self.assertEqual(len(remote.portal_calls), 2)


class AgeKeyBootstrapTests(LauncherTestCase):
    """`rebuild` places the age key before anything else on the box."""

    def setUp(self):
        super().setUp()
        key = self.tmp / ".config" / "sops" / "age" / "keys.txt"
        key.parent.mkdir(parents=True)
        key.write_text("AGE-SECRET-KEY-TEST\n")
        self.enterContext(mock.patch.object(launcher_module.Path, "home", return_value=self.tmp))
        self.enterContext(mock.patch.object(launcher_module.shutil, "which", return_value=None))

    def key_writes(self, remote: FakeRemote) -> list[tuple[str, str]]:
        return [(c, k) for c, k in remote.writes if "/dev/stdin" in c]

    def test_both_present_writes_nothing(self):
        remote = FakeRemote(age_keys={path for path, *_ in launcher_module.AGE_KEY_TARGETS})
        self.run_launcher(["rebuild"], remote)
        self.assertEqual(self.key_writes(remote), [])

    def test_existing_box_gets_root_only_system_key(self):
        # A box bootstrapped before the move has orre's copy only.
        remote = FakeRemote(age_keys={"/home/orre/.config/sops/age/keys.txt"})
        self.run_launcher(["rebuild"], remote)
        writes = self.key_writes(remote)
        self.assertEqual(len(writes), 1)
        command, key = writes[0]
        self.assertIn("install -d -m 700 -o root -g root /var/lib/sops-nix;", command)
        self.assertIn("install -m 400 -o root -g root /dev/stdin /var/lib/sops-nix/key.txt", command)
        self.assertEqual(key, "AGE-SECRET-KEY-TEST\n")

    def test_fresh_box_gets_both_copies(self):
        remote = FakeRemote()
        self.run_launcher(["rebuild"], remote)
        writes = self.key_writes(remote)
        targets = [command.rsplit(" ", 1)[1] for command, _ in writes]
        self.assertEqual(
            targets,
            ["/home/orre/.config/sops/age/keys.txt", "/var/lib/sops-nix/key.txt"],
        )
        self.assertIn("-o orre -g users", writes[0][0])

    def test_no_key_available_raises(self):
        (self.tmp / ".config" / "sops" / "age" / "keys.txt").unlink()
        with self.assertRaises(LauncherError):
            self.run_launcher(["rebuild"], FakeRemote())


class SkillSyncTests(LauncherTestCase):
    """`rebuild` ships the laptop's skills and enabled plugins' skills."""

    def setUp(self):
        super().setUp()
        key = self.tmp / ".config" / "sops" / "age" / "keys.txt"
        key.parent.mkdir(parents=True)
        key.write_text("AGE-SECRET-KEY-TEST\n")
        self.enterContext(mock.patch.object(launcher_module.Path, "home", return_value=self.tmp))
        self.enterContext(mock.patch.object(launcher_module.shutil, "which", return_value=None))
        self.claude = self.tmp / ".claude"

    def skill(self, directory: Path, body: str = "x") -> None:
        directory.mkdir(parents=True)
        (directory / "SKILL.md").write_text(body)

    def plugin(self, key: str, root: Path, enabled: bool = True, skills=None) -> None:
        settings = self.claude / "settings.json"
        data = json.loads(settings.read_text()) if settings.exists() else {"enabledPlugins": {}}
        data["enabledPlugins"][key] = enabled
        settings.write_text(json.dumps(data))
        installed = self.claude / "plugins" / "installed_plugins.json"
        installed.parent.mkdir(parents=True, exist_ok=True)
        plugins = json.loads(installed.read_text())["plugins"] if installed.exists() else {}
        plugins[key] = [{"installPath": str(root)}]
        installed.write_text(json.dumps({"version": 2, "plugins": plugins}))
        if skills is not None:
            (root / ".claude-plugin").mkdir(parents=True)
            (root / ".claude-plugin" / "plugin.json").write_text(json.dumps({"skills": skills}))

    def shipped(self, remote: FakeRemote) -> dict[str, str]:
        uploads = [data for command, data in remote.uploads if "claude-remote-skills" in command]
        self.assertEqual(len(uploads), 1)
        with tarfile.open(fileobj=io.BytesIO(uploads[0])) as tar:
            return {
                m.name: tar.extractfile(m).read().decode()
                for m in tar.getmembers()
                if m.name.endswith("/SKILL.md")
            }

    def test_ships_user_and_enabled_plugin_skills(self):
        self.skill(self.claude / "skills" / "mine")
        (self.claude / "skills" / "synced").mkdir()  # no SKILL.md: not a skill
        root = self.tmp / "cache" / "mp"
        self.skill(root / "skills" / "engineering" / "tdd")
        self.skill(root / "skills" / "deprecated" / "old")
        self.plugin("mp@m", root, skills=["./skills/engineering/tdd"])
        off = self.tmp / "cache" / "off"
        self.skill(off / "skills" / "hidden")
        self.plugin("off@m", off, enabled=False)
        remote = FakeRemote()
        self.run_launcher(["rebuild"], remote)
        self.assertEqual(sorted(self.shipped(remote)), ["mine/SKILL.md", "tdd/SKILL.md"])

    def test_user_skill_wins_over_plugin_skill_of_same_name(self):
        self.skill(self.claude / "skills" / "retro", "user")
        root = self.tmp / "cache" / "p"
        self.skill(root / "skills" / "retro", "plugin")
        self.plugin("p@m", root)
        remote = FakeRemote()
        self.run_launcher(["rebuild"], remote)
        self.assertEqual(self.shipped(remote), {"retro/SKILL.md": "user"})

    def test_symlinked_skill_ships_its_content(self):
        target = self.tmp / "agents" / "linked"
        self.skill(target, "linked")
        (self.claude / "skills").mkdir(parents=True)
        (self.claude / "skills" / "linked").symlink_to(target)
        remote = FakeRemote()
        self.run_launcher(["rebuild"], remote)
        self.assertEqual(self.shipped(remote), {"linked/SKILL.md": "linked"})

    def test_store_skills_go_over_shipped_ones_on_the_box(self):
        remote = FakeRemote()
        self.run_launcher(["rebuild"], remote)
        script = remote.uploads[0][0]
        self.assertLess(script.index("tar -xzf"), script.index("/etc/claude-remote/skills/*"))
        self.assertIn("--no-same-owner", script)


class ClaudeRemoteTests(LauncherTestCase):
    def test_logs_in_then_starts_service_when_logged_out(self):
        remote = FakeRemote(logged_in=False)
        self.run_launcher(["claude"], remote)
        self.assertEqual(len(remote.interactive_calls), 1)
        user, command = remote.interactive_calls[0]
        self.assertEqual(user, "root")
        self.assertIn("sudo -u claude-remote -H", command)
        self.assertIn("HTTPS_PROXY=http://127.0.0.1:8888", command)
        self.assertIn("claude auth login", command)
        self.assertEqual(remote.restarts, 1)

    def test_skips_login_when_already_logged_in(self):
        remote = FakeRemote(logged_in=True)
        self.run_launcher(["claude"], remote)
        self.assertEqual(remote.interactive_calls, [])
        self.assertEqual(remote.restarts, 1)

    def test_failed_login_raises_and_does_not_start_service(self):
        remote = FakeRemote(logged_in=False, login_creates=False)
        with self.assertRaises(LauncherError):
            self.run_launcher(["claude"], remote)
        self.assertEqual(remote.restarts, 0)

    def test_untrusted_workspace_opens_claude_there_then_restarts(self):
        remote = FakeRemote(logged_in=True, trusted=False)
        self.run_launcher(["claude"], remote)
        self.assertEqual(len(remote.interactive_calls), 1)
        _, command = remote.interactive_calls[0]
        self.assertIn("cd /var/lib/claude-remote/workspace", command)
        self.assertNotIn("auth login", command)
        self.assertEqual(remote.restarts, 2)

    def test_trust_then_enable_prompts_are_each_answered_once(self):
        remote = FakeRemote(logged_in=True, trusted=False, enabled=False)
        self.run_launcher(["claude"], remote)
        commands = [c for _, c in remote.interactive_calls]
        self.assertEqual(len(commands), 2)
        self.assertNotIn("remote-control", commands[0])
        self.assertIn("remote-control --name kirocrew", commands[1])
        self.assertIn("cd /var/lib/claude-remote/workspace", commands[1])
        self.assertEqual(remote.restarts, 3)
        stops = [c for c in remote.commands if c == "systemctl stop claude-remote"]
        self.assertEqual(len(stops), 2)

    def test_declined_trust_raises(self):
        remote = FakeRemote(logged_in=True, trusted=False, trust_accepts=False)
        with self.assertRaises(LauncherError):
            self.run_launcher(["claude"], remote)

    def test_crash_loop_is_reported_not_called_running(self):
        remote = FakeRemote(logged_in=True, crashes=True)
        with self.assertRaises(LauncherError) as caught:
            self.run_launcher(["claude"], remote)
        self.assertIn("Main process exited", str(caught.exception))


class ClaudeCommandParseTests(unittest.TestCase):
    def test_claude_is_a_command(self):
        self.assertEqual(parse_arguments(["claude"]).command, "claude")
        self.assertEqual(parse_arguments(["--claude"]).command, "claude")


class TicketCommandParseTests(unittest.TestCase):
    def test_analyze_takes_a_ticket_id(self):
        arguments = parse_arguments(["analyze", "RP-123"])
        self.assertEqual(arguments.command, "analyze")
        self.assertEqual(arguments.ticket, "RP-123")

    def test_analyze_without_a_ticket_fails_before_connecting(self):
        with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
            parse_arguments(["analyze"])

    def test_malformed_ticket_is_refused(self):
        for bad in ("rp-123", "RP123", "RP-", "RP-1;reboot"):
            with self.subTest(bad=bad), self.assertRaises(SystemExit), mock.patch("sys.stderr"):
                parse_arguments(["analyze", bad])

    def test_other_commands_take_no_ticket(self):
        self.assertIsNone(parse_arguments(["claude"]).ticket)

    def test_implement_takes_a_ticket_id(self):
        arguments = parse_arguments(["implement", "RP-123"])
        self.assertEqual((arguments.command, arguments.ticket), ("implement", "RP-123"))
        with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
            parse_arguments(["implement", "rp-123"])


class AnalyzeTests(LauncherTestCase):
    def test_runs_the_skill_in_the_sandboxed_session(self):
        remote = FakeRemote(logged_in=True)
        self.run_launcher(["analyze", "RP-123"], remote)
        self.assertEqual(
            remote.interactive_calls,
            [("root", "/run/current-system/sw/bin/claude-remote-session RP-123 analyze-ticket")],
        )

    def test_refuses_before_login(self):
        remote = FakeRemote(logged_in=False)
        with self.assertRaises(LauncherError) as caught:
            self.run_launcher(["analyze", "RP-123"], remote)
        self.assertIn("launch-ec2 claude", str(caught.exception))
        self.assertEqual(remote.interactive_calls, [])

    def test_syncs_repos_and_graphs_before_the_session(self):
        remote = FakeRemote(logged_in=True)
        self.run_launcher(["analyze", "RP-123"], remote)
        sync = [c for c in remote.commands if "systemctl start repo-fetch.service" in c]
        self.assertEqual(len(sync), 1)
        self.assertIn("repo-sync.service code-review-graph-sync.service", sync[0])
        self.assertEqual(len(remote.interactive_calls), 1)

    def test_reports_repos_the_sync_left_stale(self):
        remote = FakeRemote(
            logged_in=True,
            sync_report="Skipping dirty checkout (preserved, not reset): mononode\n",
        )
        self.run_launcher(["analyze", "RP-123"], remote)
        output = " ".join(str(c) for c in self.printed.call_args_list)
        self.assertIn("mononode", output)
        self.assertIn("stale", output)
        self.assertEqual(len(remote.interactive_calls), 1)


class ImplementTests(LauncherTestCase):
    def test_refuses_without_analysis(self):
        remote = FakeRemote(logged_in=True, analysis=False)
        with self.assertRaises(LauncherError) as caught:
            self.run_launcher(["implement", "RP-123"], remote)
        self.assertIn("launch-ec2 analyze RP-123", str(caught.exception))
        self.assertEqual(remote.interactive_calls, [])

    def test_runs_implement_ticket_when_analysis_exists(self):
        remote = FakeRemote(logged_in=True, analysis=True)
        self.run_launcher(["implement", "RP-123"], remote)
        self.assertIn(
            "test -e /var/lib/claude-remote/workspace/RP-123/analysis.md", remote.commands
        )
        self.assertEqual(
            remote.interactive_calls,
            [("root", "/run/current-system/sw/bin/claude-remote-session RP-123 implement-ticket")],
        )


if __name__ == "__main__":
    unittest.main()
