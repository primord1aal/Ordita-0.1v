# Одноразовая проверка RuStore Push

Контур проверки — `orbita-mobile-test` (`fjqghohhohgvwlmefdmo`). Управляющий API 6 декабря подтвердил `orbita-driver-push` v6 в состоянии `ACTIVE`, `verify_jwt=true`. Оба файла совпадают с проверенным исходником. GitHub Actions подтвердил, что `ORBITA_RUSTORE_PUSH_PROJECT_ID` задана, и вывел только признак наличия. Задание подписи не запускалось. [Проверка переменной](https://github.com/primord1aal/Ordita-0.1v/actions/runs/47588364619)

## Результаты владельца

6 декабря 2026 года владелец выполнил живые проверки в личном GitHub Codespace. Сверка SHA-256 Digest дала `project_id_matches: true`. Вызов с действительным JWT и без ключа получил `HTTP 403` от обработчика. В пяти SQL-счётчиках простоя были нули. Единственный авторизованный вызов вернул `HTTP 200` и `{"provider_accepted":0,"retry":0,"discarded":0,"unconfirmed":0}`. Блокер авторизованного вызова закрыт. Пустая очередь не вызвала обращений к RuStore, поэтому для S2S нужен ответ провайдера на реальное тестовое событие. Доставку подтверждает уведомление на физическом устройстве. [План физической приёмки](../ORBITA_0.6.4.md#порядок-приёмки-на-двух-android-устройствах)

В той же среде владелец проверил Maps v4. CORS маршрута вернул `204`, отсутствующий и неверный JWT — `401`. Существующий тестовый пассажир вошёл и проверил PNG-тайл, обратное геокодирование, поиск, GeoJSON-маршрут длиной 6627 м и `400` для неверных координат. Блокер живой проверки шлюза закрыт. [Отдельная проверка тарифного маршрута](SERVER_INTEGRATION_CHECKLIST.md#проверка-сохранения-тарифного-маршрута)

## Закрытое окружение

Для разового вызова используйте личный GitHub Codespace из ветки `codex/orbita-admin-mvp-20261128`. Подходит существующий Codespace без общих участников и открытых портов. При создании нового проверьте остаток бесплатной квоты и бюджет. Нужен Node.js 22 или новее. Параметры вводятся через скрытые запросы терминала и живут только в дочерней оболочке. [Codespaces в браузере](https://docs.github.com/en/codespaces/developing-in-a-codespace/developing-in-a-codespace?tool=webui) · [Квоты Codespaces](https://docs.github.com/en/billing/concepts/product-billing/github-codespaces)

- `ORBITA_PUSH_WORKER_KEY` — точное значение уже созданного секрета `ORBITA_PUSH_WORKER_KEY` из личного защищённого хранилища. Edge сравнивает его с заголовком `x-orbita-worker-key`. Совпадение даёт право вызвать исполнителя. Храните значение вне Git, журнала команд и чата.
- `ORBITA_PUSH_WORKER_BEARER` — включённый **legacy `anon` JWT** текущего тестового проекта. В Supabase откройте **Settings → API Keys → Legacy API keys** и скопируйте только `anon`, без префикса `Bearer `. У JWT роль `anon`, подпись `HS256` и идентификатор тестового проекта. Шлюз проверяет подпись до вызова функции. Роль `anon` не имеет права выполнять `orbita_driver_push_claim` или `orbita_driver_push_finish`. Привилегированный вызов этих RPC выполняет сама Edge Function своим встроенным ключом. Строка `sb_publishable_…` не является JWT. `service_role`, ключ подписи JWT и RuStore S2S остаются вне окружения вызывающего. [API-ключи тестового проекта](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/settings/api-keys) · [Проверка заголовков Supabase](https://supabase.com/docs/guides/functions/auth-headers) · [Права RPC](../../supabase/proposals/orbita_dispatch_push.sql)

## Наличие Edge Secrets и совпадение Project ID

В **Edge Function Secrets** тестового Supabase проверьте наличие `ORBITA_RUSTORE_PUSH_PROJECT_ID`, `ORBITA_RUSTORE_PUSH_SERVICE_TOKEN` и `ORBITA_PUSH_WORKER_KEY`. Для сверки Project ID скопируйте его из **GitHub → Settings → Secrets and variables → Actions → Variables**. Создайте короткоживущий fine-grained Supabase PAT для тестового проекта с единственным разрешением **Edge function secrets → Read only** (`edge_functions_secrets_read`). Введите его и скопированный ID в скрытых запросах личного Codespace. Скрипт возвращает три признака наличия и `project_id_matches`, сохраняя значения и хеши за пределами вывода. После проверки отзовите PAT. Для запуска Push этот PAT не нужен. [Edge Secrets](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/functions/secrets) · [Actions Variables](https://github.com/primord1aal/Ordita-0.1v/settings/variables/actions) · [Разрешение API](https://supabase.com/docs/reference/api/v1-list-all-secrets)

```bash
(
  set +x
  set -e
  IFS= read -rsp 'Supabase PAT, Edge function secrets read only: ' ORBITA_SUPABASE_SECRETS_READ_TOKEN
  printf '\n'
  IFS= read -rsp 'RuStore Project ID copied from GitHub Actions Variables: ' ORBITA_EXPECTED_RUSTORE_PROJECT_ID
  printf '\n'
  export ORBITA_SUPABASE_SECRETS_READ_TOKEN ORBITA_EXPECTED_RUSTORE_PROJECT_ID
  node tools/push_delivery/check_setup.mjs
)
```

## Отказ без ключа и один вызов на пустой очереди

1. На время проверки оставьте тестовых водителей вне линии и приостановите создание тестовых заказов. В личном Codespace выполните команды ниже. Первый запрос проверяет `403` и тело `{"error":"forbidden"}` с допустимым JWT и без заголовка ключа. `401` означает отказ на уровне JWT. `503` означает, что функция не прошла проверку конфигурации. В обоих случаях остановитесь на этом результате.
2. Пока терминал ожидает `QUEUE_EMPTY`, в SQL Editor именно `orbita-mobile-test` выполните запрос `tools/push_delivery/check_idle.sql`. Он читает только пять счётчиков. Продолжайте при пяти нулях и сохранении простоя. Снимок очереди отражает момент запроса и теряет силу, если появляется новый заказ или водитель выходит на линию. [SQL Editor тестового проекта](https://supabase.com/dashboard/project/fjqghohhohgvwlmefdmo/sql/new) · [Запрос](../../tools/push_delivery/check_idle.sql)
3. Введите `QUEUE_EMPTY`, затем тот же ключ, который хранится в Edge Function Secrets. Скрипт выполнит один авторизованный POST через `smoke.mjs`. Ожидается `HTTP 200` и по нулю в `provider_accepted`, `retry`, `discarded`, `unconfirmed`. При другом результате зафиксируйте сообщение. Повторный запуск требует отдельного разбора. Ответ с четырьмя нулями подтверждает доступ к исполнителю и пустой ответ базы. В этом сценарии обращения к RuStore и доставки на Android не происходит.

```bash
(
  set +x
  set -e
  IFS= read -rsp 'Legacy anon JWT from orbita-mobile-test: ' ORBITA_PUSH_WORKER_BEARER
  printf '\n'
  export ORBITA_PUSH_WORKER_BEARER
  node tools/push_delivery/smoke.mjs --deny-only
  IFS= read -rp 'Type QUEUE_EMPTY only after the current read-only SQL check shows five zeros: ' idle_confirmation
  [[ "$idle_confirmation" == QUEUE_EMPTY ]]
  IFS= read -rsp 'Existing Edge invocation key: ' ORBITA_PUSH_WORKER_KEY
  printf '\n'
  export ORBITA_PUSH_WORKER_KEY
  node tools/push_delivery/smoke.mjs --empty-queue
)
```

Для отчёта достаточно результата сверки ID, `403`, `200` и счётчиков. Периодическое расписание и проверка доставки на физическом Android остаются отдельными этапами.

## Maps v4

В том же личном Codespace подготовьте отдельную сессию действующего тестового аккаунта. Из защищённого хранилища передайте `SUPABASE_TEST_PUBLISHABLE_KEY`, `ORBITA_MAPS_TEST_EMAIL` и `ORBITA_MAPS_TEST_PASSWORD` только в окружение `node tools/check-test-maps.mjs --authenticated`. Сценарий проверяет PNG-тайл, обратное геокодирование, поиск, геометрию маршрута, расстояние и отказ `400` на неверных координатах. Дождитесь положительного сценария до включения километрового тарифа. [Проверка Maps v4](SERVER_INTEGRATION_CHECKLIST.md#публикация-orbita-maps-после-admin-mvp)
