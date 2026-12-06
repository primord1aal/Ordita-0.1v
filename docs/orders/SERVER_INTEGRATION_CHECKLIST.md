# Облачная приёмка диспетчеризации, веб-панели и RuStore

Все действия ниже относятся к `orbita-mobile-test` (`fjqghohhohgvwlmefdmo`) после подтверждённого Trips Apply. Сначала согласовать точные SQL, Preview/Apply и каждое изменение облачной конфигурации. Проект `swrvjwlwxeaecdhnzkjv`, настройки Auth, действующие SQL и проверенные карты исключены из этих действий. [Допуск Trips](TRIPS_INTEGRATION.md)

## Защищённый пакет после Trips

Подготовлен серверный SHA `c54f363d57eff1198d7578e6e10340d4f4102f08` на базе Trips `6abf555931738ae9e26a777624cc448148b52793`. Второй пакет записывает одну миграцию `202611290002` с SHA-256 `cd74f1eabad86af30242de19ab710204526f24b15f314b237ce8f9468a4a6737`. В порядке зависимости устанавливаются функция автономной диспетчеризации, снимок панели, операции и аудит, телефонные заказы, очередь и RPC Push. Функции, таблицы, права и зависимости сверяются по точному каталогу. Три закрытые схемы Trips добавлены в зашифрованную копию. Репетиция и транзакционный контроль подтвердили сохранность существующих координат и автомобилей наряду с заказами, квотой карт, очередью и Auth. [Пакет](https://github.com/primord1aal/Ordita-0.1v/commit/c54f363d57eff1198d7578e6e10340d4f4102f08) · [Контрольные суммы](../../tools/services_migration/lock.json)

Две зафиксированные копии предложений Cron и снимка панели совпадают побайтно с файлами ветки разработки. Их пути в серверном коммите позволяют сохранить действующие триггеры CI и не запустить workflow сборки APK. Остальные три предложения берутся из `supabase/proposals`.

После подтверждённого `applied_and_verified` для Trips защищённая ветка обновлена обычным fast-forward до серверного SHA второго пакета. Для запуска Preview владелец выставляет `ORBITA_DISPATCH_ALLOWED_SHA=c54f363d57eff1198d7578e6e10340d4f4102f08` и `ORBITA_DISPATCH_ALLOWED_OPERATION=preview` в `orbita-mobile-test-orders-migrations`. Перед ручным одобрением **Services Preview** выбрать `operation=preview`, указать `approved_sha=c54f363d57eff1198d7578e6e10340d4f4102f08`, `project_ref=fjqghohhohgvwlmefdmo` и оставить поля доказательства пустыми. Ожидаются `preview_passed`, `ORBITA-services-preview-<run_id>` и `ORBITA-services-backup-<run_id>`. Для отдельно одобренного **Services Apply** потребуются `operation=apply`, ID успешного Preview того же SHA и SHA-256 копии. Ожидаются `applied_and_verified` и шестая запись истории. Объекты до и после проверяются по закреплённому каталогу. [GitHub Environment](https://github.com/primord1aal/Ordita-0.1v/settings/environments) · [Services workflow](https://github.com/primord1aal/Ordita-0.1v/actions/workflows/orbita-services-migration.yml)

Services Preview №46188823733 завершён с `preview_passed`. Все три задания прошли, ручное одобрение подтверждено. Сверены SHA-256 обоих скачанных ZIP по метаданным GitHub. SHA-256 внутреннего `snapshot.tar.gpg` совпал с отчётом. Отчёт подтверждает расшифровку, восстановление семи SQL-схем и репетицию миграции `202611290002` в контейнере без сети. [Запуск](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46188823733) · [Отчёт](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46188823733/artifacts/15281325889) · [Зашифрованная копия](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46188823733/artifacts/15281276059)

### Допуск Services Apply

В `orbita-mobile-test-orders-migrations` нужно поменять только `ORBITA_DISPATCH_ALLOWED_OPERATION` на `apply`. Значение `ORBITA_DISPATCH_ALLOWED_SHA` сверено с защищённой веткой и остаётся `c54f363d57eff1198d7578e6e10340d4f4102f08`. [GitHub Environment](https://github.com/primord1aal/Ordita-0.1v/settings/environments)

Проверенные параметры запуска на `codex/orbita-e2e-test-060`.

```text
operation=apply
approved_sha=c54f363d57eff1198d7578e6e10340d4f4102f08
project_ref=fjqghohhohgvwlmefdmo
preview_run_id=46188823733
backup_sha256=f6ee9b86cee7256162d754ba2f1840d74b13197e4554efda4ef2dee3cf01875a
```

Services Apply №46189805485 завершён после ручного одобрения. Все задания прошли. SHA-256 скачанного ZIP совпал с метаданными GitHub, `apply.json` подтвердил `applied_and_verified` и шестую запись истории `202611290002`. Версия `services_integration` также подтверждена по списку миграций тестового Supabase. [Запуск](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46189805485) · [Отчёт Apply](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46189805485/artifacts/15281725179)

После Services Apply владелец отдельно разрешил активацию Cron, подключение Admin к Data API и публикацию Edge с проверкой JWT. Закрытый HTTPS-хост панели и периодический исполнитель Push остаются отдельными шагами.

## Автономная диспетчеризация

1. Установлен `pg_cron` 1.6.4 в `pg_catalog`, зарегистрировано ровно одно активное задание `orbita-dispatch-tick` от `postgres` в базе `postgres`. Период `5 seconds`, `lock_timeout=500ms`, `statement_timeout=3s`. Скомпонованный SQL записан в операционной миграции `20261128212520` (`orbita_dispatch_cron_activation`). SHA-256 SQL `638a2efddadbf3d1cf2db36661e19c466bcbddec091dec450fee388c2f65d5e1`. [Supabase Cron тестового проекта](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/integrations/cron/overview) · [SQL расписания](../../supabase/proposals/orbita_dispatch_autonomy_schedule.sql)
2. При облачной проверке в `cron.job_run_details` зафиксированы 27 успешных запусков без ошибок. `anon`, `authenticated` и `service_role` не имеют доступа к схеме `cron` или RPC `dispatch_scheduled_tick()`. Локальная проверка после применения Services также подтверждает отмену просроченного заказа без запроса клиента с причиной `search_timeout`. [Сценарий и точная команда остановки](DISPATCH_AUTONOMY.md)
3. На физической приёмке создать один тестовый заказ и закрыть пассажирское приложение. Оставить двух тестовых водителей доступными на линии. Просроченное предложение должно перейти следующему после 25 секунд с задержкой до ближайшего тика. Без доступных водителей поиск должен завершиться через пять минут с причиной `search_timeout`. Срок аренды линии водителя остаётся 15 секунд.
4. При необходимости остановить только это задание с отдельным разрешением. Снять `orbita-dispatch-tick` по проверенному идентификатору и владельцу без отключения расширения. [Снятие расписания](DISPATCH_AUTONOMY.md)

## Веб-диспетчерская

1. Services Apply применил SQL панели по порядку `orbita_admin_read_model.sql`, `orbita_admin_operations.sql`, `orbita_admin_phone_orders.sql`. Первый файл даёт снимок активных заказов, очереди и истории. Второй добавляет ограничения водителей и журнал. Третий направляет телефонные заказы в существующую очередь и сохраняет мобильный контракт. Контрольные суммы файлов приведены ниже. [Условия интеграции панели](ADMIN_READ_TEST.md)
2. К `public` и `graphql_public` добавлена только `orbita_admin_api` через `pgrst.db_schemas` для `authenticator` в базе `postgres`. Перезагружены конфигурация и схема PostgREST. Операционная миграция `20261128212652` (`orbita_admin_api_exposure`). HTTP-проверка подтвердила три открытые схемы, отказ анонимному `snapshot` с `401/42501` и `406/PGRST106` для `auth`, `cron`, `orbita_admin_private`, `orbita_mobile_private`, `orbita_push_private` и трёх `orbita_trip_*_private`. Гранты не менялись. Для возврата к управляемой конфигурации после отдельного допуска можно сбросить только добавленную настройку роли для базы `postgres` и перезагрузить PostgREST. [Data API тестового проекта](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/integrations/data_api/overview) · [Настройка PostgREST](https://supabase.com/kb/troubleshooting/pgrst106-the-schema-must-be-one-of-the-following-error-when-querying-an-exposed-schema)
3. Разместить `apps/orbita_admin/dist` на отдельно согласованном закрытом HTTPS-хосте. Ограничить доступ частной сетью или входом на шлюзе, сохранить CSP и задать `frame-ancestors 'none'` заголовком. В отдельный `config.json` передать только публичный `publishableKey` указанного тестового проекта. Административные и секретные ключи остаются на сервере. Публичный лендинг исключён из размещения. [Шаблон конфигурации](../../apps/orbita_admin/dist/config.example.json)
4. С разрешённым административным аккаунтом проверить снимок, историю и аудит, сравнить очередь с рабочими телефонами. Отказ пассажиру, водителю, заблокированному администратору и отозванной сессии проверять через реальный Auth и PostgREST. Ограничение должно вернуть ожидающее предложение к процессу подбора, сохранить принятую поездку и закрыть смену после её окончания. Повтор той же административной команды даёт прежнее подтверждение и одну запись журнала.
5. Телефонный заказ требует UUID уже зарегистрированного и разрешённого пассажира и два подтверждённых адреса с координатами. Для звонящего без аккаунта текущий API заказ не создаёт. Вспомогательный или чужой аккаунт недопустим. Сценарий для незарегистрированных пассажиров требует отдельного решения владельца. При приёмке повторить подтверждение с тем же идентификатором и убедиться, что новый заказ и запись аудита не дублируются. [Телефонный заказ](ADMIN_READ_TEST.md#управление-и-телефонный-заказ)

| SQL-кандидат | SHA-256 |
| --- | --- |
| `orbita_admin_read_model.sql` | `8ff5754e353f2bf88faaa17753b4f74b99d78e0d43d96d1017e803cd34ff8777` |
| `orbita_admin_operations.sql` | `e8f250b960f1fe18c536bae654249e5ed9796a0cfb92af711f5692ee18137524` |
| `orbita_admin_phone_orders.sql` | `a5e45cec16d3579e03c25990d1b8478953b21a0887d98d1ae5fa75caa13445e6` |

Локально прошли 18 проверок SQL и 6 проверок HTTP-клиента панели с синтетическими ответами. Три SQL также удалось применить после Trips в общем изолированном PostgreSQL. Экран редактирования автомобиля использует существующую серверную запись Trips через новый кандидат вместе с гостевыми заказами, тарифами по зонам и контактами поездки. Он прошёл изолированные проверки и ждёт отдельного допуска. [Следующий пакет диспетчерской](ADMIN_READ_TEST.md#автомобиль-гостевой-заказ-и-тарифы)

### Подключение пакета диспетчерской

Цель — только `orbita-mobile-test` с Project Ref `fjqghohhohgvwlmefdmo`. Перед Apply в истории целевого проекта подтверждены Trips `202611290001`, Services `202611290002` и настройка Data API `20261128212652`.

Один SQL-кандидат `orbita_admin_mvp.sql` имеет SHA-256 `04a56cc8b5db4a3da6bb68acb19e02ac46ebfea3fb355a1a156b42236d8c6840`. В локальной репетиции PostgreSQL 17.12 пакет сохранил существующий заказ и оставил его цену пустой. Искусственная ошибка после SQL откатила создание таблицы тарифов и сохранила исходные строки. [SQL-кандидат](../../supabase/proposals/orbita_admin_mvp.sql)

Первый Preview №46239155220 на SHA `6a0975bc87e279fe62955d43628281fc5c9806ff` остановился на `SOURCE_BASELINE` после проверки подключения в режиме чтения. Артефакты копии и Preview не созданы. Список миграций по-прежнему содержит восемь прежних записей. Общий код `UNKNOWN_PRIVATE_ERROR` не показал, какая проверка исходного состояния не прошла. [Первый Preview](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46239155220)

Диагностический Preview №46242498200 выявил `MIGRATION_TABLE_CATALOGUE`. Метаданные Supabase подтвердили служебные поля `created_by text`, `idempotency_key text` и `rollback text[]` сверх трёх прежних столбцов. Исполнитель принимает обе проверенные схемы таблицы, сверяет владельца, первичный ключ и клиентские права. Отпечаток истории включает служебные значения существующих записей. В пяти локальных проверках подтверждены восстановление актуальной схемы таблицы, откат при изменении служебных данных и отказ при дополнительных клиентских правах. [Диагностический Preview](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46242498200)

Исправленный Preview №46243363224 завершился после ручного одобрения `primord1aal` с защищённой ветки `codex/orbita-e2e-test-060` на SHA `51d83298a902b97b8d78ae7c328b8a1dc07c6105`. SHA-256 SQL прежний. Запись `202611290003` создаётся только в изолированной копии. [Исправленный Preview](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46243363224)

| Область | Параметр | Значение |
| --- | --- | --- |
| Repository Variables | `ORBITA_DISPATCH_REPO_ENABLED` | `true` |
| Environment Variables | `ORBITA_DISPATCH_CLOUD_ENABLED` | `true` |
| Environment Variables | `ORBITA_DISPATCH_ALLOWED_SHA` | `51d83298a902b97b8d78ae7c328b8a1dc07c6105` |
| Environment Variables | `ORBITA_DISPATCH_ALLOWED_OPERATION` | `preview` |
| Environment Variables | `SUPABASE_TEST_PROJECT_REF` | `fjqghohhohgvwlmefdmo` |
| Environment Variables | `SUPABASE_FORBIDDEN_PROJECT_REF` | `swrvjwlwxeaecdhnzkjv` |
| Environment Variables | `ORBITA_TEST_DB_CA_PEM` | Настроенный PEM для подключения к тестовой БД |
| Environment Secrets | `ORBITA_TEST_DB_PASSWORD` | Настроенный пароль тестовой БД |
| Environment Secrets | `ORBITA_ORDERS_BACKUP_PASSPHRASE` | Отдельная настроенная фраза шифрования копии |

Environment — `orbita-mobile-test-orders-migrations`. Сохранить существующие ограничения веток и подтвердить запуск вручную от `primord1aal`. `ORBITA_DISPATCH_CLOUD_ENABLED`, `ORBITA_DISPATCH_ALLOWED_SHA` и `ORBITA_DISPATCH_ALLOWED_OPERATION` должны быть только в Environment. [Настройки Environment](https://github.com/primord1aal/Ordita-0.1v/settings/environments)

Отчёт `preview.json` подтвердил `preview_passed`, восемь исходных миграций и репетицию версии `202611290003` в контейнере без сети. Отдельное задание сверило SHA-256 обоих ZIP с метаданными GitHub и SHA-256 зашифрованной копии с отчётом. SHA-256 `snapshot.tar.gpg` равен `78d0e3fca0a16ab5b698168f8c664267d381b025a1f5dbafc8f96241f5754ac1`. Отчёт подтверждает расшифровку, восстановление и репетицию. [Отчёт Preview](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46243363224/artifacts/15302574420) · [Сверка артефактов](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46244163515)

После подтверждения Apply разместить обновлённую панель на закрытом хосте и опубликовать обновлённый `orbita-maps` отдельным действием перед включением ставки за километр. Для приёмки гостевых заказов нужны обновлённые приложения тестовых водителей.

### Допуск Admin MVP Apply

Первый Apply №46244803842 завершился на допуске Environment с `MIGRATION_SETTINGS_INVALID: ORBITA_DISPATCH_ALLOWED_OPERATION`. GitHub подтвердил, что шаги подключения и применения были пропущены. Артефактов Apply нет. Исполнитель нового запуска независимо сверяет эти признаки у конкретной предыдущей попытки. [Отказ на допуске](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46244803842)

Apply №46248245392 завершился после ручного одобрения `primord1aal` на защищённой ветке `codex/orbita-e2e-test-060` с SHA `fe0ff545348350bdfe1008199c770492c61763d8`. Параметры включают `operation=apply`, `project_ref=fjqghohhohgvwlmefdmo`, `preview_run_id=46243363224` и `backup_sha256=78d0e3fca0a16ab5b698168f8c664267d381b025a1f5dbafc8f96241f5754ac1`. Исполнитель сверяет историческую версию Preview на `51d83298a902b97b8d78ae7c328b8a1dc07c6105`. SHA-256 SQL кандидата совпадает с Preview. Восемь локальных проверок прошли, признаки предыдущего отказа дополнительно сверены с живым API GitHub. Все три задания завершились успешно. [Apply](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46248245392)

В **Environment variables** среды `orbita-mobile-test-orders-migrations` задать `ORBITA_DISPATCH_ALLOWED_SHA=fe0ff545348350bdfe1008199c770492c61763d8` и `ORBITA_DISPATCH_ALLOWED_OPERATION=apply`. Значение операции вводится в нижнем регистре, без кавычек и пробелов. Сохраняются `ORBITA_DISPATCH_CLOUD_ENABLED=true`, репозиторный флаг, Project Ref, существующие правила веток и ручное одобрение `primord1aal`.

После одобрения gate проверяет исходный GitHub-запуск, отчёт и зашифрованную копию до подключения к БД. Исполнитель сверяет состояние тестовой базы с Preview, перепроверяет его под блокировками, применяет пакет одной транзакцией и проверяет данные перед commit. После commit отдельно сверяет каталог, историю и отпечаток существующих данных. Сводка задания после commit подтвердила `applied_and_verified` и `preservation_verified=true`. Контрольный отпечаток существующих данных совпал с отпечатком до Apply и равен `44f419d70b0ae9c41f1861806cdbb1c3619b09bc79e3d7b157c2f22b8ffb29cd`. Список миграций Supabase подтвердил девятую запись `202611290003` (`admin_mvp_integration`). Метаданные четырёх новых таблиц `driver_contacts`, `guest_contacts`, `tariffs` и `fare_routes` подтвердили включённую RLS. [Отчёт Apply](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46248245392/artifacts/15304109125)

### Публикация orbita-maps после Admin MVP

С разрешения владельца 29 ноября 2026 г. в 19:00 UTC в `orbita-mobile-test` (`fjqghohhohgvwlmefdmo`) опубликована `orbita-maps` версии 4. Опубликованные `index.ts` и `proxy.ts` совпали с файлами из `a16affdd416145fd32fe54f0eacd2a62d665ee91`. Состояние `ACTIVE`, `verify_jwt=true`. Проверка GitHub Actions вернула `OPTIONS 204` с CORS для маршрута и `401` без JWT и с неверным JWT. Журнал версии 4 подтвердил эти три запроса. [Edge Function](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/functions/orbita-maps/details) · [Проверка HTTP](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46298540511)

Исходники предыдущей версии 3 побайтно совпадают с `211f25aeee88c4ca3430ada564115510ef47e17a`. Для отката повторно опубликовать два файла с этого коммита в том же тестовом проекте с `verify_jwt=true` и сверить опубликованный исходник. SHA-256 файлов для отката равны `a0d2f2bb7e79a21e78bcabec97fadac95b7ef0edb97a758228d948922f33fdb1` для `index.ts` и `2321191395e268d35c0b11f2eb9332f13ff3812988dd8027ca563403a48d30e7` для `proxy.ts`. Версия 3 предшествует поддержке браузерного CORS маршрута и записи маршрутов для тарифов. Перед откатом отложить включение ставки за километр. Если ставка уже настроена, согласовать временную приостановку километровых заказов с владельцем. [Документация Supabase](https://supabase.com/docs/guides/functions/deploy)

Для повторной проверки границы доступа запустить `orbita-e2e-060.yml` с `verify_maps_only=true`. 3 декабря 2026 года CI подтвердил ожидаемые `204` и `401` на версии 4 и пропустил сборочные задания. [Проверка GitHub Actions](https://github.com/primord1aal/Ordita-0.1v/actions/runs/47114952228)

Для положительного сценария запустить `node tools/check-test-maps.mjs --authenticated` с Node.js 22+ из закрытой среды с доступом к тестовому Supabase. Передать `SUPABASE_TEST_PUBLISHABLE_KEY`, `ORBITA_MAPS_TEST_EMAIL` и `ORBITA_MAPS_TEST_PASSWORD` из хранилища. Скрипт проверяет PNG-тайл, обратное геокодирование и поиск адреса в районе Чика, координаты и геометрию маршрута, расстояние дорожного маршрута в метрах и `400` с `maps_unavailable` для неверных координат. Сессия завершается после проверки. Квоту `429`, временные ошибки `502`–`504` и отсутствие автоматического повтора проверять с имитацией API, без расходования живой квоты. [Скрипт проверки](../../tools/check-test-maps.mjs) · [Изолированные проверки шлюза](../../supabase/functions/orbita-maps/handler.test.ts)

После положительной проверки и согласования цены проверить один вымышленный километровый заказ из Android и один из диспетчерской. Сервер должен сохранить цену при изменении тарифа. Для фиксированного направления проверить создание без обязательного расчёта километража. Успех GeoJSON сам по себе не подтверждает сохранение тарифного маршрута. Его подтверждает создание тестового заказа без ошибки `ORB_FARE_ROUTE_REQUIRED` после обновления маршрута. Права записи маршрута остаются у `service_role`.

### Проверка сохранения тарифного маршрута

6 декабря владелец подтвердил живой GeoJSON-маршрут Maps v4 длиной 6627 м. Отдельный `READ ONLY` запрос в `orbita-mobile-test` в 10:05 по Новосибирску показал ревизию тарифа `0`, выключенную ставку за километр, `0` записей в `orbita_admin_private.fare_routes` и `0` свежих маршрутов текущей ревизии. Управляемый журнал за проверенный интервал содержит два `POST` к `public.orbita_record_fare_route` с `HTTP 204`. В записи журнала отсутствует привязка этих вызовов к конкретному сеансу владельца.

Фактическое определение RPC подтвердило выход при `outside_kopecks_per_km IS NULL`. Выполнение доступно `service_role` и закрыто для `anon` и `authenticated`. Длина 6627 м относится ко всему дорожному маршруту. Сохранённая для расчёта длина вне зон при выключенной ставке отсутствует. Подключение километровой ставки требует отдельного тестового согласования. После допуска подтвердить свежую запись для текущей ревизии, создание заказа с ожидаемой фиксированной суммой и сохранение суммы после правки. [Функция и таблица](../../supabase/proposals/orbita_admin_mvp.sql) · [Журналы тестового проекта](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/logs/explorer)

## RuStore Push

6 декабря управляющий API подтвердил активную `orbita-driver-push` v6 с `verify_jwt=true`. Исходники совпадают с проверенной реализацией. В личном Codespace владелец подтвердил совпадение Project ID, `403` без ключа и `200` с четырьмя нулями при авторизованном вызове. Доступ к обработчику и пустая очередь проверены. Для S2S и телефона нужен отдельный опыт с живым событием. [Результаты владельца](PUSH_WORKER_SMOKE.md#результаты-владельца) · [План сервера](PUSH_HOSTING_PLAN.md)

### Действия владельца в RuStore Console

1. Открыть **Инструменты → Push-уведомления → Проекты** и найти существующий проект тестового Android-пакета `ru.orbita.taxi.dev`. Проверить пакет и SHA-256 подписи установленной целевой сборки. Если подходящего проекта нет, создать его один раз с этим package name и отпечатком сертификата целевой сборки. Подходящий проект и действующий S2S-токен переиспользуются. Доступ к вашему списку проектов из рабочей среды не подтверждён. [RuStore Console](https://console.rustore.ru/) · [Ввод пакета и подписи](https://www.rustore.ru/help/sdk/push-notifications/test-push-notifications)
2. Для будущего тестового APK подготовлен постоянный сертификат с SHA-256 `9d41b162f03383a0caaa75b4cbcbd77cf169ba1084932dd2482d9c039e715310`. До первой установки проверить `ANDROID-SIGNATURE.txt` и этот отпечаток. Архив 0.6.3+15 подписан прежним сертификатом `f66aac16c3c0dfff4eac0cca3ae30e46854dc77a28a525680661154c5a5027d8`, Project ID в том APK отсутствует. Для настройки Console использовать закреплённый отпечаток, подтверждённый `signing-check`. После выпуска сравнить его с SHA-256 из `apksigner verify --print-certs`. [Архив сборки и отчёт о сертификате](https://github.com/primord1aal/Ordita-0.1v/actions/runs/45924962018/artifacts/15166247583) · [Проверка подписи RuStore](https://www.rustore.ru/help/guides/check-sign)
3. Скопировать публичный **ID проекта** в `ORBITA_RUSTORE_PUSH_PROJECT_ID`. Он должен совпадать в окружении сборки Gradle, когда она будет разрешена, и Edge Function. В этом же проекте взять **сервисный токен (S2S)** для RuStore Push API, при отсутствии создать один. Передать его непосредственно через защищённое поле `ORBITA_RUSTORE_PUSH_SERVICE_TOKEN` в тестовом Supabase. Руководство RuStore подтверждает использование S2S как Bearer именно для `vkpns.rustore.ru`. Пользовательский токен устройства создаёт SDK на телефоне. [RuStore Push API](https://www.rustore.ru/help/sdk/push-notifications/send-push-notifications) · [Edge Function Secrets тестового проекта](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/functions/secrets)

### Отдельный допуск Supabase и проверка доставки

1. Services Apply применил `orbita_dispatch_push.sql` с SHA-256 `42747590bbf22e386586b2767528818c47d7f354f7939d5ec422c6d2e84368c4`. Он добавляет частную очередь, привязку устройства к действующей сессии, heartbeat и ограниченные RPC исполнителя. [SQL очереди](../../supabase/proposals/orbita_dispatch_push.sql)
2. `orbita-driver-push` впервые опубликована из `index.ts` и `worker.ts` на рабочем SHA `ec6753bb5d5f0dafc8fc43d8706e72af5c0af098`. В тестовом проекте подтверждена версия 6 с `verify_jwt=true`. В Edge Function Secrets нужны `ORBITA_RUSTORE_PUSH_PROJECT_ID`, `ORBITA_RUSTORE_PUSH_SERVICE_TOKEN` и отдельный случайный `ORBITA_PUSH_WORKER_KEY`. Для закрытого исполнителя сохранить тот же ключ вызова и допустимый bearer в его защищённом окружении. `SUPABASE_URL` и `SUPABASE_SERVICE_ROLE_KEY` предоставляет платформа. Секреты вводятся только в защищённые поля. [Edge Functions тестового проекта](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/functions) · [Edge Function Secrets](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/functions/secrets)
3. Перед включением периодических вызовов проверить отказ без ключа, закрытость RPC и ответ авторизованного исполнителя на пустой очереди. После отдельного разрешения на сборку сверить пакет, сертификат и Project ID в согласованном APK. На телефоне проверить вход водителя, разрешение уведомлений, получение токена, тестовое уведомление RuStore, затем реальное тестовое предложение в приложении, в фоне и на заблокированном экране. Проверить один звук и отсутствие дубля, отказ от истёкшего предложения и отзыв сессии. Ответ RuStore подтверждает приём запроса. Доставку подтверждает только устройство. [Тестовый Push из Console](https://www.rustore.ru/help/sdk/push-notifications/test-push-notifications)

Ранее локально прошли 11 SQL-проверок очереди и аренды, 3 проверки Edge-исполнителя и проверка типов Deno. Серверная очередь применена. Владелец сообщил, что добавил RuStore Project ID и S2S-токен. В ноябрьской проверке журнала были два ответа `401` и три `503`. `503` не определяет состояние отдельного секрета. 3 декабря подтверждены активная версия 3 и точное соответствие исходников. Проверка 6 декабря снова показала, что Actions Variable проекта, ключ и JWT исполнителя недоступны проверочному GitHub Actions. Это свидетельство относится к GitHub. Наличие ключа в Supabase, доступность внешнего хранилища, расписание Push и доставка на телефоне остаются неподтверждёнными. [Проверка наличия](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46238370815/attempts/3) · [Edge Function Secrets](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/functions/secrets)

Подготовлена команда `node tools/push_delivery/invoke.mjs` для закрытого исполнителя. Один вызов делает один POST на зафиксированный тестовый Edge, запрещает перенаправления, ограничивает ожидание семью секундами и выводит только проверенные счётчики. Исполнитель получает `ORBITA_PUSH_WORKER_BEARER` и `ORBITA_PUSH_WORKER_KEY` из собственного хранилища секретов. После допуска, публикации Edge и настройки секретов первый вызов проводить при пустой очереди. Ожидаются четыре нулевых счётчика. Реальные вызовы могут обработать ожидающие события. Три локальных теста проверяют запрос, отклонение неполных настроек и сохранение конфиденциальности ошибок. Периодическое расписание и его хост требуют отдельной проверки. [Команда](../../tools/push_delivery/invoke.mjs)

`pg_net` хранит расшифрованные заголовки в очереди до отправки. `pgsql-http` 1.7.0 записывает дополнительные заголовки на уровне DEBUG2 и следует перенаправлениям POST. Для периодического включения используется закрытый исполнитель с внешним хранилищем секретов. [Ограничение очереди pg_net](https://supabase.com/kb/troubleshooting/database-roles-can-read-request-headers-queued-by-pg_net-ad6357) · [Исходник pgsql-http](https://github.com/pramsey/pgsql-http/blob/v1.7.0/http.c)


### Что осталось для RuStore Push

1. Согласовать тестовый APK с SDK RuStore и постоянным сертификатом `9d41b162f03383a0caaa75b4cbcbd77cf169ba1084932dd2482d9c039e715310`. После установки подтвердить регистрацию Android-устройства водителя. [Приёмка 0.6.4+16](../ORBITA_0.6.4.md)
2. В согласованное окно провести один управляемый вызов для одного тестового предложения. Подтвердить приём RuStore с S2S и отдельно появление уведомления на телефоне. [Физическая приёмка](../ORBITA_0.6.4.md#порядок-приёмки-на-двух-android-устройствах)
3. Выбрать закрытый хост, оценить задержку и квоты, согласовать отдельный допуск на включение таймера. [Архитектура и бюджет](PUSH_HOSTING_PLAN.md)

## Постоянная подпись тестового APK

6 декабря 2026 года владелец создал постоянный JKS для `ru.orbita.taxi.dev`, подготовил зашифрованную резервную копию и вручную добавил `ORBITA_TEST_KEYSTORE_B64`, `ORBITA_TEST_STORE_PASSWORD` и `ORBITA_TEST_KEY_PASSWORD` в Repository Actions Secrets. Проверка подтвердила наличие всех трёх по булевым признакам. Владелец указал псевдоним `orbita-test`, RSA 3072 и срок действия до 23 апреля 2054 года. [Проверка наличия](https://github.com/primord1aal/Ordita-0.1v/actions/runs/46238370815/attempts/3)

SHA-256 `9d41b162f03383a0caaa75b4cbcbd77cf169ba1084932dd2482d9c039e715310` закреплён в `apps/orbita_mobile/android/test-signing-cert.sha256`. Workflow `orbita-e2e-060.yml` на `82472bb07e19cd3ce29e0cd1389bf76a65805b7b` с `verify_signing_only=true` и `verify_maps_only=false` подтвердил чтение сертификата с паролем хранилища, совпадение отпечатка и подписание запроса на сертификат с паролем ключа. Временный JKS хранится в `$RUNNER_TEMP` с правами `0600` и удаляется после шага. При отдельном допуске к сборке Gradle использует этот ключ с `ORBITA_TEST_SIGNING_REQUIRED=true`, а `apksigner` проверяет отпечаток готового APK. [Проверка подписи](https://github.com/primord1aal/Ordita-0.1v/actions/runs/47583333654) · [Закреплённый отпечаток](../../apps/orbita_mobile/android/test-signing-cert.sha256)

### Ручная настройка подписи владельцем

Порядок сохранён для восстановления и справки. Для текущей подписи владелец уже подготовил постоянный JKS, резервную копию и секреты. При восстановлении использовать исходную зашифрованную копию.

#### С iPhone через личный GitHub Codespace

Откройте в Safari ветку `codex/orbita-admin-mvp-20261128`, выберите **Code → Codespaces → Create codespace** и откройте терминал. При узкой панели можно запросить настольную версию сайта. Используйте личный Codespace, без общего доступа и публикации портов. На GitHub Free для личной учётной записи включены 120 часов вычислений и 15 ГБ-месяцев хранения. Перед запуском проверьте остаток и бюджет в GitHub Billing. Если Safari не даёт работать с терминалом, тот же сценарий можно выполнить в личном Linux-терминале через панель уже доступного вам сервера. [GitHub Codespaces](https://docs.github.com/en/codespaces/about-codespaces/what-are-codespaces) · [Лимиты](https://docs.github.com/en/billing/concepts/product-billing/github-codespaces)

В терминале нужны `keytool`, `gpg`, `openssl` и `gh`. Если в Codespace отсутствует Java, установите OpenJDK 17 пакетом `openjdk-17-jdk-headless`. Первая команда создаёт JKS с двумя случайными паролями. На диске остаётся зашифрованная копия JKS и паролей. Введите фразу шифрования через скрытый запрос и сохраните её отдельно в менеджере паролей.

```bash
bash tools/owner-test-signing.sh create "$HOME/orbita-signing-backup/orbita-test.tar.gpg"
```

Скачайте `orbita-test.tar.gpg` через **Explorer → Download…**. Папку вне репозитория можно открыть через **File → Open Folder**. Сохраните архив в личном защищённом хранилище. Затем вернитесь в репозиторий и создайте короткоживущий fine-grained token с доступом только к `primord1aal/Ordita-0.1v` и `Repository permissions → Secrets → Read and write`. Скопируйте токен только в скрытый запрос терминала команды ниже. `gh` зашифрует и загрузит три значения по stdin, а скрипт выведет публичный отпечаток. [Создание токена](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens#creating-a-fine-grained-personal-access-token) · [Документация `gh secret set`](https://cli.github.com/manual/gh_secret_set)

```bash
bash tools/owner-test-signing.sh upload "$HOME/orbita-signing-backup/orbita-test.tar.gpg"
```

Если загрузка прервалась после первого успешного секрета, повторите со словом `resume` и с тем же архивом. Существующие секреты скрипт оставит на месте. После загрузки отзовите временный токен через **Settings → Developer settings → Personal access tokens → Fine-grained tokens → Delete**. Передайте только публичный `SHA-256` и удалите Codespace, когда зашифрованная копия сохранена. После закрепления отпечатка запускается `verify_signing_only=true` перед сборкой APK. [Отзыв токена](https://github.com/settings/personal-access-tokens) · [Скрипт](../../tools/owner-test-signing.sh)

#### Ручной ввод с компьютера

Исходный JKS недоступен, APK с ним не выпускался. Создайте новый JKS на компьютере с JDK в закрытой папке вне Git. `keytool` запросит два пароля. Используйте разные пароли и сохраните их вместе с закрытой резервной копией JKS в защищённом хранилище.

```bash
umask 077
keytool -genkeypair -storetype JKS -keystore orbita-test.jks -alias orbita-test \
  -keyalg RSA -keysize 3072 -validity 10000 -dname "CN=Orbita Test"
keytool -list -v -storetype JKS -keystore orbita-test.jks -alias orbita-test
```

В GitHub откройте **Settings → Secrets and variables → Actions → New repository secret** и внесите три секрета. Скопируйте JKS в буфер как одну строку Base64. В macOS используйте `openssl base64 -A -in orbita-test.jks | pbcopy`, в Linux с Wayland замените `pbcopy` на `wl-copy`. В PowerShell используйте `Set-Clipboard ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path 'orbita-test.jks').Path)))`. Очистите буфер после вставки. API Codex для этого не требуется. [GitHub Actions Secrets](https://github.com/primord1aal/Ordita-0.1v/settings/secrets/actions)

| Секрет | Значение |
| --- | --- |
| `ORBITA_TEST_KEYSTORE_B64` | JKS в Base64 одной строкой |
| `ORBITA_TEST_STORE_PASSWORD` | Пароль хранилища |
| `ORBITA_TEST_KEY_PASSWORD` | Пароль ключа `orbita-test` |

Передайте в чат только публичный SHA-256 из вывода `keytool -list -v`. После обновления `test-signing-cert.sha256` в рабочей ветке `codex/orbita-admin-mvp-20261128` выбрать эту ветку в `orbita-e2e-060.yml` и включить `verify_signing_only=true` перед запуском. Эта проверка не собирает APK. Обычный интеграционный режим для `0.6.4+16` запускать после успешной проверки и отдельного разрешения на выпуск. Android принимает обновление поверх предыдущей установки при совпадении сертификата. Для установки поверх прежнего тестового `0.6.3+15` с другим сертификатом понадобится чистая установка после сохранения нужных локальных данных.
