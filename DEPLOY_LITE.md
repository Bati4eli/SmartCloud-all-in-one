# DEPLOY_LITE — основной бэкенд на дешёвом VPS (только тариф `self_desktop`)

> Реализовано для k3s: `SmartCloud-Backend-apps/deploy/k8s-lite` (README там же). Kafka и ZooKeeper не нужны —
> `APP_KAFKA_ENABLED=false`. Ниже — исходный план для docker compose.

Инструкция для агента. Цель: поднять основной бэкенд на VPS **4 vCPU / 6 ГБ RAM / 80 ГБ NVMe / 1 Гбит/с** без ИИ и без
тарифа `full_remote`. Файлы и обработка фото — на ПК пользователя (узел SmartCloud Desktop). Сервер отвечает за аккаунты,
тарифы, сигналинг P2P, TURN-релей и web-клиент.

## 1. Какие сервисы поднимать

Имена — из `SmartCloud-Backend-apps/CI-CD-local/docker-compose.yml` (+ `docker-compose.tls.yml` и compose для ACME).
Память — замер локального стенда, без ограничений.

| Сервис | Зачем | RAM (замер) |
|---|---|---|
| `db` (PostgreSQL) | аккаунты, тарифы, сессии | ~130 МБ |
| `redis` | кеш, сессии | ~10 МБ |
| `zookeeper` + `kafka` | события между сервисами | ~150 МБ + ~1 ГБ |
| `s3-storage` (SeaweedFS) | APK Android-клиента, служебные файлы | ~210 МБ |
| `app-cloud-api` | основной gRPC API, вход, тарифы | ~1 ГБ |
| `app-cloud-file-gateway` | REST: скачивание APK, позже прокси публичных ссылок (Q-9) | ~730 МБ |
| `app-cloud-realtime-gateway` | `subscribe_events`, сигналинг P2P | ~680 МБ |
| `grpc-web-proxy`, `grpc-web-proxy-files`, `grpc-web-proxy-realtime` | gRPC-Web для браузера | ~20 МБ |
| `app-cloud-frontend` | nginx + web-клиент, TLS | ~20 МБ |
| `coturn` | TURN-релей, когда прямой P2P не проходит | ~15 МБ |

Без ограничений набор занимает ~4 ГБ, поэтому на 6 ГБ он помещается. Ограничения из раздела 3 оставляют запас на
кеш ОС и пики.

## 2. Что НЕ поднимать

- `ai-ollama`, `app-py-image-embedder`, `app-py-face-detector`, `app-py-location-preview` — ИИ и медиа-обработка
  (на сервере для `self_desktop` их нет; образы весят десятки ГБ).
- `app-cloud-media-worker` — фоновая обработка медиа `full_remote`.
- `prometheus`, `grafana`, `kafka-ui-client` — мониторинг, по желанию позже.
- `storage-migrate` — разовая миграция хранилища.

## 3. Как поднимать

1. `app-cloud-api` в `depends_on` тянет `ai-ollama`. Поэтому сервисы поднимать **с `--no-deps` и явным списком**
   (или вынести список в отдельный `docker-compose.lite.yml` через `profiles`):
   ```
   docker compose -f docker-compose.yml -f docker-compose.tls.yml -f <acme>.yml up -d --no-deps \
     db redis zookeeper kafka s3-storage app-cloud-api app-cloud-file-gateway app-cloud-realtime-gateway \
     grpc-web-proxy grpc-web-proxy-files grpc-web-proxy-realtime coturn app-cloud-frontend
   ```
2. Ограничить память (через `docker-compose.lite.yml`, не меняя основной compose):
   - Java-сервисам — `JAVA_TOOL_OPTIONS=-Xmx512m -XX:+UseSerialGC` (api — `-Xmx768m`).
   - `kafka` — `KAFKA_HEAP_OPTS=-Xmx384m -Xms384m`, `zookeeper` — `KAFKA_HEAP_OPTS=-Xmx128m`.
   - Включить swap 2 ГБ на хосте — страховка от OOM.
3. Проверить, что `app-cloud-api` стартует без Ollama (ИИ-вызовы должны падать при обращении, а не при запуске).
   Если падает — добавить флаг отключения ИИ в настройки, а не поднимать Ollama.
4. Не собирать образы на VPS: build-кеш занимает десятки ГБ. Собирать jar и образы локально (или в CI) и
   передавать готовые образы (`docker save | ssh ... docker load` или registry).
5. Открыть порты: 80/443 (web, gRPC), 3478 TCP/UDP и диапазон relay-портов `coturn` (UDP).
6. Проверка: `/about` и `/about-tariffs` открываются, `get_tariffs` отвечает, вход testUser работает,
   P2P-проверка из web/Android проходит (в т.ч. через TURN), APK скачивается с `/rest/files/app-update/download`.

## 4. Риски

- **Трафик TURN.** Когда прямой P2P не проходит, весь поток «телефон ↔ ПК» идёт через сервер. Канал 1 Гбит/с хватает,
  но надо проверить лимит трафика в тарифе хостинга и ограничить скорость релея (`coturn`: `max-bps`).
- **Kafka** — самый тяжёлый вспомогательный сервис. Если памяти не хватит — первым кандидатом на замену будет KRaft
  без ZooKeeper или Redis Streams (отдельная задача).
- **Бэкапы БД** — `pg_dump` по расписанию на внешнее хранилище: на сервере теперь только аккаунты, но терять их нельзя.
