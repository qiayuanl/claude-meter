#!/usr/bin/env python3
"""Continues the Claude Code sessions that a usage limit stopped, 3 minutes after the limit resets.

Twice a minute it looks at the live sessions of all accounts. The conversation of a stopped session ends with a limit
message, and its record has the reset time. Claude Code continues some sessions itself within 2 minutes of the reset. A
session that has no reply after 3 minutes gets PROMPT, typed into its Ghostty tab.

Start it in a Ghostty tab, as cl.zsh does: macOS lets a program from there control Ghostty without asking. It goes on in
the background until Ghostty quits, and writes what it does to ~/Library/Logs/claude-wake.log.
"""
import fcntl, glob, json, os, subprocess, time

PROMPT = ("Automatic message: the usage limit that stopped you has reset. Continue your work where it stopped. Check "
          "your agents, workflows, background jobs and timers, and resume those that stopped. This approves nothing "
          "and answers no open question. If nothing is left to do, say so in one line.")
# The tab is the one whose foreground process is the session, so nothing is typed into a shell.
TYPE = """on run {sessionPid, theText, theKey}
    with timeout of 300 seconds
        tell application "Ghostty"
            set theTab to first terminal whose pid is (sessionPid as integer)
            if theText is not "" then
                input text theText to theTab
                delay 1
            end if
            send key theKey to theTab
        end tell
    end timeout
end run"""
HOME = os.path.expanduser("~")
LOG = HOME + "/Library/Logs/claude-wake.log"


def files(pattern):
    """The files that match in ~/.claude and the account folders. A folder that they share by symlink counts once."""
    folders = [HOME + "/.claude", *glob.glob(HOME + "/.claude-accounts/*")]
    return {os.path.realpath(path) for folder in folders for path in glob.glob(f"{folder}/{pattern}")}


def live_sessions():
    for path in files("sessions/*.json"):
        try:
            with open(path) as file:
                session = json.load(file)
            os.kill(session["pid"], 0)
            yield session
        except (OSError, ValueError, KeyError, TypeError):
            pass


def last_reply(session_id):
    """The record of the last reply in the conversation, or of the limit message in its place."""
    path = max(files(f"projects/*/{session_id}.jsonl"), key=os.path.getmtime, default=os.devnull)
    with open(path, "rb") as file:
        file.seek(max(0, os.path.getsize(path) - 10_000_000))  # The end is enough. A conversation can have 1 GB.
        for line in reversed(file.readlines()):
            if b'"type":"assistant"' in line:
                reply = json.loads(line)
                # After another error, such as a lost connection, the session is still stopped.
                if reply.get("quotaLimits") or not reply.get("isApiErrorMessage"):
                    return reply
    return {}


def log(*words):
    print(time.strftime("%b %d %H:%M:%S"), *words, flush=True)


def check(session, stops):
    """Wakes the session when it is due. True while the Mac must stay awake. `stops` has the prompt times per stop."""
    reply, now = last_reply(session["sessionId"]), time.time()
    if not reply.get("isApiErrorMessage"):
        return False
    due = reply["quotaLimits"]["resetsAt"] + 3 * 60
    prompts = stops.setdefault(reply["uuid"], [])
    # A session that is still stopped after 12 hours counts as left on purpose.
    if len(prompts) == 6 or now > due + 12 * 60 * 60:
        return False
    # 5, 10, 20, 40 and 80 minutes pass between the prompts.
    if now < due or prompts and now < prompts[-1] + 5 * 60 * 2 ** (len(prompts) - 1):
        return True
    if session.get("status") in ("idle", "shell"):
        keys = [PROMPT, "enter"]
        prompts.append(now)
    elif session.get("waitingFor") == "dialog open":  # A menu, such as that of the limit.
        keys = ["", "escape"]
    else:
        return False
    result = subprocess.run(["osascript", "-e", TYPE, str(session["pid"]), *keys], capture_output=True, text=True)
    log(session.get("name") or session["sessionId"], "sent", keys[1], result.stderr.strip())
    return True


def main():
    ghostty = int(subprocess.run(["pgrep", "-ax", "ghostty"], capture_output=True, text=True).stdout.split()[0])
    if os.fork():
        return
    os.setsid()
    output = open(LOG, "a")
    os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
    os.dup2(output.fileno(), 1)
    os.dup2(output.fileno(), 2)
    fcntl.flock(output, fcntl.LOCK_EX)  # One at a time: a second one waits here.
    log("started")
    stops, waiting = {}, set()
    while subprocess.run(["ps", "-p", str(ghostty)], capture_output=True).returncode == 0:
        before, waiting = waiting, set()
        for session in live_sessions():
            try:
                if check(session, stops):
                    waiting.add(session.get("name") or session["sessionId"])
            except Exception as error:
                log(session.get("sessionId"), repr(error))
        if waiting != before:
            log("stopped sessions:", ", ".join(sorted(waiting)) or "none")
        # The Mac must not go to sleep before a reset.
        subprocess.run(["caffeinate", "-i", "sleep", "30"] if waiting else ["sleep", "30"])
    log("ended with Ghostty")


main()
