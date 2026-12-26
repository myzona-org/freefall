"""A Return, Space or spaced text that would ask only because the focused
element is unknown is assessed again with the client's fresh focus report.

Lines are gated as the model streams them, before the lines before them run,
so `press cmd+l`, `type "site"`, `press return` in one reply assessed the
Return with no focused element and asked. With nobody at the keyboard the
confirmation timed out and the task stopped with "command failed or denied".
Now the brain, in command order, waits briefly for the client's report of
what has focus after the earlier lines ran, and puts that element through
the gate's own rules: Chrome's address bar runs, a chat composer, a Send
button, a field in a dialog or no report at all still ask. The gate's
verdicts are unchanged (gate.py decides, with better information).

The brain's own focus wait (SessionBrain.await_focus, tests/test_focus_wait.py)
helps only when the report is already due as the line streams; these three
lines stream in one reply, before the first has run, so without the re-check
the Return asked whether the planner streamed them at once or at a real
model's pace.
"""

import asyncio
import json
from types import SimpleNamespace

import pytest

from freefall.providers.fake import FakeProvider
from freefall.server import dispatch

from brain_host import as_brain_host
from test_elements import client
from test_server import send

LOW = 0.1 * 4
STATE = dict(held=[], frontmost_app="FixtureApp", pointer=dict(x=1, y=1))
BAR = dict(role="AXTextField", title="Address and search bar")  # Chrome's omnibox
SEARCH = dict(role="AXSearchField", title="Search")
CHAT = dict(role="AXTextArea", title="Message")
SEND = dict(role="AXButton", title="Send")
BROWSER_RETURN = 'press cmd+l\ntype "example.com"\npress return\ndone "x"\n'
UNKNOWN = "press return (the focused element is unknown)"


def reporting(element, *, delay=0.05, state=STATE, only=None):
    """An `on_cmd` that reports `element` as the focus after every line (or
    after the lines in `only`), stamped with that line's cmd_id."""

    async def on_cmd(ws, c, ran):
        if only is not None and c["line"] not in only:
            return
        await asyncio.sleep(delay)  # after the server noted the focus move
        data = dict(state)
        if element is not None:
            data["ax_focus"] = dict(element, after_cmd=c["cmd_id"])
        await send(ws, "client.state", **data)

    return on_cmd


async def replay(monkeypatch, script, *, on_cmd=None, target="FixtureApp", risk=LOW, pace=None):
    """Run one task written by the fake planner; every confirmation is
    refused. `pace`: (chunk, seconds between chunks), a real model's stream.
    Returns (lines run, confirmations asked)."""
    monkeypatch.setenv("FREEFALL_FAKE_ANSWERS", json.dumps({"risk": risk, "step_done": 1.0}))
    chunk, delay = pace or (1000, 0.0)
    planner = FakeProvider(script=script, delay_s=delay, chunk=chunk)
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
    monkeypatch.setattr(dispatch, "FOCUS_REPORT_LAG_S", 0.0)
    as_brain_host(monkeypatch, "macos")
    ran, asked = [], []
    async with client(target=target, decider="fake", platform="macos") as (ws, s):
        await asyncio.sleep(0.05)
        await send(ws, "input.text.append", text="Tidy up.")
        async with asyncio.timeout(10):
            while True:
                event = json.loads(await ws.recv())
                kind, data = event["type"], event["data"]
                if kind == "computer.commands":
                    for c in data["cmds"]:
                        if not c["line"].startswith("done "):
                            ran.append(c["line"])
                        await send(ws, "computer.command.results", results=[dict(cmd_id=c["cmd_id"], at=1, ok=True)])
                        if on_cmd:
                            await on_cmd(ws, c, ran)
                elif kind == "confirm.request":
                    asked.append(data["summary"])
                    await send(ws, "confirm.reply", confirm_id=data["confirm_id"], approved=False)
                elif kind == "task.updated" and data.get("state") in ("done", "failed", "stopped", "cancelled"):
                    return ran, asked


def run(monkeypatch, *args, **kw):
    return asyncio.run(replay(monkeypatch, *args, **kw))


# ----------------------------------------------- the address bar runs
@pytest.mark.parametrize("field", [BAR, SEARCH], ids=["chrome-address-bar", "search-field"])
def test_return_after_cmd_l_and_type_runs_when_the_client_reports_the_address_bar(monkeypatch, field):
    ran, asked = run(monkeypatch, [BROWSER_RETURN], on_cmd=reporting(field))
    assert asked == [] and ran == ["press cmd+l", 'type "example.com"', "press return"], (ran, asked)


def test_the_return_runs_when_the_lines_stream_at_a_models_pace(monkeypatch):
    # About half a second between lines: the Return still streams before the
    # settled report of the `type` can come, so the re-check is what reads it.
    ran, asked = run(monkeypatch, [BROWSER_RETURN], on_cmd=reporting(BAR), pace=(12, 0.4))
    assert asked == [] and ran == ["press cmd+l", 'type "example.com"', "press return"], (ran, asked)


def test_spaced_text_after_cmd_l_runs_in_the_address_bar(monkeypatch):
    ran, asked = run(monkeypatch, ['press cmd+l\ntype "space news"\npress return\ndone "x"\n'], on_cmd=reporting(BAR))
    assert asked == [] and ran == ["press cmd+l", 'type "space news"', "press return"], (ran, asked)


def test_a_report_read_after_the_last_line_is_enough(monkeypatch):
    # Only the `type` (the last focus-moving line before the Return) is reported.
    ran, asked = run(monkeypatch, [BROWSER_RETURN], on_cmd=reporting(BAR, only={'type "example.com"'}))
    assert asked == [] and "press return" in ran, (ran, asked)


# ----------------------------------------------- everything else still asks
def test_a_fresh_report_of_a_chat_composer_still_asks_and_names_it(monkeypatch):
    ran, asked = run(monkeypatch, [BROWSER_RETURN], on_cmd=reporting(CHAT))
    assert "press return" not in ran
    assert asked == ['press return (the focused element is textarea "Message", where Return may send)'], asked


def test_a_fresh_report_of_a_send_button_still_asks_for_space(monkeypatch):
    ran, asked = run(monkeypatch, ['press tab\npress space\ndone "x"\n'], on_cmd=reporting(SEND))
    assert asked == ['press space (button "Send")'] and "press space" not in ran, (ran, asked)


def test_an_address_bar_inside_a_dialog_is_not_read_this_way(monkeypatch):
    in_dialog = dict(BAR, context="Delete this site's data?")
    ran, asked = run(monkeypatch, [BROWSER_RETURN], on_cmd=reporting(in_dialog))
    assert asked == [UNKNOWN] and "press return" not in ran, (ran, asked)


def test_no_report_in_time_asks_as_before(monkeypatch):
    ran, asked = run(monkeypatch, [BROWSER_RETURN])
    assert asked == [UNKNOWN] and "press return" not in ran, (ran, asked)


def test_a_report_from_before_the_type_ran_does_not_count(monkeypatch):
    # The bar is reported after `press cmd+l` only; the `type` after it moved
    # focus for all the brain knows, and no newer report comes.
    ran, asked = run(monkeypatch, [BROWSER_RETURN], on_cmd=reporting(BAR, only={"press cmd+l"}))
    assert asked == [UNKNOWN] and "press return" not in ran, (ran, asked)


def test_a_report_with_no_focused_element_asks(monkeypatch):
    ran, asked = run(monkeypatch, [BROWSER_RETURN], on_cmd=reporting(None))
    assert asked == [UNKNOWN] and "press return" not in ran, (ran, asked)


def test_a_high_risk_score_still_asks_whatever_the_field(monkeypatch):
    ran, asked = run(monkeypatch, [BROWSER_RETURN], on_cmd=reporting(BAR), risk=0.9 * 4)
    assert asked and "press return" not in ran, (ran, asked)


def test_the_wait_is_bounded(monkeypatch):
    monkeypatch.setattr(dispatch, "FRESH_FOCUS_WAIT_S", 0.2)
    loop = asyncio.new_event_loop()
    try:
        t0 = loop.time()
        ran, asked = loop.run_until_complete(replay(monkeypatch, [BROWSER_RETURN]))
        elapsed = loop.time() - t0
    finally:
        loop.close()
    assert asked == [UNKNOWN] and "press return" not in ran
    assert elapsed < 3.0, elapsed


# ----------------------------------------------- the report must be about the app keys go to
def test_without_a_target_app_the_report_counts_only_with_the_front_app_proven():
    # No target app: the client reads the frontmost app's focus, while
    # Background keys go to the app last opened or clicked. Without
    # `frontmost_bundle` (the client's proof that they are the same app)
    # the report is not used. (A scripted planner cannot act without a
    # target app, so the rule is checked on the brain's method itself.)
    def brain(target_app, state, focus=BAR):
        session = SimpleNamespace(target_app=target_app, state=state)
        b = SimpleNamespace(executor=SimpleNamespace(s=session), _stopping=lambda: False, client_focus=lambda: focus)
        b.focus_names_key_app = lambda: dispatch.SessionBrain.focus_names_key_app(b)
        return b

    assert dispatch.SessionBrain.focus_names_key_app(brain("FixtureApp", {}))
    assert not dispatch.SessionBrain.focus_names_key_app(brain(None, {}))
    assert not dispatch.SessionBrain.focus_names_key_app(brain(None, {"frontmost_bundle": 7}))
    assert dispatch.SessionBrain.focus_names_key_app(brain(None, {"frontmost_bundle": "com.google.Chrome"}))

    fresh = dispatch.SessionBrain.fresh_focus
    assert asyncio.run(fresh(brain("FixtureApp", {}))) == BAR
    assert asyncio.run(fresh(brain(None, {}))) is None
    assert asyncio.run(fresh(brain(None, {"frontmost_bundle": "com.google.Chrome"}))) == BAR
    assert asyncio.run(fresh(brain("FixtureApp", {}, focus=None))) is None  # no report inside the wait
