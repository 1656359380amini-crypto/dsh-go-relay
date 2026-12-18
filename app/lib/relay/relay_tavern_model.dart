import 'dart:math';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:http/http.dart' as http;

import 'relay_service.dart';

TavernModelConfig newRelayTavernConfig(String Function() appKey) => TavernModelConfig(
  apiKey: () async {
    final key = appKey().trim();
    if (!RelayService.isStationKey(key)) {
      throw const TavernModelException(TavernFailure.noKey, 'no_api_key');
    }
    return key;
  },
  // The station is OpenAI-compatible. Setting deepseek:true instead selects
  // the provider's /beta route, which the station does not implement.
  baseUrl: kRelayApiBaseUrl,
  model: kRelayDefaultModel,
  deepseek: false,
);

/// The Tavern's transport selects one endpoint; retries keep the same request
/// identity so a lost response cannot cause a second station-side charge.
class RelayTavernModelClient extends TavernModelClient {
  RelayTavernModelClient({
    http.Client Function()? clientFactory,
    void Function(String)? onKeyRejected,
    super.onUsageSettled,
  }) : super(clientFactory: () => _StationOnlyHttpClient((clientFactory ?? http.Client.new)(), onKeyRejected));

  final Random _random = Random.secure();

  @override
  Stream<ModelDelta> generate({
    required TavernModelConfig config,
    required Map<String, Object?> body,
    required ModelCancellation cancellation,
    void Function(int attempt)? onRequestStarted,
  }) async* {
    cancellation.check();
    final id = List.generate(16, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final wrapped = TavernModelConfig(
      apiKey: config.apiKey,
      baseUrl: config.baseUrl,
      model: config.model,
      deepseek: false,
      thinking: config.thinking,
      headers: {...await RelayService.buildClientHeaders(), 'Idempotency-Key': 'tavern-$id'},
    );
    yield* super.generate(config: wrapped, body: body, cancellation: cancellation, onRequestStarted: onRequestStarted);
  }
}

class _StationOnlyHttpClient extends http.BaseClient {
  _StationOnlyHttpClient(this._inner, this._onKeyRejected);
  final http.Client _inner;
  final void Function(String)? _onKeyRejected;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method != 'POST' || request.url != Uri.parse('$kRelayApiBaseUrl/chat/completions')) {
      throw const TavernModelException(TavernFailure.network, 'relay_endpoint_required');
    }
    final auth = request.headers['authorization'];
    if (auth == null || !auth.startsWith('Bearer ') || !RelayService.isStationKey(auth.substring(7))) {
      throw const TavernModelException(TavernFailure.noKey, 'no_api_key');
    }
    request.followRedirects = false;
    final response = await _inner.send(request);
    if (response.statusCode == 401 || response.statusCode == 403) _onKeyRejected?.call(auth.substring(7));
    return response;
  }

  @override
  void close() => _inner.close();
}
