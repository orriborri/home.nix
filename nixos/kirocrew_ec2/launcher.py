"""Main coordinator that ties AWS resources, state, and remote host together."""
from __future__ import annotations

import json
import shlex
import shutil
import tarfile
import tempfile
import time
import uuid
from datetime import datetime
from pathlib import Path
from typing import Callable

from .aws_resources import AwsResources
from .models import (
    AGE_KEY_TARGETS,
    DEFAULT_AMI,
    DEFAULT_INSTANCE_TYPE,
    DEFAULT_REGION,
    CLAUDE_REMOTE_PROXY,
    CLAUDE_REMOTE_SESSION,
    CLAUDE_REMOTE_SETTLE_SECS,
    CLAUDE_REMOTE_WORKSPACE,
    KEY_NAME,
    OBSIDIAN_PORT,
    Arguments,
    AwsIdentity,
    InstanceState,
    LauncherError,
    PreviousInstance,
    StateStore,
    parse_config,
)
from .runtime import AwsCli, CommandRunner, RemoteHost, inherited_environment

# Runs a command as the claude-remote uid through the egress proxy, its only
# route out.
AS_CLAUDE_REMOTE = (
    "sudo -u claude-remote -H env "
    f"HTTPS_PROXY={CLAUDE_REMOTE_PROXY} HTTP_PROXY={CLAUDE_REMOTE_PROXY} "
)
CLAUDE = "/run/current-system/sw/bin/claude"

CLAUDE_REMOTE_SKILLS = "/var/lib/claude-remote-skills"
# Unpacks the skills archive on stdin into a fresh root-owned directory, puts
# the store skills (/etc/claude-remote/skills) over any same-named entry, and
# swaps it into place. The claude-remote uid can read it but not change it.
SYNC_SKILLS_SCRIPT = f"""set -eu
dest={CLAUDE_REMOTE_SKILLS}
rm -rf "$dest.new" "$dest.old"
install -d -m 0755 "$dest.new"
tar -xzf - -C "$dest.new" --no-same-owner
for s in /etc/claude-remote/skills/*; do
  rm -rf "$dest.new/${{s##*/}}"
  ln -s "$s" "$dest.new/"
done
chmod -R a+rX,go-w "$dest.new"
if [ -e "$dest" ] || [ -L "$dest" ]; then mv -T "$dest" "$dest.old"; fi
mv -T "$dest.new" "$dest"
rm -rf "$dest.old"
"""


def local_skill_dirs(claude_dir: Path) -> dict[str, Path]:
    """The skills this laptop's Claude loads, by directory name.

    ~/.claude/skills first, then the skills of enabled plugins (their
    plugin.json `skills` list, or skills/*/). The first of a name wins.
    Missing files mean nothing to add, not an error.
    """
    found: dict[str, Path] = {}

    def add(directory: Path) -> None:
        if (directory / "SKILL.md").is_file():
            found.setdefault(directory.name, directory)

    def read_json(path: Path) -> dict:
        try:
            return json.loads(path.read_text())
        except (OSError, ValueError):
            return {}

    user_skills = claude_dir / "skills"
    if user_skills.is_dir():
        for directory in sorted(user_skills.iterdir()):
            add(directory)
    enabled = read_json(claude_dir / "settings.json").get("enabledPlugins", {})
    installed = read_json(claude_dir / "plugins" / "installed_plugins.json").get("plugins", {})
    for key in sorted(name for name, on in enabled.items() if on):
        for entry in installed.get(key, []):
            root = Path(entry["installPath"])
            manifest = read_json(root / ".claude-plugin" / "plugin.json")
            if isinstance(manifest.get("skills"), list):
                for relative in manifest["skills"]:
                    add(root / relative)
            elif (root / "skills").is_dir():
                for directory in sorted((root / "skills").iterdir()):
                    add(directory)
    return found


def _skip_junk(info: tarfile.TarInfo) -> tarfile.TarInfo | None:
    parts = Path(info.name).parts
    return None if {".git", "node_modules", "__pycache__"} & set(parts) else info


class Launcher:
    """Coordinates user commands across state, AWS resources, and the remote host."""

    def __init__(
        self,
        arguments: Arguments,
        script_dir: Path,
        *,
        store: StateStore,
        saved_state: InstanceState | None,
        defaults: dict[str, str],
        runner: CommandRunner,
        aws: AwsCli,
        identity: AwsIdentity,
        resources: AwsResources,
        key_file: Path,
        remote_for: Callable[[str], RemoteHost] | None = None,
    ) -> None:
        self.arguments = arguments
        self.script_dir = script_dir
        self.flake_dir = script_dir.parent
        self.config_file = script_dir / ".kirocrew-ec2.config"
        self.store = store
        self.saved_state = saved_state
        self.defaults = defaults
        self.runner = runner
        self.aws = aws
        self.identity = identity
        self.resources = resources
        self.key_file = key_file
        self.remote_for = remote_for or (
            lambda instance_id: RemoteHost(runner, aws, instance_id, key_file)
        )
        self.instance_type = arguments.instance_type or defaults.get(
            "DEFAULT_INSTANCE_TYPE", DEFAULT_INSTANCE_TYPE
        )
        self.ami = arguments.ami or defaults.get("DEFAULT_AMI", DEFAULT_AMI)

    @classmethod
    def from_arguments(cls, arguments: Arguments, script_dir: Path) -> Launcher:
        """Build a Launcher wired to the real AWS CLI, SSM and state file."""
        config_file = script_dir / ".kirocrew-ec2.config"
        store = StateStore(script_dir / ".kirocrew-ec2.json")
        defaults = parse_config(config_file)
        saved_state = (
            store.load_for_replacement()
            if arguments.command == "new"
            else store.load()
        )

        use_saved = arguments.command != "new" and saved_state is not None
        saved_profile = saved_state.profile if saved_state else ""
        saved_region = saved_state.region if use_saved else ""
        profile = (
            arguments.profile
            or saved_profile
            or defaults.get("DEFAULT_PROFILE", "")
        )
        region = (
            arguments.region
            or saved_region
            or defaults.get("DEFAULT_REGION", DEFAULT_REGION)
        )
        if not profile:
            raise LauncherError(
                f"No AWS profile specified, saved in {store.path}, "
                f"or configured in {config_file}"
            )

        key_file = Path.home() / ".ssh" / f"{KEY_NAME}.pem"
        runner = CommandRunner()
        aws = AwsCli(runner, profile, region)
        identity = aws.identity()
        resources = AwsResources(runner, aws, store, identity, key_file)
        return cls(
            arguments,
            script_dir,
            store=store,
            saved_state=saved_state,
            defaults=defaults,
            runner=runner,
            aws=aws,
            identity=identity,
            resources=resources,
            key_file=key_file,
        )

    # ── Public command dispatch ────────────────────────────────────────────────

    def run(self) -> None:
        print(
            f"» AWS identity: {self.identity.account_id} "
            f"({self.aws.profile}, {self.aws.region})"
        )
        if self.arguments.command == "stop":
            self._stop()
            return
        if self.arguments.command == "destroy":
            self._destroy()
            return
        if self.arguments.command == "resize":
            self._resize()
            return

        if self.saved_state is not None:
            self.saved_state = self.resources.bind_identity(self.saved_state)

        if self.arguments.command == "new":
            state = self._launch_replacement()
        else:
            state = self._ensure_active()
            if state is None:
                if self.arguments.command != "start":
                    raise LauncherError(
                        f"{self.arguments.command} requires a managed instance"
                    )
                state = self._launch_replacement()

        if self.arguments.command == "obsidian":
            self._open_obsidian(state)
            return
        if self.arguments.command == "connect":
            self._open_ssm_session(state)
            return
        if self.arguments.command == "ssh":
            self._open_ssh(state)
            return
        if self.arguments.command == "claude":
            self._open_claude(state)
            return
        if self.arguments.command == "analyze":
            self._open_ticket_session(state, "analyze-ticket")
            return
        if self.arguments.command == "implement":
            self._open_implement(state)
            return
        self._deploy(state)

    # ── Lifecycle helpers ──────────────────────────────────────────────────────

    def _ensure_active(self) -> InstanceState | None:
        state = self.saved_state
        if state is None:
            return None
        if state.lifecycle in {"launching", "provisioning"}:
            state = self.resources.recover_or_launch(state)
            state = self.resources.finish_launch(state)
            self.resources.wait_for_ssm(state.instance_id)
            self.saved_state = state
            return state
        if not state.instance_id:
            raise LauncherError("State has no instance ID or pending token")

        current = self.resources.instance_state(state.instance_id)
        if current == "running":
            self.resources.wait_for_ssm(state.instance_id)
            return self._persist(state, "running")
        if current in {"stopped", "stopping"}:
            if current == "stopping":
                self.aws.run(
                    "ec2", "wait", "instance-stopped",
                    "--instance-ids", state.instance_id
                )
            print(f"» Starting stopped instance {state.instance_id}...")
            self.aws.run(
                "ec2", "start-instances", "--instance-ids", state.instance_id
            )
            self.aws.run(
                "ec2", "wait", "instance-running",
                "--instance-ids", state.instance_id
            )
            state = self._persist(state, "running")
            self.resources.wait_for_ssm(state.instance_id)
            return state
        if current in {"terminated", "shutting-down", "not-found"}:
            previous = state.as_previous()
            updated = state.updated(
                instance_id="",
                lifecycle="terminated",
                previous_instances=_append_previous(
                    state.previous_instances, previous
                ),
            )
            self.store.save(updated)
            self.saved_state = updated
            return None
        raise LauncherError(
            f"Instance {state.instance_id} is {current}; ownership retained"
        )

    def _launch_replacement(self) -> InstanceState:
        previous_state = self.saved_state
        self.resources.ensure_iam()
        key_pair_id, key_fingerprint = self.resources.ensure_key_pair()
        security_group_id = self.resources.ensure_security_group()
        previous = previous_state.as_previous() if previous_state else None
        previous_instances = _append_previous(
            previous_state.previous_instances if previous_state else (), previous
        )
        token = str(uuid.uuid4())
        state = InstanceState(
            instance_id="",
            region=self.aws.region,
            profile=self.aws.profile,
            account_id=self.identity.account_id,
            caller_arn=self.identity.arn,
            lifecycle="launching",
            client_token=token,
            security_group_id=security_group_id,
            key_pair_id=key_pair_id,
            key_fingerprint=key_fingerprint,
            ami=self.ami,
            instance_type=self.instance_type,
            key_file=str(self.key_file),
            flake_dir=str(self.flake_dir),
            created=datetime.now().astimezone().isoformat(timespec="seconds"),
            previous_instances=previous_instances,
        )
        self.store.save(state)
        print(f"» Launching {self.instance_type} from {self.ami}...")
        state = self.resources.recover_or_launch(state)
        print(f"  Instance: {state.instance_id}")
        state = self.resources.finish_launch(state)
        self.resources.wait_for_ssm(state.instance_id)
        self.saved_state = state
        if previous:
            print(f"  Previous instance {previous.instance_id} retained in state history")
        return state

    def _stop(self) -> None:
        state = self._require_bound_state()
        current = self.resources.instance_state(state.instance_id)
        if current == "stopped":
            print(f"Instance {state.instance_id} is already stopped.")
            return
        self._persist(state, "stopping")
        self.aws.run("ec2", "stop-instances", "--instance-ids", state.instance_id)
        print("  ✓ Stop initiated; ownership retained")

    def _resize(self) -> None:
        """Change the EC2 instance type in place: stop, modify, start.

        A running EC2 instance's type is immutable; AWS only allows the change
        while the instance is stopped. This does the full cycle and restarts the
        box, so the root/EBS volume and ALL state (the built source release, the
        vault, MCP tokens, config) are preserved — only the compute shape
        changes. The instance is briefly DOWN during the stop/start, which
        interrupts any in-flight agent sessions, the same as `stop` + `start`.

        The new type is persisted to the saved state so a later `start`/`rebuild`
        relaunch (which reads `instance_type` from state) keeps the new shape
        rather than reverting to the packaged default. The user-level
        DEFAULT_INSTANCE_TYPE in .kirocrew-ec2.config is NOT rewritten here (it is
        an operator-owned file); this prints a reminder when the two disagree.
        """
        state = self._require_bound_state()
        target = self.instance_type
        if not target:
            raise LauncherError("resize requires a target instance type")

        current = self.resources.instance_state(state.instance_id)
        if current in {"terminated", "shutting-down", "not-found"}:
            raise LauncherError(
                f"Instance {state.instance_id} is {current}; cannot resize"
            )

        # The saved type may be blank on older state; only skip when we can
        # positively confirm the live instance already runs the target type.
        live_type = self._live_instance_type(state.instance_id)
        if live_type == target and current == "running":
            print(f"Instance {state.instance_id} is already {target}; nothing to do.")
            if state.instance_type != target:
                self._persist_type(state, target, "running")
            return

        print(
            f"» Resizing {state.instance_id}: "
            f"{live_type or state.instance_type or 'unknown'} → {target}"
        )

        # 1. Stop (idempotent: skip if already stopped).
        if current != "stopped":
            print("  Stopping instance...")
            self._persist(state, "stopping")
            self.aws.run("ec2", "stop-instances", "--instance-ids", state.instance_id)
            self.aws.run(
                "ec2", "wait", "instance-stopped", "--instance-ids", state.instance_id
            )
            print("  ✓ Stopped")

        # 2. Modify the immutable-while-running instance type.
        print(f"  Setting instance type to {target}...")
        self.aws.run(
            "ec2",
            "modify-instance-attribute",
            "--instance-id",
            state.instance_id,
            "--instance-type",
            f"Value={target}",
        )
        # Persist the new type NOW, before the start: if the start races or the
        # process dies, the saved state already reflects the type the instance
        # actually carries, so a later `start` cannot relaunch the old shape.
        state = self._persist_type(state, target, "starting")

        # 3. Start and wait for the SSM agent to come back.
        print("  Starting instance...")
        self.aws.run("ec2", "start-instances", "--instance-ids", state.instance_id)
        self.aws.run(
            "ec2", "wait", "instance-running", "--instance-ids", state.instance_id
        )
        self.resources.wait_for_ssm(state.instance_id)
        state = self._persist(state, "running")
        print(f"  ✓ Instance is running as {target}")

        # Nudge the operator to keep the packaged default in step, since state
        # (this JSON) and the .config default are separate sources.
        config_default = self.defaults.get("DEFAULT_INSTANCE_TYPE")
        if config_default and config_default != target:
            print(
                f"  Note: DEFAULT_INSTANCE_TYPE in {self.config_file} is still "
                f"{config_default!r}. Update it to {target!r} to make this the "
                "default for future launches."
            )

    def _live_instance_type(self, instance_id: str) -> str:
        """The instance type AWS currently reports, or '' if unreadable."""
        result = self.aws.run(
            "ec2",
            "describe-instances",
            "--instance-ids",
            instance_id,
            "--query",
            "Reservations[0].Instances[0].InstanceType",
            "--output",
            "text",
            capture=True,
            check=False,
        )
        value = (result.stdout or "").strip()
        return "" if not value or value == "None" else value

    def _persist_type(
        self, state: InstanceState, instance_type: str, lifecycle: str
    ) -> InstanceState:
        updated = state.updated(instance_type=instance_type, lifecycle=lifecycle)
        self.store.save(updated)
        self.saved_state = updated
        return updated

    def _destroy(self) -> None:
        state = self._require_bound_state()
        print(f"DESTROY {state.instance_id} in {state.region}.")
        if input("Type 'destroy' to confirm: ").strip() != "destroy":
            print("Aborted.")
            return
        self._persist(state, "terminating")
        self.aws.run(
            "ec2", "terminate-instances", "--instance-ids", state.instance_id
        )
        self.aws.run(
            "ec2", "wait", "instance-terminated", "--instance-ids", state.instance_id
        )
        self.store.clear()
        self.saved_state = None
        print("  ✓ Instance terminated and state removed")

    def _forward_with_reconnect(
        self,
        remote: "RemoteHost",
        remote_port: str,
        local_port: str,
        *,
        label: str,
    ) -> None:
        """Hold an SSM port-forward open, reconnecting when it drops.

        Shared by the portal and Obsidian tunnels. The SSM session ends on any
        network blip, agent restart, or AWS timeout; each returns from
        remote.portal(), so we back off briefly and re-establish it. Only
        Ctrl+C ends the loop.
        """
        backoff = 2
        max_backoff = 30
        while True:
            started = time.monotonic()
            try:
                remote.portal(remote_port, local_port)
            except KeyboardInterrupt:
                raise
            except LauncherError as error:
                print(f"  ⚠ Port-forward error: {error}")
            # A session that ran for a while was healthy; reset the backoff so a
            # long-lived tunnel that finally drops reconnects immediately.
            if time.monotonic() - started >= 15:
                backoff = 2
            try:
                print(
                    f"  {label} disconnected; reconnecting in {backoff}s "
                    "(Ctrl+C to stop)..."
                )
                time.sleep(backoff)
            except KeyboardInterrupt:
                raise
            backoff = min(backoff * 2, max_backoff)

    def _open_obsidian(self, state: InstanceState) -> None:
        """Open browser Obsidian (Xpra HTML5) through an SSM port-forward.

        Access is SSM-only: hold an SSM tunnel open (with reconnect) and open
        the local URL. The Xpra endpoint is TLS with a self-signed certificate,
        so the browser will warn on first connect — expected for a
        loopback/tunnelled service. The session persists on the instance;
        closing this tunnel only ends local access, not the running Obsidian
        process.
        """
        remote = self._remote(state)
        url_path = "/"
        if shutil.which("session-manager-plugin") is None:
            raise LauncherError("The AWS Session Manager plugin is required")
        url = f"https://127.0.0.1:{OBSIDIAN_PORT}{url_path}"
        print(f"\n» Opening Obsidian at {url}")
        print("  TLS uses a self-signed cert; accept the browser warning.")
        print("  Keep this command running; press Ctrl+C to close the tunnel.")
        # Open the browser shortly; the tunnel loop below blocks. The page
        # retries until the forward is established, so a small head start is
        # fine and avoids needing a second process.
        self._open_browser(url)
        self._forward_with_reconnect(
            remote, OBSIDIAN_PORT, OBSIDIAN_PORT, label="Obsidian"
        )

    def _open_ssh(self, state: InstanceState) -> None:
        remote = self._remote(state)
        print("\n» Opening interactive shell with X11 forwarding...")
        print("  Run 'firefox &' or 'chromium &' to launch browsers.")
        remote.x11_ssh("orre")

    def _open_claude(self, state: InstanceState) -> None:
        """Log in the claude-remote uid once, then start its unit.

        The unit runs `claude remote-control --name kirocrew`; sessions are
        then opened from claude.ai/code or the Claude app. The login runs on a
        terminal because it prints a URL and waits for the pasted code. It goes
        through the egress proxy, the uid's only route out.
        """
        remote = self._remote(state)
        as_claude, claude = AS_CLAUDE_REMOTE, CLAUDE

        if not self._claude_logged_in(remote):
            print("\n» Logging in Claude for the claude-remote user...")
            print("  Open the printed URL on this machine and paste the code back.")
            remote.interactive("root", f"{as_claude}{claude} auth login")
            if not self._claude_logged_in(remote):
                raise LauncherError(
                    "Claude login did not complete; `claude auth status` "
                    "still reports logged out"
                )

        # One-time prompts the unit cannot answer without a terminal. Each is
        # answered once, interactively, as the claude-remote uid in the
        # workspace; claude records the answer, so the unit then starts.
        prompts = {
            "untrusted": (
                (
                    "The workspace is not trusted yet. Claude opens there now:\n"
                    "  accept the trust prompt, then type /exit."
                ),
                claude,
            ),
            "enable": (
                (
                    "Remote Control asks to be enabled once. It starts here now:\n"
                    "  answer y, wait until it says it is ready, then press Ctrl+C."
                ),
                f"{claude} remote-control --name kirocrew",
            ),
        }
        status, detail = self._restart_claude_remote(remote)
        answered: set[str] = set()
        while status in prompts and status not in answered:
            answered.add(status)
            message, command = prompts[status]
            print(f"\n» {message}")
            # Stop the unit so its restarts do not race the interactive run.
            remote.run("root", "systemctl stop claude-remote")
            remote.interactive(
                "root",
                f"cd {shlex.quote(CLAUDE_REMOTE_WORKSPACE)} && {as_claude}{command}",
            )
            status, detail = self._restart_claude_remote(remote)
        if status != "running":
            raise LauncherError(
                f"claude-remote did not stay running ({status}). Last log lines:\n{detail}"
            )
        print("✓ Claude Remote Control is running as 'kirocrew'.")
        if detail:
            print(f"  Open: {detail}")
        print("  Or open claude.ai/code or the Claude app and pick 'kirocrew'.")
        print("  Push and merge requests use the GitLab token on the box (GITLAB_TOKEN).")

    def _open_ticket_session(self, state: InstanceState, skill: str) -> None:
        """Run `/<skill> <ticket>` in a sandboxed Claude session on this terminal.

        claude-remote-session (kirocrew-claude-remote.nix) starts claude as the
        claude-remote uid under the same sandbox as the claude-remote unit,
        with Remote Control on, so the session also shows in claude.ai/code.
        It reuses the uid's login, so `launch-ec2 claude` must have run once.
        """
        remote = self._remote(state)
        if not self._claude_logged_in(remote):
            raise LauncherError(
                "claude-remote is not logged in; run 'launch-ec2 claude' first"
            )
        self._sync_code(remote)
        ticket = self.arguments.ticket
        print(f"\n» Opening /{skill} {ticket} on the instance (exit with /exit)...")
        remote.interactive(
            "root",
            f"{CLAUDE_REMOTE_SESSION} {shlex.quote(ticket)} {shlex.quote(skill)}",
        )

    def _open_implement(self, state: InstanceState) -> None:
        """Run /implement-ticket once the ticket has been analyzed.

        The skill builds on workspace/<ticket>/analysis.md and resumes from
        the todo.md it keeps there, so re-running continues the same ticket.
        """
        ticket = self.arguments.ticket
        analysis = f"{CLAUDE_REMOTE_WORKSPACE}/{ticket}/analysis.md"
        if not self._remote_exists(self._remote(state), analysis):
            raise LauncherError(
                f"{ticket} has no analysis yet; run 'launch-ec2 analyze {ticket}' first"
            )
        self._open_ticket_session(state, "implement-ticket")

    @staticmethod
    def _sync_code(remote: RemoteHost) -> None:
        """Fetch every repo, fast-forward the checkouts and update the graphs.

        The same units the 15-minute timer runs, started now and waited for,
        so the session sees the latest default branch. A checkout the sync
        skips (local work) or fails on stays stale; those are listed.
        """
        print("\n» Syncing repositories and code graphs on the instance...")
        script = """since=$(date +%s)
systemctl start repo-fetch.service repo-sync.service code-review-graph-sync.service
journalctl -u repo-fetch -u repo-sync --since "@$since" -o cat \\
  | grep -E 'Skipping|failed|unavailable' || true
"""
        report = remote.run("root", script, capture=True, check=False).stdout or ""
        stale = [line for line in report.splitlines() if line.strip()]
        if stale:
            print("  ⚠ These checkouts are stale; the session sees old code for them:")
            for line in stale:
                print(f"    {line}")
        else:
            print("  ✓ All checkouts are on the latest default branch")

    @staticmethod
    def _claude_logged_in(remote: RemoteHost) -> bool:
        # The credentials file outlives an expired or revoked login; `auth
        # status` exits non-zero once claude has dropped it.
        probe = f"{AS_CLAUDE_REMOTE}{CLAUDE} auth status >/dev/null"
        return remote.run("root", probe, capture=True, check=False).returncode == 0

    @staticmethod
    def _remote_exists(remote: RemoteHost, path: str) -> bool:
        probe = f"test -e {shlex.quote(path)}"
        return remote.run("root", probe, capture=True, check=False).returncode == 0

    def _restart_claude_remote(self, remote: RemoteHost) -> tuple[str, str]:
        """Restart claude-remote and report whether it stayed up.

        Returns (status, detail): "running" with the session link from the
        log (or ""), "untrusted" when the workspace trust check failed, or
        "failed" with the unit's recent log lines. The unit restarts itself
        after a crash, so `is-active` alone right after start proves nothing;
        the log since the restart decides. "enable" means it stopped at the
        one-time "Enable Remote Control? (y/n)" prompt.
        """
        print("\n» Starting Claude Remote Control...")
        script = f"""since=$(date +%s)
systemctl restart claude-remote
sleep {CLAUDE_REMOTE_SETTLE_SECS}
log=$(journalctl -u claude-remote --since "@$since" -o cat)
if printf '%s\\n' "$log" | grep -q 'Workspace not trusted'; then
  echo untrusted
elif printf '%s\\n' "$log" | grep -q 'Enable Remote Control?'; then
  echo enable
elif systemctl is-active --quiet claude-remote && ! printf '%s\\n' "$log" | grep -q 'Main process exited'; then
  echo running
  printf '%s\\n' "$log" | grep -o 'https://claude\\.ai/[^ ]*' | tail -n 1
else
  echo failed
  printf '%s\\n' "$log" | tail -n 10
fi
"""
        result = remote.run("root", script, capture=True)
        status, _, detail = (result.stdout or "").partition("\n")
        return status.strip(), detail.strip()

    def _open_ssm_session(self, state: InstanceState) -> None:
        if not state.instance_id:
            raise LauncherError("Cannot connect without an instance ID")
        if shutil.which("session-manager-plugin") is None:
            raise LauncherError("The AWS Session Manager plugin is required")
        print(f"\n» Opening SSM session to {state.instance_id}...")
        self.aws.run(
            "ssm", "start-session", "--target", state.instance_id,
        )

    @staticmethod
    def _open_browser(url: str) -> None:
        """Open the URL in the default browser, or print it if that fails."""
        import webbrowser

        if not webbrowser.open(url):
            print(f"  Open this URL in your browser: {url}")

    # ── Deploy workflow ────────────────────────────────────────────────────────

    def _deploy(self, state: InstanceState) -> None:
        self.resources.ensure_iam()
        key_pair_id, key_fingerprint = self.resources.ensure_key_pair()
        sg_id = self.resources.ensure_security_group()
        self.resources.attach_security_group(state.instance_id, sg_id)
        state = state.updated(
            security_group_id=sg_id,
            key_pair_id=key_pair_id,
            key_fingerprint=key_fingerprint,
        )
        self.store.save(state)
        self.saved_state = state
        remote = self._remote(state)
        self._bootstrap_age_key(remote)
        self._rebuild_nixos(remote)
        self._sync_skills(remote)
        failures = self._sync_repositories(remote)
        self._restart_pasta(remote)
        self._setup_code_review_graph(remote)
        self._print_result(state, failures)

    def _bootstrap_age_key(self, remote: RemoteHost) -> None:
        print("\n» Ensuring age decryption key is on the remote...")
        missing = [
            target
            for target in AGE_KEY_TARGETS
            if remote.run(
                "root",
                f"test -s {target[0]} && echo yes || echo no",
                capture=True,
            ).stdout.strip()
            != "yes"
        ]
        if not missing:
            print("  ✓ Age key already present")
            return
        age_key = ""
        if shutil.which("op") is not None:
            result = self.runner.run(
                ["op", "read", "op://Readpeak/kirocrew-age/private key"],
                capture=True,
                check=False,
            )
            if result.returncode == 0:
                age_key = result.stdout
        if not age_key:
            local = Path.home() / ".config" / "sops" / "age" / "keys.txt"
            if local.exists():
                age_key = local.read_text()
        if not age_key:
            raise LauncherError("No age key available")
        for path, owner, group, mode in missing:
            directory = path.rsplit("/", 1)[0]
            remote.run(
                "root",
                f"set -e; install -d -m 700 -o {owner} -g {group} {directory}; "
                f"install -m {mode} -o {owner} -g {group} /dev/stdin {path}",
                input_text=age_key,
            )
            print(f"  ✓ Age key placed at {path}")

    def _rebuild_nixos(self, remote: RemoteHost) -> None:
        print("\n» Rebuilding NixOS config on the remote through SSM...")
        self.runner.run(
            [
                "nix", "run", "nixpkgs#nixos-rebuild", "--", "switch",
                "--flake", f"{self.flake_dir}#kirocrew-ec2",
                "--target-host", f"root@{remote.instance_id}",
                "--build-host", f"root@{remote.instance_id}",
            ],
            env=inherited_environment(NIX_SSHOPTS=remote.nix_ssh_options()),
        )

    def _sync_skills(self, remote: RemoteHost) -> None:
        """Give claude-remote the skills this laptop's Claude has.

        The repo is public and many skills are Readpeak-internal, so they stay
        out of the store and are copied over on every deploy instead.
        """
        print("\n» Syncing Claude skills to the claude-remote user...")
        skills = local_skill_dirs(Path.home() / ".claude")
        with tempfile.TemporaryFile() as archive:
            with tarfile.open(fileobj=archive, mode="w:gz", dereference=True) as tar:
                for name, directory in skills.items():
                    tar.add(directory, arcname=name, filter=_skip_junk)
            archive.seek(0)
            remote.run("root", SYNC_SKILLS_SCRIPT, stdin=archive)
        print(f"  ✓ {len(skills)} skills synced")

    def _restart_pasta(self, remote: RemoteHost) -> None:
        """Start or restart the pasta daemon (system or user service)."""
        print("\n» Starting pasta daemon...")
        remote.run(
            "root",
            """set -e
# Try system service first (EC2/headless), then user service (workstation).
if systemctl list-unit-files pasta-daemon.service >/dev/null 2>&1 && \
   systemctl is-enabled pasta-daemon.service >/dev/null 2>&1; then
  systemctl restart pasta-daemon.service
  echo "pasta-daemon system service restarted"
else
  uid=$(id -u orre)
  if sudo -u orre env XDG_RUNTIME_DIR="/run/user/${uid}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
     systemctl --user list-unit-files pasta.service >/dev/null 2>&1; then
    sudo -u orre env XDG_RUNTIME_DIR="/run/user/${uid}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
      systemctl --user restart pasta.service
    echo "pasta user service restarted"
  else
    echo "pasta service not found (first deploy — will start after next rebuild)"
  fi
fi
""",
            check=False,
        )
        print("  ✓ Pasta daemon started")

    def _sync_repositories(self, remote: RemoteHost) -> list[str]:
        """Run the declarative protected-mirror and checkout services."""
        print("\n» Syncing code repositories...")
        result = remote.run(
            "root",
            r"""fetch_failed=0
sync_failed=0
systemctl restart repo-fetch.service || fetch_failed=1
systemctl start repo-sync.service || sync_failed=1
systemctl is-active --quiet repo-fetch.timer || true
if [ "$fetch_failed" -ne 0 ] || [ "$sync_failed" -ne 0 ]; then
  exit 1
fi
""",
            capture=True,
            check=False,
        )
        if result.returncode != 0:
            print("  ⚠ One or more repository operations need attention")
            return ["repo-sync"]
        print("  ✓ All repositories ready")
        return []

    # ── Code Review Graph ────────────────────────────────────────────────────

    def _setup_code_review_graph(self, remote: RemoteHost) -> None:
        """Install code-review-graph and build graphs for repos that lack one."""
        print("\n» Setting up code-review-graph...")
        # Clean up the legacy orre-owned CRG install/state. CRG used to run as
        # the orre user; it now runs as kirocrew (see kirocrew-code.nix), so the
        # old binary, uv tool venv, and daemon state under /home/orre are dead.
        # Best-effort: a fresh box or an already-cleaned box just skips these.
        remote.run(
            "root",
            r"""set +e
# Stop any lingering orre-side daemon still registered from the old layout.
sudo -u orre -H env PATH="/home/orre/.local/bin:/run/current-system/sw/bin:$PATH" \
  code-review-graph daemon stop >/dev/null 2>&1
# Uninstall the old uv tool (removes the venv + the ~/.local/bin shim).
sudo -u orre -H env PATH="/etc/profiles/per-user/orre/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:$PATH" \
  uv tool uninstall code-review-graph >/dev/null 2>&1
# Remove orphaned state and any leftover binary/venv.
rm -rf /home/orre/.code-review-graph \
       /home/orre/.local/share/uv/tools/code-review-graph \
       /home/orre/.local/bin/code-review-graph
true
""",
        )
        # Install the validated version used by the declarative service, as the
        # kirocrew user (the CRG sync/daemon units and the gateway all run as
        # kirocrew). `uv tool install` drops the binary at
        # /var/lib/kirocrew/.local/bin/code-review-graph, which the units
        # reference. uv itself is provided system-wide (environment.systemPackages
        # in kirocrew.nix), so it is on the default Nix path for any user.
        # --force ensures a clean reinstall, repairing a partial/corrupt env.
        #
        # NOTE: the declarative code-review-graph-install.service also performs
        # this install (ordered before the sync/daemon units, so activation
        # succeeds on a fresh box). This launcher step is kept as a belt-and-
        # suspenders early install; both are idempotent.
        remote.run(
            "root",
            r"""set -e
sudo -u kirocrew -H env \
  HOME=/var/lib/kirocrew \
  PATH="/var/lib/kirocrew/.local/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:$PATH" \
  uv tool install --force code-review-graph==2.3.8 2>&1 | tail -3
""",
        )
        # Run the declarative units immediately after deployment instead of
        # duplicating their repository discovery and graph lifecycle logic here.
        remote.run(
            "root",
            r"""set -e
systemctl restart repo-fetch.service || true
systemctl start repo-sync.service || true
systemctl start code-review-graph-sync.service || true
systemctl restart code-review-graph-daemon.service
systemctl is-active --quiet code-review-graph-daemon.service
""",
        )
        print("  ✓ code-review-graph ready and supervised")

    # ── Internal helpers ───────────────────────────────────────────────────────

    def _require_bound_state(self) -> InstanceState:
        state = self.saved_state
        if state is None:
            raise LauncherError(f"No managed instance at {self.store.path}")
        state = self.resources.bind_identity(state)
        if not state.instance_id:
            raise LauncherError("No instance ID in saved state")
        self.saved_state = state
        return state

    def _persist(self, state: InstanceState, lifecycle: str) -> InstanceState:
        updated = state.updated(lifecycle=lifecycle)
        self.store.save(updated)
        self.saved_state = updated
        return updated

    def _remote(self, state: InstanceState) -> RemoteHost:
        if not state.instance_id:
            raise LauncherError("Cannot connect without an instance ID")
        return self.remote_for(state.instance_id)

    def _print_result(self, state: InstanceState, failures: list[str]) -> None:
        print(f"\n✓ Done — instance {state.instance_id} is deployed")
        print(f"  Claude:   {self.script_dir / 'launch-ec2'} claude")
        print(f"  Connect:  {self.script_dir / 'launch-ec2'} connect")
        print(f"  SSH:      {self.script_dir / 'launch-ec2'} ssh")
        if failures:
            print(f"  ⚠ Failed repos: {', '.join(failures)}")


def _append_previous(
    existing: tuple[PreviousInstance, ...],
    item: PreviousInstance | None,
) -> tuple[PreviousInstance, ...]:
    if item is None:
        return existing
    return (*existing, item)

