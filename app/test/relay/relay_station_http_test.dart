import 'dart:convert';

import 'package:dsh_app/relay/relay_release_policy.dart';
import 'package:dsh_app/relay/relay_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response packet(Map<String, Object> body, [int status = 200]) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: {'Content-Type': 'application/json; charset=utf-8'},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final key = 'sk-relay-${'a' * 48}';

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'invalid external key never leaves the device; zero balance can log in',
    () async {
      var seen = 0;
      final mock = MockClient((request) async {
        seen++;
        expect(request.method, 'GET');
        expect(request.url.toString(), '$kRelayApiBaseUrl/auth/me');
        expect(request.headers['authorization'], 'Bearer $key');
        expect(request.headers['x-client-device-id'], isNotEmpty);
        return packet({
          'ok': true,
          'userId': 1,
          'tokenId': 2,
          'balanceUsd': 0,
          'alipayEnabled': false,
        });
      });
      await expectLater(
        RelayService.verifyKey('external-key', transport: mock),
        throwsException,
      );
      expect(seen, 0);
      final info = await RelayService.verifyKey(key, transport: mock);
      expect(info.balanceUsd, 0);
      expect(info.alipayEnabled, isFalse);
      expect(seen, 1);
    },
  );

  test('HTML gateway error is legible and does not trigger a retry', () async {
    var seen = 0;
    final mock = MockClient((_) async {
      seen++;
      return http.Response('<html>temporarily unavailable</html>', 502);
    });
    await expectLater(
      RelayService.verifyKey(key, transport: mock),
      throwsA(predicate((error) => '$error'.contains('HTTP 502'))),
    );
    expect(seen, 1);
  });

  test('server sets package, pending/paid/refunded statuses do not create duplicate order', () async {
    final phases = [
      RelayPaymentState.pending,
      RelayPaymentState.paid,
      RelayPaymentState.refunded,
    ];
    var checks = 0;
    var creates = 0;
    final mock = MockClient((request) async {
      switch (request.url.path) {
        case '/v1/client/bootstrap':
          expect(request.headers['authorization'], isNull);
          return packet({
            'ok': true,
            'alipayEnabled': true,
            'rechargePackages': [
              {'amountCny': 12.5, 'creditUsd': 1.7},
            ],
          });
        case '/v1/pay/alipay/create':
          creates++;
          expect(jsonDecode(request.body), {
            'amountCny': 12.5,
            'isMobile': true,
          });
          return packet({
            'ok': true,
            'orderNo': 'fixture',
            'amountCny': 12.5,
            'creditUsd': 1.7,
            'payUrl': 'https://openapi.alipay.com/gateway.do?order=test',
          });
        case '/v1/pay/alipay/status/fixture':
          return packet({
            'ok': true,
            'orderNo': 'fixture',
            'status': phases[checks++].name.toUpperCase(),
          });
        default:
          fail('unexpected sandbox path');
      }
    });
    final cfg = await RelayService.fetchCheckoutConfig(transport: mock);
    final order = await RelayService.createAlipayOrder(
      key,
      cfg.packages.single.amountCny,
      transport: mock,
    );
    for (final phase in phases) {
      final status = await RelayService.queryAlipayOrderStatus(
        key,
        order.orderNo,
        transport: mock,
      );
      expect(status.paymentState, phase);
    }
    expect(creates, 1);
  });

  test('a paid response for another order never counts as payment', () async {
    final mock = MockClient(
      (_) async =>
          packet({'ok': true, 'orderNo': 'different', 'status': 'PAID'}),
    );
    await expectLater(
      RelayService.queryAlipayOrderStatus(key, 'own', transport: mock),
      throwsException,
    );
  });
}
