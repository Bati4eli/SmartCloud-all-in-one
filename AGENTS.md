# AGENTS.md (workspace root)
<!-- SPECKIT START -->
For additional context about technologies to be used, project structure,
shell commands, and other important information, read the current plan
<!-- SPECKIT END -->

Этот каталог объединяет **четыре независимых git-репозитория**:
- `SmartCloud-Backend-apps`
- `SmartCloud-Android`
- `SmartCloud-Frontend`
- `SmartCloud-Desktop-Avalonia`

Документ задает правила работы AI-агента на уровне общей папки.

## 0. Тестовые Учётные Данные
- приложение: `owner` / `owner`;
- PostgreSQL: `postgres` / `postgres`.

## 0.1. Стенды
| Стенд | Адрес | Откуда | Как разворачивается |
|---|---|---|---|
| dev | `bati4eli.ru` | рабочая ветка, локальная отладка | `docker compose` из `SmartCloud-Backend-apps/CI-CD-local` |
| prod | `smart-cloud-bati4eli.ru` | ветка `main` | k3s на VPS: манифесты `SmartCloud-Backend-apps/deploy/k8s-lite`, GitHub Actions `deploy-lite` |

Клиенты собираются под стенд:
- web — один образ на оба стенда, сервер = `location.origin`; пакет Android-сборки для QR-входа выбирается по домену.
- Android — flavor `dev` (`applicationId …client.dev`, «SmartCloud Dev») и `prod` (`…client`); обе ставятся рядом.
  Отладка — `:app:assembleDevDebug`, CI — `:app:assembleProdRelease`.
- desktop — `SmartCloudStand`: Debug → dev, Release / `dotnet publish` → prod (только сервер по умолчанию).

Правила:
- Агент проверяет и тестирует только dev-стенд. На prod без явной просьбы пользователя ничего не делать:
  не деплоить, не менять секреты, не трогать данные.
- Секреты prod (`smartcloud-secrets` в namespace `smartcloud`) задаёт пользователь сам на сервере, см.
  `deploy/k8s-lite/README.md`. Токены и ключи у стендов разные (например, Telegram-бот: один токен — один стенд).
- Новый адрес сервера в коде не хардкодить: брать из стенда сборки (BuildConfig, `location.origin`, `DefaultServerUrl`).

## 1. Приоритет И Непротиворечивость
1. Инструкции пользователя в текущей задаче.
2. Этот `AGENTS.md` (корень workspace).
3. Локальный `AGENTS.md` целевого репозитория:
   - `SmartCloud-Backend-apps/AGENTS.md`
   - `SmartCloud-Android/AGENTS.md`
   - `SmartCloud-Frontend/AGENTS.md`
   - `SmartCloud-Desktop-Avalonia/AGENTS.md`

При конфликте правил агент обязан явно указать конфликт и запросить приоритет у пользователя.

## 2. Границы Репозиториев
- Всегда явно определять, какой репозиторий(и) затрагиваются задачей.
- Не смешивать изменения двух репозиториев в один набор действий без необходимости.
- Для каждого репозитория выполнять команды в его собственной директории.
- Не выполнять git-команды в корневой папке-агрегаторе (она не является единым репозиторием).

## 3. Git-Дисциплина
- `SmartCloud-Backend-apps`, `SmartCloud-Android`, `SmartCloud-Frontend` и `SmartCloud-Desktop-Avalonia` считать отдельными зонами ответственности.
- Проверять статус отдельно в каждом репозитории (`git status` в каждой папке).
- Если изменения в нескольких репозиториях нужны по задаче, фиксировать это явно в отчете:
  - что изменено в backend;
  - что изменено в android-клиенте;
  - что изменено в web-клиенте;
  - что изменено в desktop-клиенте;
  - почему изменения связаны.
- Не выполнять откат/сброс (`reset --hard`, `checkout --`) без явного разрешения пользователя.
- Не выполнять `stash`.
- Не делать commit автоматически по итогу задачи.
- Каждый новый файл добавлять в git сразу после его создания: выполнить `git add <path>` для этого файла до следующих правок.
- Если пользователь просит сделать commit, коммитить все файлы, а не только измененные агентом.

## 4. Контракты И Синхронизация
- Если меняется контракт взаимодействия (DTO, protobuf/gRPC, API-модели), проверить влияние на все клиенты.
- При необходимости синхронно обновить backend, android-клиент, web-клиент и desktop-клиент: десктоп поддерживается
  автоматически в той же задаче, без отдельной просьбы пользователя.
- Источник proto-контракта — backend `SmartCloud-Backend-apps/lib-common-grpc/src/main/proto`. **При любом изменении
  `.proto` в backend в той же задаче актуализировать proto во всех проектах**, чтобы каждый репозиторий собирался сам,
  без соседних репозиториев и доступа к backend в CI:
  - Android: скопировать изменённые файлы в `SmartCloud-Android/Common-gRPC/src/main/proto`;
  - Desktop: скопировать изменённые файлы в `SmartCloud-Desktop-Avalonia/src/SmartCloud.Grpc/Protos`;
  - Web: перегенерировать TS-клиенты `npm run gen:proto` в `SmartCloud-Frontend` (сгенерированный `src/app/gen` в git).
- После обновления proto в десктопе выполнить
  `dotnet build SmartCloud.Desktop.sln` и `dotnet test`, поправить сломанный код; если меняется смысл RPC, которые
  использует синхронизация (`get_sub_files`, `upload_file`, `download_file`, `rename_file`, `delete_file`, `create_folder`,
  `get_file_info`, вход/refresh), обновить `GrpcCloudApi`/`AuthService` и тесты на `FakeCloud`.
- Узел «Свой компьютер» (`SmartCloud-Desktop-Avalonia/src/SmartCloud.Node`) поддерживается автоматически: если меняется
  смысл RPC, уже реализованного в узле (см. `NODE_PORTING.md`), в той же задаче обновить узел и его тесты.
  RPC, ставший в узле «готов», добавить в списки маршрутизации к узлу: web `core/node/node-routing.ts` (`NODE_METHODS`)
  и Android `service/node/NodeRoutingChannel` (`NODE_METHODS`). Формат кадров канала `node-rpc` одинаков в трёх проектах.
- В итоговом отчете отдельным пунктом описать совместимость версий и что нужно обновить/пересобрать.

## 5. Синхронизация UI Между Клиентами
- Любое изменение UI или поведения экрана (новый экран, подпись, переход, жест, раскладка) применять одновременно в `SmartCloud-Frontend` и `SmartCloud-Android`, если пользователь не ограничил задачу одним клиентом.
- Тексты, порядок элементов и переходы держать одинаковыми в обоих клиентах; платформенные отличия (жесты, системные диалоги) допустимы.
- Если изменение невозможно применить к одному из клиентов (нет API, платформенное ограничение, другая модель навигации), в итоговом сообщении явно отметить это строкой с эмодзи `❗`: какой клиент, что не перенесено и почему.
- `SmartCloud-Desktop-Avalonia` в синхронизацию UI не входит: у него только UI настроек синхронизации. Изменения API
  (§4) в нём поддерживаются всегда, изменения экранов web/Android — нет.
