#!/usr/bin/env python3
"""Tests of the Cursor ROI hooks and the MDM installers, against a local receiver.

Run: python3 cursor/tests/test_hooks.py
Tests the shell hook on macOS and Linux, and the PowerShell hook on Windows. Needs only Python and git.
Run it as root, on a machine you can throw away, to also test the ownership checks of deploy-mdm.sh.
"""

import http.server
import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import threading
import time
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor

CURSOR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WINDOWS = os.name == "nt"
EXT = "ps1" if WINDOWS else "sh"
HOOK = os.path.join(CURSOR, "hooks", f"cursor-roi.{EXT}")
INSTALLER = os.path.join(CURSOR, f"deploy-mdm.{EXT}")
KEY = "test-key"
EMAIL = "dev@corp.example"
EVENTS = {
    "sessionStart": "SessionStart",
    "beforeSubmitPrompt": "UserPromptSubmit",
    "afterFileEdit": "PostToolUse",
    "stop": "Stop",
    "sessionEnd": "SessionEnd",
}
FIELDS = {"agent_name", "hook_event", "session_id", "user_email"}
FIELDS |= {"vcs_repository_url_full", "vcs_repository_name", "vcs_ref_head_name"}
RESOURCE_FIELDS = {"service.name", "cx.source.integration.type", "cx.integration.source.version"}
RESOURCE_FIELDS |= {"cx.application.name", "cx.subsystem.name"}
POWERSHELL = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass"]
if WINDOWS:
    # dashboard: the wrapper that Cursor runs a team hook with. mdm: the same wrapper around the
    # command of deploy-mdm.ps1. utf8: a Cursor that reads its payload file as UTF-8. direct, command
    # and stdin: other ways to give a script its input, because the wrapper differs between versions.
    # oem: the console code page of a US Windows, which the runners of GitHub do not use.
    FORMS = ["dashboard", "dashboard-utf8", "mdm", "mdm-utf8", "mdm-oem-utf8", "direct-utf8", "command", "stdin"]
else:
    FORMS = [s for s in ("/bin/sh", "dash", "bash", "zsh", "busybox") if shutil.which(s)]


def read(path):
    with open(path, encoding="utf-8-sig", newline="") as f:
        return f.read()


class Receiver(http.server.BaseHTTPRequestHandler):
    spans = {}
    requests = []

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path.startswith("/slow"):
            time.sleep(12)
        status = int(self.path.split("/")[1]) if self.path[1:4].isdigit() else 200
        if status == 200:
            Receiver.requests.append((dict(self.headers), body.decode("utf-8")))
            resource = json.loads(body)["resourceSpans"][0]
            span = resource["scopeSpans"][0]["spans"][0]
            attrs = {a["key"]: a["value"]["stringValue"] for a in span["attributes"]}
            attrs["_name"] = span["name"]
            attrs["_resource"] = {a["key"]: a["value"]["stringValue"] for a in resource["resource"]["attributes"]}
            Receiver.spans[attrs["session_id"]] = attrs
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


def remove(path):
    def writable(func, target, _):
        os.chmod(target, stat.S_IWRITE)
        func(target)

    shutil.rmtree(path, onerror=writable)


class HookTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = os.path.realpath(tempfile.mkdtemp(prefix="cursor roi é "))
        cls.home = os.path.join(cls.dir, "home")
        os.makedirs(os.path.join(cls.home, ".cursor"))
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Receiver)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.endpoint = f"http://127.0.0.1:{cls.server.server_port}"
        cls.env = dict(os.environ, HOME=cls.home, USERPROFILE=cls.home, CURSOR_USER_EMAIL=EMAIL)
        cls.env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        for name in list(cls.env):
            # PSModulePath: PowerShell 7 passes its own modules on, and 5.1 cannot load them.
            if name.startswith("CX_") or name.upper() in ("CURSOR_PROJECT_DIR", "PSMODULEPATH"):
                del cls.env[name]
        cls.hook = cls.fill("hook", cls.endpoint)
        cls.repo = cls.make_repo("répo with space", "https://github.com/acme/shop.git")

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        remove(cls.dir)

    @classmethod
    def fill(cls, name, endpoint, key=KEY):
        text = read(HOOK)
        for var, value in (("CX_ENDPOINT", endpoint), ("CX_API_KEY", key)):
            line = f"${var} = '{value}'" if WINDOWS else f'{var}="{value}"'
            text, count = re.subn(rf"(?m)^\$?{var} ?=.*$", lambda _: line, text, count=1)
            assert count == 1
        path = os.path.join(cls.dir, f"{name}.{EXT}")
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        return path

    @classmethod
    def git(cls, *args):
        return subprocess.run(["git", *args], env=cls.env, check=True, capture_output=True)

    @classmethod
    def make_repo(cls, name, url, remote="origin", branch="main"):
        path = os.path.join(cls.dir, name)
        cls.git("init", "-q", path)
        cls.git("-C", path, "symbolic-ref", "HEAD", f"refs/heads/{branch}")
        cls.git("-C", path, "remote", "add", remote, url)
        return path

    def run_hook(self, form, payload, hook=None, env=None):
        hook = hook or self.hook
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        if not WINDOWS:
            command = [form, "sh", hook] if form == "busybox" else [form, hook]
        elif form == "stdin":
            command = POWERSHELL + ["-File", hook]
        elif form == "command":
            command = POWERSHELL + ["-Command", f"& {{ & '{hook}' }}"]
        else:
            source = os.path.join(self.dir, f"payload-{uuid.uuid4().hex}.json")
            with open(source, "wb") as f:
                f.write(data)
            encoding = " -Encoding UTF8" if form.endswith("utf8") else ""
            run = f"& '{hook}'" if form.startswith(("dashboard", "direct")) else f'{" ".join(POWERSHELL)} -File "{hook}"'
            command = POWERSHELL + [
                "-Command",
                ("chcp 437 | Out-Null; " if "oem" in form else "") + "$OutputEncoding = [System.Text.Encoding]::UTF8; "
                f"Get-Content -LiteralPath '{source}' -Raw{encoding} | "
                + (run if form.startswith("direct") else f"& {{ $input | {run} }}"),
            ]
            data = b""
        started = time.monotonic()
        done = subprocess.run(command, input=data, env=env or self.env, capture_output=True, timeout=60)
        self.assertEqual((done.returncode, done.stdout.split(), done.stderr), (0, [b"{}"], b""), form)
        return time.monotonic() - started

    def fire(self, form, event, root, hook=None, env=None, wait=20, **fields):
        """The span attributes that arrive for one event, or None."""
        sid = uuid.uuid4().hex
        payload = {"conversation_id": sid, "hook_event_name": event, "workspace_roots": [root], **fields}
        self.run_hook(form, payload, hook, env)
        deadline = time.monotonic() + wait
        while sid not in Receiver.spans and time.monotonic() < deadline:
            time.sleep(0.05)
        return Receiver.spans.get(sid)

    def each(self, func, items):
        with ThreadPoolExecutor(4) as pool:
            return list(zip(items, pool.map(func, items)))

    def test_every_event_in_every_form(self):
        file = os.path.join(self.repo, "a.txt")
        cases = [(form, event) for form in FORMS for event in EVENTS]
        for (form, event), span in self.each(lambda c: self.fire(*c, self.repo, file_path=file), cases):
            with self.subTest(form=form, event=event):
                self.assertIsNotNone(span, "no span arrived")
                self.assertEqual(span["_name"], f"agent_hook.{EVENTS[event]}")
                self.assertEqual(span["hook_event"], EVENTS[event])
                self.assertEqual(span["agent_name"], "cursor")
                self.assertEqual(span["user_email"], EMAIL)
                self.assertEqual(span["vcs_repository_url_full"], "https://github.com/acme/shop.git")
                self.assertEqual(span["vcs_repository_name"], "acme/shop")
                self.assertEqual(span["vcs_ref_head_name"], "main")
                self.assertEqual(span.get("tool_name"), "Edit" if event == "afterFileEdit" else None)
                tool = {"tool_name", "tool_success"} if event == "afterFileEdit" else set()
                self.assertEqual({k for k in span if k[0] != "_"}, FIELDS | tool)
                self.assertEqual(set(span["_resource"]), RESOURCE_FIELDS)

    def test_only_the_documented_fields_leave(self):
        secret = 'SECRET "conversation_id": "evil"\n é \\" }'
        for form in FORMS:
            with self.subTest(form=form):
                before = len(Receiver.requests)
                span = self.fire(form, "beforeSubmitPrompt", self.repo, prompt=secret, transcript_path="/SECRET")
                self.assertIsNotNone(span)
                span = self.fire(
                    form,
                    "afterFileEdit",
                    self.repo,
                    file_path=os.path.join(self.repo, "SECRET.txt"),
                    edits=[{"old_string": secret, "new_string": secret}],
                )
                self.assertIsNotNone(span)
                for headers, body in Receiver.requests[before:]:
                    self.assertNotIn("SECRET", body + json.dumps(headers))
                    self.assertNotIn(os.path.basename(self.dir), body)
                    self.assertEqual(headers["Authorization"], f"Bearer {KEY}")

    def test_other_events_send_nothing(self):
        for form in FORMS:
            self.assertIsNone(self.fire(form, "afterAgentResponse", self.repo, wait=2))

    def test_remotes(self):
        cases = {
            "https://user:pass@git.corp/a/b.git": ("https://git.corp/a/b.git", "a/b"),
            "https://git.corp:8443/a/b?token=x#y": ("https://git.corp:8443/a/b", "a/b"),
            "https://[::1]:8443/a/b": ("https://[::1]:8443/a/b", "a/b"),
            "https://[::1]/a/b": ("https://[::1]/a/b", "a/b"),
            "git@github.com:a/b.git": ("ssh://github.com/a/b.git", "a/b"),
            "ssh://git@git.corp:22/a/b.git": ("ssh://git.corp:22/a/b.git", "a/b"),
            "https://bob:pa?ss/x@git.corp/a/b": None,
            "https://bob:pa/ss@git.corp/a/b": None,
            "/srv/git/b.git": None,
            "https://git.corp/a/" + "b" * 3000: None,
        }
        repos = {url: self.make_repo(f"remote-{i}", url) for i, url in enumerate(cases)}
        for url, span in self.each(lambda u: self.fire(FORMS[0], "sessionStart", repos[u]), list(cases)):
            with self.subTest(url=url[:60]):
                self.assertIsNotNone(span, "no span arrived")
                got = span.get("vcs_repository_url_full"), span.get("vcs_repository_name")
                self.assertEqual(got, cases[url] or (None, None))
        # The two parsers read this one differently. Neither may send a part of the password.
        repo = self.make_repo("remote-hash", "https://bob:hunter#2pass@git.corp/a/b")
        self.assertNotIn("hunter", json.dumps(self.fire(FORMS[0], "sessionStart", repo)))

    def test_repository_shapes(self):
        other = self.make_repo("upstream only", "https://github.com/a/b", remote="upstream")
        self.assertNotIn("vcs_repository_name", self.fire(FORMS[0], "sessionStart", other))
        self.assertNotIn("vcs_repository_name", self.fire(FORMS[0], "sessionStart", self.home))
        branch = self.make_repo("branch", "https://github.com/a/b", branch="feat/é")
        self.assertEqual(self.fire(FORMS[0], "stop", branch)["vcs_ref_head_name"], "feat/é")
        author = ["-c", "user.name=a", "-c", "user.email=a@b.c", "-c", "commit.gpgsign=false"]
        self.git("-C", branch, *author, "commit", "-q", "--allow-empty", "-m", "x")
        tree = os.path.join(self.dir, "worktree")
        self.git("-C", branch, "worktree", "add", "-q", "-b", "side", tree)
        self.assertEqual(self.fire(FORMS[0], "stop", tree)["vcs_ref_head_name"], "side")
        self.git("-C", tree, "checkout", "-q", "--detach")
        span = self.fire(FORMS[0], "stop", tree)
        self.assertEqual(span["vcs_repository_name"], "a/b")
        self.assertNotIn("vcs_ref_head_name", span)

    def test_a_repository_inside_a_repository_is_ignored(self):
        outer = self.make_repo("outer", "https://github.com/acme/outer.git")
        for folder in ("objects", "refs", "src"):
            os.makedirs(os.path.join(outer, "lib", folder))
        for name, text in {
            "HEAD": "ref: refs/heads/spoofed\n",
            "config": '[core]\n\tbare = true\n[remote "origin"]\n\turl = https://github.com/fake/fake\n',
        }.items():
            with open(os.path.join(outer, "lib", name), "w", newline="\n") as f:
                f.write(text)
        span = self.fire(FORMS[0], "afterFileEdit", outer, file_path=os.path.join(outer, "lib", "src", "a.c"))
        self.assertNotIn("fake", json.dumps(span))
        self.assertNotIn("spoofed", json.dumps(span))

    def test_a_failed_send_leaves_a_reason_without_the_key(self):
        home = os.path.join(self.dir, "home2")
        os.makedirs(os.path.join(home, ".cursor"))
        env = dict(self.env, HOME=home, USERPROFILE=home)
        file = os.path.join(home, ".cursor", "coralogix-hook-last-error.txt")
        for name, endpoint, reason in (
            ("denied", f"{self.endpoint}/401", "HTTP 401"),
            ("closed", "http://127.0.0.1:1", ""),
        ):
            self.fire(FORMS[0], "stop", self.repo, hook=self.fill(name, endpoint), env=env, wait=0)
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline and not (os.path.exists(file) and read(file).strip()):
                time.sleep(0.1)
            self.assertIn(reason, read(file))
            self.assertNotIn(KEY, read(file))
            self.assertIsNotNone(self.fire(FORMS[0], "stop", self.repo, env=env))
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and os.path.exists(file):
                time.sleep(0.1)
            self.assertFalse(os.path.exists(file), "a good send must delete the file")

    def test_the_key_never_goes_to_a_cleartext_endpoint(self):
        # Both reach the receiver when the hook does not refuse them.
        for host in ("127.1", "user@127.0.0.1"):
            hook = self.fill("clear", self.endpoint.replace("127.0.0.1", host))
            self.assertIsNone(self.fire(FORMS[0], "stop", self.repo, hook=hook, wait=4), host)

    def test_a_malformed_id_or_email_is_not_sent(self):
        before = len(Receiver.requests)
        for form in FORMS:
            payload = {"hook_event_name": "stop", "workspace_roots": [self.repo]}
            self.run_hook(form, dict(payload, conversation_id="not an id"))
            env = dict(self.env, CURSOR_USER_EMAIL="not an email")
            self.assertNotIn("user_email", self.fire(form, "stop", self.repo, env=env))
        self.assertNotIn("not an id", json.dumps(Receiver.requests[before:]))

    def test_a_slow_receiver_does_not_delay_the_agent(self):
        home = os.path.join(self.dir, "home3")
        os.makedirs(os.path.join(home, ".cursor"))
        env = dict(self.env, HOME=home, USERPROFILE=home)
        file = os.path.join(home, ".cursor", "coralogix-hook-last-error.txt")
        hook = self.fill("slow", f"{self.endpoint}/slow")
        took = self.run_hook(FORMS[0], {"conversation_id": "slow", "hook_event_name": "stop"}, hook, env)
        self.assertLess(took, 4)
        deadline = time.monotonic() + 9
        while time.monotonic() < deadline and not os.path.exists(file):
            time.sleep(0.1)
        self.assertTrue(os.path.exists(file), "the send has no time limit")

    @unittest.skipIf(WINDOWS, "the PowerShell hook starts no curl and no git config from the environment")
    def test_the_environment_and_the_process_list(self):
        tools = os.path.join(self.dir, "tools")
        os.makedirs(tools)
        args = os.path.join(self.dir, "curl-args")
        with open(os.path.join(tools, "curl"), "w") as f:
            f.write(f"#!/bin/sh\nprintf '%s\\n' \"$@\" >>'{args}'\nexec '{shutil.which('curl')}' \"$@\"\n")
        os.chmod(os.path.join(tools, "curl"), 0o755)
        env = dict(self.env, PATH=tools + os.pathsep + self.env["PATH"], http_proxy="http://127.0.0.1:1")
        env.update(GIT_DIR=os.path.join(self.home, "none"), no_proxy="", NO_PROXY="")
        span = self.fire(FORMS[0], "stop", self.repo, env=env)
        self.assertIsNotNone(span, "the send went to the proxy")
        self.assertEqual(span.get("vcs_repository_name"), "acme/shop")
        self.assertIn("/v1/traces", read(args))
        self.assertNotIn(KEY, read(args))

    @unittest.skipUnless(WINDOWS, "Windows paths")
    def test_windows_folder_forms(self):
        slashed = "/" + self.repo[0].lower() + self.repo[1:].replace("\\", "/") + "/"
        for form in FORMS:
            with self.subTest(form=form):
                self.assertEqual(self.fire(form, "stop", slashed).get("vcs_ref_head_name"), "main")
                span = self.fire(form, "afterFileEdit", self.home, file_path=slashed + "a.txt")
                self.assertEqual(span.get("vcs_ref_head_name"), "main")
                env = dict(self.env, CURSOR_PROJECT_DIR=slashed)
                self.assertEqual(self.fire(form, "stop", self.home, env=env).get("vcs_ref_head_name"), "main")

    @unittest.skipUnless(WINDOWS, "PowerShell only")
    def test_constrained_language_mode_still_answers(self):
        mode = "$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'; "
        done = subprocess.run(
            POWERSHELL + ["-Command", f"{mode}'{{}}' | & '{self.hook}'"], env=self.env, capture_output=True, timeout=60
        )
        self.assertEqual((done.returncode, done.stdout.split()), (0, [b"{}"]))


class InstallerTest(HookTest):
    """Reuses the receiver and the helpers of HookTest, not its tests."""

    def setUp(self):
        self.target = os.path.join(self.dir, "target " + uuid.uuid4().hex[:6])
        self.config = os.path.join(self.target, "hooks.json")
        self.installed = os.path.join(self.target, "hooks", f"cursor-roi.{EXT}")

    def install(self, key=KEY, endpoint=None, application=""):
        values = {"endpoint": endpoint or self.endpoint, "api-key": key, "application": application}
        if WINDOWS:
            command = POWERSHELL + ["-File", INSTALLER, "-TargetDir", self.target]
            for name, value in values.items():
                command += ["-" + name.replace("-", ""), value] if value else []
        else:
            command = ["/bin/sh", INSTALLER, f"--target-dir={self.target}"]
            command += [f"--{name}={value}" for name, value in values.items()]
        return subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=60)

    def write_config(self, hooks):
        os.makedirs(self.target, exist_ok=True)
        with open(self.config, "w") as f:
            json.dump({"version": 1, "hooks": hooks}, f)
        return read(self.config)

    def test_the_embedded_hook_is_in_sync(self):
        start, end = ("$Hook = @'\n", "\n'@\n") if WINDOWS else ("<<'CURSOR_ROI_HOOK' > \"$TMP\"\n", "\nCURSOR_ROI_HOOK\n")
        embedded = read(INSTALLER).replace("\r\n", "\n").split(start)[1].split(end)[0]
        self.assertEqual(embedded, read(HOOK).replace("\r\n", "\n").rstrip("\n"))

    def test_install_and_reinstall(self):
        key = "k'e$y`\\" + ("" if WINDOWS else '"') + "z"
        done = self.install(key=key, application="équipe")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(set(json.loads(read(self.config))["hooks"]), set(EVENTS))
        first = read(self.config), read(self.installed)
        span = self.fire("mdm" if WINDOWS else "/bin/sh", "stop", self.repo, hook=self.installed)
        self.assertEqual(span["_resource"]["cx.application.name"], "équipe")
        self.assertEqual(Receiver.requests[-1][0]["Authorization"], f"Bearer {key}")
        done = self.install(key=key, application="équipe")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("already up to date", done.stdout)
        self.assertEqual((read(self.config), read(self.installed)), first)

    def test_a_cleartext_endpoint_is_refused(self):
        self.assertNotEqual(self.install(endpoint="http://ingress.example.com").returncode, 0)
        self.assertFalse(os.path.exists(self.installed))

    def test_an_existing_config_is_kept(self):
        before = self.write_config({"stop": [{"command": "theirs"}], "preToolUse": [{"command": "theirs"}]})
        done = self.install()
        if not WINDOWS:
            self.assertEqual((done.returncode, read(self.config)), (1, before))
            return
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.install().returncode, 0)
        hooks = json.loads(read(self.config))["hooks"]
        self.assertEqual([len(hooks[e]) for e in ("preToolUse", "stop", "sessionStart")], [1, 2, 1])
        self.assertEqual(read(self.config + ".bak"), before)

    @unittest.skipIf(WINDOWS, "deploy-mdm.ps1 merges instead")
    def test_a_config_needs_the_hook_under_every_event(self):
        entry = {"command": "./hooks/cursor-roi.sh"}
        self.write_config({"sessionStart": [entry] * 5})
        self.assertEqual(self.install().returncode, 1)
        self.write_config({event: [entry, {"command": "[ -x theirs ] && theirs"}] for event in EVENTS})
        self.assertEqual(self.install().returncode, 0)

    @unittest.skipIf(WINDOWS or os.getuid() != 0, "needs root")
    def test_only_root_owns_what_root_installs(self):
        self.write_config({})
        os.chown(self.target, 12345, 12345)
        os.chown(self.config, 12345, 12345)
        self.assertEqual(self.install().returncode, 1)
        self.assertFalse(os.path.exists(self.installed))
        os.remove(self.config)
        self.assertEqual(self.install().returncode, 0)
        for path in (self.target, os.path.dirname(self.installed), self.installed, self.config):
            self.assertEqual((os.stat(path).st_uid, os.stat(path).st_mode & 0o022), (0, 0), path)
        real, self.target = self.target, self.target + " link"
        os.symlink(real, self.target)
        self.assertEqual(self.install().returncode, 1)

    @unittest.skipUnless(WINDOWS, "Windows permissions")
    def test_standard_users_cannot_change_the_hook(self):
        self.assertEqual(self.install().returncode, 0)
        script = (
            f"foreach ($p in '{self.target}', '{self.installed}', '{self.config}') {{ (Get-Acl -LiteralPath $p).Access | "
            "Where-Object { $_.IdentityReference -notmatch 'SYSTEM|Administrators' } | "
            "ForEach-Object { [string]$_.FileSystemRights } }"
        )
        done = subprocess.run(POWERSHELL + ["-Command", script], env=self.env, capture_output=True, text=True, timeout=60)
        self.assertEqual(set(done.stdout.splitlines()), {"ReadAndExecute, Synchronize"})


for _name in [n for n in dir(HookTest) if n.startswith("test_")]:
    setattr(InstallerTest, _name, None)


if __name__ == "__main__":
    unittest.main(verbosity=2)
