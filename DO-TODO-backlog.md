## TODO для всего проекта

* [ ] `010.2-location-amenity` 🗺️ backend: сохранять название заведения из reverse-geocoding в `Location`.
  * Источник: поле `address.amenity` полного ответа Nominatim. Пример — [CV-python-module/log-example.md](SmartCloud-Backend-apps/CV-python-module/log-example.md): для координат «Мята Platinum» оно содержит `"amenity": "Мята Platinum"`.
  * `CV-python-module/app-location-preview/main.py`, endpoint `POST /get_location_info`: добавить `amenity` в JSON-ответ рядом с `fullName` и `raw`.
  * Main module: расширить `LocationInfoResponse` полем `amenity`, чтобы `ClientLocationPreview` десериализовал его из ответа Python-модуля.
  * БД: добавить в таблицу `location` отдельную колонку для `amenity` через Liquibase и расширить `DaoLocation`.
  * `LocationService.initDaoLocation`: записывать `info.amenity` в новое поле при создании локации. `shortPlaceName` не менять.

* [ ] `100.3-camera-exif` backend: нужно понять как самсунг сохраняет в exif инфо об обьективе.
* [ ] `123-photo-label-place` PhotosFragment в списке фоток есть лейбл-разделитель с датой, к нему нужен лейбл второстепенного цвета с обозначением места (или нескольких мест сьемки)
* [ ] `1005-write-meta-to-file` 💾 backend & node: запись места и даты, изменённых вручную (`1000-edit-location`, `1001-edit-date`), в сам файл. Сейчас они меняются только в БД (пометки `manual_location` / `manual_date` в `exif_info`).
  * Фото: EXIF GPS, `DateTimeOriginal`/`CreateDate`/`OffsetTimeOriginal`; видео: `location`/`©xyz`, `creation_time` в MP4/MOV; в backend (S3) и в узле (папка-хранилище).
  * После записи пересчитать размер, хэш (`file_hash`) и `modified`; клиенты синхронизации получают изменённый файл как обычное изменение.
  * Открытые вопросы:
    * чем писать: exiftool (без потерь, JPEG/HEIC/PNG/MP4/MOV) или библиотеки Java/C#; как поставлять инструмент в Docker-образ и с узлом;
    * запись без потерь: остальной EXIF, превью, motion photo; нужна ли резервная копия оригинала;
    * форматы, куда записать нельзя (AVI): оставить только БД;
    * перезапись в фоне очередью (большие видео).
* [ ] `1007-guess-date-from-name` 🕰️ backend & node: если у медиа нет своего времени съёмки в EXIF, предлагать хотя бы приблизительное — по имени файла или пути до него (названиям папок).
  * Это черновая идея, готового решения пока нет.
  * Возможный путь: отправлять имена и пути в VLM пачками, по много файлов в одном запросе.
  * Открытые вопросы:
    * нужна ли VLM для имён с явной датой (`IMG_20190714_153012.jpg`) или их разбирать по шаблонам, а в VLM отдавать только остальное («Лето 2015/Крым»);
    * как хранить и показывать приблизительную дату (только год, месяц) и как отличать её от EXIF и от ручной (`manual_date`, `1001-edit-date`);
    * как предлагать: подтверждение пользователем (по одному файлу, папкой) или автоматическая подстановка с пометкой;
    * что делать на узле без VLM.
