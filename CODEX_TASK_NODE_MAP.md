# Задача для Codex: метки на карте у узла «Свой компьютер»

Сейчас у тарифа `self_desktop` карта пустая: `get_photos_on_map` в узле не реализован (UNIMPLEMENTED), а лента
по метке (`find_media_files` с `location.clusterId`) нарочно ничего не находит (`NodeMediaFeed.Filter.Parse`,
`matchesNothing`). Нужно повторить поведение бэкенда в узле на C#, чтобы клиенты (web, Android) не заметили разницы.

Перед началом прочитай: корневой `AGENTS.md`, `SmartCloud-Desktop-Avalonia/AGENTS.md`, `NODE_PORTING.md`
(разделы MediaService и «Транспорт»), `SPEC_SELF_DESKTOP.md` §3.5 и §7 п.5.

## 1. Как это работает на бэкенде (эталон)

| Что | Где |
|---|---|
| RPC | `lib-cloud-core/.../service/CommonAlbumService.groovy` → `getPhotosOnMap` |
| Уровни, нормализация радиуса | `lib-cloud-core/.../service/MapClusterService.groovy` |
| SQL кластеризации и чтения | `lib-common/.../db/repository/MapClusterRepo.groovy` |
| Настройки уровней | `lib-cloud-core/src/main/resources/cloud-core.yaml` → `app.map.zoom-settings` |
| Фильтр ленты по метке | `lib-common/.../db/repository/AlbumsRepo.groovy` → `buildLocationJoin`, `filterLocationExists` |
| Валидация | `ValidatorService.validateReqMapPhotosOnMap` (`viewportRadiusKm > 0`, иначе INVALID_ARGUMENT) |
| Тесты-образцы | `MapPhotosOnMapFixtures.groovy`, `CommonAlbumServiceMapIntegrationTest.groovy`, `CommonAlbumServiceTest.groovy` |

Алгоритм бэкенда, который надо повторить:

1. **15 уровней** — `zoom-settings`, отсортированные по `interval-km`:
   `0.385, 0.770, 1.540, 3.079, 6.156, 12.305, 24.575, 49.015, 97.489, 192.831, 377.175, 721.312, 1318.442, 2207.562, 2710.346`.
   Делитель у всех `GROUPING_DISTANCE_DIVISOR` = **5**, кроме `0.770` → **4.8**, `1.540` → **6**, `97.489` → **6.5**.
   Радиус группировки уровня = `interval-km / divisor`.
2. **Выбор уровня** по запросу: ближайший `interval-km` к `viewportRadiusKm` (минимум `|interval − requested|`).
3. **Кластеризация уровня** — `ST_ClusterDBSCAN(point, eps, minpoints := 1)` по координатам в градусах (плоско, без
   геодезии), `eps = radiusKm / (2π · 6371 / 360)` (`AbstractCustomRepo.calculateEps`, `Constants.EARTH_RADIUS_KM`).
   При `minpoints = 1` это **компоненты связности**: точки в одном кластере, если между ними есть цепочка соседей
   с евклидовым расстоянием в градусах ≤ eps. Не k-means и не сетка.
4. **Кластер**:
   - центр — среднее координат EXIF, взвешенное числом файлов в точке (`SUM(lat)/COUNT`, `SUM(lon)/COUNT`);
   - `cluster_id` = `z{level}:{lon}:{lat}` центра, 6 знаков после точки, точка как разделитель (`FM999999990.000000`,
     инвариантная культура!) — стабилен, пока состав кластера не меняется;
   - `radius_km` = радиус группировки уровня, округлённый вверх до 3 знаков;
   - название — самое конкретное поле места, одинаковое у всех точек кластера, иначе `Unknown` (см. 6.1).
5. **Ответ** (`RespAlbumInfo`, поток, сортировка по `cluster_id`): `albumId` = `clusterId` = `cluster_id`,
   `albumName`, `fileId` = максимальный `file_id` в кластере (обложка), `amount` = число файлов, `latitude`,
   `longitude` = центр, `radiusKm`. Учитываются только живые файлы (не в корзине).
6. **Фильтр альбома** (`req.filter`): кластеры **не пересчитываются**; в каждом готовом кластере остаются только файлы,
   подходящие под фильтр (место фильтра игнорируется), пустые кластеры пропадают; `amount` и `fileId` — по оставшимся.
7. **Лента по метке**: `find_media_files` и `find_media_files_counters` с `location.clusterId` возвращают медиа,
   чья точка входит в этот кластер этого уровня (уровень — из префикса `z{N}:`). Неизвестный `clusterId` → пусто.

## 2. Как сделать в узле

Проект `SmartCloud-Desktop-Avalonia/src/SmartCloud.Node`.

1. **Миграция** в `Data/NodeDatabase.cs` (новый элемент `Migrations`, старые не трогать):
   - `map_cluster (cluster_id TEXT PRIMARY KEY, level INTEGER, name TEXT, latitude REAL, longitude REAL, radius_km REAL)`;
   - `map_point (latitude REAL, longitude REAL, level INTEGER, cluster_id TEXT, PRIMARY KEY (latitude, longitude, level))`
     + индекс `(level, cluster_id)`.
   Точка = уникальная пара `exif_info.gps_latitude/gps_longitude` (у бэка точка — строка `location`; у узла справочника
   мест нет, кластеризуем сами координаты EXIF — так и записать в `NODE_PORTING.md`).
2. **`Media/NodeMapClusters.cs`** — чистая логика без БД, чтобы покрыть тестами:
   - константы уровней из п.1.1 в одном месте с комментарием «до `get_node_config` (3.1.5) — копия `cloud-core.yaml`»;
   - `ResolveLevel(double viewportRadiusKm)`;
   - `Cluster(IReadOnlyList<Point> points, int level)` → кластеры: union-find по парам с расстоянием ≤ eps. Чтобы
     не было O(n²) на десятках тысяч точек — сетка с ячейкой eps и проверка только соседних ячеек;
   - формирование `cluster_id` через `CultureInfo.InvariantCulture`, формат `0.000000`.
3. **Пересчёт** (`RefreshAsync`): все 15 уровней в одной транзакции под `NodeDatabase.WriteLock`, как бэк
   (удалить уровень → вставить заново). Звать после прохода медиа-обработки, только если изменились координаты или
   набор живых файлов с GPS (корзина, восстановление, удаление). Флаг «грязно» + пересчёт в конце прохода — не на
   каждый файл.
4. **RPC** `get_photos_on_map` в `Services/NodeMediaService.cs`: валидация, уровень, чтение `map_cluster` +
   `map_point` + `exif_info` + `file_info` (живые), фильтр альбома — переиспользуй `NodeMediaFeed.Filter`
   (`Parse` + `AppendWhere`), а не пиши условия заново.
5. **Лента по метке**: в `NodeMediaFeed.Filter` убери `request.Location != null` из `matchesNothing` и добавь условие
   `EXISTS (SELECT 1 FROM map_point mp WHERE mp.latitude = ei.gps_latitude AND mp.longitude = ei.gps_longitude
   AND mp.cluster_id = ?)`. Пустой `clusterId` — по-прежнему INVALID_ARGUMENT.
6. **Маршрутизация**: `get_photos_on_map` — в web `core/node/node-routing.ts` (`NODE_MEDIA_METHODS`) и Android
   `service/node/NodeRoutingChannel` (`NODE_METHODS`), в том же формате, что соседние записи.

### 6.1. Название кластера

У узла есть только `location_cache (short_name, country)` по точным координатам (`Media/NodeLocationCache.cs`).
Правило: если у всех точек кластера одинаковый непустой `short_name` → он; иначе одинаковая `country` → она; иначе
`Unknown`. Точка без записи в кеше → `Unknown` для кластера по этому полю. Сетевых вызовов `describe_location` при
пересчёте **не делать**. Отличие от бэка (у него 11 уровней полей адреса) — записать в `NODE_PORTING.md`.

## 3. Тесты (`tests/SmartCloud.Node.Tests`)

- Данные — те же координаты, что в `MapPhotosOnMapFixtures.groovy`; ожидаемые числа кластеров и `amount` по уровням —
  как в `CommonAlbumServiceMapIntegrationTest`.
- Две точки на расстоянии чуть меньше и чуть больше eps → одна и две метки (граница DBSCAN).
- Цепочка A–B–C, где A и C дальше eps, а соседние ближе → один кластер (связность, не радиус от центра).
- `cluster_id` не зависит от культуры потока (прогнать под `ru-RU`).
- **Ложные срабатывания**: фото без GPS, файл в корзине, удалённый файл, папка — на карту не попадают; после
  восстановления из корзины — снова на карте; пересчёт не трогает избранное и строки `exif_info`.
- Фильтр альбома: кластер, в котором нет подходящих файлов, пропадает; у остальных `amount` уменьшается.
- Лента по `clusterId`: возвращает ровно файлы кластера; чужой уровень/неизвестный id → пусто; счётчики по дням
  сходятся с лентой.
- `viewportRadiusKm <= 0` → INVALID_ARGUMENT.

## 4. Проверка и оформление

- `dotnet build SmartCloud.Desktop.sln`, `dotnet test` — всё зелёное.
- Web: `npm run build`; Android: `JAVA_HOME="C:\Program Files\Java\jdk-21" ./gradlew :app:assembleDevDebug`.
- `NODE_PORTING.md`: строка `get_photos_on_map` — «готов» с примечаниями (точки = координаты EXIF, название — 6.1,
  NSFW-фильтра нет — у узла нет NSFW).
- Proto не меняется. Бэкенд не трогать.
- Новые файлы — сразу `git add`. **Не коммитить**: коммит — по просьбе пользователя.

## 5. Что закрывает в спеке (`SPEC_SELF_DESKTOP.md`)

Отдельного пункта под карту в спеке нет — это часть шага «гео» в §7 п.5. Поэтому:

- **§7 п.5** — галочку **не ставить** (остаются лица, эмбеддинги, NSFW, VLM, альбомы). Дописать в его
  *«Частично…»*: «карта: метки (`get_photos_on_map`, кластеры как `ST_ClusterDBSCAN` бэка) и лента по метке — с узла»;
  в строке «Остаток» убрать карту из «место по GPS ⏱ 1,5 ч» (остаток гео — 0) и пересчитать ⏱ п.5 и итог в §7.
- **3.1.3** (проверки паритета) — галочку не ставить, но тесты на данных `MapPhotosOnMapFixtures` упомянуть в его
  *«Частично»* как ещё один сценарий паритета.
- **4.3** — не закрывается (живая проверка на устройствах — отдельно), только упомянуть карту в списке маршрутизации.
- Таблица §3.5, строка «Описание места по GPS» — уже сделано (`describe_location`), не менять.

Готово = карта в web и Android под testUser на dev показывает метки с ПК, нажатие на метку открывает её фото,
все тесты зелёные, спека и `NODE_PORTING.md` обновлены.
