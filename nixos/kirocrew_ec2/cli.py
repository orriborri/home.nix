"""CLI argument parsing for the EC2 launcher."""
from __future__ import annotations

import argparse
import re
from typing import Sequence

from .models import (
    COMMANDS,
    TICKET_COMMANDS,
    TICKET_PATTERN,
    Arguments,
    LauncherError,
)


def parse_arguments(argv: Sequence[str]) -> Arguments:
    aliases = {
        "--obsidian": "obsidian",
        "--stop": "stop",
        "--destroy": "destroy",
        "--rebuild": "rebuild",
        "--resize": "resize",
        "--new": "new",
        "--ssh": "ssh",
        "--connect": "connect",
        "--claude": "claude",
    }
    normalized = [aliases.get(argument, argument) for argument in argv]
    selected_commands = [argument for argument in normalized if argument in COMMANDS]
    if len(selected_commands) > 1:
        raise LauncherError("Specify exactly one launcher command")
    command = selected_commands[0] if selected_commands else "start"
    if selected_commands:
        normalized.remove(command)

    # `resize` takes the target instance type as a bare positional
    # (`resize t4g.2xlarge`). Pull it out here so the generic positional parse
    # below doesn't mistake it for the profile slot. `--instance-type` still
    # works too and takes precedence; a legacy positional is the final fallback.
    resize_type: str | None = None
    if command == "resize":
        # An EC2 instance type looks like "<family><size>.<class>" e.g.
        # t4g.2xlarge, m7g.large, c7g.xlarge — a token containing a dot and no
        # slash, not an option flag. Match the first such BARE positional, but
        # never consume the value that belongs to --instance-type (that stays
        # for argparse to bind).
        for index, argument in enumerate(normalized):
            preceded_by_opt = index > 0 and normalized[index - 1] in {
                "--instance-type",
                "--profile",
                "--region",
                "--ami",
            }
            if (
                "." in argument
                and not argument.startswith("-")
                and "/" not in argument
                and not preceded_by_opt
            ):
                resize_type = argument
                normalized.pop(index)
                break

    # Ticket commands take the ticket ID as their first bare positional, so it
    # does not land in the legacy profile slot. Validated after parsing.
    ticket: str | None = None
    if command in TICKET_COMMANDS:
        for index, argument in enumerate(normalized):
            preceded_by_opt = index > 0 and normalized[index - 1] in {
                "--instance-type",
                "--profile",
                "--region",
                "--ami",
            }
            if not argument.startswith("-") and not preceded_by_opt:
                ticket = normalized.pop(index)
                break

    parser = argparse.ArgumentParser(
        prog="launch-ec2",
        usage="launch-ec2 [COMMAND] [profile] [region] [instance-type] [ami-id] [OPTIONS]",
        description="Manage the KiroCrew EC2 instance through AWS SSM.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "commands:\n"
            "  start              launch or resume and rebuild (default)\n"
            "  obsidian           start or resume and open Obsidian at https://127.0.0.1:14500\n"
            "  connect            open a direct SSM session to the instance\n"
            "  ssh                open interactive shell with X11 forwarding\n"
            "  claude             log in and start Claude Remote Control (env: kirocrew)\n"
            "  analyze TICKET     run /analyze-ticket TICKET in a sandboxed Claude session\n"
            "                     on this terminal (e.g. analyze RP-123)\n"
            "  implement TICKET   run /implement-ticket TICKET the same way; needs\n"
            "                     analyze first, resumes from the ticket's todo.md\n"
            "  stop               stop the saved instance\n"
            "  destroy            permanently terminate the saved instance\n"
            "  rebuild            rebuild the saved instance\n"
            "  resize TYPE        stop, change instance type, and restart\n"
            "                     (e.g. resize t4g.2xlarge). Preserves the disk\n"
            "                     and all state; the instance briefly goes down.\n"
            "  new                launch a new instance"
        ),
    )
    parser.add_argument("legacy_profile", nargs="?")
    parser.add_argument("legacy_region", nargs="?")
    parser.add_argument("legacy_instance_type", nargs="?")
    parser.add_argument("legacy_ami", nargs="?")
    parser.add_argument("--profile", dest="profile_option", help="AWS profile")
    parser.add_argument("--region", dest="region_option", help="AWS region")
    parser.add_argument(
        "--instance-type", dest="instance_type_option", help="EC2 instance type"
    )
    parser.add_argument("--ami", dest="ami_option", help="AMI ID")
    parsed = parser.parse_args(normalized)
    if command in TICKET_COMMANDS:
        if not ticket:
            parser.error(
                f"{command} requires a ticket ID, e.g. 'launch-ec2 {command} RP-123'"
            )
        if not re.fullmatch(TICKET_PATTERN, ticket):
            parser.error(f"'{ticket}' is not a ticket ID like RP-123")
    resolved_instance_type = (
        parsed.instance_type_option or resize_type or parsed.legacy_instance_type
    )
    if command == "resize" and not resolved_instance_type:
        parser.error(
            "resize requires a target instance type, e.g. "
            "'launch-ec2 resize t4g.2xlarge'"
        )
    return Arguments(
        command=command,
        profile=parsed.profile_option or parsed.legacy_profile,
        region=parsed.region_option or parsed.legacy_region,
        instance_type=resolved_instance_type,
        ami=parsed.ami_option or parsed.legacy_ami,
        ticket=ticket,
    )
