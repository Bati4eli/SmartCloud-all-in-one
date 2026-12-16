# CLAUDE.md (workspace root)

Workspace SmartBerryStorage: свой git-репозиторий (правила, `Publish.ps1`, общие документы) и четыре независимых
git-репозитория:
- `SmartCloud-Backend-apps` — многомодульный backend (Java + Groovy + Python, Gradle, gRPC, PostgreSQL).
- `SmartCloud-Android` — Android-клиент на Java, общается с сервером по gRPC.
- `SmartCloud-Frontend` — web-клиент (Angular + Material 3, PWA), ходит к серверу через gRPC-Web и REST.
- `SmartCloud-Desktop-Avalonia` — десктопный клиент синхронизации (Avalonia + .NET 8, Windows/Linux/macOS), нативный gRPC.

Все правила работы агента — в AGENTS.md (единый источник правил для Codex и Claude):
@AGENTS.md

Правила конкретного репозитория лежат в его AGENTS.md и подключаются через его CLAUDE.md.
