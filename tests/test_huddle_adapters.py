"""Contract fixtures for the thin Codex and Antigravity huddle adapters."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

HUDDLE_DIR = Path(__file__).parent.parent / "lib"


@pytest.mark.parametrize(
    "adapter",
    ["huddle-codex-adapter.cjs", "huddle-antigravity-adapter.cjs"],
)
def test_adapters_never_launch_git_maintenance(adapter: str) -> None:
    source = (HUDDLE_DIR / adapter).read_text()
    assert "huddle-main-watch" not in source
    assert "huddle-service.sh" not in source


@pytest.fixture()
def adapter_dir(tmp_path: Path) -> Path:
    """Copy adapters beside tiny script doubles, preserving their __dirname seam."""
    for name in ("huddle-codex-adapter.cjs", "huddle-antigravity-adapter.cjs"):
        shutil.copy2(HUDDLE_DIR / name, tmp_path / name)

    for name, reply in (
        ("huddle-session-start.sh", "session context"),
        ("huddle-poll.sh", "poll context"),
    ):
        (tmp_path / name).write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            f'cat > "$HUDDLE_CAPTURE_DIR/{name}.json"\n'
            f"printf '%s\\n' '{reply}'\n"
        )
        (tmp_path / name).chmod(0o755)

    (tmp_path / "huddle-pr-announce.sh").write_text(
        "#!/usr/bin/env bash\n"
        "set -euo pipefail\n"
        'cat > "$HUDDLE_CAPTURE_DIR/pr-announce.json"\n'
    )
    (tmp_path / "huddle-pr-announce.sh").chmod(0o755)
    return tmp_path


def run_adapter(
    adapter_dir: Path,
    adapter: str,
    *args: str,
    payload: dict[str, object],
    extra_env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    capture_dir = adapter_dir / "captured"
    capture_dir.mkdir(exist_ok=True)
    return subprocess.run(
        ["node", str(adapter_dir / adapter), *args],
        cwd=adapter_dir,
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        check=True,
        env=os.environ | {"HUDDLE_CAPTURE_DIR": str(capture_dir)} | (extra_env or {}),
    )


def install_fake_git_gh(
    adapter_dir: Path,
    *,
    branch: str = "feat/test-branch",
    gh_stdout: str = "[]",
    gh_exit: int = 0,
) -> tuple[dict[str, str], Path]:
    """Install fake `git` and `gh` binaries on PATH and return (env_override, gh_log)."""
    bin_dir = adapter_dir / "fake-bin"
    bin_dir.mkdir(exist_ok=True)
    gh_log = adapter_dir / "captured" / "gh-args.log"
    gh_log.parent.mkdir(exist_ok=True)
    if gh_log.exists():
        gh_log.unlink()

    fake_git = bin_dir / "git"
    fake_git.write_text(
        "#!/usr/bin/env bash\n"
        f"printf '%s\\n' '{branch}'\n"
    )
    fake_git.chmod(0o755)

    fake_gh = bin_dir / "gh"
    fake_gh.write_text(
        "#!/usr/bin/env bash\n"
        f'printf \'%s\\n\' "$*" >> "{gh_log}"\n'
        f"printf '%s\\n' '{gh_stdout}'\n"
        f"exit {gh_exit}\n"
    )
    fake_gh.chmod(0o755)
    path_env = f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}"
    return {"PATH": path_env}, gh_log


def captured(adapter_dir: Path, name: str) -> dict[str, str]:
    return json.loads((adapter_dir / "captured" / f"{name}.json").read_text())


def test_codex_start_passes_its_real_contract_to_core(adapter_dir: Path) -> None:
    payload = {
        "session_id": "codex-session",
        "transcript_path": "/real/codex.jsonl",
        "cwd": str(adapter_dir),
    }
    result = run_adapter(
        adapter_dir, "huddle-codex-adapter.cjs", "start", payload=payload
    )

    assert json.loads(result.stdout) == {
        "continue": True,
        "hookSpecificOutput": {
            "hookEventName": "SessionStart",
            "additionalContext": "session context\n",
        },
    }
    expected = {
        **payload,
        "hook_event_name": "SessionStart",
        "source": "startup",
        "harness": "Codex",
    }
    assert captured(adapter_dir, "huddle-session-start.sh") == expected
    assert not (adapter_dir / "captured" / "pr-announce.json").exists()


def test_codex_start_uses_thread_id_as_huddle_session_id(adapter_dir: Path) -> None:
    payload = {"threadId": "codex-thread", "cwd": str(adapter_dir)}
    result = run_adapter(
        adapter_dir, "huddle-codex-adapter.cjs", "start", payload=payload
    )

    assert json.loads(result.stdout) == {
        "continue": True,
        "hookSpecificOutput": {
            "hookEventName": "SessionStart",
            "additionalContext": "session context\n",
        },
    }
    expected = {
        "session_id": "codex-thread",
        "transcript_path": "",
        "cwd": str(adapter_dir),
        "hook_event_name": "SessionStart",
        "source": "startup",
        "harness": "Codex",
    }
    assert captured(adapter_dir, "huddle-session-start.sh") == expected
    assert not (adapter_dir / "captured" / "pr-announce.json").exists()


def test_codex_post_tool_preserves_event_and_uses_poll(adapter_dir: Path) -> None:
    payload = {
        "sessionId": "codex-session",
        "transcriptPath": "/real/codex.jsonl",
        "cwd": str(adapter_dir),
    }
    result = run_adapter(
        adapter_dir, "huddle-codex-adapter.cjs", "post-tool", payload=payload
    )

    assert json.loads(result.stdout) == {
        "continue": True,
        "hookSpecificOutput": {
            "hookEventName": "PostToolUse",
            "additionalContext": "poll context\n",
        },
    }
    expected = {
        "session_id": "codex-session",
        "transcript_path": "/real/codex.jsonl",
        "cwd": str(adapter_dir),
        "hook_event_name": "PostToolUse",
        "source": "startup",
        "harness": "Codex",
    }
    assert captured(adapter_dir, "huddle-poll.sh") == expected
    assert captured(adapter_dir, "pr-announce") == payload


def test_codex_manifest_hooks_point_at_the_stable_entrypoint() -> None:
    """Codex pins hook trust to a hash of each handler at a positional key.

    Editing a command string — or reordering matcher groups — silently revokes
    trust, and the hook then stops firing while still reporting as enabled. So
    every Codex hook must name `bin/huddle-hook`, never a lib script directly;
    all churn belongs inside that entrypoint, below the trust boundary.
    """
    manifest = Path(__file__).parent.parent / ".codex-plugin" / "plugin.json"
    hooks = json.loads(manifest.read_text())["hooks"]["hooks"]

    assert set(hooks) == {"SessionStart", "UserPromptSubmit", "PostToolUse"}
    for event, groups in hooks.items():
        for group in groups:
            for handler in group["hooks"]:
                assert "/bin/huddle-hook" in handler["command"], (
                    f"{event} hook must dispatch through bin/huddle-hook, "
                    f"not {handler['command']}"
                )


def test_antigravity_first_invocation_returns_system_message_session_context(
    adapter_dir: Path,
) -> None:
    payload = {
        "conversationId": "anti-session",
        "transcriptPath": "/real/anti.jsonl",
        "workspacePaths": [str(adapter_dir)],
        "invocationNum": 0,
    }
    result = run_adapter(
        adapter_dir, "huddle-antigravity-adapter.cjs", "before-agent", payload=payload
    )

    assert json.loads(result.stdout) == {
        "injectSteps": [{"systemMessage": {"systemMessage": "session context"}}]
    }
    expected = {
        "session_id": "anti-session",
        "transcript_path": "/real/anti.jsonl",
        "cwd": str(adapter_dir),
        "hook_event_name": "SessionStart",
        "source": "startup",
    }
    assert captured(adapter_dir, "huddle-session-start.sh") == expected
    assert not (adapter_dir / "captured" / "pr-announce.json").exists()


def test_antigravity_later_invocation_uses_system_message_and_skips_non_pr_post_tool(
    adapter_dir: Path,
) -> None:
    later = {
        "conversationId": "anti-session",
        "transcriptPath": "/real/anti.jsonl",
        "workspacePaths": [str(adapter_dir)],
        "invocationNum": 2,
    }
    result = run_adapter(
        adapter_dir, "huddle-antigravity-adapter.cjs", "before-agent", payload=later
    )

    assert json.loads(result.stdout) == {
        "injectSteps": [{"systemMessage": {"systemMessage": "poll context"}}]
    }
    expected_poll = {
        "session_id": "anti-session",
        "transcript_path": "/real/anti.jsonl",
        "cwd": str(adapter_dir),
        "hook_event_name": "UserPromptSubmit",
        "source": "startup",
    }
    assert captured(adapter_dir, "huddle-poll.sh") == expected_poll

    result = run_adapter(
        adapter_dir, "huddle-antigravity-adapter.cjs", "post-tool", payload=later
    )
    assert json.loads(result.stdout) == {}
    assert not (adapter_dir / "captured" / "pr-announce.json").exists()


def test_antigravity_post_tool_run_command_gh_pr_create_resolves_and_announces(
    adapter_dir: Path,
) -> None:
    gh_json = json.dumps(
        [
            {
                "number": 42,
                "title": "feat: antigravity parity (PP-ag01)",
                "url": "https://github.com/timothyfroehlich/PinPoint/pull/42",
            }
        ]
    )
    extra_env, gh_log = install_fake_git_gh(
        adapter_dir, branch="feat/antigravity-parity", gh_stdout=gh_json
    )
    payload = {
        "conversationId": "anti-session",
        "transcriptPath": "/real/anti.jsonl",
        "cwd": str(adapter_dir),
        "toolCall": {
            "id": "toolu_01",
            "name": "run_command",
            "args": {
                "CommandLine": "git push -u origin feat/antigravity-parity && gh pr create --draft --title 'feat: antigravity parity (PP-ag01)'"
            },
        },
    }
    result = run_adapter(
        adapter_dir,
        "huddle-antigravity-adapter.cjs",
        "post-tool",
        payload=payload,
        extra_env=extra_env,
    )

    assert json.loads(result.stdout) == {}
    assert (
        gh_log.read_text().strip()
        == "pr list --head feat/antigravity-parity --state open --limit 1 --json number,title,url"
    )
    assert captured(adapter_dir, "pr-announce") == {
        "session_id": "anti-session",
        "transcript_path": "/real/anti.jsonl",
        "cwd": str(adapter_dir),
        "hook_event_name": "PostToolUse",
        "tool_name": "run_command",
        "tool_input": payload["toolCall"]["args"],
        "tool_response": {
            "number": 42,
            "title": "feat: antigravity parity (PP-ag01)",
            "html_url": "https://github.com/timothyfroehlich/PinPoint/pull/42",
        },
    }


def test_antigravity_post_tool_call_mcp_tool_create_pr_resolves_with_args(
    adapter_dir: Path,
) -> None:
    gh_json = json.dumps(
        [
            {
                "number": 88,
                "title": "feat: mcp pr (PP-mcp1)",
                "url": "https://github.com/timothyfroehlich/huddle/pull/88",
            }
        ]
    )
    extra_env, gh_log = install_fake_git_gh(
        adapter_dir, branch="unused-branch", gh_stdout=gh_json
    )
    payload = {
        "conversationId": "anti-session",
        "transcriptPath": "/real/anti.jsonl",
        "cwd": str(adapter_dir),
        "toolCall": {
            "id": "toolu_02",
            "name": "call_mcp_tool",
            "args": {
                "ServerName": "github",
                "ToolName": "create_pull_request",
                "Arguments": {
                    "owner": "timothyfroehlich",
                    "repo": "huddle",
                    "head": "timothyfroehlich:feat/mcp-pr",
                    "base": "main",
                    "title": "feat: mcp pr (PP-mcp1)",
                },
            },
        },
    }
    result = run_adapter(
        adapter_dir,
        "huddle-antigravity-adapter.cjs",
        "post-tool",
        payload=payload,
        extra_env=extra_env,
    )

    assert json.loads(result.stdout) == {}
    assert (
        gh_log.read_text().strip()
        == "pr list --head feat/mcp-pr --state open --limit 1 --json number,title,url --repo timothyfroehlich/huddle"
    )
    assert captured(adapter_dir, "pr-announce")["tool_name"] == "call_mcp_tool"
    assert captured(adapter_dir, "pr-announce")["tool_response"] == {
        "number": 88,
        "title": "feat: mcp pr (PP-mcp1)",
        "html_url": "https://github.com/timothyfroehlich/huddle/pull/88",
    }


def test_antigravity_post_tool_eager_mcp_create_pr_resolves_and_announces(
    adapter_dir: Path,
) -> None:
    gh_json = json.dumps(
        [
            {
                "number": 91,
                "title": "fix: eager mcp (PP-eag1)",
                "url": "https://github.com/timothyfroehlich/PinPoint/pull/91",
            }
        ]
    )
    extra_env, gh_log = install_fake_git_gh(
        adapter_dir, branch="fix/eager", gh_stdout=gh_json
    )
    payload = {
        "conversationId": "anti-session",
        "transcriptPath": "/real/anti.jsonl",
        "cwd": str(adapter_dir),
        "toolCall": {
            "id": "toolu_03",
            "name": "mcp_github_create_pull_request",
            "args": {"title": "fix: eager mcp (PP-eag1)"},
        },
    }
    result = run_adapter(
        adapter_dir,
        "huddle-antigravity-adapter.cjs",
        "post-tool",
        payload=payload,
        extra_env=extra_env,
    )

    assert json.loads(result.stdout) == {}
    assert (
        gh_log.read_text().strip()
        == "pr list --head fix/eager --state open --limit 1 --json number,title,url"
    )
    assert (
        captured(adapter_dir, "pr-announce")["tool_name"]
        == "mcp_github_create_pull_request"
    )
    assert captured(adapter_dir, "pr-announce")["tool_response"]["number"] == 91


def test_antigravity_post_tool_skips_when_tool_errored(adapter_dir: Path) -> None:
    gh_json = json.dumps([{"number": 42, "title": "should not post", "url": "https://x"}])
    extra_env, gh_log = install_fake_git_gh(adapter_dir, gh_stdout=gh_json)
    payload = {
        "conversationId": "anti-session",
        "cwd": str(adapter_dir),
        "error": "exit status 1",
        "toolCall": {
            "id": "toolu_04",
            "name": "run_command",
            "args": {"CommandLine": "gh pr create --fill"},
        },
    }
    result = run_adapter(
        adapter_dir,
        "huddle-antigravity-adapter.cjs",
        "post-tool",
        payload=payload,
        extra_env=extra_env,
    )

    assert json.loads(result.stdout) == {}
    assert not gh_log.exists()
    assert not (adapter_dir / "captured" / "pr-announce.json").exists()


@pytest.mark.parametrize(
    "tool_call",
    [
        {"name": "run_command", "args": {"CommandLine": "git status"}},
        {"name": "run_command", "args": {"CommandLine": "gh pr view 42 --json title"}},
        {"name": "run_command", "args": {"CommandLine": "echo 'gh pr create'"}},
        {"name": "run_command", "args": {"CommandLine": "gh pr create --help"}},
        {
            "name": "call_mcp_tool",
            "args": {"ServerName": "github", "ToolName": "list_issues"},
        },
        {
            "name": "call_mcp_tool",
            "args": {"ServerName": "other", "ToolName": "create_pull_request"},
        },
        {"name": "read_file", "args": {"Path": "/tmp/a.txt"}},
    ],
)
def test_antigravity_post_tool_skips_non_pr_calls(
    adapter_dir: Path, tool_call: dict[str, object]
) -> None:
    gh_json = json.dumps([{"number": 42, "title": "should not post", "url": "https://x"}])
    extra_env, gh_log = install_fake_git_gh(adapter_dir, gh_stdout=gh_json)
    payload = {
        "conversationId": "anti-session",
        "cwd": str(adapter_dir),
        "toolCall": tool_call,
    }
    result = run_adapter(
        adapter_dir,
        "huddle-antigravity-adapter.cjs",
        "post-tool",
        payload=payload,
        extra_env=extra_env,
    )

    assert json.loads(result.stdout) == {}
    assert not gh_log.exists()
    assert not (adapter_dir / "captured" / "pr-announce.json").exists()


def test_antigravity_post_tool_fails_open_when_gh_fails_or_head_detached(
    adapter_dir: Path,
) -> None:
    extra_env, _ = install_fake_git_gh(adapter_dir, gh_stdout="", gh_exit=1)
    payload = {
        "conversationId": "anti-session",
        "cwd": str(adapter_dir),
        "toolCall": {
            "id": "toolu_05",
            "name": "run_command",
            "args": {"CommandLine": "gh pr create --fill"},
        },
    }
    result = run_adapter(
        adapter_dir,
        "huddle-antigravity-adapter.cjs",
        "post-tool",
        payload=payload,
        extra_env=extra_env,
    )
    assert json.loads(result.stdout) == {}
    assert not (adapter_dir / "captured" / "pr-announce.json").exists()

    extra_env_detached, gh_log = install_fake_git_gh(
        adapter_dir, branch="HEAD", gh_stdout='[{"number": 42, "title": "t", "url": "u"}]'
    )
    result = run_adapter(
        adapter_dir,
        "huddle-antigravity-adapter.cjs",
        "post-tool",
        payload=payload,
        extra_env=extra_env_detached,
    )
    assert json.loads(result.stdout) == {}
    assert not gh_log.exists()
    assert not (adapter_dir / "captured" / "pr-announce.json").exists()
