import re
import sys
from pathlib import Path


TODO_ID_RE = r"\d{3,4}(?:(?:\.\d+)|(?:-[a-z0-9]+))*"
TODO_RE = re.compile(rf"^\* \[([ xX!])\] `(?P<id>{TODO_ID_RE})` (?P<title>.+)$")

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8")
if hasattr(sys.stderr, "reconfigure"):
    sys.stderr.reconfigure(encoding="utf-8")


def usage() -> int:
    print("Usage: find_todo.py <workspace-root> <todo-id>", file=sys.stderr)
    return 2


def main() -> int:
    if len(sys.argv) != 3:
        return usage()

    workspace_root = Path(sys.argv[1])
    todo_id = sys.argv[2]
    if not re.fullmatch(TODO_ID_RE, todo_id):
        print("TODO id must use 000, 0000, 000.0, or 000-name format, example: 090-map-filter or 1000", file=sys.stderr)
        return 2

    todo_files = (
        workspace_root / "DO-TODO-backlog.md",
        workspace_root / "DO-TODO-done.md",
    )
    entries = []
    for todo_file in todo_files:
        if not todo_file.exists():
            print(f"TODO file not found: {todo_file}", file=sys.stderr)
            continue

        lines = todo_file.read_text(encoding="utf-8").splitlines()
        for index, line in enumerate(lines):
            match = TODO_RE.match(line)
            if match:
                entries.append((todo_file, lines, index, match))

    found = [entry for entry in entries if entry[3].group("id") == todo_id]
    if not found:
        # "do 1000" finds "1000-edit-location": the id without its text suffix.
        found = [entry for entry in entries if entry[3].group("id").startswith(f"{todo_id}-")]
    if not found:
        print(f"TODO {todo_id} not found in backlog or done files", file=sys.stderr)
        return 1
    if len({entry[3].group("id") for entry in found}) > 1:
        print(f"TODO {todo_id} is ambiguous, use the full id:", file=sys.stderr)
        for todo_file, _, index, match in found:
            print(f"  {match.group('id')} ({todo_file.name}:{index + 1})", file=sys.stderr)
        return 1

    todo_file, lines, index, match = found[0]
    details = []
    for extra in lines[index + 1:]:
        if TODO_RE.match(extra) or extra.startswith("## "):
            break
        if extra.strip():
            details.append(extra)

    print(f"id: {match.group('id')}")
    print(f"file: {todo_file}")
    print(f"line: {index + 1}")
    status = {"x": "done", "!": "blocked"}.get(match.group(1).lower(), "open")
    print(f"status: {status}")
    print(f"title: {match.group('title')}")
    if details:
        print("details:")
        for detail in details:
            print(detail)
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
