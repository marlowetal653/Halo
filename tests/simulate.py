#!/usr/bin/env python3
"""
Halo end-to-end simulation: the real app binary in --simulate mode, with

  - a fake lid (a file containing "open" / "closed"),
  - a fake LED (levels are logged, the real logo is never touched),
  - no real keep-awake (the root keeper runs as a normal child and only pretends to call pmset),
  - a fake Claude Code registry (session files whose pids are `sleep` processes),
  - hook events fed through the real hook path (`Halo --hook claude|codex`),
  - throw-away preferences and folders under tests/out/ (your ~/.claude, ~/.codex, ~/.halo are not used).

Usage: ./build.sh && python3 tests/simulate.py
"""
import json, os, shutil, signal, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.environ.get("HALO_APP", os.path.join(ROOT, "build/Halo.app/Contents/MacOS/Halo"))
OUT = os.path.join(ROOT, "tests", "out", "sim")
t0 = time.time()
results = []
sleepers = []


def log(msg):
    print(f"[{time.time() - t0:5.1f}s] {msg}", flush=True)


def check(name, ok, detail=""):
    results.append((name, bool(ok), detail))
    log(("PASS " if ok else "FAIL ") + name + (f"  — {detail}" if detail and not ok else ""))


class Sim:
    def __init__(self):
        shutil.rmtree(OUT, ignore_errors=True)
        self.home = os.path.join(OUT, "halo")
        self.claude = os.path.join(OUT, "claude")
        self.codex = os.path.join(OUT, "codex")
        self.sessions = os.path.join(self.claude, "sessions")
        for d in (self.home, self.sessions, self.codex):
            os.makedirs(d)
        self.lid = os.path.join(OUT, "lid")
        self.battery = os.path.join(OUT, "battery")
        self.jobs = os.path.join(OUT, "jobs")
        open(self.jobs, "w").write("")
        self.set_lid("open")
        self.set_battery("80 ac")
        self.env = dict(os.environ, HALO_HOME=self.home, HALO_CLAUDE_DIR=self.claude, HALO_CODEX_HOME=self.codex,
                        HALO_FAKE_LID=self.lid, HALO_FAKE_BATTERY=self.battery, HALO_FAKE_LED="1", HALO_FAKE_JOBS=self.jobs,
                        HALO_POLL="0.5", HALO_LOGO_SETTLE="1", HALO_ESCALATE_AFTER="4")
        # Quiet hours off so the time of day does not change the brightness under test.
        self.app = subprocess.Popen([APP, "--simulate", "240", "-quietHours", "<false/>", "-brightness", "<real>1</real>"],
                                    env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def set_lid(self, s): open(self.lid, "w").write(s)
    def set_battery(self, s): open(self.battery, "w").write(s)

    def lines(self):
        p = os.path.join(self.home, "sim-status.jsonl")
        out = []
        if os.path.exists(p):
            for l in open(p):
                try: out.append(json.loads(l))
                except ValueError: pass
        return out

    def tick(self):
        ticks = [l for l in self.lines() if l.get("tick")]
        return ticks[-1] if ticks else {}

    def wait(self, cond, secs=15):
        end = time.time() + secs
        while time.time() < end:
            if cond(self.tick()): return True
            time.sleep(0.2)
        return False

    def hook(self, agent, event, sid, **fields):
        payload = dict(hook_event_name=event, session_id=sid, cwd="/tmp/demo-project", **fields)
        subprocess.run([APP, "--hook", agent], input=json.dumps(payload).encode(), env=self.env, timeout=10)

    def registry(self, pid, sid, status, waiting_for=None, name="Demo agent"):
        d = dict(pid=pid, sessionId=sid, status=status, statusUpdatedAt=int(time.time() * 1000), name=name, cwd="/tmp/demo-project")
        if waiting_for: d["waitingFor"] = waiting_for
        tmp = os.path.join(self.sessions, f"{pid}.json.tmp")
        open(tmp, "w").write(json.dumps(d))
        os.rename(tmp, os.path.join(self.sessions, f"{pid}.json"))


def sleeper():
    p = subprocess.Popen(["sleep", "600"])
    sleepers.append(p)
    return p


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def main():
    if not os.path.exists(APP):
        sys.exit("build first: ./build.sh")
    real_settings = os.path.expanduser("~/.claude/settings.json")
    before = open(real_settings).read() if os.path.exists(real_settings) else None
    s = Sim()
    try:
        ok = s.wait(lambda t: t.get("on") and t.get("keeper"), 15)
        t = s.tick()
        check("Halo turns on, keeper running", ok and alive(t.get("keeper", 0)), json.dumps(t))
        time.sleep(0.5)
        keeper_lines = [l.get("keeper", "") for l in s.lines() if "keeper" in l and isinstance(l.get("keeper"), str)]
        check("the keeper only pretends (pmset is never called in a simulation)",
              any("disablesleep 1 (dry run)" in k for k in keeper_lines), json.dumps(keeper_lines))
        helper = t.get("keeper", 0)
        check("lid open: LED left to macOS", t.get("phase") == "released" and t.get("writes") == 0, json.dumps(t))

        a = sleeper()
        s.registry(a.pid, "agent-a", "busy")
        s.set_lid("closed")
        ok = s.wait(lambda t: t.get("phase") == "showing" and t.get("pattern") == "working", 15)
        t = s.tick()
        check("lid closed: settles, arms, then breathes 'working'", ok and 0.14 <= t.get("led", -1) <= 0.71, json.dumps(t))

        s.registry(a.pid, "agent-a", "waiting", waiting_for="permission")
        ok = s.wait(lambda t: t.get("status") == "needsYou" and t.get("pattern") == "needsYou")
        check("registry 'waiting' → needs you (double flash)", ok, json.dumps(s.tick()))
        check("agent row says what it waits for", any("needs you (permission)" in r for r in s.tick().get("rows", [])), json.dumps(s.tick()))
        ok = s.wait(lambda t: t.get("pattern") == "needsYouEscalated", 10)
        check("still waiting after the escalation delay → fast double flash", ok, json.dumps(s.tick()))

        s.registry(a.pid, "agent-a", "busy")
        check("answered → working again", s.wait(lambda t: t.get("status") == "working"), json.dumps(s.tick()))

        s.hook("claude", "StopFailure", "agent-a", error="rate_limit", last_assistant_message="secret")
        ok = s.wait(lambda t: t.get("status") == "error" and "rate_limit" in t.get("error", ""))
        check("StopFailure → error (3 blinks) naming the cause", ok, json.dumps(s.tick()))
        events = open(os.path.join(s.home, "events.jsonl")).read()
        check("hook log keeps no message text", "secret" not in events and "rate_limit" in events)

        s.hook("claude", "UserPromptSubmit", "agent-a", prompt="my private prompt")
        s.registry(a.pid, "agent-a", "idle")
        s.hook("claude", "Stop", "agent-a")
        ok = s.wait(lambda t: t.get("status") == "allDone" and abs(t.get("led", 0) - 0.35) < 0.01)
        check("work finished → all done (steady glow)", ok, json.dumps(s.tick()))
        check("hook log keeps no prompt", "my private prompt" not in open(os.path.join(s.home, "events.jsonl")).read())

        s.hook("codex", "UserPromptSubmit", "cx-1")
        check("Codex prompt → working", s.wait(lambda t: t.get("status") == "working"), json.dumps(s.tick()))
        s.hook("codex", "PermissionRequest", "cx-1", tool_name="shell")
        check("Codex permission request → needs you", s.wait(lambda t: t.get("status") == "needsYou"), json.dumps(s.tick()))
        s.hook("codex", "PostToolUse", "cx-1", tool_name="shell")
        check("Codex continues → working", s.wait(lambda t: t.get("status") == "working"), json.dumps(s.tick()))
        s.hook("codex", "Stop", "cx-1")
        check("Codex done → all done", s.wait(lambda t: t.get("status") == "allDone"), json.dumps(s.tick()))

        s.registry(a.pid, "agent-a", "busy")
        s.wait(lambda t: t.get("status") == "working")
        a.kill(); a.wait()
        ok = s.wait(lambda t: t.get("status") == "error" and "stopped" in t.get("error", ""))
        check("agent process dies mid-turn → error", ok, json.dumps(s.tick()))

        s.set_lid("open")
        check("lid opened → handed back to macOS", s.wait(lambda t: t.get("phase") == "released"), json.dumps(s.tick()))
        s.set_lid("closed")
        ok = s.wait(lambda t: t.get("phase") == "showing" and t.get("status") == "off" and t.get("led") == 0, 15)
        check("closed again with nothing new → dark (opening the lid counts as seen)", ok, json.dumps(s.tick()))

        open(s.jobs, "w").write("citadel-ci-runner · containers 140\n")
        check("a CI job running → job pattern (soft tick)", s.wait(lambda t: t.get("status") == "job" and t.get("pattern") == "job"), json.dumps(s.tick()))
        open(s.jobs, "w").write("")
        check("job finished → all done", s.wait(lambda t: t.get("status") == "allDone"), json.dumps(s.tick()))
        s.set_lid("open"); s.wait(lambda t: t.get("phase") == "released"); s.set_lid("closed")
        s.wait(lambda t: t.get("phase") == "showing" and t.get("status") == "off", 15)
        s.set_battery("18 battery")
        check("unplugged at 18% → low battery blip", s.wait(lambda t: t.get("status") == "lowBattery"), json.dumps(s.tick()))
        s.set_battery("10 battery")
        ok = s.wait(lambda t: not t.get("on"))
        t = s.tick()
        check("below 15% → Halo turns itself off, LED off", ok and t.get("led") == 0 and t.get("phase") == "released"
              and "battery" in t.get("safety", ""), json.dumps(t))
        time.sleep(1)
        check("keeper gone after turning off", not alive(helper))

        s.set_battery("80 ac")
        open(os.path.join(s.home, "sim-toggle"), "w").write("1")
        ok = s.wait(lambda t: t.get("on") and t.get("keeper"))
        helper2 = s.tick().get("keeper", 0)
        check("turned on again from the menu action", ok, json.dumps(s.tick()))
        b = sleeper()
        s.registry(b.pid, "agent-b", "busy")
        s.wait(lambda t: t.get("phase") == "showing" and t.get("status") == "working", 15)
        open(os.path.join(s.home, "sim-stop"), "w").write("1")
        s.app.wait(timeout=20)
        shut = next((l for l in s.lines() if l.get("event") == "shutdown"), {})
        check("quit with the lid closed → LED off", shut.get("led") == 0, json.dumps(shut))
        time.sleep(1)
        check("quit → keeper gone", helper2 and not alive(helper2))
        after = open(real_settings).read() if os.path.exists(real_settings) else None
        check("your real ~/.claude/settings.json was not touched", after == before)

        # The app is killed (kill -9, a crash): the keeper sees it at once and gives sleep back.
        s = Sim()
        ok = s.wait(lambda t: t.get("on") and t.get("keeper"), 15)
        keeper = s.tick().get("keeper", 0)
        os.kill(s.app.pid, signal.SIGKILL)
        s.app.wait(timeout=10)
        end = time.time() + 5
        while time.time() < end and alive(keeper): time.sleep(0.1)
        stopped = [l.get("keeper") for l in s.lines() if isinstance(l.get("keeper"), str) and "stopped" in l.get("keeper")]
        check("app killed -9 → keeper stops at once and restores sleep", ok and not alive(keeper)
              and any("app exited" in x or "app is gone" in x for x in stopped), json.dumps(stopped))
    finally:
        for p in sleepers:
            if p.poll() is None: p.kill()
        if s.app.poll() is None:
            s.app.send_signal(signal.SIGTERM)
            s.app.wait(timeout=10)
    passed = sum(1 for _, ok, _ in results if ok)
    print(f"\n{passed}/{len(results)} checks passed")
    sys.exit(0 if passed == len(results) else 1)


if __name__ == "__main__":
    main()
