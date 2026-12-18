import 'dart:convert';

import 'package:dsh_app/relay/relay_service.dart';
import 'package:dsh_app/relay/relay_tavern_model.dart';
import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  final key = 'sk-relay-${'b' * 48}';

  Map<String, Object?> body() => {
    'messages': [
      {'role': 'user', 'content': 'fixture'},
    ],
    'stream': false,
  };

  test('actual Tavern client sends /v1 not /beta; one retry keeps one accounting ID', () async {
    var calls = 0;
    final ids = <String?>[];
    final devices = <String?>[];
    final client = RelayTavernModelClient(
      clientFactory: () => MockClient((request) async {
        calls++;
        expect(request.url.toString(), '$kRelayApiBaseUrl/chat/completions');
        expect(request.headers['authorization'], 'Bearer $key');
        expect((jsonDecode(request.body) as Map)['stream'], isFalse);
        ids.add(request.headers['idempotency-key']);
        devices.add(request.headers['x-client-device-id']);
        if (calls == 1) return http.Response('{"error":{"message":"fixture outage"}}', 503);
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {'content': 'fixture answer'},
                'finish_reason': 'stop',
              },
            ],
          }),
          200,
          headers: {'Content-Type': 'application/json'},
        );
      }),
    );
    final deltas = await client
        .generate(config: newRelayTavernConfig(() => key), body: body(), cancellation: ModelCancellation())
        .toList();
    expect(deltas, isNotEmpty);
    expect(calls, 2);
    expect(ids.first, isNotEmpty);
    expect(ids.toSet(), hasLength(1));
    expect(devices.first, isNotEmpty);
    expect(devices.toSet(), hasLength(1));
  });

  test('no local key and off-site endpoint never send a model request', () async {
    var calls = 0;
    final client = RelayTavernModelClient(
      clientFactory: () => MockClient((_) async {
        calls++;
        return http.Response('{}', 200);
      }),
    );
    final badInputs = [
      newRelayTavernConfig(() => 'external-key'),
      TavernModelConfig(baseUrl: 'https://example.test/v1', apiKey: () async => key),
    ];
    for (final bad in badInputs) {
      await expectLater(
        client.generate(config: bad, body: body(), cancellation: ModelCancellation()).toList(),
        throwsA(isA<TavernModelException>()),
      );
    }
    expect(calls, 0);
  });
}
