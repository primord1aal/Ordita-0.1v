import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:orbita_mobile/src/maps/address_models.dart';
import 'package:orbita_mobile/src/maps/geoapify_service.dart';
import 'package:orbita_mobile/src/maps/map_settings.dart';
import 'package:orbita_mobile/src/maps/passenger_address_controller.dart';

import 'maps_test_fakes.dart';

class _CloseAwareClient extends MockClient {
  _CloseAwareClient(super.handler);

  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await super.send(request);
    if (_closed) throw http.ClientException('Закрыто', request.url);
    return response;
  }

  @override
  void close() {
    _closed = true;
    super.close();
  }
}

void main() {
  late MapSettings settings;
  late FakeAddressService service;
  late PassengerAddressController controller;
  setUp(() {
    settings = MapSettings(initialKey: fakeMapKey);
    service = FakeAddressService();
    controller = PassengerAddressController(
      settings,
      serviceFactory: (_) => service,
    );
  });
  tearDown(() {
    controller.dispose();
    settings.dispose();
  });

  testWidgets('Станция находит обе стороны локально и ждёт выбора', (
    tester,
  ) async {
    const chik = AddressPlace(
      'Ж/Д станция Чик — со стороны Чика',
      GeoPoint(55, 82),
      specialPointId: 'chik_station_chik',
    );
    const other = AddressPlace(
      'Ж/Д станция Чик — со стороны Прокудского',
      GeoPoint(55.01, 82.02),
      specialPointId: 'chik_station_prokudskoye',
      roadAccessible: false,
    );
    var loads = 0;
    final stations = MapSettings(
      initialKey: fakeMapKey,
      specialPoints: () async {
        loads++;
        return const [other, chik];
      },
    );
    final search = PassengerAddressController(
      stations,
      serviceFactory: (_) => service,
    );
    addTearDown(stations.dispose);
    addTearDown(search.dispose);
    for (final query in ['станция Чик', 'вокзал', 'ЖД', 'Ж/Д']) {
      search.edit(AddressField.pickup, query);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(search.pickup.suggestions, [chik, other]);
      expect(search.pickup.place, isNull);
    }
    search.select(AddressField.pickup, other);
    expect(search.pickup.place?.specialPointId, other.specialPointId);
    expect(loads, 1);
    expect(service.queries, isEmpty);
  });

  testWidgets('Подсказки ждут окончания ввода и трёх символов', (tester) async {
    controller.edit(AddressField.pickup, 'Чи');
    await tester.pump(const Duration(seconds: 1));
    expect(service.queries, isEmpty);
    controller.edit(AddressField.pickup, 'Чик');
    await tester.pump(const Duration(milliseconds: 300));
    controller.edit(AddressField.pickup, 'Чик, улица');
    await tester.pump(const Duration(milliseconds: 499));
    expect(service.queries, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(service.queries, ['Чик, улица']);
    expect(controller.pickup.suggestions.single, examplePlace);
  });
  test('Старый ответ не подменяет адрес другого поля', () async {
    final pending = Completer<List<AddressPlace>>();
    service.pending = pending;
    controller.edit(AddressField.pickup, 'Старый адрес');
    final old = controller.searchNow(AddressField.pickup);
    controller.edit(AddressField.destination, 'Новый адрес');
    service.pending = null;
    await controller.searchNow(AddressField.destination);
    pending.complete([
      const AddressPlace('Устаревшая подсказка', GeoPoint(55.0, 82.4)),
    ]);
    await old;
    expect(controller.pickup.suggestions, isEmpty);
    expect(controller.destination.suggestions.single, examplePlace);
  });
  test(
    'Выбор подсказки сохраняет настоящие координаты; редактирование их сбрасывает',
    () {
      controller.select(AddressField.pickup, examplePlace);
      expect(controller.pickup.text, examplePlace.label);
      expect(controller.pickup.place!.point, examplePlace.point);
      controller.edit(AddressField.pickup, '${examplePlace.label}а');
      expect(controller.pickup.place, isNull);
      expect(controller.destination.text, isEmpty);
    },
  );
  test(
    'Обратный поиск не переносит выбранную точку на соседний адрес',
    () async {
      const point = GeoPoint(55.008, 82.445);
      await controller.choosePoint(AddressField.destination, point);
      expect(controller.destination.text, service.reverseLabel);
      expect(controller.destination.place!.point, point);
      expect(controller.pickup.place, isNull);
    },
  );
  test('Сбой обратного поиска сохраняет точку, не выдумывает адрес', () async {
    service.failure = const MapFailure(MapFailureKind.network);
    await controller.choosePoint(AddressField.pickup, examplePlace.point);
    expect(controller.pickup.place!.point, examplePlace.point);
    expect(controller.pickup.text, 'Точка на карте');
    expect(controller.pickup.message, contains('Выбранная точка сохранена'));
  });
  test(
    'Закрытый доступ отменяет запрос, поздний ответ не попадает в черновик',
    () async {
      final pending = Completer<List<AddressPlace>>();
      service.pending = pending;
      controller.edit(AddressField.pickup, 'Проверочный адрес');
      final result = controller.searchNow(AddressField.pickup);
      controller.setEnabled(false);
      pending.complete([examplePlace]);
      await result;
      expect(controller.pickup.busy, isFalse);
      expect(controller.pickup.suggestions, isEmpty);
      expect(controller.pickup.text, 'Проверочный адрес');
      controller.select(AddressField.pickup, examplePlace);
      expect(controller.pickup.place, isNull);
      controller.setEnabled(true);
      expect(controller.pickup.text, 'Проверочный адрес');
    },
  );
  test('Точка и адрес не теряются при уходе на другую вкладку', () {
    controller.select(AddressField.pickup, examplePlace);
    controller.setEnabled(false);
    controller.setEnabled(true);
    expect(controller.pickup.place, examplePlace);
    expect(controller.pickup.text, examplePlace.label);
    expect(service.queries, isEmpty);
  });
  testWidgets('Без настройки карты ручной ввод не запускает запросы', (
    tester,
  ) async {
    await settings.clear();
    controller.edit(AddressField.destination, 'Ручной адрес без карты');
    await tester.pump(const Duration(seconds: 2));
    await controller.searchNow(AddressField.destination);
    expect(service.queries, isEmpty);
    expect(controller.destination.text, 'Ручной адрес без карты');
    expect(controller.destination.place, isNull);
  });
  test(
    'Пустой результат и ошибка различимы, повтор запускается только явно',
    () async {
      controller.edit(AddressField.pickup, 'Неизвестный адрес');
      service.results = [];
      await controller.searchNow(AddressField.pickup);
      expect(controller.pickup.message, contains('Адрес не найден'));
      service.failure = const MapFailure(MapFailureKind.limit);
      await controller.searchNow(AddressField.pickup);
      expect(controller.pickup.message, contains('ограничил запросы'));
      expect(service.queries.length, 2);
    },
  );
  test('Смена ключа отменяет прежний запрос, сохраняя ручной текст', () async {
    final pending = Completer<List<AddressPlace>>();
    service.pending = pending;
    controller.edit(AddressField.pickup, 'Черновик');
    final request = controller.searchNow(AddressField.pickup);
    await settings.clear();
    pending.complete([examplePlace]);
    await request;
    expect(controller.pickup.suggestions, isEmpty);
    expect(controller.pickup.text, 'Черновик');
  });
  test('Preview показывает адрес, но Back не изменяет черновик', () async {
    controller.edit(AddressField.pickup, 'Прежний ручной адрес');
    final label = await controller.previewPoint(examplePlace.point);
    expect(label, service.reverseLabel);
    expect(controller.pickup.text, 'Прежний ручной адрес');
    expect(controller.pickup.place, isNull);
    await controller.choosePoint(
      AddressField.pickup,
      examplePlace.point,
      address: label,
    );
    expect(controller.pickup.text, label);
    expect(controller.pickup.place!.point, examplePlace.point);
    expect(service.points, hasLength(1));
  });
  test(
    'Старый reverse preview после новой точки или потери доступа отклоняется',
    () async {
      final pending = Completer<String?>();
      service.reversePending = pending;
      final old = controller.previewPoint(examplePlace.point);
      final rejection = expectLater(old, throwsA(isA<MapFailure>()));
      controller.cancelPointPreview();
      controller.setEnabled(false);
      pending.complete('Устаревший адрес');
      await rejection;
      expect(controller.pickup.place, isNull);
      expect(controller.pickup.text, isEmpty);
    },
  );
  test(
    'Автоматический GPS сохраняет точную координату при сбое reverse',
    () async {
      service.failure = const MapFailure(MapFailureKind.network);
      const point = GeoPoint(55.007123, 82.441234);
      await controller.useCurrentLocation(point);
      expect(controller.pickup.place!.point, same(point));
      expect(controller.pickup.text, startsWith('Координаты:'));
      expect(controller.pickup.message, contains('точная координата GPS'));
    },
  );
  test('Автоматический GPS не заменяет уже введённое отправление', () async {
    controller.edit(AddressField.pickup, 'Мой ручной адрес');
    await controller.useCurrentLocation(const GeoPoint(55, 82.43));
    expect(controller.pickup.text, 'Мой ручной адрес');
    expect(service.points, isEmpty);
  });
  test('Поздний reverse GPS не перезаписывает ручное исправление', () async {
    final pending = Completer<String?>();
    service.reversePending = pending;
    final request = controller.useCurrentLocation(const GeoPoint(55, 82.43));
    controller.edit(AddressField.pickup, 'Другой адрес');
    pending.complete('Старый GPS адрес');
    await request;
    expect(controller.pickup.text, 'Другой адрес');
    expect(controller.pickup.place, isNull);
  });
  test('GPS reverse меняет подпись, а не реальную координату', () async {
    const point = GeoPoint(55.007123, 82.441234);
    await controller.useCurrentLocation(point);
    expect(controller.pickup.place!.point, same(point));
    expect(controller.pickup.text, service.reverseLabel);
    expect(controller.pickupFromLocation, isTrue);
  });
  test('Обновление GPS не отменяет активный поиск назначения', () async {
    controller.edit(AddressField.destination, 'Чик, Титова');
    final cancels = service.cancels;
    await controller.useCurrentLocation(const GeoPoint(55, 82.43));
    expect(service.cancels, cancels);
    expect(controller.destination.text, 'Чик, Титова');
  });

  test('Ввод назначения не прерывает уточнение адреса по GPS', () async {
    final reverseStarted = Completer<void>();
    final releaseReverse = Completer<void>();
    final transport = GeoapifyTransport(
      clientFactory: () => _CloseAwareClient((request) async {
        final isReverse = request.url.path == '/v1/geocode/reverse';
        if (isReverse) {
          reverseStarted.complete();
          await releaseReverse.future;
        }
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'results': [
                {
                  'city': 'Чик',
                  'street': isReverse ? 'улица Ленина' : 'улица Титова',
                  'lat': 55.0,
                  'lon': 82.43,
                },
              ],
            }),
          ),
          200,
        );
      }),
    );
    final addresses = PassengerAddressController(
      settings,
      serviceFactory: (key) =>
          GeoapifyAddressService(key, transport: transport),
    );
    addTearDown(addresses.dispose);

    const precisePoint = GeoPoint(55.007123, 82.441234);
    final lookup = addresses.useCurrentLocation(precisePoint);
    await reverseStarted.future;
    addresses.edit(AddressField.destination, 'Чик, Титова');
    await addresses.searchNow(AddressField.destination);
    expect(addresses.pickup.busy, isTrue);
    expect(addresses.destination.suggestions.single.label, 'Чик, улица Титова');

    releaseReverse.complete();
    await lookup;
    expect(addresses.pickup.place!.point, same(precisePoint));
    expect(addresses.pickup.text, 'Чик, улица Ленина');
    expect(addresses.pickup.busy, isFalse);
    expect(addresses.activeField, AddressField.destination);
  });

  test('Уход в фон сохраняет точку GPS и завершает ожидание адреса', () async {
    final pending = Completer<String?>();
    service.reversePending = pending;
    const point = GeoPoint(55, 82.43);
    final lookup = controller.useCurrentLocation(point);
    controller.setEnabled(true, foreground: false);
    controller.setEnabled(true);
    pending.complete('Запоздалый результат');
    await lookup;

    expect(controller.pickup.place!.point, same(point));
    expect(controller.pickup.text, startsWith('Координаты:'));
    expect(controller.pickup.busy, isFalse);
    expect(controller.pickup.message, contains('Адрес пока недоступен'));
  });
}
