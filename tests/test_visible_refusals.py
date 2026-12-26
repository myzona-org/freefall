"""A refused line is visible: the task's note names the line and the reason,
and brain.log has a line for it (public #928, #1297, #2018).

Before, a task stopped by a declined confirmation or a client refusal said
only "Task stopped: command failed or denied"; History showed the steps
that ran and no row for the one that did not; brain.log had the same bare
note. Now the stopped note reads `Task stopped: press return did not run:
the focused element is unknown (not confirmed)`, a refusal the planner
recovers from is a note on the task too, and both go to stderr (brain.log)
with the command id. A stop reason the brain sets itself (a second send the
user did not confirm) keeps its own words.
"""

import asyncio
import json

from freefall.commands import parse_line
from freefall.providers.fake import FakeProvider
from freefall.server.dispatch import REFUSAL_REASON_CHARS, refusal_note

from brain_host import as_brain_host
from test_background_recovery import planner, refuse
from test_elements import client as fixture_client
from test_server import ack, client, send, until


# ----------------------------------------------- the note itself
def test_the_refusal_note_names_the_line_and_the_reason():
    cmd = parse_line("press return", width=80, height=60)
    assert refusal_note(cmd, "the focused element is unknown (not confirmed)") == (
        "press return did not run: the focused element is unknown (not confirmed)"
    )
    click = parse_line("click 60 40 left", width=80, height=60)
    assert refusal_note(click, "off_target_window: blocked by another app's window") == (
        "click 60 40 left did not run: off_target_window: blocked by another app's window"
    )
    assert refusal_note(click, None) == "click 60 40 left did not run: refused"


def test_the_note_stays_inside_the_history_cap():
    long_type = parse_line('type "' + "x" * 1001 + '"', width=80, height=60)
    note = refusal_note(long_type, "no_target_app")
    assert note == "type (1001 characters) did not run: no_target_app"
    short = parse_line('type "hello"', width=80, height=60)
    # The typed value itself is never in the note: its length, as everywhere else.
    assert refusal_note(short, "no_target_app") == "type [typed 5 chars: text] did not run: no_target_app"
    verbose = refusal_note(short, "no_effect: " + "why " * 100)
    assert len(verbose) < 300 and verbose.endswith("…")
    assert len(verbose) - len("type [typed 5 chars: text] did not run: ") == REFUSAL_REASON_CHARS
    # A line cut short still keeps its typed value only as a length.
    cut = parse_line('type "' + "y" * 115 + '"', width=80, height=60)  # 122 characters as written
    assert refusal_note(cut, "no_target_app").startswith("type [typed ") and "yyy" not in refusal_note(cut, "x")
    # Keys in a client's error text never reach History or the log.
    assert "sk-abcdefghijklmnopqrstuvwxyz0123456789" not in refusal_note(
        short, "x sk-abcdefghijklmnopqrstuvwxyz0123456789"
    )


# ----------------------------------------------- a declined confirmation
def test_a_declined_line_names_itself_in_the_stopped_note_and_in_brain_log(monkeypatch, capfd):
    monkeypatch.setenv("FREEFALL_FAKE_ANSWERS", json.dumps({"risk": 0.4, "step_done": 1.0}))
    planner_ = FakeProvider(script=['press tab\npress return\ndone "x"\n'], delay_s=0.0)
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner_)
    as_brain_host(monkeypatch, "macos")

    async def run():
        async with fixture_client(decider="fake", platform="macos") as (ws, s):
            await send(ws, "input.text.append", text="Tidy up.")
            async with asyncio.timeout(10):
                while True:
                    event = json.loads(await ws.recv())
                    kind, data = event["type"], event["data"]
                    if kind == "computer.commands":
                        for c in data["cmds"]:
                            await ack(ws, c)
                    elif kind == "confirm.request":
                        await send(ws, "confirm.reply", confirm_id=data["confirm_id"], approved=False)
                    elif kind == "task.updated" and data.get("state") == "stopped":
                        return data["notes"]

    notes = asyncio.run(run())
    assert notes == ["Task stopped: press return did not run: the focused element is unknown (not confirmed)"], notes
    err = capfd.readouterr().err
    assert "c_000000000002 press return did not run: the focused element is unknown (not confirmed)" in err, err
    assert "Task stopped: press return did not run" in err


# ----------------------------------------------- a client refusal
def test_a_recovered_client_refusal_is_a_note_on_the_task_and_in_brain_log(monkeypatch, capfd):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, [["press cmd+l"], ['open "Safari"', 'done "opened Safari"']], seen)

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="open Safari and search for kites")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, first, "no_target_app")
            noted = await until(ws, "task.updated", state="active")
            second = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, second)
            last = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, last)
            done = await until(ws, "task.updated", state="done")
            return noted["notes"], done["notes"]

    noted, final = asyncio.run(run())
    assert noted == ["press cmd+l did not run: no_target_app"], noted
    assert final[0] == "press cmd+l did not run: no_target_app" and len(final) == 2, final
    assert "c_000000000001 press cmd+l did not run: no_target_app" in capfd.readouterr().err


def test_a_drive_refusal_names_the_line_and_the_reason_in_the_stopped_note(monkeypatch, capfd):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, [["click 60 40 left"], ['done "x"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="open Safari and search for kites")
            c = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, c, "off_target_window: blocked by another app's window")
            return (await until(ws, "task.updated", state="stopped"))["notes"]

    notes = asyncio.run(run())
    assert notes == [
        "Task stopped: click 60 40 left did not run: off_target_window: blocked by another app's window"
    ], notes
    err = capfd.readouterr().err
    assert "c_000000000001 click 60 40 left did not run: off_target_window: blocked by another app's window" in err


# ----------------------------------------------- the Mac client's no_effect refusal
def test_no_effect_from_the_client_is_feedback_the_planner_recovers_from(monkeypatch, capfd):
    """The Mac client's Background fallback fails a click or keys the app
    did not react to (`no_effect`, app/Sources/FreefallClient/EffectProbe.swift,
    tests/test_no_effect_recovery.py). The refused line is a note on the
    task, with the reason cut to fit, and a line in brain.log."""
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, [["click 40 30"], ['open "https://example.com"', 'done "opened"']], seen)
    refusal = "no_effect: the app did not react to the posted click within 800 ms (its focus, text, selection and windows did not change, nor did the screen); events posted to an app's process are ignored by some apps"

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="show me the example site")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == "click 40 30"
            await refuse(ws, first, refusal)
            noted = (await until(ws, "task.updated", state="active"))["notes"]
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == 'open "https://example.com"'
            await ack(ws, second)
            await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
            await until(ws, "task.updated", state="done")
            return noted

    noted = asyncio.run(run())
    assert "click 40 30 did not run (no_effect)" in seen[1][1]
    assert noted == ["click 40 30 did not run: " + refusal[: REFUSAL_REASON_CHARS - 1] + "…"], noted
    assert "c_000000000001 click 40 30 did not run: no_effect: the app did not react" in capfd.readouterr().err
