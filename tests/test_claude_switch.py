"""全部在临时目录里用假数据跑，不碰真实的 Claude。运行：python3 -m unittest discover tests"""
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import stat
import tempfile
import time
import unittest
from unittest import mock

PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "claude-switch")
loader = importlib.machinery.SourceFileLoader("claude_switch", PATH)
cs = importlib.util.module_from_spec(importlib.util.spec_from_loader("claude_switch", loader))
import sys  # noqa: E402
sys.dont_write_bytecode = True
loader.exec_module(cs)

A, B, C = "aaaaaaaa-1", "bbbbbbbb-2", "cccccccc-3"


class FakeApp:
    def __init__(self):
        self.up, self.is_inside, self.quits, self.opens, self.waited = True, False, 0, 0, 0
        self.refuse, self.on_quit, self.reopened = False, None, False

    def running(self):
        return self.up

    def inside(self):
        return self.is_inside

    def quit(self):
        if self.refuse:
            raise cs.SwitchError("没有退出")
        self.quits += 1
        self.up = self.reopened
        if self.on_quit:
            self.on_quit()

    def open(self):
        self.opens += 1
        self.up = True

    def wait(self, seconds):
        self.waited += seconds


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir, self.home, self.projects = (os.path.join(tmp.name, d) for d in ("Claude", "home", "projects"))
        self.app, self.out = FakeApp(), []
        self.login(A)
        self.sw = self.new()

    def new(self):
        return cs.Switcher(self.dir, self.home, self.projects, self.app, self.out.append)

    def path(self, *p):
        return os.path.join(self.dir, *p)

    def login(self, who):
        """模拟在 Claude 里登录。"""
        cfg = cs.read_json(self.path("config.json")) if os.path.exists(self.path("config.json")) else {"theme": "dark"}
        cfg.update({"oauth:tokenCache": "v1-" + who, "oauth:tokenCacheV2": "v2-" + who,
                    "lastKnownAccountUuid": who, "lastActiveOrgUuid": "org-" + who})
        cs.write_json(self.path("config.json"), cfg)
        cs.write_bytes(self.path("Cookies"), b"cookie-" + who.encode())

    def chat(self, who, name, at=100, transcript=True, org=None, **extra):
        cli = extra.pop("cli", "cli-" + name)
        data = dict({"cliSessionId": cli, "title": name, "lastActivityAt": at}, **extra)
        path = self.path("claude-code-sessions", who, org or "org-" + who, "local_%s.json" % name)
        cs.write_json(path, data)
        if transcript:
            cs.write_bytes(os.path.join(self.projects, "p", cli + ".jsonl"), b"{}")
        return path

    def entry(self, who, name):
        path = self.path("claude-code-sessions", who, "org-" + who, "local_%s.json" % name)
        return cs.read_json(path) if os.path.exists(path) else None

    def two_accounts(self):
        self.sw.name("甲")
        self.sw.add()
        self.login(B)
        self.sw.name("乙")
        self.sw.use(A)
        self.app.quits = self.app.opens = 0
        self.out.clear()

    def live(self):
        return {f: cs.read_bytes(f) for f in self.sw.live_files() if os.path.exists(f)}

    def assertLogin(self, who):
        cfg = cs.read_json(self.path("config.json"))
        self.assertEqual(cfg.get("oauth:tokenCacheV2"), "v2-" + who)
        self.assertEqual(cfg.get("lastKnownAccountUuid"), who)
        self.assertEqual(cfg.get("lastActiveOrgUuid"), "org-" + who)
        self.assertEqual(cfg["theme"], "dark")
        self.assertEqual(cs.read_bytes(self.path("Cookies")), b"cookie-" + who.encode())


class LoginTest(Base):
    def test_add_clears_login_but_keeps_settings_and_saved_login(self):
        self.sw.add()
        cfg = cs.read_json(self.path("config.json"))
        self.assertEqual(cfg, {"theme": "dark"})
        self.assertFalse(os.path.exists(self.path("Cookies")))
        self.assertTrue(self.sw.has_profile(A))
        self.assertEqual((self.app.quits, self.app.opens), (1, 1))

    def test_round_trip(self):
        self.two_accounts()
        self.assertLogin(A)
        self.sw.use(self.sw.find("乙"))
        self.assertLogin(B)
        self.new().use(A)
        self.assertLogin(A)

    def test_latest_login_is_saved_before_leaving(self):
        self.two_accounts()
        cfg = cs.read_json(self.path("config.json"))
        cfg["oauth:tokenCacheV2"] = "v2-renewed"
        cs.write_json(self.path("config.json"), cfg)
        self.sw.use(B)
        self.sw.use(A)
        self.assertEqual(cs.read_json(self.path("config.json"))["oauth:tokenCacheV2"], "v2-renewed")

    def test_waits_only_for_new_login(self):
        self.two_accounts()
        self.app.waited = 0
        self.sw.use(B)
        self.assertEqual(self.app.waited, 0)
        self.sw.add()
        self.login(C)
        self.sw.use(A)
        self.assertEqual(self.app.waited, cs.COOKIE_SETTLE)

    def test_works_while_claude_is_closed(self):
        self.two_accounts()
        self.app.up = False
        self.sw.use(B)
        self.assertLogin(B)
        self.assertEqual((self.app.quits, self.app.opens), (0, 1))

    def test_back_out_of_login_screen(self):
        self.two_accounts()
        self.sw.add()
        self.sw.use(A)
        self.assertLogin(A)

    def test_files_are_private(self):
        self.two_accounts()
        for root, _, files in os.walk(self.home):
            self.assertEqual(stat.S_IMODE(os.stat(root).st_mode) & 0o077, 0, root)
            for f in files:
                if f != "lock":
                    self.assertEqual(stat.S_IMODE(os.stat(os.path.join(root, f)).st_mode), 0o600, f)

    def test_backups_are_limited(self):
        self.two_accounts()
        for i in range(12):
            self.sw.use(B if i % 2 == 0 else A)
        self.assertEqual(len(os.listdir(os.path.join(self.home, "backups"))), cs.KEEP_BACKUPS)

    def test_remove(self):
        self.two_accounts()
        with self.assertRaises(cs.SwitchError):
            self.sw.remove(A)
        self.sw.remove(B)
        self.assertFalse(self.sw.has_profile(B))


class SafetyTest(Base):
    def setUp(self):
        super().setUp()
        self.two_accounts()

    def refused(self, quits=0):
        before = self.live()
        with self.assertRaises(cs.SwitchError):
            self.sw.use(B)
        self.assertEqual(self.live(), before)
        self.assertEqual(self.app.quits, quits)
        self.assertFalse(os.path.exists(self.sw.pending))

    def test_refuses_inside_claude(self):
        self.app.is_inside = True
        self.refused()

    def test_refuses_when_claude_does_not_quit(self):
        self.app.refuse = True
        self.refused()

    def test_refuses_unknown_token_format(self):
        cfg = cs.read_json(self.path("config.json"))
        cfg["oauth:tokenCacheV3"] = "x"
        cs.write_json(self.path("config.json"), cfg)
        self.refused()

    def test_refuses_when_claude_reopens(self):
        self.app.reopened = True
        self.refused(quits=1)

    def test_refuses_second_run(self):
        import fcntl
        with open(os.path.join(self.home, "lock"), "w") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            self.refused()

    def test_incomplete_saved_login_is_not_used(self):
        cs.write_json(os.path.join(self.sw.profile(B), "config.json"), {"lastKnownAccountUuid": B})
        self.refused(quits=1)

    def test_every_failing_write_rolls_back(self):
        """让第 1、2、3……次写入登录文件失败，每次都必须完整还原。"""
        real, self.count = cs.write_bytes, 0
        before = self.live()
        for fail_at in range(1, 30):
            count = [0]

            def flaky(path, data, mtime=None):
                if path in self.sw.live_files():
                    count[0] += 1
                    if count[0] == fail_at:
                        raise OSError("磁盘满了")
                return real(path, data, mtime)
            with mock.patch.object(cs, "write_bytes", flaky):
                try:
                    self.sw.use(B)
                except OSError:
                    self.assertEqual(self.live(), before)
                    self.assertFalse(os.path.exists(self.sw.pending))
                    continue
            break
        self.assertGreater(fail_at, 2)
        self.assertLogin(B)

    def test_killed_midway_recovers_next_time(self):
        class Killed(BaseException):
            pass
        real = self.sw.restore
        self.sw.restore = mock.Mock(side_effect=Killed)  # 模拟进程被杀：来不及还原
        with mock.patch.object(self.sw, "sync", side_effect=Killed), self.assertRaises(Killed):
            self.sw.use(B)
        self.sw.restore = real
        self.assertTrue(os.path.exists(self.sw.pending))
        self.assertEqual(self.app.opens, 0)
        self.new().use(A)
        self.assertLogin(A)
        self.assertIn("上次切换没有完成", "".join(self.out))


class JournalTest(Base):
    def setUp(self):
        super().setUp()
        self.two_accounts()

    def journal(self, base, data, tamper=False):
        digest = hashlib.sha256(data).hexdigest()
        cs.write_bytes(self.sw.journal, ("%s %s .\n" % (digest, base)).encode() + data + (b"x" if tamper else b""))

    def renewed(self):
        cfg = cs.read_json(self.path("config.json"))
        cfg["theme"] = "dark"
        cfg["oauth:tokenCacheV2"] = "v2-journal"
        return json.dumps(cfg).encode()

    def saved_token(self):
        return cs.read_json(os.path.join(self.sw.profile(A), "config.json"))["oauth:tokenCacheV2"]

    def test_pending_save_is_applied(self):
        base = hashlib.sha256(cs.read_bytes(self.path("config.json"))).hexdigest()
        self.app.on_quit = lambda: self.journal(base, self.renewed())
        self.sw.use(B)
        self.assertEqual(self.saved_token(), "v2-journal")
        self.assertLogin(B)
        self.assertFalse(os.path.exists(self.sw.journal))

    def test_stale_or_torn_save_is_dropped(self):
        base = hashlib.sha256(cs.read_bytes(self.path("config.json"))).hexdigest()
        for args in (("0" * 64, self.renewed()), (base, self.renewed(), True)):
            self.journal(*args)
            self.sw.use(B)
            self.assertEqual(self.saved_token(), "v2-" + A)
            self.sw.use(A)

    def test_unknown_format_stops(self):
        cs.write_bytes(self.sw.journal, b"v9 something\n{}")
        before = self.live()
        with self.assertRaises(cs.SwitchError):
            self.sw.use(B)
        self.assertEqual(self.live(), before)


class SyncTest(Base):
    def setUp(self):
        super().setUp()
        self.two_accounts()

    def test_chats_follow(self):
        self.chat(A, "one", bridgeSessionIds=["remote"], isStarred=True, cwd="/x")
        self.sw.use(B)
        self.assertEqual(self.entry(B, "one"), {"cliSessionId": "cli-one", "title": "one",
                                                "lastActivityAt": 100, "cwd": "/x"})
        self.assertTrue(self.entry(A, "one")["isStarred"])

    def test_newer_copy_wins_and_own_keys_stay(self):
        self.chat(A, "one", at=200, isStarred=True)
        self.chat(B, "one", at=100, bridgeSessionIds=["b"])
        self.chat(A, "two", at=100)
        self.chat(B, "two", at=300, model="b-model")
        self.sw.use(B)
        self.assertEqual(self.entry(B, "one")["lastActivityAt"], 200)
        self.assertEqual(self.entry(B, "one")["bridgeSessionIds"], ["b"])
        self.assertNotIn("isStarred", self.entry(B, "one"))
        self.assertEqual(self.entry(B, "two")["model"], "b-model")

    def test_skips(self):
        self.chat(A, "lost", transcript=False)
        self.chat(A, "dupe", cli="same")
        self.chat(B, "other", cli="same")
        self.chat(A, "deleted")
        cs.write_bytes(self.path("claude-code-sessions", B, "org-" + B, "deleted_deleted"), b"1")
        cs.write_bytes(self.path("claude-code-sessions", A, "org-" + A, "local_bad.json"), b"{oops")
        self.sw.use(B)
        for name in ("lost", "dupe", "deleted", "bad"):
            self.assertIsNone(self.entry(B, name), name)
        self.assertIn("跳过 1 条正文已丢失的", "".join(self.out))

    def test_unreadable_target_entry_is_not_overwritten(self):
        self.chat(A, "one")
        bad = self.path("claude-code-sessions", B, "org-" + B, "local_one.json")
        cs.write_bytes(bad, b"{oops")
        self.sw.use(B)
        self.assertEqual(cs.read_bytes(bad), b"{oops")

    def test_unknown_accounts_only_on_request(self):
        self.chat(C, "old")
        self.sw.use(B)
        self.assertIsNone(self.entry(B, "old"))
        self.sw.sync_current(cs.source_folders(self.sw, ["cccc"]))
        self.assertIsNotNone(self.entry(B, "old"))
        self.assertLogin(B)

    def test_share_off(self):
        self.chat(A, "secret")
        self.sw.share(A, False)
        self.sw.use(B)
        self.assertIsNone(self.entry(B, "secret"))

    def test_interrupted_chats_do_not_resume(self):
        old = self.chat(A, "old", interruptedByQuitAt=5)

        def on_quit():
            self.chat(A, "busy", interruptedByQuitAt=int(time.time() * 1000) + 5, interruptedAwaitingPerson=False)
        self.app.on_quit = on_quit
        self.sw.use(B)
        for who in (A, B):
            self.assertFalse(set(cs.QUIT_MARKS) & set(self.entry(who, "busy")))
        self.assertIn("interruptedByQuitAt", cs.read_json(old))

    def test_sync_failure_is_undone_but_login_switches(self):
        self.chat(A, "one", at=200)
        self.chat(B, "one", at=100)
        self.chat(A, "two", at=150)
        self.chat(A, "three", at=50)
        before = self.entry(B, "one")
        real = cs.write_bytes

        def flaky(path, data, mtime=None):
            if path.endswith("local_three.json"):
                raise OSError("磁盘满了")
            return real(path, data, mtime)
        with mock.patch.object(cs, "write_bytes", flaky):
            self.sw.use(B)
        self.assertLogin(B)
        self.assertEqual(self.entry(B, "one"), before)
        self.assertIsNone(self.entry(B, "two"))
        self.assertIn("已撤销同步", "".join(self.out))

    def test_preview_changes_nothing(self):
        self.chat(A, "one")
        self.sw.preview(B)
        self.assertIsNone(self.entry(B, "one"))
        self.assertEqual(self.app.quits, 0)
        self.assertIn("新增 one", "".join(self.out))


class InterfaceTest(Base):
    """菜单栏应用依赖的输出。"""

    def run_json(self, *argv):
        with mock.patch("builtins.print") as p:
            cs.run(self.sw, cs.parse(list(argv)))
        return json.loads(p.call_args[0][0])

    def test_status(self):
        first = self.run_json("list", "--json")
        self.assertEqual([(a["id"], a["saved"], a["named"]) for a in first["accounts"]], [(A, False, False)])
        self.two_accounts()
        self.chat(A, "one")
        s = self.run_json("list", "--json")
        self.assertEqual([(a["label"], a["active"], a["saved"], a["sessions"]) for a in s["accounts"]],
                         [("甲", True, True, 1), ("乙", False, True, 0)])
        self.assertTrue(s["signedIn"])
        self.assertFalse(s["unfinished"])

    def test_preview_counts(self):
        self.two_accounts()
        self.chat(A, "one")
        self.chat(A, "two", transcript=False)
        self.assertEqual(self.run_json("use", "乙", "--dry-run", "--json"), {"added": 1, "updated": 0, "missing": 1})
        self.assertEqual(self.run_json("sync", "--dry-run", "--json"), {"added": 0, "updated": 0, "missing": 0})
        self.assertEqual(self.app.quits, 0)

    def test_rename_other_account(self):
        self.two_accounts()
        cs.run(self.sw, cs.parse(["rename", B, "丙"]))
        self.assertEqual(self.sw.label(B), "丙")
        with self.assertRaises(cs.SwitchError):
            cs.run(self.sw, cs.parse(["rename", B, "甲"]))


class ProcessTest(unittest.TestCase):
    def app(self, procs):
        app = cs.ClaudeApp()
        app._processes = lambda: procs
        return app

    def test_main_process_detection(self):
        main = "/Applications/Claude.app/Contents/MacOS/Claude"
        self.assertTrue(self.app({9: (1, main)}).running())
        for other in ("/x/claude.app/Contents/MacOS/claude", "/A/Claude Helper.app/Contents/MacOS/Claude Helper"):
            self.assertFalse(self.app({9: (1, other)}).running())
        me = os.getpid()
        self.assertTrue(self.app({me: (8, "python3"), 8: (9, "zsh"), 9: (1, main)}).inside())
        self.assertFalse(self.app({me: (8, "python3"), 8: (1, "zsh"), 9: (1, main)}).inside())


if __name__ == "__main__":
    unittest.main()
