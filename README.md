<p align="center">
  <img src="Resources/AppIcon-1024.png" width="160" alt="Halo icon">
</p>

<h1 align="center">Halo</h1>

<p align="center">
  <b>Close your MacBook. Your agents keep working, and the glowing Apple logo tells you how they are doing.</b>
</p>

---

Halo is a small macOS menu-bar app for people who run coding agents (Claude Code, Codex) for a long time.

- **Turn Halo on and closing the lid no longer puts the Mac to sleep.** Day or night, until you turn it off. It asks for your admin password when you turn it on; turning it off needs none.
- **On MacBook Pro models with the lit Apple logo (PROLED XDR display), the logo becomes a status light** while the lid is closed: it breathes while agents work, flashes when one needs you, blinks when something broke.
- **The menu shows every agent** and what it is doing: working, waiting for you (and for what), idle, or failed (and why), and every heavy job (CI runner, build) with its CPU use.

## The light language

One white LED, so every state has its own rhythm. When several agents run, the most urgent state wins.

| Pattern | Meaning |
|---|---|
| Fast double flash, every 1.5 s | **An agent needs you**: a permission prompt, a question or a form is waiting |
| Faster double flash, every 0.75 s | It has been waiting for more than 10 minutes (can be turned off) |
| 3 quick blinks, then a pause | **Error**: an API error ended a turn, an agent process died mid-turn, or the Mac could not be kept awake |
| A short dark gap and one dim blip every 10 s, on top of the pattern | **Battery low** (unplugged, close to the auto-off level). It never hides the agents' state; with nothing else to show, the logo only blips. |
| Slow breathing, 3 s | **Agents working** |
| One soft tick every 2 s over a dim glow | **A job is running**: a CI runner, a build, a test run, or another process that stays heavy |
| Steady dim glow | **All done**: work finished since you last opened the lid |
| Dark | Nothing ran since you last looked |
| One quick fade | **Armed**: shown right after you close the lid |

Opening the lid counts as "seen": it clears *all done* and *error*. *Needs you* and *working* are live states.
Quiet hours (default 23:00 to 07:00) cap the logo at 30%. Brightness can be set to 100, 60 or 30%.
**Show Status With the Lid Open** (Settings, off by default) also drives the logo while the lid is open; turning it off gives the logo back to macOS at the level it had.
**Play Test Patterns** in the menu runs every pattern for 90 s: close the lid to watch.

## Jobs: CI runners, builds, test runs

While Halo is on, it reads each of your processes' CPU time from the kernel every 2 s (no admin rights, about 5 ms) and groups busy processes into jobs:

- A process tree whose command line contains a word from the **watch list** is one job while it really uses CPU, so an idle CI runner waiting for work does not count. The job is named after the matched word or folder.
- Work inside containers counts too: a busy Docker / OrbStack / QEMU virtual machine is a job, named after the watched tool that launched the containers (for example `galac6-ci · containers`).
- Any other process above 80% of a core for 30 seconds is a job of its own ("heavy: ffmpeg").
- Coding agents are shown as agents, and the builds and tests they start count as the agent working.

The watch list is `~/.halo/watch.txt` (**Settings → Edit Watch List…**): one word per line, `*` as a wildcard. The defaults catch most self-hosted CI runners (`*-ci`, `*ci-runner*`, `*-runner`, `actions-runner`) and common build tools (`xcodebuild`, `swift-build`, `cargo`, `gradle`, `docker`, `npm`, `pnpm`, `yarn`, `bun`, `pytest`, `make`, `ninja`, `bazel`). Turn jobs off with **Settings → Show Jobs in Progress**.

## Install

Requirements: an Apple silicon Mac with macOS 13 or newer to run it. To build it: the Xcode command-line tools 15.3 or newer (Swift 5.10+; `xcode-select --install`, check with `swiftc --version`).

```bash
git clone https://github.com/marlowetal653/Halo.git
cd Halo
./build.sh install
```

`./build.sh install` builds `Halo.app`, quits a running Halo, swaps the app into `/Applications` in one move and opens it.
`./build.sh` alone only builds `build/Halo.app`. The app is ad-hoc signed, not notarized.

On first launch Halo asks whether it may add a few hooks to Claude Code (see below). Then click the lid icon in the menu bar and choose **Turn Halo On**, and enter your admin password. If Halo was on when it quit, it turns back on at the next launch and asks again.

## Permissions and what Halo changes

- **Lid and idle sleep:** turning Halo on asks for your admin password once and starts a small root "keeper" through launchd (in memory only: nothing is installed, nothing survives a restart). The keeper runs `pmset -a disablesleep 1`, so the Mac stays awake with the lid closed; the display can still sleep. It runs `pmset -a disablesleep 0` again as soon as you turn Halo off (no password: the app deletes `~/.halo/keeper.lease`), the app quits, crashes or is killed (it watches the app's process), the Mac gets too hot, or the battery drops below the auto-off level. It checks heat and battery itself every second, so this works even if the app is stuck. As root it never reads or writes your files: it only checks that the lease file exists, belongs to you and is not a link. If `disablesleep` is ever left on without a keeper (a restart while Halo was on, say), the menu offers **Repair**; see also [Recovery](#recovery).
- **Claude Code hooks** (optional, asked once): entries in `~/.claude/settings.json` for `UserPromptSubmit`, `PreToolUse` (only for `AskUserQuestion`), `PostToolUse`, `Notification`, `Stop`, `StopFailure` and `SessionEnd`. Your own hooks are kept, a one-time backup is written next to the file (`settings.json.halo-backup`), a symlinked file stays a symlink, and a file that is not valid JSON is never touched. Remove them from **Settings → Remove Claude Code Hooks**. A newer Halo updates the set it installed itself; if you remove some of its hooks by hand, it does not add them back silently (Settings offers **Repair**).
- **Codex hooks** (optional, from Settings): entries in `~/.codex/hooks.json` for `UserPromptSubmit`, `PermissionRequest`, `PostToolUse`, `Stop`, `SessionEnd` and `Interrupt`. Codex runs new hooks only after you trust them with `/hooks`. *Codex support is untested: it is built from the Codex documentation, not tried against a real Codex install yet.*
- **Open at Login** is available in Settings.
- **Custom folders:** Halo uses `~/.claude` and `~/.codex`, or `CLAUDE_CONFIG_DIR` / `CODEX_HOME` when they are visible to apps. A variable exported only in your shell profile is not visible to an app opened from the Dock or at login: set it with `launchctl setenv` too. Settings shows the folder Halo uses.

## Safety

A Mac kept awake under a closed lid keeps using its battery and making heat.

- Halo turns itself off on battery below 15% (choose 10%, 15%, 20% or never), and when macOS reports serious or critical thermal pressure. The root keeper checks heat and battery every second on its own too, so this works even if the app stalls.
- If the Mac sleeps anyway while Halo is on, the menu says when, for how long and why.
- **Do not put the Mac in a bag while Halo is on.**

## Privacy

Everything stays on your Mac. No network, no telemetry.
Halo reads Claude Code's own session list (`~/.claude/sessions`), which says whether each session is busy, waiting or idle. To find jobs it reads your processes' names, CPU time and command lines in memory; nothing about them is stored or sent anywhere.
The hooks append to `~/.halo/events.jsonl` (private, mode 600). At 5 MB it is renamed to `events.1.jsonl`, replacing the older one, so at most about 10 MB stays on disk; hooks keep logging while Halo is not running. Halo itself only uses the last 24 hours. Each line holds only: time, agent, event name, session id, notification type, the error code of a failed turn, the tool name when it is `AskUserQuestion`, and the working folder. **Never prompts, messages, code, tool input or output.**

## Supported hardware

- **Lid-closed awake:** `pmset -a disablesleep`, expected to work on any Apple silicon MacBook; tested on `Mac17,10` only.
- **Logo status light:** MacBook Pro with PROLED XDR display (lit Apple logo). Tested on a 16-inch M5 Max (`Mac17,10`) with macOS 27.2. On other Macs the logo options are hidden.

What has been verified on real hardware so far: the logo animates with the lid closed with no write failures; macOS keeps switching its logo off for about 10 s after the lid closes (and again later, when the display sleeps); with the lid open, macOS did not overwrite the logo during a 6-second test. An earlier no-password method (`kPMSetClamshellSleepState`) kept the Mac awake for 27 minutes once, but failed once on battery, so Halo now uses `pmset -a disablesleep` only.

## How it works

- **Agents.** Claude Code writes one file per running session in `~/.claude/sessions/` with a status: `busy`, `waiting` (a dialog waits for you, with a `waitingFor` reason), `idle` or `shell`. That is Halo's main signal: it changes the moment you answer and never times out. A session that disappears while busy or waiting (process gone, no clean exit) counts as an error. The hooks add API errors (`StopFailure`) and cover agents with no session file (Codex, older Claude Code): for those, "waiting" is trusted for 6 hours and "working" for 1 hour after the last event.
- **The logo.** The lit logo is a PWM-driven LED, IORegistry node `IODeviceTree:/arm-io/pwm1/bklb-backlight`. macOS drives it while the lid is open and switches it off when the lid closes. Halo then writes the duty cycle (`set-duty-cycle`, `set-hz`, `set-enabled`) with plain IOKit, reads it back, and writes again if macOS switched it off. With the lid open it writes only when you turned on **Show Status With the Lid Open**, and puts macOS's level back afterwards. It switches the LED off when it stops (Halo off, quit, app gone).
- **Status.** A pure function turns the session list, the hook events, the jobs, the battery and "when did you last look" into one state (see `StatusEngine` in `Sources/Agents.swift`). Priority: needs you, error, agents working, all done, job, off ("all done" means it is your turn, which matters more than a job still running in the background, and only a job that finished counts as work done); low battery is an overlay.
- **Turn-on.** After the lid closes, macOS keeps switching its logo off for about 10 seconds, and again when the display sleeps. Halo checks the lid 4 times a second, shows the status at once, and while macOS fights it rewrites the LED in a fast burst (about 240 times a second, 26 µs each) so macOS's off moments last only milliseconds.

## Building and tests

```bash
./build.sh                          # build/Halo.app (swiftc, no Xcode project, no dependencies)
build/Halo.app/Contents/MacOS/Halo --selftest   # unit checks, in temporary folders only
python3 tests/simulate.py           # end to end: fake lid, fake LED, fake sessions, real hooks
build/Halo.app/Contents/MacOS/Halo --logo-test 120   # every pattern on the real logo (needs sleep disabled; or use Play Test Patterns)
build/Halo.app/Contents/MacOS/Halo --jobs 20     # what Halo would call a job right now, every 2 s
log show --predicate 'subsystem == "app.halo.Halo"' --last 1h   # once-a-minute logo stats while the lid was closed
swift scripts/make_icons.swift      # redraws Resources/AppIcon.icns and the menu-bar icons from code
```

The self-test and the simulation never touch your `~/.claude`, `~/.codex`, `~/.halo` or preferences, never drive the real LED, never run `pmset` (the simulated keeper only logs what it would do) and never look at your real processes (jobs come from a test file).
`--logo-test` drives the real logo; it refuses while the Halo app runs, and unless sleep is already disabled.

## Recovery

If the Mac ever stops sleeping when you close the lid while Halo is off, choose **Repair** in the Halo menu, or run:

```bash
sudo pmset -a disablesleep 0
```

## Uninstall

1. In Halo's Settings, remove the Claude Code and Codex hooks, and turn off Open at Login.
2. Quit Halo.
3. Delete `/Applications/Halo.app` and `~/.halo`.
4. Optionally delete the backups `~/.claude/settings.json.halo-backup` and `~/.codex/hooks.json.halo-backup`, and run `defaults delete app.halo.Halo`.

## Credits

- [LidPulse](https://github.com/siumiu1968/LidPulse) by siumiu1968, for showing that the PROLED lid logo can be driven through IOKit and can signal coding agents.
- [NeverSleep](https://github.com/jadedagher/NeverSleep) by jadedagher, for the idea of keeping a MacBook awake lid-closed while coding agents work overnight, driven by Claude Code hooks, with `pmset disablesleep` held by a root helper started through launchd.

Halo's code is its own; no code from either project is included.

## License

MIT. See [LICENSE](LICENSE).
