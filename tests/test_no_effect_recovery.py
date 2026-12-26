"""The Mac client's Background fallback posts a click, keys or text to the
app's process and now fails the line with `no_effect` when neither the app
(through Accessibility) nor the screen shows a change within its wait
(app/Sources/FreefallClient/EffectProbe.swift): Chromium browsers and System
Settings ignore events posted that way, and every step was recorded as done
while nothing happened (public #1297, #1662, #2018).

Nothing happened, so in Background mode the planner is told and tries
another way, as for a refusal that posted nothing; in Drive mode the real
pointer is in play and the task stops as for any other error.

No TCP, model or OS input: real WebSocket frames against a fake planner.
"""

import asyncio

from freefall.server.dispatch import RECOVERY_HINTS, recoverable

from brain_host import as_brain_host
from test_background_recovery import planner, refuse
from test_server import ack, client, send, until

NO_EFFECT = (
    "no_effect: the app did not react to the posted click within 800 ms (its focus, text, selection and windows "
    "did not change, nor did the screen); events posted to an app's process are ignored by some apps"
)


def test_no_effect_is_a_background_refusal_the_planner_recovers_from_not_a_drive_one():
    hint = RECOVERY_HINTS["no_effect"]
    assert recoverable(NO_EFFECT, "background") == hint and recoverable(NO_EFFECT, "dry-run") == hint
    assert recoverable(NO_EFFECT, "drive") is None
    # The hint names ways that do not post events, and warns off a repeat.
    assert "Do not repeat the same line" in hint
    for way in ('open "https://..."', "press #N", "type #N", "Drive mode"):
        assert way in hint, way


def test_the_planner_is_told_the_app_ignored_the_click_and_tries_another_way(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, [["click 40 30"], ['open "https://example.com"', 'done "opened"']], seen)

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="show me the example site")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == "click 40 30"
            await refuse(ws, first, NO_EFFECT)
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == 'open "https://example.com"'
            await ack(ws, second)
            await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
            return (await until(ws, "task.updated", state="done"))["state"]

    assert asyncio.run(run()) == "done"
    feedback = seen[1][1]
    assert "click 40 30 did not run (no_effect)" in feedback
    assert "Do not repeat the same line" in feedback and 'open "https://..."' in feedback
