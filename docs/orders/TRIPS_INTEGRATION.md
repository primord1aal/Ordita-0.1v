# Защищённое подключение истории, координат и карточек поездки

Цель — `orbita-mobile-test`, Project Ref `fjqghohhohgvwlmefdmo`. Trips Preview и Apply выполнены на серверном коммите `6abf555931738ae9e26a777624cc448148b52793`, который был добавлен в защищённую ветку `codex/orbita-e2e-test-060` обычным fast-forward с `8c64185566e019ad63b5adb370e253ec975ef756`. Он добавляет только SQL-кандидаты, проверку и защищённый workflow. Перечень файлов не пересекается с путями запуска CI сборки APK. [Сравнение коммитов](https://github.com/primord1aal/Ordita-0.1v/compare/8c64185566e019ad63b5adb370e253ec975ef756...6abf555931738ae9e26a777624cc448148b52793)

## Состав пакета и проверки

| Порядок | Подключение | Что получает клиент |
| --- | --- | --- |
| 1 | `orbita_trip_history.sql` | `orbita_order_history` для завершённых и отменённых поездок текущего пассажира или водителя |
| 2 | `orbita_trip_location.sql` | `orbita_trip_location` с одной актуальной позицией по активному заказу, записью от назначенного водителя и очисткой при завершении |
| 3 | `orbita_trip_people.sql` | `orbita_trip_peer`, `orbita_my_vehicle` и отдельная административная запись через `orbita_admin_set_vehicle` |

Три файла уже используют существующие контракты Auth и заказов и не зависят от данных, создаваемых соседними кандидатами. Поэтому исполнитель записывает их одной транзакцией и добавляет ровно одну запись миграции `202611290001` (`trip_integration`). SHA-256 объединённых байтов `f3e8afc9d2ac83fdd79ee4f1f1f4d9c5c5c3298fcd3ad16323785e442cadc24e`. Артефакт содержит контрольную сумму зашифрованной копии и подтверждение расшифровки, восстановления и репетиции. Протокол сверяет четыре записанные миграции и каталог до и после. Перед записью повторно проверяет состояние под блокировками. Любое расхождение или ошибка проверки в транзакции останавливает применение. [Закреплённые контрольные суммы](../../tools/trips_migration/lock.json)

Локально на PostgreSQL 17.11 проверены 11 сценариев Trips и 12 сценариев общей инфраструктуры Maps. В том числе проверены реальные синтетические строки заказов, очередь и квота карт, восстановление зашифрованной копии, отзыв доступа и сессии, запрет чужой истории и позиции, очистка и просрочка позиции, права изменения автомобиля, отказ при изменении базы и откат всего пакета. Облачный Preview подтвердил совпадение фактического каталога с эталоном, восстановление копии и репетицию в контейнере без сети. Копия охватывает четыре SQL-схемы из уже одобренного процесса Maps. Полное восстановление проекта, ключей Auth и Storage этой процедурой не подтверждается.

## Допуск Preview

Trips Preview №46181183047 завершён с `preview_passed`. Все три задания прошли, одобрение владельца подтверждено. Скачаны и сверены SHA-256 обоих ZIP по метаданным GitHub. SHA-256 внутреннего `snapshot.tar.gpg` совпал с `preview.json`. Отчёт подтверждает расшифровку, восстановление четырёх SQL-схем и репетицию без сети. [Запуск](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46181183047) · [Отчёт](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46181183047/artifacts/15277384606) · [Зашифрованная копия](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46181183047/artifacts/15277404618)

1. Владелец отдельно разрешает перевести `codex/orbita-e2e-test-060` с `8c64185566e019ad63b5adb370e253ec975ef756` на `6abf555931738ae9e26a777624cc448148b52793` обычным fast-forward и запустить только Trips Preview. [Защищённая ветка](https://github.com/primord1aal/Ordita-0.1v/tree/codex/orbita-e2e-test-060)
2. В существующем Environment `orbita-mobile-test-orders-migrations` владелец устанавливает `ORBITA_DISPATCH_ALLOWED_SHA=6abf555931738ae9e26a777624cc448148b52793` и `ORBITA_DISPATCH_ALLOWED_OPERATION=preview`. Остальные контрольные переменные и пароль БД, CA и фраза шифрования используются из действующего процесса Maps. [Environment](https://github.com/primord1aal/Ordita-0.1v/settings/environments)
3. В запуске указать `operation=preview`, `approved_sha=6abf555931738ae9e26a777624cc448148b52793`, `project_ref=fjqghohhohgvwlmefdmo`. Поля `preview_run_id` и `backup_sha256` оставить пустыми. После `verify` и `entry` GitHub попросит отдельное ручное одобрение `guarded`. Кнопка находится в **Review deployments → Approve and deploy** на странице конкретного запуска. [Trips workflow](https://github.com/primord1aal/Ordita-0.1v/actions/workflows/orbita-trips-migration.yml)
4. Ожидаемый результат — `preview_passed` и два артефакта `ORBITA-trips-preview-<run_id>` и `ORBITA-trips-backup-<run_id>`. Перед переходом к Apply сверить SHA-256 шифротекста из отчёта с содержимым второго артефакта. На время Preview и до Apply приостановить тестовые заказы и закрыть тестовые клиентские сессии на устройствах до начала окна без повторных входов. Изменение заказов, данных Auth, очереди или квоты карт после снимка блокирует применение.

## Отдельный допуск Apply

В `orbita-mobile-test-orders-migrations` нужно выставить `ORBITA_DISPATCH_ALLOWED_OPERATION=apply`. Для этого запуска остаётся `ORBITA_DISPATCH_ALLOWED_SHA=6abf555931738ae9e26a777624cc448148b52793`. [Environment](https://github.com/primord1aal/Ordita-0.1v/settings/environments)

Проверенные параметры запуска на `codex/orbita-e2e-test-060`.

```text
operation=apply
approved_sha=6abf555931738ae9e26a777624cc448148b52793
project_ref=fjqghohhohgvwlmefdmo
preview_run_id=46181183047
backup_sha256=a72d3ad0275ceadacbaf4242efc805644f4785abdf268bdead5be0674c87620e
```

Trips Apply №46185986748 после ручного одобрения успешно применил миграцию. Все задания прошли. SHA-256 скачанного ZIP совпал с GitHub, `apply.json` подтверждает `applied_and_verified`, пять записей истории и последнюю версию `202611290001`. [Запуск](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46185986748) · [Отчёт Apply](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46185986748/artifacts/15278939657) Затем проверить через Data API отозванную сессию, владельца поездки и постороннего тестового пользователя. Для живого движения и карточек на Android нужна отдельная физическая приёмка будущей согласованной сборки. [Trips workflow](https://github.com/primord1aal/Ordita-0.1v/actions/workflows/orbita-trips-migration.yml)

При `apply_outcome_unknown` сохранить отчёт и согласовать отдельную read-only инспекцию. Запрещены автоматические повторы, восстановление в исходный облачный проект и исправление записей прежней истории. Сохранять правила и обязательного проверяющего Environment, прежние SQL, `main`, проект `swrvjwlwxeaecdhnzkjv`, ключи Auth и настройки карт. Три внутренние схемы Trips остаются закрытыми для Data API. [История успешного Maps Apply](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46077396302)
