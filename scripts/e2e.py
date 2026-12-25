#!/usr/bin/env python3
"""SO-159: end-to-end scenarios for Stage One against real windows.

Run by scripts/e2e.sh on a GitHub-hosted macOS runner. Drives the app with the bundled `stage`
CLI and checks the result with Tests/E2E/Probe.swift, which reads CGWindowList and knows
nothing about Stage One.

Every scenario runs even if an earlier one failed. Exit code: 0 all passed, 1 something
failed, 2 blocked (Stage One got no Accessibility access, so nothing was tested).
"""
import argparse
import json
import os
import signal
import statistics
import subprocess
import sys
import time

BUNDLE_ID = "africa.venusone.StageOne"
TOLERANCE = 2.0          # points a restored frame may be off
LANE = 204.0             # StripSize.full, the reserved lane on the left edge
TIME_LIMIT = 270.0       # seconds for all scenarios together
HUNG_SWITCH_LIMIT = 2.0  # seconds a switch may take while an app is frozen


class Blocked(Exception):
    """Stage One can't work on this machine at all."""


class Failed(Exception):
    """A scenario's expectation didn't hold; the text says expected versus actual."""


def log(text):
    print(text, flush=True)


def show(frame):
    return "none" if frame is None else "%g,%g %gx%g" % tuple(round(v, 1) for v in frame)


def close_to(a, b):
    return all(abs(x - y) <= TOLERANCE for x, y in zip(a, b))


class Mac:
    """The machine: processes, the CLI and the window probe."""

    def __init__(self, app, work, results):
        self.app = app
        self.work = work
        self.results = results
        self.cli = os.path.join(app, "Contents/Helpers/stage")
        self.probe_path = os.path.join(work, "probe")
        self.server = None
        self.launches = 0

    def run(self, args, timeout=10):
        """Runs a command; returns (exit code, stdout, stderr). A timeout is exit code 124."""
        try:
            p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
            return p.returncode, p.stdout.strip(), p.stderr.strip()
        except subprocess.TimeoutExpired:
            return 124, "", "no answer within %gs" % timeout

    def stage(self, *args, timeout=10):
        return self.run([self.cli, *args], timeout)

    def probe(self, *args):
        code, out, err = self.run([self.probe_path, *args])
        if code != 0 or not out:
            raise RuntimeError("probe %s failed: %s" % (" ".join(args), err))
        return json.loads(out)

    def windows(self, pids):
        """CGWindowList entries for some apps, by window id."""
        if self.server is None:
            self.server = subprocess.Popen([self.probe_path, "serve"], stdin=subprocess.PIPE,
                                           stdout=subprocess.PIPE, text=True, bufsize=1)
        self.server.stdin.write(" ".join(map(str, pids)) + "\n")
        self.server.stdin.flush()
        return {w["id"]: w for w in json.loads(self.server.stdout.readline())}

    def stage_one_pids(self):
        return self.probe("pids", BUNDLE_ID)

    def launch_stage_one(self):
        self.launches += 1
        out, err = (os.path.join(self.results, "stage-one-%d.%s.log" % (self.launches, n)) for n in ("out", "err"))
        # `open` makes Stage One its own responsible process. Started straight from this script,
        # macOS would check the runner agent's permissions instead of the app's.
        code, _, err = self.run(["open", "--stdout", out, "--stderr", err, self.app], timeout=20)
        if code != 0:
            raise RuntimeError("could not open Stage One: %s" % err)

    def clear_paused(self):
        self.run(["defaults", "write", BUNDLE_ID, "paused", "-bool", "false"])

    def launch_windows_app(self, name, args):
        bundle = os.path.join(self.work, "E2E %s.app" % name)
        code, _, err = self.run(["open", "-n", bundle, "--args", *args], timeout=20)
        if code != 0:
            raise RuntimeError("could not open %s: %s" % (bundle, err))

    def open_textedit(self, path):
        self.run(["open", "-a", "TextEdit", path], timeout=20)

    def grant_without_signature(self):
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "e2e-grant.sh")
        code, out, err = self.run([script, self.app, "--no-csreq"], timeout=30)
        log(out or err)
        return code == 0

    def kill(self, pid, sig):
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            pass

    def watchdog_running(self, pid):
        return self.run(["pgrep", "-f", "stage watchdog --pid %d" % pid])[0] == 0

    def screenshot(self, name):
        self.run(["screencapture", "-x", os.path.join(self.results, name + ".png")])


class Window:
    def __init__(self, title, wid, pid):
        self.title = title
        self.id = wid
        self.pid = pid
        self.expected = None  # the frame it must come back to; None until seen on stage


class Suite:
    def __init__(self, mac):
        self.mac = mac
        self.started = time.monotonic()
        self.results = []
        self.latencies = []
        self.helper_pid = {}
        self.groups = {}  # group name -> its windows, as they should be
        self.notes = []
        self.restored = 0  # when a scene was last restored

    # Waiting

    def remaining(self):
        return TIME_LIMIT - (time.monotonic() - self.started)

    def wait(self, check, timeout, step=0.02):
        """Polls until check() is truthy. Returns its last value."""
        end = time.monotonic() + timeout
        while True:
            value = check()
            if value or time.monotonic() >= end:
                return value
            time.sleep(step)

    # Reading the desktop

    def all_windows(self):
        return [w for ws in self.groups.values() for w in ws]

    def frames(self):
        live = self.mac.windows(sorted({w.pid for w in self.all_windows()}))
        return {w.id: live[w.id]["frame"] if w.id in live else None for w in self.all_windows()}

    def visible_part(self, frame):
        """The largest piece of a frame that shows on any display, as (width, height)."""
        best = (0.0, 0.0)
        for s in self.screens:
            x, y, w, h = s["frame"]
            vw = min(frame[0] + frame[2], x + w) - max(frame[0], x)
            vh = min(frame[1] + frame[3], y + h) - max(frame[1], y)
            if vw > 0 and vh > 0 and vw * vh > best[0] * best[1]:
                best = (vw, vh)
        return best

    def is_parked(self, frame):
        # A parked window leaves a sliver of about 1pt in a corner.
        return min(self.visible_part(frame)) <= 4

    def lane_overlap(self, frame):
        """How far a frame reaches into the strip's lane, in points."""
        x, y, _, h = self.screens[0]["visible"]
        if frame[1] >= y + h or frame[1] + frame[3] <= y:
            return 0.0
        return max(0.0, min(frame[0] + frame[2], x + LANE) - max(frame[0], x))

    def problems(self, on_stage, parked=()):
        """What differs from: these windows at their frames, those parked."""
        now = self.frames()
        bad = []
        for w in on_stage:
            f = now[w.id]
            if f is None:
                bad.append("%s: expected on stage, actual window is gone" % w.title)
            elif w.expected is not None and not close_to(f, w.expected):
                bad.append("%s: expected %s, actual %s" % (w.title, show(w.expected), show(f)))
            elif w.expected is None and self.is_parked(f):
                bad.append("%s: expected on stage, actual parked at %s" % (w.title, show(f)))
        for w in parked:
            f = now[w.id]
            if f is None:
                bad.append("%s: expected parked, actual window is gone" % w.title)
            elif not self.is_parked(f):
                bad.append("%s: expected parked, actual visible at %s" % (w.title, show(f)))
        return bad

    def others(self, group):
        return [w for name, ws in self.groups.items() if name != group for w in ws]

    def settle(self, on_stage, parked, timeout=4.0):
        """Waits for the wanted state, then checks it still holds. Returns problems and seconds taken."""
        begin = time.monotonic()
        self.wait(lambda: not self.problems(on_stage, parked), timeout, step=0.01)
        took = time.monotonic() - begin
        # Animations and corrections that land late count as a failure.
        time.sleep(0.7)
        bad = self.problems(on_stage, parked)
        if not bad:
            now = self.frames()
            for w in on_stage:
                # A window still in the lane is the lane scenario's to report; it has no right frame yet.
                if w.expected is None and self.lane_overlap(now[w.id]) <= TOLERANCE:
                    w.expected = now[w.id]
        return bad, took

    def expect_stage(self, group, timeout=4.0):
        bad, took = self.settle(self.groups[group], self.others(group), timeout)
        if bad:
            raise Failed("with “%s” on stage: %s" % (group, "; ".join(bad)))
        return took

    # Driving Stage One

    def command(self, *args, timeout=10):
        code, out, err = self.mac.stage(*args, timeout=timeout)
        if code != 0:
            raise Failed("expected `stage %s` to work, actual exit %d: %s" % (" ".join(args), code, err or out))
        return out

    def list_groups(self):
        code, out, _ = self.mac.stage("list", "--json")
        if code != 0:
            return None
        return json.loads(out).get("groups") or []

    def switch(self, group, timeout=4.0):
        """Puts a group on stage and measures from the command to every window in place."""
        begin = time.monotonic()
        self.command("group", group)
        replied = time.monotonic() - begin
        total = replied + self.expect_stage(group, timeout)
        self.latencies.append(total)
        return total

    def sees_windows(self):
        return any(g["windows"] for g in self.list_groups() or [])

    def stage_one_pid(self):
        pids = self.mac.stage_one_pids()
        return pids[0] if pids else None

    def start_stage_one(self, timeout=20.0):
        """Launches the app and waits until it manages the test windows."""
        self.mac.launch_stage_one()
        names = set(self.groups)

        def ready():
            groups = self.list_groups()
            return groups is not None and names <= {g["name"] for g in groups}
        return self.wait(ready, timeout, step=0.25)

    def stop_stage_one(self):
        """Gets rid of the app by any means, to recover between scenarios."""
        for pid in self.mac.stage_one_pids():
            self.mac.probe("quit", str(pid))
        if not self.wait(lambda: not self.mac.stage_one_pids(), 5, step=0.2):
            for pid in self.mac.stage_one_pids():
                self.mac.kill(pid, signal.SIGKILL)
            self.wait(lambda: not self.mac.stage_one_pids(), 3, step=0.2)
            time.sleep(2)  # the watchdog puts windows back

    def reset(self, group):
        """A known start for a scenario, whatever the one before it left behind."""
        for pid in self.helper_pid.values():
            self.mac.kill(pid, signal.SIGCONT)
        bad = ["Stage One isn't answering"]
        for attempt in range(2):
            if attempt or self.list_groups() is None:
                self.notes.append("restarted Stage One first (%s)" % "; ".join(bad))
                self.stop_stage_one()
                self.mac.clear_paused()
                self.start_stage_one(10)
            code, out, err = self.mac.stage("group", group)
            if code != 0:
                bad = [err or out]
                continue
            bad, _ = self.settle(self.groups[group], self.others(group))
            if not bad:
                return
        # Go on from where the windows are, so one lost frame doesn't fail every later scenario.
        now = self.frames()
        for w in self.all_windows():
            f = now[w.id]
            if f and w.expected and not self.is_parked(f) and not close_to(f, w.expected):
                w.expected = None
        self.notes.append("started from a wrong desk: %s" % "; ".join(bad))

    # Setup

    def open_windows(self):
        info = self.mac.probe("screens")
        self.screens = info["screens"]
        for s in self.screens:
            log("Display %s, visible %s" % (show(s["frame"]), show(s["visible"])))
        log("Reduce Motion is %s" % ("on" if info["reduceMotion"] else "off"))
        x, y, _, _ = self.screens[0]["visible"]
        left = x + LANE
        plan = {
            "Alpha": ["--window", "Alpha 1|%g,%g,400,300" % (left + 30, y + 30),
                      "--window", "Alpha 2|%g,%g,420,320" % (left + 150, y + 110),
                      "--extra", "Alpha 3|%g,%g,380,280" % (left + 80, y + 70)],
            "Beta": ["--toolbar", "yes", "--window", "Beta 1|%g,%g,500,360" % (left + 90, y + 60)],
            # Opens across the lane on purpose, and moves back into it on SIGUSR2.
            "Gamma": ["--window", "Gamma 1|%g,%g,440,300" % (x + 20, y + 50),
                      "--window", "Gamma 2|%g,%g,360,260" % (left + 200, y + 180),
                      "--poke", "%g,%g" % (x + 40, y + 90)],
        }
        self.plan = plan
        for name, args in plan.items():
            self.mac.launch_windows_app(name, ["--state", self.state_path(name), *args])
            count = args.count("--window")
            state = self.wait(lambda: self.state(name, count), 20, step=0.1)
            if not state:
                raise RuntimeError("E2E %s didn't open its %d windows" % (name, count))
            self.helper_pid[name] = state["pid"]
            self.groups["E2E " + name] = [Window(w["title"], w["id"], state["pid"]) for w in state["windows"]]
        self.open_textedit()
        time.sleep(1)
        now = self.frames()
        for w in self.all_windows():
            f = now[w.id]
            if f is None:
                raise RuntimeError("%s isn't in the window list" % w.title)
            if self.lane_overlap(f) == 0:
                w.expected = f
            log("Opened %s at %s%s" % (w.title, show(f), "" if w.expected else " (in the lane)"))

    def open_textedit(self):
        path = os.path.join(self.mac.work, "E2E notes.txt")
        with open(path, "w") as f:
            f.write("Stage One end-to-end test\n")
        self.mac.open_textedit(path)

        def opened():
            pids = self.mac.probe("pids", "com.apple.TextEdit")
            found = [w for w in self.mac.windows(pids).values() if w["onscreen"] and w["frame"][3] > 100] if pids else []
            return found[0] if len(found) == 1 else None
        w = self.wait(opened, 15, step=0.3)
        if w:
            self.groups["TextEdit"] = [Window("TextEdit", w["id"], w["pid"])]
        else:
            log("::warning title=End-to-end test::TextEdit opened no window, so only the test apps are covered")

    def state_path(self, name):
        return os.path.join(self.mac.work, name + ".json")

    def state(self, name, count=0):
        try:
            with open(self.state_path(name)) as f:
                state = json.load(f)
        except (OSError, ValueError):
            return None
        return state if len(state["windows"]) >= count else None

    def first_launch(self):
        """Starts Stage One and makes sure it was allowed to control windows."""
        if self.start_stage_one():
            return
        if self.sees_windows():
            return  # it sees windows; the grouping scenario reports what is wrong
        log("Stage One found no windows. Trying again with a permission row matched by bundle id only.")
        self.stop_stage_one()
        if self.mac.grant_without_signature() and (self.start_stage_one() or self.sees_windows()):
            return
        if self.stage_one_pid() is None:
            raise Blocked("Stage One isn't running after launch. See stage-one-*.log and system.log.")
        raise Blocked("Stage One is running but manages no windows, so macOS didn't give it Accessibility "
                      "access on this runner. See the TCC lines in system.log.")

    # Scenarios

    def groups_per_app(self):
        listed = self.list_groups()
        if listed is None:
            raise Failed("expected `stage list` to answer, actual no answer")
        bad = []
        for name, windows in self.groups.items():
            got = [g["windows"] for g in listed if g["name"] == name]
            if got != [len(windows)]:
                bad.append("%s: expected one group of %d, actual %s" % (name, len(windows), got or "no group"))
        active = [g["name"] for g in listed if g["active"]]
        if len(active) != 1:
            bad.append("expected one group on stage, actual %s" % active)
        if bad:
            raise Failed("; ".join(bad))
        return "one group each for %s, “%s” on stage" % (", ".join(self.groups), active[0])

    def switching(self):
        # Twice round, so every group is also seen coming back from being parked by a switch.
        took = {}
        bad = []
        for lap in range(2):
            for group in self.groups:
                try:
                    took[group] = self.switch(group)
                except Failed as e:
                    bad.append(str(e))
        if bad:
            raise Failed(" | ".join(bad))
        return "every window parked and back within %gpt; last lap %s" % (
            TOLERANCE, ", ".join("%s %.2fs" % (g, t) for g, t in took.items()))

    def order_and_focus(self):
        group = "E2E Alpha"
        self.reset(group)
        ids = {w.id: w.title for w in self.groups[group]}

        def order():
            return [ids[i] for i in self.mac.probe("order") if i in ids]
        before = order()
        self.switch("E2E Beta")
        self.switch(group)
        after = order()
        front = self.mac.probe("front")
        if before != after:
            raise Failed("expected front to back %s, actual %s" % (before, after))
        if front["pid"] != self.helper_pid["Alpha"]:
            raise Failed("expected E2E Alpha in front, actual %s" % (front["bundle"] or "nothing"))
        return "%s kept, app in front" % " over ".join(after)

    def rapid_switches(self):
        names = ["E2E Alpha", "E2E Beta", "E2E Gamma"]
        self.reset(names[2])
        begin = time.monotonic()
        for i in range(10):
            self.command("group", names[i % 3])
        sent = time.monotonic() - begin
        last = names[9 % 3]
        self.expect_stage(last, timeout=5)
        active = [g["name"] for g in self.list_groups() or [] if g["active"]]
        if active != [last]:
            raise Failed("expected “%s” active, actual %s" % (last, active))
        return "10 switches in %.2fs, “%s” on stage and the rest parked" % (sent, last)

    def strip_lane(self):
        bad = []
        for group, windows in self.groups.items():
            self.reset(group)
            now = self.frames()
            for w in windows:
                over = self.lane_overlap(now[w.id]) if now[w.id] else 0
                if over > TOLERANCE:
                    bad.append("%s: expected 0pt in the lane, actual %.0fpt" % (w.title, over))
        if bad:
            raise Failed("; ".join(bad))

        # An app moves its own window into the lane.
        self.reset("E2E Gamma")
        w = self.groups["E2E Gamma"][0]
        moves = self.state("Gamma")["moves"]
        self.mac.kill(self.helper_pid["Gamma"], signal.SIGUSR2)
        if not self.wait(lambda: self.state("Gamma")["moves"] > moves, 3):
            raise Failed("expected the test app to move its window, actual no move (test problem)")
        begin = time.monotonic()
        self.wait(lambda: self.lane_overlap(self.frames()[w.id]) <= TOLERANCE, 2)
        took = time.monotonic() - begin
        time.sleep(0.5)
        f = self.frames()[w.id]
        w.expected = None
        if self.lane_overlap(f) > TOLERANCE:
            raise Failed("%s moved into the lane: expected it moved out, actual still at %s" % (w.title, show(f)))
        if self.is_parked(f):
            raise Failed("%s moved into the lane: expected it on stage, actual parked at %s" % (w.title, show(f)))
        w.expected = f
        return "no window in the lane; one that moved in was back out after %.2fs" % took

    def hung_app(self):
        bad = []
        took = {}
        # First an app that is off stage, then the one being switched away from.
        for frozen, start in (("Beta", "E2E Alpha"), ("Alpha", "E2E Alpha")):
            self.reset(start)
            target = self.groups["E2E Gamma"]
            pid = self.helper_pid[frozen]
            label = "off-stage app frozen" if frozen == "Beta" else "on-stage app frozen"
            self.mac.kill(pid, signal.SIGSTOP)
            try:
                begin = time.monotonic()
                code, out, err = self.mac.stage("group", "E2E Gamma")
                self.wait(lambda: not self.problems(target), max(0.1, 8 - (time.monotonic() - begin)))
                took[label] = time.monotonic() - begin
                left = self.problems(target)
                if code != 0:
                    bad.append("%s: expected the switch to work, actual %s" % (label, err or out))
                elif left:
                    bad.append("%s: %s" % (label, "; ".join(left)))
                elif took[label] > HUNG_SWITCH_LIMIT:
                    bad.append("%s: expected a switch within %gs, actual %.2fs" % (label, HUNG_SWITCH_LIMIT, took[label]))
            finally:
                self.mac.kill(pid, signal.SIGCONT)
            left, _ = self.settle(target, self.others("E2E Gamma"), timeout=8)
            if left:
                bad.append("%s, after it woke up: %s" % (label, "; ".join(left)))
        if bad:
            raise Failed(" | ".join(bad))
        return ", ".join("%s: %.2fs" % (k, v) for k, v in took.items())

    def new_window(self):
        group = "E2E Alpha"
        self.reset(group)
        windows = self.groups[group]
        count = len(windows)
        self.mac.kill(self.helper_pid["Alpha"], signal.SIGUSR1)
        state = self.wait(lambda: self.state("Alpha", count + 1), 5, step=0.05)
        if not state:
            raise Failed("expected the test app to open a window, actual none (test problem)")
        new = [w for w in state["windows"] if w["id"] not in {x.id for x in windows}][0]
        windows.append(Window(new["title"], new["id"], state["pid"]))

        def counted():
            return [g["windows"] for g in self.list_groups() or [] if g["name"] == group] == [count + 1]
        joined = self.wait(counted, 4, step=0.2)
        if not joined:
            raise Failed("expected “%s” to have %d windows, actual %s" % (
                group, count + 1, [(g["name"], g["windows"]) for g in self.list_groups() or []]))
        # Stage One may cascade the new window, so its frame is learned once it is at rest.
        time.sleep(1)
        self.expect_stage(group)
        self.switch("E2E Beta")
        self.switch(group)
        return "“%s” joined “%s” and follows it on and off stage" % (new["title"], group)

    def read_context(self, *args):
        """`stage context` as (card, seconds taken)."""
        begin = time.monotonic()
        out = self.command("context", *args, "--json", timeout=25)
        return json.loads(out)["context"], time.monotonic() - begin

    def reads_a_stage(self):
        """SO-140 to SO-142: text and pictures, from windows that are parked."""
        self.reset("E2E Beta")
        group = "E2E Alpha"
        card, took = self.read_context(group, "--copy")
        bad = []
        titles = sorted(w.title for w in self.groups[group])
        got = sorted(w["title"] for w in card["windows"])
        if got != titles:
            bad.append("expected windows %s, actual %s" % (titles, got))
        for w in card["windows"]:
            if w["title"] not in (w.get("text") or ""):
                bad.append("%s: expected its label in the text, actual %r" % (w["title"], w.get("text")))
            path = w.get("imagePath")
            if not path or not os.path.exists(path):
                bad.append("%s: expected a picture, actual %s" % (w["title"], path or "none"))
                continue
            _, size, _ = self.mac.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", path])
            numbers = [int(t) for t in size.split() if t.isdigit()]
            if len(numbers) != 2 or min(numbers) < 200:
                bad.append("%s: expected a readable picture, actual %s" % (w["title"], size))
        _, pasted, _ = self.mac.run(["pbpaste"])
        if "## Stage: %s" % group not in pasted:
            bad.append("expected the card on the clipboard, actual %r" % pasted[:80])
        _, kinds, err = self.mac.run(["osascript", "-e", "clipboard info"])
        if "PNG" not in kinds:
            bad.append("expected a picture on the clipboard, actual %s" % (kinds or err))
        if took > 3:
            bad.append("expected an answer within 3s, actual %.2fs" % took)
        left = self.problems(self.groups["E2E Beta"], self.others("E2E Beta"))
        if left:
            bad.append("reading moved windows: %s" % "; ".join(left))
        if bad:
            raise Failed(" | ".join(bad))
        return "text and pictures of %d parked windows in %.2fs, and on the clipboard" % (len(titles), took)

    def private_stays_private(self):
        """The window titled Gamma 2 is on the private list (set in e2e.sh)."""
        self.reset("E2E Gamma")
        card, _ = self.read_context()
        if [w["title"] for w in card["windows"]] != ["Gamma 1"] or card["privateLeftOut"] != 1:
            raise Failed("expected only Gamma 1 and one left out, actual %s and %s" % (
                [w["title"] for w in card["windows"]], card["privateLeftOut"]))
        if "Gamma 2" in json.dumps(card):
            raise Failed("expected no trace of the private window, actual it is in the card")
        hits = json.loads(self.command("find", "Gamma 2", "--json", timeout=25))["hits"]
        if hits:
            raise Failed("expected find to skip the private window, actual %s" % hits)
        return "left out of the card and of find"

    def find_text(self):
        self.reset("E2E Gamma")
        query, group = ("end-to-END test", "TextEdit") if "TextEdit" in self.groups else ("beta 1", "E2E Beta")
        begin = time.monotonic()
        hits = json.loads(self.command("find", query, "--json", timeout=25))["hits"]
        took = time.monotonic() - begin
        if [h["group"] for h in hits] != [group]:
            raise Failed("expected one match in “%s”, actual %s" % (group, hits))
        return "found in a parked window in %.2fs: %s" % (took, hits[0]["snippet"])

    def frozen_app_context(self):
        self.reset("E2E Gamma")
        pid = self.helper_pid["Beta"]
        self.mac.kill(pid, signal.SIGSTOP)
        try:
            card, took = self.read_context("E2E Beta")
        finally:
            self.mac.kill(pid, signal.SIGCONT)
        if len(card["windows"]) != 1 or took > 4:
            raise Failed("expected one window within 4s, actual %d in %.2fs" % (len(card["windows"]), took))
        return "answered in %.2fs" % took

    def agent_reads(self):
        self.reset("E2E Beta")
        call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "get_stage_context"}}
        p = subprocess.run([self.mac.cli, "mcp"], input=json.dumps(call) + "\n", capture_output=True, text=True, timeout=30)
        try:
            result = json.loads(p.stdout)["result"]
        except (ValueError, KeyError):
            raise Failed("expected a reply, actual %r %r" % (p.stdout[:200], p.stderr[:200]))
        kinds = [c["type"] for c in result["content"]]
        if result["isError"] or kinds != ["text", "image"] or "Beta 1" not in result["content"][0]["text"]:
            raise Failed("expected Beta 1 as text and a picture, actual %s: %s" % (kinds, result["content"][0].get("text", "")[:200]))
        return "an agent gets the text and picture of the stage"

    def bar_finds_text(self):
        """SO-143: types into the real command bar and picks the first row."""
        self.reset("E2E Gamma")
        query, group = ("end-to-end test", "TextEdit") if "TextEdit" in self.groups else ("beta 1", "E2E Beta")
        for step in ("key code 49 using control down", 'keystroke "%s"' % query, "key code 36"):
            code, _, err = self.mac.run(["osascript", "-e", 'tell application "System Events" to ' + step])
            if code != 0:
                raise Failed("could not press keys on this machine: %s" % err)
            if step.startswith("keystroke"):
                self.mac.screenshot("command-bar")
            time.sleep(0.7)
        self.expect_stage(group)
        front = self.mac.probe("front")["pid"]
        if front != self.groups[group][0].pid:
            raise Failed("expected the window's app in front, actual pid %s" % front)
        return "“%s” brought “%s” forward" % (query, group)

    def copy_text(self, text, *types):
        """Copies as an app would, with extra marker types, and gives the shelf time to see it."""
        script = ("ObjC.import('AppKit'); var p = $.NSPasteboard.generalPasteboard; p.clearContents; "
                  "p.setStringForType(%s, 'public.utf8-plain-text'); " % json.dumps(text)
                  + "".join("p.setStringForType('', '%s'); " % t for t in types) + "true")
        code, _, err = self.mac.run(["osascript", "-l", "JavaScript", "-e", script])
        if code != 0:
            raise Failed("could not copy: %s" % err)
        time.sleep(1.2)

    def shelf_pastes(self):
        """SO-145: a stage's shelf has only its own clips, no passwords, and pastes into the app."""
        if "TextEdit" not in self.groups:
            return "skipped, TextEdit has no group here"
        words = "zebra shelf words"
        self.reset("TextEdit")
        self.copy_text(words)
        self.copy_text("hunter2 secret", "org.nspasteboard.ConcealedType")
        self.reset("E2E Beta")
        self.copy_text("copied on beta")
        self.reset("TextEdit")
        for step in ("key code 9 using {option down, command down}", "key code 36"):
            code, _, err = self.mac.run(["osascript", "-e", 'tell application "System Events" to ' + step])
            if code != 0:
                raise Failed("could not press keys on this machine: %s" % err)
            time.sleep(1)
            if step.startswith("key code 9"):
                self.mac.screenshot("paste-shelf")
        time.sleep(1)
        _, pasted, _ = self.mac.run(["pbpaste"])
        if pasted != words:
            raise Failed("expected the first row to be %r, actual %r" % (words, pasted))
        hits = json.loads(self.command("find", words, "--json", timeout=25))["hits"]
        if [h["group"] for h in hits] != ["TextEdit"]:
            raise Failed("expected the words in TextEdit's window, actual %s" % hits)
        return "the stage's own clip went into TextEdit; the password and Beta's clip weren't offered"

    def pause_restores(self):
        self.reset("E2E Beta")
        parked = sum(self.is_parked(f) for f in self.frames().values() if f)
        self.command("pause")
        bad, took = self.settle(self.all_windows(), [])
        if bad:
            raise Failed("while paused: %s" % "; ".join(bad))
        return "%d parked windows back in %.2fs" % (parked, took)

    def resume_works(self):
        # Follows pause_restores; pauses by itself if that one didn't get there.
        if self.list_groups() is not None and not self.problems([], self.others("E2E Beta")):
            self.command("pause")
            time.sleep(1)
        self.command("resume")
        answered = self.wait(lambda: self.list_groups() is not None, 5, step=0.1)
        if not answered:
            raise Failed("expected Stage One to answer after resuming, actual no answer")
        for group in ("E2E Alpha", "E2E Beta"):
            self.command("group", group)
            self.expect_stage(group)
        return "groups kept and switching works again"

    def scene_regroups(self):
        """Saves a scene, joins two of its groups in the file, and restores that."""
        self.reset("E2E Gamma")
        self.command("save", "E2E base")
        path = os.path.join(self.mac.work, "regrouped.stagescene")
        self.command("export", "E2E base", path)
        with open(path) as f:
            scene = json.load(f)
        by_name = {g["name"]: g for g in scene["groups"]}
        if not {"E2E Alpha", "E2E Beta"} <= set(by_name):
            raise Failed("expected both groups in the scene, actual %s" % list(by_name))
        by_name["E2E Alpha"]["name"] = "Client work"
        by_name["E2E Alpha"]["windows"] += by_name["E2E Beta"]["windows"]
        scene["groups"] = [g for g in scene["groups"] if g["name"] != "E2E Beta"]
        scene["active"] = [g["name"] for g in scene["groups"]].index("Client work")
        scene["name"] = "E2E regrouped"
        with open(path, "w") as f:
            json.dump(scene, f)
        self.command("import", path)
        self.command("restore", "E2E regrouped")
        self.restored = time.monotonic()
        listed = {g["name"]: g["windows"] for g in self.list_groups() or []}
        want = len(self.groups["E2E Alpha"]) + len(self.groups["E2E Beta"])
        if listed.get("Client work") != want or "E2E Beta" in listed:
            raise Failed("expected “Client work” with %d windows and no “E2E Beta”, actual %s" % (want, listed))
        joined = self.groups.pop("E2E Alpha") + self.groups.pop("E2E Beta")
        self.groups = {"Client work": joined, **self.groups}
        self.expect_stage("Client work", timeout=5)
        return "“Client work” holds %d windows from two apps, all in place" % want

    def apps_stay_together(self):
        """Groups two apps, quits one, and opens it again from another stage."""
        name = "Client work"  # the same apps as in scene_regroups, now put together by hand
        self.command("together", "E2E Alpha", "E2E Beta", "--name", name)
        want = len(self.groups[name])

        def grouped():
            listed = self.list_groups() or []
            return [g["windows"] for g in listed if g["name"] == name] == [want] and not any(
                g["name"] in ("E2E Alpha", "E2E Beta") for g in listed)
        if not self.wait(grouped, 5, step=0.2):
            raise Failed("expected one “%s” with %d windows, actual %s" % (name, want, self.list_groups()))
        self.expect_stage(name, timeout=5)
        self.switch("E2E Gamma")

        old = self.helper_pid["Beta"]
        self.mac.probe("quit", str(old))
        self.groups[name] = [w for w in self.groups[name] if w.pid != old]
        if not self.wait(lambda: [g["windows"] for g in self.list_groups() or [] if g["name"] == name] == [want - 1], 6, step=0.2):
            raise Failed("expected “%s” to drop the closed window, actual %s" % (name, self.list_groups()))
        os.remove(self.state_path("Beta"))
        # For 8 seconds after a scene restore (the scenario before this one) the restore alone
        # decides where windows go, so an app opened then stays on stage.
        time.sleep(max(0, self.restored + 9 - time.monotonic()))
        self.mac.launch_windows_app("Beta", ["--state", self.state_path("Beta"), *self.plan["Beta"]])
        state = self.wait(lambda: self.state("Beta", 1), 15, step=0.1)
        if not state:
            raise Failed("expected the test app to open again, actual no window (test problem)")
        self.helper_pid["Beta"] = state["pid"]
        self.groups[name] += [Window(w["title"], w["id"], state["pid"]) for w in state["windows"]]
        if not self.wait(grouped, 8, step=0.2):
            raise Failed("expected the reopened app back in “%s”, actual %s" % (name, self.list_groups()))
        self.expect_stage(name, timeout=5)
        return "“%s” kept its place and took its app back when it reopened" % name

    def clean_quit(self):
        self.reset("E2E Gamma")
        # Text in both, so a wrong count or a scene that is gone shows up.
        status = self.command("status")
        total = sum(g["windows"] for g in self.list_groups() or [])
        if "with %d window" % total not in status:
            raise Failed("expected `stage status` to count %d windows, actual “%s”" % (total, status))
        self.before_quit = {g["name"]: g["windows"] for g in self.list_groups() or []}
        pid = self.stage_one_pid()
        if pid is None:
            raise Failed("expected Stage One running before the quit, actual not running")
        begin = time.monotonic()
        self.mac.probe("quit", str(pid))
        if not self.wait(lambda: not self.mac.stage_one_pids(), 8, step=0.05):
            raise Failed("expected Stage One to quit, actual still running after 8s")
        gone = time.monotonic() - begin
        bad, _ = self.settle(self.all_windows(), [])
        if bad:
            raise Failed("after quitting: %s" % "; ".join(bad))
        return "quit in %.2fs, all %d windows back" % (gone, len(self.all_windows()))

    def relaunch_keeps_groups(self):
        before = getattr(self, "before_quit", None)
        if not before:
            raise Failed("expected groups from before the quit, actual none were recorded")
        if self.stage_one_pid() is not None:
            self.stop_stage_one()
        self.start_stage_one()
        # Give a late import the chance to do damage.
        time.sleep(2)
        after = {g["name"]: g["windows"] for g in self.list_groups() or []}
        if after != before:
            raise Failed("expected %s, actual %s" % (before, after))
        active = [g["name"] for g in self.list_groups() or [] if g["active"]]
        if active != ["E2E Gamma"]:
            raise Failed("expected “E2E Gamma” on stage as before the quit, actual %s" % active)
        for group in self.groups:
            self.command("group", group)
            self.expect_stage(group)
        return "%s, each with its own windows" % ", ".join("%s (%d)" % i for i in after.items())

    def kill_restores(self):
        self.reset("E2E Gamma")
        frames = [f for f in self.frames().values() if f]
        parked = sum(self.is_parked(f) for f in frames)
        if parked == 0:
            raise Failed("expected parked windows before the kill, actual none")
        pid = self.stage_one_pid()
        if pid is None:
            raise Failed("expected Stage One running before the kill, actual not running")
        watched = self.mac.watchdog_running(pid)
        self.mac.kill(pid, signal.SIGKILL)
        bad, took = self.settle(self.all_windows(), [], timeout=10)
        if bad:
            raise Failed("after kill -9 (watchdog %s): %s" % ("was running" if watched else "was NOT running", "; ".join(bad)))
        return "%d parked windows back in %.2fs" % (parked, took)

    def strays_rescued(self):
        """Windows left in the parking corner, with nothing on disk about them."""
        self.reset("E2E Gamma")
        strays = [w for w in self.others("E2E Gamma") if w.pid == self.helper_pid["Beta"]]
        pid = self.stage_one_pid()
        if pid is None:
            raise Failed("expected Stage One running, actual not running")
        self.mac.run(["pkill", "-9", "-f", "stage watchdog --pid %d" % pid])
        self.mac.kill(pid, signal.SIGKILL)
        self.wait(lambda: not self.mac.stage_one_pids(), 3, step=0.1)
        time.sleep(1)
        now = self.frames()
        if not strays or not all(self.is_parked(now[w.id]) for w in strays):
            raise Failed("expected the test to leave windows in the corner, actual %s (test problem)"
                         % [show(now[w.id]) for w in strays])
        left_at = ", ".join(show(now[w.id]) for w in strays)
        os.remove(os.path.expanduser("~/Library/Application Support/StageOne/parked.json"))
        for w in self.all_windows():
            w.expected = None  # their own places are lost; they only have to be back in view
        self.start_stage_one()
        for group in self.groups:
            self.command("group", group)
            self.expect_stage(group)
        self.stop_stage_one()
        bad, _ = self.settle(self.all_windows(), [])
        if bad:
            raise Failed("after quitting: %s" % "; ".join(bad))
        return "left at %s, back in view, and still there after a quit" % left_at

    # Reporting

    def scenarios(self):
        return [
            ("groups are created per app", self.groups_per_app),
            ("switching parks and restores exact frames", self.switching),
            ("switching keeps stacking order and focus", self.order_and_focus),
            ("10 rapid switches end consistent", self.rapid_switches),
            ("no window sits in the strip lane", self.strip_lane),
            ("a frozen app doesn't stall switching", self.hung_app),
            ("a new window lands in its app's group", self.new_window),
            ("a stage's text and pictures can be read", self.reads_a_stage),
            ("private windows are never read", self.private_stays_private),
            ("find sees text in parked windows", self.find_text),
            ("a frozen app doesn't stall reading", self.frozen_app_context),
            ("an agent can read a stage", self.agent_reads),
            ("the command bar finds text in a parked window", self.bar_finds_text),
            ("the paste shelf keeps each stage's clips", self.shelf_pastes),
            ("pause restores all windows", self.pause_restores),
            ("resume works", self.resume_works),
            ("restoring a scene regroups windows", self.scene_regroups),
            ("apps put together stay together", self.apps_stay_together),
            ("clean quit restores all windows", self.clean_quit),
            ("relaunch keeps groups", self.relaunch_keeps_groups),
            ("kill -9 restores all windows", self.kill_restores),
            ("windows left in the corner are rescued", self.strays_rescued),
        ]

    def record(self, name, ok, detail):
        if self.notes:
            detail += " [%s]" % "; ".join(self.notes)
            self.notes = []
        self.results.append({"scenario": name, "passed": ok, "detail": detail})
        log("%s  %s: %s" % ("PASS" if ok else "FAIL", name, detail))

    def run(self):
        for number, (name, scenario) in enumerate(self.scenarios(), 1):
            if self.remaining() <= 0:
                self.record(name, False, "expected to run, actual out of time (%gs limit)" % TIME_LIMIT)
                continue
            try:
                self.record(name, True, scenario())
            except Failed as e:
                self.record(name, False, str(e))
            except Exception as e:  # a broken test must not hide the scenarios after it
                self.record(name, False, "test error: %s: %s" % (type(e).__name__, e))
            if not self.results[-1]["passed"]:
                self.mac.screenshot("%02d-failed" % number)

    def report(self):
        failed = [r for r in self.results if not r["passed"]]
        latency = None
        if self.latencies:
            latency = {"switches": len(self.latencies), "median": round(statistics.median(self.latencies), 3),
                       "max": round(max(self.latencies), 3)}
            log("Switch latency, command to last window in place: median %(median).2fs, max %(max).2fs over %(switches)d switches" % latency)
        log("%d of %d scenarios passed in %.0fs" % (len(self.results) - len(failed), len(self.results), time.monotonic() - self.started))
        with open(os.path.join(self.mac.results, "results.json"), "w") as f:
            json.dump({"results": self.results, "latency": latency, "latencies": self.latencies}, f, indent=2, ensure_ascii=False)
        lines = ["### End-to-end test", "", "| | Scenario | Detail |", "|---|---|---|"]
        lines += ["| %s | %s | %s |" % ("pass" if r["passed"] else "**FAIL**", r["scenario"], r["detail"].replace("|", "/").replace("\n", " "))
                  for r in self.results]
        if latency:
            lines += ["", "Switch latency: median %(median).2fs, max %(max).2fs over %(switches)d switches." % latency]
        summarize(lines)
        for r in failed:
            log("::error title=End-to-end: %s::%s" % (r["scenario"], r["detail"].replace("%", "%25").replace("\n", " ")))
        return 1 if failed else 0


def summarize(lines):
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a") as f:
            f.write("\n".join(lines) + "\n")


def main(suite):
    try:
        suite.open_windows()
        suite.first_launch()
    except (Blocked, RuntimeError) as e:
        for name, _ in suite.scenarios():
            log("FAIL  %s: not run" % name)
        log("::error title=End-to-end test BLOCKED::%s No window behaviour was tested." % e)
        summarize(["### End-to-end test BLOCKED", "", "%s No window behaviour was tested." % e])
        suite.mac.screenshot("blocked")
        return 2
    suite.run()
    return suite.report()


if __name__ == "__main__":
    if (os.environ.get("CI"), os.environ.get("GITHUB_ACTIONS"), os.environ.get("RUNNER_ENVIRONMENT")) != ("true", "true", "github-hosted"):
        sys.exit("error: this only runs on a GitHub-hosted runner, through scripts/e2e.sh")
    parser = argparse.ArgumentParser()
    for name in ("--app", "--work", "--results"):
        parser.add_argument(name, required=True)
    options = parser.parse_args()
    sys.exit(main(Suite(Mac(options.app, options.work, options.results))))
