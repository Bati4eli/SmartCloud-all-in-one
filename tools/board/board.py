"""Доска задач Vikunja -> Claude Code. Описание и порядок запуска: tools/board/README.md."""
import argparse
import getpass
import html
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone
from html.parser import HTMLParser
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
ENV_FILE = ROOT / "BOARD.env"
DATA_DIR = ROOT / ".board"
REPOS = ("", "SmartCloud-Backend-apps", "SmartCloud-Android", "SmartCloud-Frontend", "SmartCloud-Desktop-Avalonia")

PROJECT = "SmartBerryStorage"
BACKLOG, START, WORK, ASK, REVIEW, DONE = COLUMNS = (
    "Бэклог", "Начать выполнять", "В работе", "Нужен ответ", "На проверку", "Готово")
DEFAULT_BUCKETS = {"To-Do": BACKLOG, "Doing": WORK, "Done": DONE}
BOT = "🤖"  # с него начинаются комментарии диспетчера: доска знает только одного пользователя
TODO_RE = re.compile(r"^\* \[([ !])\] `(?P<id>\d{3,4}(?:\.\d+|-[a-z0-9]+)*)` (?P<title>.+)$")
ID_RE = re.compile(r"^\s*(\d{3,4}(?:\.\d+|-[a-z0-9]+)*)\b")
COMMIT_RE = re.compile(r"^(feat|fix|chore|refactor|test|docs|build|ci|perf|style|revert): \S")

SCHEMA = {
    "type": "object",
    "properties": {
        "status": {"enum": ["done", "question", "failed"]},
        "summary": {"type": "string", "description": "Итог по-русски: что сделано или что выяснено"},
        "questions": {"type": "array", "items": {"type": "string"}},
        "assumptions": {"type": "array", "items": {"type": "string"}},
        "checks": {"type": "array", "items": {"type": "string"}, "description": "Проверка и её результат"},
        "commit_message": {"type": "string", "description": "Коммит на английском по скиллу commit"},
    },
    "required": ["status", "summary", "questions", "assumptions", "checks", "commit_message"],
    "additionalProperties": False,
}


class BoardError(Exception):
    """Ошибка, текст которой можно показать пользователю."""


# ---------- текст ----------

def inline(text):
    text = html.escape(text, quote=False)
    text = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", lambda m: m[1] if m[1] == m[2] else f"{m[1]} ({m[2]})", text)
    return re.sub(r"`([^`]+)`", r"<code>\1</code>", text)


def md_to_html(lines):
    """Строки задачи из бэклога -> HTML описания карточки; вложенность берётся из отступов."""
    out, stack = [], []
    for line in lines:
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip())
        bullet = re.match(r"\s*[*-]\s+(.*)", line)
        if not bullet:
            text = inline(line.strip())
            out.append(f"<br>{text}" if stack else f"<p>{text}</p>")
            continue
        while stack and indent < stack[-1]:
            out.append("</li></ul>")
            stack.pop()
        if stack and indent == stack[-1]:
            out.append("</li>")
        else:
            out.append("<ul>")
            stack.append(indent)
        out.append(f"<li>{inline(bullet[1])}")
    out.extend("</li></ul>" for _ in stack)
    return "".join(out)


class _Text(HTMLParser):
    def __init__(self):
        super().__init__()
        self.out, self.depth = [], 0

    def handle_starttag(self, tag, attrs):
        if tag in ("ul", "ol"):
            self.depth += 1
        elif tag == "li":
            self.out.append("\n" + "  " * (self.depth - 1) + "* ")
        elif tag in ("p", "br", "div", "pre", "h1", "h2", "h3"):
            if not (self.out and self.out[-1].endswith("* ")):
                self.out.append("\n")
        elif tag == "code":
            self.out.append("`")

    def handle_endtag(self, tag):
        if tag in ("ul", "ol"):
            self.depth -= 1
            self.out.append("\n")
        elif tag == "code":
            self.out.append("`")

    def handle_data(self, data):
        self.out.append(data)


def html_to_text(value):
    parser = _Text()
    parser.feed(value or "")
    parser.close()
    return re.sub(r"\n\s*\n+", "\n", "".join(parser.out)).strip()


def parse_backlog(text):
    """Открытые задачи бэклога: [{id, title, lines}]."""
    items = []
    for line in text.splitlines():
        match = TODO_RE.match(line)
        if match:
            items.append({"id": match["id"], "title": match["title"].strip(), "lines": []})
        elif line.startswith(("## ", "* [")):
            items.append(None)
        elif items and items[-1]:
            items[-1]["lines"].append(line)
    return [item for item in items if item]


def task_key(task):
    """Имя ветки и ключ состояния: номер из бэклога, а для карточек без номера — id карточки."""
    match = ID_RE.match(task["title"])
    return match[1] if match else f"card-{task['id']}"


# ---------- Vikunja ----------

class Vikunja:
    def __init__(self, url, token=""):
        self.url, self.token = url.rstrip("/") + "/api/v1", token

    def call(self, method, path, body=None, raw=False):
        headers = {"Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(self.url + path, data, headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                payload = response.read()
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")[:300]
            raise BoardError(f"Vikunja {method} {path}: {error.code} {detail}") from error
        except OSError as error:
            raise BoardError(f"Vikunja недоступна: {error}") from error
        return payload if raw else json.loads(payload or b"null")

    def pages(self, path):
        page, result = 1, []
        while True:
            sep = "&" if "?" in path else "?"
            part = self.call("GET", f"{path}{sep}page={page}&per_page=50") or []
            result += part
            if len(part) < 50:
                return result
            page += 1


class Board:
    """Проект с канбан-доской."""

    def __init__(self, api, project):
        """project — номер проекта: название пользователь может менять."""
        self.api, self.project = api, int(project)
        views = api.call("GET", f"/projects/{self.project}/views")
        self.view = next(v for v in views if v["view_kind"] == "kanban")
        self.base = f"/projects/{self.project}/views/{self.view['id']}"
        self.buckets = {}
        self.reload()

    @classmethod
    def create(cls, api, project=None):
        board = cls(api, project or api.call("PUT", "/projects", {"title": PROJECT})["id"])
        for old, new in DEFAULT_BUCKETS.items():
            if old in board.buckets and new not in board.buckets:
                api.call("POST", f"{board.base}/buckets/{board.buckets[old]}", {"title": new})
        board.reload()
        for title in COLUMNS:
            if title not in board.buckets:
                api.call("PUT", f"{board.base}/buckets", {"title": title})
        board.reload()
        for index, title in enumerate(COLUMNS):
            api.call("POST", f"{board.base}/buckets/{board.buckets[title]}",
                     {"title": title, "position": (index + 1) * 1000})
        api.call("POST", board.base, {**board.view, "default_bucket_id": board.buckets[BACKLOG],
                                      "done_bucket_id": board.buckets[DONE]})
        return board

    def reload(self):
        self.buckets = {b["title"]: b["id"] for b in self.api.call("GET", f"{self.base}/buckets")}

    def check_columns(self):
        missing = [title for title in COLUMNS if title not in self.buckets]
        if missing:
            raise BoardError(f"на доске нет колонок: {', '.join(missing)}. Верни им прежние названия")

    def column(self, title):
        for bucket in self.api.call("GET", f"{self.base}/tasks?per_page=50") or []:
            if bucket["id"] == self.buckets[title]:
                return bucket.get("tasks") or []
        return []

    def move(self, task_id, title):
        self.api.call("POST", f"{self.base}/buckets/{self.buckets[title]}/tasks", {"task_id": task_id})

    def comments(self, task_id):
        return sorted(self.api.call("GET", f"/tasks/{task_id}/comments") or [], key=lambda c: c["id"])

    def say(self, task_id, body):
        return self.api.call("PUT", f"/tasks/{task_id}/comments", {"comment": f"<p>{BOT} {body}"})["id"]


# ---------- git ----------

def git(repo, *args, check=True):
    result = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, encoding="utf-8",
                            errors="replace")
    if check and result.returncode:
        raise BoardError(f"git {' '.join(args[:2])} в {Path(repo).name}: {(result.stderr or result.stdout).strip()[:400]}")
    return result.stdout.strip()


class Workspace:
    """Отдельная рабочая копия корня и четырёх репозиториев (git worktree) для агента."""

    def __init__(self, root, path, repos=REPOS):
        self.root, self.path, self.repos = Path(root), Path(path), repos

    def dirs(self):
        return [self.path / name for name in self.repos]

    def prepare(self, branch):
        for name in self.repos:
            target = self.path / name
            if not (target / ".git").exists():
                git(self.root / name, "worktree", "add", "--detach", str(target), "main")
        for repo in self.dirs():
            if git(repo, "status", "--porcelain"):
                raise BoardError(f"в {repo} остались незакоммиченные изменения, разбери их вручную")
        for repo in self.dirs():
            if git(repo, "branch", "--list", branch):
                git(repo, "switch", branch)
            else:
                git(repo, "switch", "-c", branch, "main")

    def finish(self, branch, message):
        """Коммитит правки в ветку задачи, убирает пустые ветки. Возвращает [(репозиторий, статистика)]."""
        changed = []
        for name in self.repos:
            repo = self.path / name
            if git(repo, "branch", "--show-current") != branch:
                raise BoardError(f"{repo}: ожидалась ветка {branch}, изменения не закоммичены")
            if git(repo, "status", "--porcelain"):
                git(repo, "add", "-A")
                git(repo, "commit", "-m", message)
            ahead = git(repo, "rev-list", "--count", f"main..{branch}") != "0"
            if ahead:
                changed.append((name or "workspace", git(repo, "diff", "--shortstat", f"main...{branch}")))
            git(repo, "switch", "--detach")
            if not ahead:
                git(repo, "branch", "-D", branch)
        return changed


# ---------- Claude ----------

def claude_env():
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CLAUDE", "ANTHROPIC_"))}
    env["PYTHONIOENCODING"] = "utf-8"
    sdk = Path(os.environ.get("LOCALAPPDATA", "")) / "Android" / "Sdk"
    if "ANDROID_HOME" not in env and sdk.is_dir():
        env["ANDROID_HOME"] = str(sdk)
    return env


def kill_tree(process):
    if os.name == "nt":
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(process.pid)], capture_output=True)
    else:
        process.kill()
    process.wait()


def run_claude(prompt, session, resume, cwd, log, conf):
    """Один запуск Claude без диалога. Возвращает разобранный JSON результата."""
    command = [conf.get("CLAUDE_EXE") or shutil.which("claude") or str(Path.home() / ".local/bin/claude.exe"),
               "-p", "--output-format", "json", "--json-schema", json.dumps(SCHEMA),
               "--permission-mode", "dontAsk", "--setting-sources", "project", "--strict-mcp-config",
               "--settings", str(HERE / "agent-settings.json"),
               "--append-system-prompt", (HERE / "agent-rules.md").read_text(encoding="utf-8"),
               "--resume" if resume else "--session-id", session]
    if conf.get("BOARD_MODEL"):
        command += ["--model", conf["BOARD_MODEL"]]
    log.parent.mkdir(parents=True, exist_ok=True)
    source, errors = log.with_suffix(".prompt.txt"), log.with_suffix(".err.txt")
    source.write_text(prompt, encoding="utf-8")
    with open(source, "rb") as stdin, open(log, "wb") as stdout, open(errors, "wb") as stderr:
        process = subprocess.Popen(command, cwd=cwd, env=claude_env(), stdin=stdin, stdout=stdout, stderr=stderr)
        try:
            process.wait(timeout=float(conf.get("BOARD_TIMEOUT_MIN") or 120) * 60)
        except subprocess.TimeoutExpired:
            kill_tree(process)
            return {"is_error": True, "result": "превышено время выполнения"}
        except BaseException:
            kill_tree(process)
            raise
    try:
        return json.loads(log.read_text(encoding="utf-8"))
    except ValueError:
        text = errors.read_text(encoding="utf-8", errors="replace") + log.read_text(encoding="utf-8", errors="replace")
        return {"is_error": True, "result": text.strip()[-1500:] or f"код выхода {process.returncode}"}


def outcome(raw):
    """Результат Claude -> (вид, данные): done, question, failed, limit, lost (сессия не найдена)."""
    data = raw.get("structured_output")
    if not raw.get("is_error") and isinstance(data, dict) and data.get("status") in ("done", "question", "failed"):
        kind = "question" if data.get("questions") else data["status"]
        return kind, data
    text = " ".join([str(raw.get("result") or ""), *map(str, raw.get("errors") or [])]).strip()
    if re.search(r"no conversation found", text, re.I):
        return "lost", {"summary": text}
    if raw.get("api_error_status") == 429 or re.search(r"(usage|session|weekly|rate) limit|hit your .*limit", text, re.I):
        return "limit", {"summary": text}
    return "failed", {"summary": text or "Claude не вернул результат"}


# ---------- диспетчер ----------

class Dispatcher:
    def __init__(self, board, workspace, conf, data_dir=DATA_DIR, runner=run_claude):
        self.board, self.workspace, self.conf, self.runner = board, workspace, conf, runner
        self.data_dir = Path(data_dir)
        self.state_file = self.data_dir / "state.json"
        self.state = json.loads(self.state_file.read_text(encoding="utf-8")) if self.state_file.exists() else {}

    def save(self):
        self.data_dir.mkdir(parents=True, exist_ok=True)
        temp = self.state_file.with_suffix(".tmp")
        temp.write_text(json.dumps(self.state, ensure_ascii=False, indent=1), encoding="utf-8")
        temp.replace(self.state_file)

    def recover(self):
        """Задачи, на которых диспетчер был остановлен: сохранить правки и спросить пользователя."""
        for card, entry in self.state.items():
            if not entry.get("running"):
                continue
            note = "Работа прервана: диспетчер был остановлен. Верни карточку в «Начать выполнять», и я продолжу."
            try:
                self.workspace.finish(entry["branch"], f"chore: 🤖 interrupted work on {entry['branch']}")
            except BoardError as error:
                note += f" Правки не сохранены в ветку: {error}"
            self.board.say(int(card), html.escape(note))
            self.board.move(int(card), ASK)
            entry["running"] = False
            self.save()

    def attachments(self, task, key):
        """Вложения карточки складываются рядом с кодом, в папку вне git."""
        files = self.board.api.call("GET", f"/tasks/{task['id']}/attachments") or []
        folder, names = self.workspace.path / ".board" / key, []
        for item in files:
            name = f"{item['id']}-" + re.sub(r"[^\w.-]", "_", Path(item["file"]["name"]).name)
            folder.mkdir(parents=True, exist_ok=True)
            (folder.parent / ".gitignore").write_text("*\n")
            (folder / name).write_bytes(self.board.api.call(
                "GET", f"/tasks/{task['id']}/attachments/{item['id']}", raw=True))
            names.append(f".board/{key}/{name}")
        return names

    def prompt(self, task, comments, files, resume):
        talk = "\n\n".join(html_to_text(c["comment"]) for c in comments)
        extra = "\n\nФайлы из карточки:\n" + "\n".join(files) if files else ""
        if resume:
            return (f"Пользователь вернул карточку в работу. Его комментарии:\n\n{talk or '(без комментариев, продолжай)'}"
                    f"{extra}\n\nТекущий текст карточки:\n{task['title']}\n{html_to_text(task.get('description'))}")
        return (f"Выполни задачу с доски по скиллу do-todo.\n\n{task['title']}\n{html_to_text(task.get('description'))}"
                f"{extra}" + (f"\n\nКомментарии пользователя:\n\n{talk}" if talk else ""))

    def handle(self, task):
        """Выполняет одну карточку. Возвращает вид результата."""
        card, key = str(task["id"]), task_key(task)
        entry = self.state.setdefault(card, {"session": None, "seen": 0, "branch": f"task/{key}"})
        branch = entry["branch"]
        self.board.move(task["id"], WORK)
        try:
            self.workspace.prepare(branch)
        except BoardError as error:
            self.board.say(task["id"], f"Не могу начать: {html.escape(str(error))}")
            self.board.move(task["id"], ASK)
            return "failed"
        entry["running"] = True
        self.save()

        files = self.attachments(task, key)
        talk = [c for c in self.board.comments(task["id"]) if not html_to_text(c["comment"]).startswith(BOT)]
        kind, data = "lost", {}
        if entry["session"]:
            fresh = [c for c in talk if c["id"] > entry["seen"]]
            kind, data = self.launch(entry["session"], True, self.prompt(task, fresh, files, True), key)
        if kind == "lost":
            entry["session"] = str(uuid.uuid4())
            self.save()
            kind, data = self.launch(entry["session"], False, self.prompt(task, talk, files, False), key)

        message = data.get("commit_message", "")
        if not COMMIT_RE.match(message):
            number = re.match(r"[\d.]*", key)[0]
            message = f"chore: {'#' + number + ' ' if number else ''}🤖 work in progress"
        try:
            changed = self.workspace.finish(branch, message)
        except BoardError as error:
            kind, changed = "failed", []
            data["summary"] = f"{data.get('summary', '')}\n{error}"
        if kind == "limit":
            # комментарии остаются непрочитанными: следующий запуск получит их снова
            self.board.say(task["id"], "Лимит Claude исчерпан, продолжу автоматически, когда он обновится.")
            self.board.move(task["id"], START)
        else:
            entry["seen"] = max([entry["seen"], *(c["id"] for c in talk)])
            self.board.say(task["id"], report(kind, data, branch, changed))
            self.board.move(task["id"], REVIEW if kind == "done" else ASK)
        entry["running"] = False
        self.save()
        return kind

    def launch(self, session, resume, prompt, key):
        log = self.data_dir / "logs" / f"{key}-{datetime.now():%Y%m%d-%H%M%S}.json"
        return outcome(self.runner(prompt, session, resume, self.workspace.path, log, self.conf))

    def step(self):
        """Берёт верхнюю карточку из «Начать выполнять». None — очередь пуста."""
        queue = self.board.column(START)
        if not queue:
            return None
        print(f"{datetime.now():%H:%M:%S} беру: {queue[0]['title'][:90]}", flush=True)
        kind = self.handle(queue[0])
        print(f"{datetime.now():%H:%M:%S} результат: {kind}", flush=True)
        return kind


def report(kind, data, branch, changed):
    heads = {"done": "Готово к проверке", "question": "Нужен ответ", "failed": "Не получилось"}
    parts = [f"<strong>{heads[kind]}</strong></p>"]
    parts += [f"<p>{inline(line)}</p>" for line in data.get("summary", "").splitlines() if line.strip()]
    for title, name in (("Вопросы", "questions"), ("Допущения", "assumptions"), ("Проверка", "checks")):
        if data.get(name):
            tag = "ol" if name == "questions" else "ul"
            parts.append(f"<p>{title}:</p><{tag}>" + "".join(f"<li>{inline(x)}</li>" for x in data[name]) + f"</{tag}>")
    if changed:
        parts.append(f"<p>Ветка <code>{branch}</code>:</p><ul>"
                     + "".join(f"<li>{name}: {stat}</li>" for name, stat in changed) + "</ul>")
    if kind != "done":
        parts.append("<p>Ответь комментарием и верни карточку в «Начать выполнять».</p>")
    return "".join(parts)


# ---------- команды ----------

def load_conf():
    conf = {}
    if ENV_FILE.exists():
        for line in ENV_FILE.read_text(encoding="utf-8").splitlines():
            if "=" in line and not line.lstrip().startswith("#"):
                key, value = line.split("=", 1)
                conf[key.strip()] = value.strip()
    conf.setdefault("BOARD_URL", "http://localhost:3456")
    conf.setdefault("BOARD_WORKSPACE", str(ROOT.parent / "SmartBerryStorage-agent"))
    return conf


def save_conf(key, value):
    lines = ENV_FILE.read_text(encoding="utf-8").splitlines() if ENV_FILE.exists() else []
    lines = [line for line in lines if not line.startswith(f"{key}=")] + [f"{key}={value}"]
    ENV_FILE.write_text("\n".join(lines) + "\n", encoding="utf-8")


def open_board(api, conf):
    if not conf.get("BOARD_PROJECT_ID"):
        raise BoardError("доска не создана: выполни board.py import")
    board = Board(api, conf["BOARD_PROJECT_ID"])
    board.check_columns()
    return board


def token_permissions(routes):
    """Права токена: проекты и задачи без удаления."""
    result = {}
    for group, actions in routes.items():
        if group.startswith(("projects", "tasks")):
            allowed = [name for name in actions if "delete" not in name]
            if allowed:
                result[group] = allowed
    return result


def cmd_login(conf):
    """Пользователь вводит свой пароль сам; в BOARD.env попадает только токен."""
    api = Vikunja(conf["BOARD_URL"])
    login = {"username": input("Логин Vikunja: ").strip(), "password": getpass.getpass("Пароль: ")}
    api.token = api.call("POST", "/login", login)["token"]
    expires = datetime.now(timezone.utc) + timedelta(days=365)
    token = api.call("PUT", "/tokens", {"title": "board dispatcher", "expires_at": expires.strftime("%Y-%m-%dT%H:%M:%SZ"),
                                        "permissions": token_permissions(api.call("GET", "/routes"))})["token"]
    save_conf("BOARD_TOKEN", token)
    print(f"Токен сохранён в {ENV_FILE.name}, действует год.")


def cmd_import(api, conf):
    board = Board.create(api, conf.get("BOARD_PROJECT_ID"))
    save_conf("BOARD_PROJECT_ID", board.project)
    existing = {task_key(task) for title in COLUMNS for task in board.column(title)}
    items = parse_backlog((ROOT / "DO-TODO-backlog.md").read_text(encoding="utf-8"))
    added = 0
    for item in items:
        if item["id"] in existing:
            continue
        title = f"{item['id']} {item['title'].replace('`', '')}"
        lines = item["lines"]
        if len(title) > 240:
            title, lines = title[:237] + "...", [item["title"], *lines]
        api.call("PUT", f"/projects/{board.project}/tasks", {"title": title, "description": md_to_html(lines)})
        added += 1
    print(f"В бэклоге {len(items)}, добавлено карточек: {added}. Доска: {api.url[:-7]}/projects/{board.project}/{board.view['id']}")


def single_instance():
    """Второй диспетчер не должен работать в той же копии."""
    DATA_DIR.mkdir(exist_ok=True)
    handle = open(DATA_DIR / "lock", "a+")
    try:
        if os.name == "nt":
            import msvcrt
            handle.seek(0)
            msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        raise BoardError("диспетчер уже запущен") from None
    return handle


def cmd_run(api, conf, once):
    lock = single_instance()
    dispatcher = Dispatcher(open_board(api, conf), Workspace(ROOT, conf["BOARD_WORKSPACE"]), conf)
    dispatcher.recover()
    print("Диспетчер работает, остановка — Ctrl+C.", flush=True)
    try:
        while True:
            kind = None
            try:
                kind = dispatcher.step()
                if kind is None:
                    dispatcher.recover()
            except BoardError as error:
                print(f"{datetime.now():%H:%M:%S} {error}", file=sys.stderr, flush=True)
                if once:
                    raise
            if once:
                return
            time.sleep(1800 if kind == "limit" else 30)
    except KeyboardInterrupt:
        print("Остановлен.")
    finally:
        lock.close()


def main():
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description="Доска задач для Claude")
    parser.add_argument("command", choices=("login", "import", "run", "once"))
    command, conf = parser.parse_args().command, load_conf()
    try:
        if command == "login":
            return cmd_login(conf)
        if not conf.get("BOARD_TOKEN"):
            raise BoardError("нет токена: выполни board.py login")
        api = Vikunja(conf["BOARD_URL"], conf["BOARD_TOKEN"])
        if command == "import":
            return cmd_import(api, conf)
        return cmd_run(api, conf, command == "once")
    except BoardError as error:
        sys.exit(f"Ошибка: {error}")


if __name__ == "__main__":
    main()
