"""Serve Ghost's backend for one Nativ session: loopback only, random port, bearer token.

This wraps Ghost's unmodified app so that only this Nativ session can reach it. It prints one JSON
line with the port, and exits (with any jobs it started) when its stdin closes, so it cannot outlive Nativ.
"""

import hmac
import json
import os
import re
import runpy
import signal
import socket
import sys
import threading
import time

TOKEN = os.environ.pop("NATIV_GHOST_TOKEN", "")


class TokenOnly:
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] == "lifespan":
            return await self.app(scope, receive, send)
        sent = dict(scope.get("headers") or []).get(b"authorization", b"")
        if scope["type"] == "http" and hmac.compare_digest(sent, b"Bearer " + TOKEN.encode()):
            return await self.app(scope, receive, send)
        if scope["type"] == "websocket":
            return await send({"type": "websocket.close", "code": 1008})
        await send({"type": "http.response.start", "status": 401, "headers": []})
        await send({"type": "http.response.body", "body": b""})


class LookOnly:
    """Serve only the routes Nativ uses, and refuse the ones that would drive a real phone at once.

    Ghost's API can also tap, type and run commands on a phone directly; none of that is reachable.
    """

    ROUTES = (
        ("GET", r"/api/(health|skills|schedules|explorer/(runs|status)|scheduler/(queue|history))"),
        ("POST", r"/nativ/(claim|release|shown)"),
        ("POST", r"/api/scheduler/queue/[0-9]+/kill"),
        ("POST", r"/api/schedules(/[0-9]+/toggle)?"),
        ("DELETE", r"/api/schedules/[0-9]+"),
        ("POST", r"/api/skills/create-from-recording"),
        ("PUT", r"/api/skills/[^/]+/update"),
        ("POST", r"/api/skills/[^/]+/run"),
        ("DELETE", r"/api/skills/[^/]+"),
        ("POST", r"/api/explorer/(start|stop)"),
    )

    def __init__(self, app, may_drive):
        self.app = app
        self.may_drive = may_drive

    @staticmethod
    def drives(path):
        return path == "/api/explorer/start" or (path.startswith("/api/skills/") and path.endswith("/run"))

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        method, path = scope["method"], scope["path"]
        if not any(method == verb and re.fullmatch(pattern, path) for verb, pattern in self.ROUTES):
            await send({"type": "http.response.start", "status": 403, "headers": []})
            return await send({"type": "http.response.body", "body": b""})
        if method != "POST" or not self.drives(path):
            return await self.app(scope, receive, send)
        messages = []
        while not messages or messages[-1].get("more_body"):
            messages.append(await receive())
        try:
            data = json.loads(b"".join(message.get("body", b"") for message in messages))
            # "device" is what both routes act on; without it Ghost would fall back to its default.
            device = data.get("device")
            others = [data.get(key) for key in ("phone_serial", "serial") if data.get(key)]
            refused = not all(self.may_drive(phone) for phone in [device, *others])
        except (ValueError, AttributeError):
            refused = True
        if refused:
            await send({"type": "http.response.start", "status": 403, "headers": [(b"content-type", b"application/json")]})
            return await send({"type": "http.response.body", "body": b'{"detail": "Look only is on for your phone."}'})

        async def replay():
            return messages.pop(0) if messages else await receive()

        return await self.app(scope, replay, send)


def run_skill(runner, arguments):
    """Run Ghost's skill runner with its app launch fixed.

    Replay in ghost-in-the-droid 1.6.0 launches with `am start <package>`, which some phones cannot
    resolve. It exits 0, so the run reports success while the next taps land on the home screen.
    """
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(runner))))
    from gitd.skills import base

    execute = base.RecordedStepAction.execute

    def execute_launching_properly(self):
        package = self._step.get("package")
        if self._step.get("action") != "launch" or not package:
            return execute(self)
        output = self.device.adb("shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1")
        if "No activities found" in str(output):
            return base.ActionResult(success=False, error=f"could not open {package}")
        return base.ActionResult(success=True)

    base.RecordedStepAction.execute = execute_launching_properly
    sys.argv = [runner, *arguments]
    runpy.run_path(runner, run_name="__main__")


def use_skill_runner():
    """Start skill jobs through `run_skill` above."""
    from gitd.services import job_engine

    build = job_engine._build_scheduled_cmd

    def build_through_this_script(job_type, config, phone):
        command = build(job_type, config, phone)
        if command and job_type in ("skill_workflow", "skill_action"):
            # [python, "-u", runner, ...]
            command[2:2] = [os.path.abspath(__file__), "--run-skill"]
        return command

    job_engine._build_scheduled_cmd = build_through_this_script


def add_phone_claims(app):
    """One driver per phone: Nativ claims a phone, or Ghost starts a job on it, never both.

    Both sides take the same lock, so there is no gap between checking and starting.
    """
    from fastapi import HTTPException
    from gitd.routers import explorer
    from gitd.services import job_engine

    lock = threading.RLock()
    held = set()
    # Which kind of device the page is showing. Nothing launches until Nativ says.
    shown = {"kind": None}

    def allowed(phone):
        # Look only: nothing is ever run on a real phone from here.
        return kind_of(phone) == "emulator" and shown["kind"] == "emulator"

    def kind_of(phone):
        return "emulator" if re.fullmatch(r"emulator-[0-9]+", str(phone)) else "phone"

    launch = job_engine._launch_scheduled_job

    def exploring(phone):
        proc = explorer._active_proc.get("proc")
        return proc is not None and proc.poll() is None and explorer._active_proc.get("device") == phone

    def launch_unless_claimed(db, job_row):
        with lock:
            phone = job_row.get("phone_serial")
            # An unlaunched job stays queued and is tried again on the next tick.
            if allowed(phone) and phone not in held and not exploring(phone):
                launch(db, job_row)

    job_engine._launch_scheduled_job = launch_unless_claimed

    @app.post("/nativ/claim")
    def claim(data: dict):
        phone = data.get("device")
        with lock:
            job = job_engine._phone_procs.get(phone)
            if phone in held or exploring(phone) or (job and job["proc"].poll() is None):
                raise HTTPException(409, "The phone is busy with another Ghost task.")
            held.add(phone)
        return {"ok": True}

    @app.post("/nativ/shown")
    def show(data: dict):
        """Jobs for the kind of device that is not on screen never start."""
        with lock:
            shown["kind"] = data.get("kind")
        return {"ok": True}

    def may_drive(phone):
        """Skill runs and exploring start at once, outside the queue."""
        return kind_of(phone) == "emulator"

    app.add_middleware(LookOnly, may_drive=may_drive)

    @app.post("/nativ/release")
    def release(data: dict):
        with lock:
            held.discard(data.get("device"))
        return {"ok": True}


def stop_when_parent_goes():
    sys.stdin.buffer.read()
    os.killpg(0, signal.SIGTERM)
    time.sleep(5)
    os.killpg(0, signal.SIGKILL)


def main():
    if sys.argv[1:2] == ["--run-skill"]:
        return run_skill(sys.argv[2], sys.argv[3:])
    if not TOKEN:
        sys.exit("NATIV_GHOST_TOKEN is required")
    os.setpgrp()

    import uvicorn
    from gitd.app import create_app

    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    print(json.dumps({"port": listener.getsockname()[1]}), flush=True)
    threading.Thread(target=stop_when_parent_goes, daemon=True).start()
    app = create_app()
    add_phone_claims(app)
    use_skill_runner()
    config = uvicorn.Config(TokenOnly(app), log_level="warning", access_log=False)
    uvicorn.Server(config).run(sockets=[listener])


if __name__ == "__main__":
    main()
