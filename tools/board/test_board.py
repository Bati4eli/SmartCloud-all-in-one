"""python -m unittest discover -s tools/board"""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import board as b


class FakeBoard:
    """Доска в памяти; api отдаёт только вложения."""

    def __init__(self, *tasks):
        self.tasks = {t["id"]: t for t in tasks}
        self.where = {t["id"]: b.START for t in tasks}
        self.talk, self.next_id, self.api, self.files = [], 1, self, {}

    def call(self, method, path, body=None, raw=False):
        return b"png" if raw else self.files.get(int(path.split("/")[2]), [])

    def column(self, title):
        return [self.tasks[i] for i, column in self.where.items() if column == title]

    def move(self, task_id, title):
        self.where[task_id] = title

    def comments(self, task_id):
        return [c for c in self.talk if c["task"] == task_id]

    def add(self, task_id, text):
        self.talk.append({"id": self.next_id, "task": task_id, "comment": text})
        self.next_id += 1

    def say(self, task_id, body):
        self.add(task_id, f"<p>{b.BOT} {body}")


def answer(status, **extra):
    data = {"status": status, "summary": "итог", "questions": [], "assumptions": [], "checks": [],
            "commit_message": "fix: #017 🐛 carousel", **extra}
    return {"is_error": False, "structured_output": data}


class DispatcherTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(temp.cleanup)
        self.dir = Path(temp.name)
        root = self.dir / "root"
        for repo in (root, root / "app"):
            repo.mkdir()
            b.git(repo, "init", "-b", "main")
            b.git(repo, "config", "user.name", "t")
            b.git(repo, "config", "user.email", "t@t")
            (repo / ".gitignore").write_text("app/\n" if repo == root else "")
            b.git(repo, "add", "-A")
            b.git(repo, "commit", "-m", "init")
        self.root, self.space = root, b.Workspace(root, self.dir / "agent", ("", "app"))
        self.task = {"id": 5, "title": "017-carousel карусель", "description": "<ul><li>раз</li></ul>"}
        self.board, self.calls, self.script = FakeBoard(self.task), [], []

    def dispatcher(self):
        def runner(prompt, session, resume, cwd, log, conf):
            self.calls.append((prompt, session, resume))
            action = self.script.pop(0)
            return action(Path(cwd)) if callable(action) else action
        return b.Dispatcher(self.board, self.space, {}, self.dir / "data", runner)

    def test_question_answer_resume_done(self):
        def ask(cwd):
            (cwd / "app" / "draft.txt").write_text("1")
            return answer("question", questions=["Какой вариант?"])

        def finish(cwd):
            self.assertTrue((cwd / "app" / "draft.txt").exists())
            (cwd / "app" / "code.txt").write_text("2")
            return answer("done")
        self.script = [ask, finish]
        self.assertEqual("question", self.dispatcher().step())
        self.assertEqual(b.ASK, self.board.where[5])
        self.assertIn("Какой вариант?", self.board.talk[-1]["comment"])

        self.board.add(5, "<p>Первый</p>")
        self.board.move(5, b.START)
        self.assertEqual("done", self.dispatcher().step())  # новый диспетчер: состояние читается с диска
        self.assertEqual(b.REVIEW, self.board.where[5])
        first, second = self.calls
        self.assertEqual((False, True), (first[2], second[2]))
        self.assertEqual(first[1], second[1])
        self.assertIn("Первый", second[0])
        self.assertNotIn("Какой вариант?", second[0])
        app = self.root / "app"
        self.assertEqual("2", b.git(app, "rev-list", "--count", "main..task/017-carousel"))
        self.assertEqual("", b.git(self.root, "branch", "--list", "task/*"))  # пустая ветка убрана
        self.assertEqual("main", b.git(app, "branch", "--show-current"))

    def test_seen_comments_are_not_repeated(self):
        self.board.add(5, "старый")
        self.script = [answer("question", questions=["?"]), answer("done")]
        self.dispatcher().step()
        self.board.add(5, "новый")
        self.board.move(5, b.START)
        self.dispatcher().step()
        self.assertIn("старый", self.calls[0][0])
        self.assertNotIn("старый", self.calls[1][0])
        self.assertIn("новый", self.calls[1][0])

    def test_lost_session_starts_again_with_all_comments(self):
        self.board.add(5, "старый")
        self.script = [answer("question", questions=["?"]),
                       {"is_error": True, "errors": ["No conversation found with session ID: x"]}, answer("done")]
        self.dispatcher().step()
        self.board.move(5, b.START)
        self.assertEqual("done", self.dispatcher().step())
        self.assertFalse(self.calls[2][2])
        self.assertNotEqual(self.calls[1][1], self.calls[2][1])
        self.assertIn("старый", self.calls[2][0])

    def test_limit_returns_card_to_queue_and_keeps_comments_unread(self):
        self.board.add(5, "важно")
        self.script = [{"is_error": True, "result": "You've hit your session limit"}, answer("done")]
        self.assertEqual("limit", self.dispatcher().step())
        self.assertEqual(b.START, self.board.where[5])
        self.assertEqual("done", self.dispatcher().step())
        self.assertIn("важно", self.calls[1][0])

    def test_interrupted_run_is_saved_and_reported(self):
        def crash(cwd):
            (cwd / "app" / "half.txt").write_text("1")
            raise KeyboardInterrupt
        self.script = [crash]
        with self.assertRaises(KeyboardInterrupt):
            self.dispatcher().step()
        self.dispatcher().recover()
        self.assertEqual(b.ASK, self.board.where[5])
        self.assertEqual("1", b.git(self.root / "app", "rev-list", "--count", "main..task/017-carousel"))

    def test_dirty_workspace_is_not_touched(self):
        self.space.prepare("task/x")
        (self.dir / "agent" / "app" / "foreign.txt").write_text("1")
        self.assertEqual("failed", self.dispatcher().step())
        self.assertEqual([], self.calls)
        self.assertEqual(b.ASK, self.board.where[5])
        self.assertTrue((self.dir / "agent" / "app" / "foreign.txt").exists())

    def test_attachment_reaches_agent_but_not_git(self):
        self.board.files[5] = [{"id": 9, "file": {"name": "../a b.png"}}]
        self.script = [answer("done")]
        self.dispatcher().step()
        self.assertIn(".board/017-carousel/9-a_b.png", self.calls[0][0])
        self.assertEqual("", b.git(self.root, "branch", "--list", "task/*"))


class TextTest(unittest.TestCase):
    def test_backlog_round_trip(self):
        items = b.parse_backlog("## T\n* [ ] `001.1-space` 💾 a <b>\n  * x `c`\n    * y\n  * z\n\n* [x] `002` no\n  * n\n* [!] `997.1` q\n")
        self.assertEqual(["001.1-space", "997.1"], [i["id"] for i in items])
        self.assertEqual("* x `c`\n  * y\n* z", b.html_to_text(b.md_to_html(items[0]["lines"])))

    def test_real_backlog_is_fully_parsed(self):
        text = (b.ROOT / "DO-TODO-backlog.md").read_text(encoding="utf-8")
        items = b.parse_backlog(text)
        self.assertEqual(sum(line.startswith(("* [ ]", "* [!]")) for line in text.splitlines()), len(items))
        for item in items:
            plain = b.html_to_text(b.md_to_html(item["lines"]))
            self.assertEqual(sum(bool(x.strip()) for x in item["lines"]), len(plain.splitlines()) if plain else 0, item["id"])

    def test_task_key(self):
        self.assertEqual("998.1", b.task_key({"id": 1, "title": "998.1 Находясь"}))
        self.assertEqual("card-7", b.task_key({"id": 7, "title": "Новая задача"}))

    def test_questions_win_over_done(self):
        self.assertEqual("question", b.outcome(answer("done", questions=["?"]))[0])

    def test_token_has_no_delete(self):
        routes = {"tasks": {"read_all": {}, "delete": {}}, "teams": {"create": {}}}
        self.assertEqual({"tasks": ["read_all"]}, b.token_permissions(routes))


if __name__ == "__main__":
    unittest.main()
