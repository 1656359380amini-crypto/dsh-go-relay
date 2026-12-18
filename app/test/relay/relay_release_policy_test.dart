import 'package:dsh_app/relay/relay_release_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'server recharge packages replace APK defaults; reject bad/duplicate rows',
    () {
      final config = RelayCheckoutConfig.fromJson({
        'alipayEnabled': true,
        'supportContact': ' help@example.test ',
        'rechargePackages': [
          {'amountCny': 12.5, 'creditUsd': 1.7},
          {'amountCny': 6, 'creditUsd': .8},
          {'amountCny': 6, 'creditUsd': 9},
          {'amountCny': -1, 'creditUsd': 5},
          {'amountCny': 20, 'creditUsd': 'not a number'},
          {'amountCny': double.infinity, 'creditUsd': 1},
          'wrong',
        ],
      });
      expect(config.alipayEnabled, isTrue);
      expect(config.packages.map((p) => p.amountCny), [12.5, 6]);
      expect(config.packages.map((p) => p.creditUsd), [1.7, .8]);
      expect(config.supportContact, 'help@example.test');
      expect(RelayCheckoutConfig.fromJson({}).alipayEnabled, isFalse);
      expect(RelayCheckoutConfig.fromJson({}).packages, isEmpty);
    },
  );

  test('checkout only opens configured, HTTPS Alipay gateways', () {
    expect(
      relayAlipayUri('https://openapi.alipay.com/gateway.do?order=test'),
      isNotNull,
    );
    expect(
      relayAlipayUri(
        'https://openapi-sandbox.dl.alipaydev.com/gateway.do?order=test',
      ),
      isNotNull,
    );
    expect(
      relayAlipayUri('http://openapi.alipay.com/gateway.do?order=test'),
      isNull,
    );
    expect(
      relayAlipayUri('https://example.test/gateway.do?order=test'),
      isNull,
    );
    expect(
      relayAlipayUri('https://openapi.alipay.com:444/gateway.do?order=test'),
      isNull,
    );
    expect(relayAlipayUri('https://openapi.alipay.com/other'), isNull);
  });

  test('upgrade accepts HTTPS CDN URLs, not arbitrary local app actions', () {
    expect(
      relayHttpsUri('https://downloads.example.test/rel-2.apk'),
      isNotNull,
    );
    expect(
      relayHttpsUri('https://me@downloads.example.test/rel-2.apk'),
      isNull,
    );
    expect(relayHttpsUri('file:///sdcard/rel-2.apk'), isNull);
    expect(relayHttpsUri('intent://install'), isNull);
    expect(relayHttpsUri('https:relative.apk'), isNull);
  });

  test('a browser return or an unrecognized status does not mean paid', () {
    for (final code in ['PENDING', 'REDIRECTED', 'UNKNOWN', null]) {
      expect(RelayPaymentState.parse(code).isTerminal, isFalse);
      expect(RelayPaymentState.parse(code), isNot(RelayPaymentState.paid));
    }
    expect(RelayPaymentState.parse('PAID'), RelayPaymentState.paid);
    for (final code in [
      'REFUNDED',
      'EXPIRED',
      'CLOSED',
      'FAILED',
      'CANCELLED',
    ]) {
      expect(RelayPaymentState.parse(code).isTerminal, isTrue);
      expect(RelayPaymentState.parse(code), isNot(RelayPaymentState.paid));
    }
  });
}
