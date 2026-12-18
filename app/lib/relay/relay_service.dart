import 'dart:convert';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../state/settings_state.dart';
import 'relay_release_policy.dart';

/// Locked 24/7 Cloudflare Workers relay station base URL (CN direct custom domain).
const String kRelayOrigin = 'https://relay.creamai.top';
const String kRelayApiBaseUrl = '$kRelayOrigin/v1';
const String kRelayDefaultModel = 'deepseek-v4.1-flash-1214';
const String kRelayProviderId = 'relay_station_locked';
const String kRelayRouteId = 'relay-station';
const String kRelayApiKeyRef = 'RELAY_STATION_API_KEY';
const String kRelayAppVersion = String.fromEnvironment(
  'DSH_APP_VERSION',
  defaultValue: '2.0.1',
);

const String _kDeviceIdPref = 'relay_client_device_id';
const String _kForcedModelPref = 'relay_forced_model';
const String _kPinnedMemoriesPref = 'relay_pinned_memories_v1';
const String _kCompressedSummaryPref = 'relay_compressed_summary_v1';

class RelayAccountInfo {
  const RelayAccountInfo({
    required this.userId,
    required this.accountEmailMasked,
    required this.tokenId,
    required this.tokenName,
    required this.keyPrefix,
    required this.balanceUsd,
    required this.totalUsedUsd,
    required this.tokenUsedUsd,
    required this.tokenQuotaUsd,
    required this.maxDevices,
    required this.boundDevices,
    required this.forcedModel,
    required this.forcedModelDisplayName,
    required this.alipayEnabled,
    this.period = '',
    this.nextSwitchAtMs,
    this.estimatedTurnsPeak,
    this.estimatedTurnsOffpeak,
  });

  final int userId;
  final String accountEmailMasked;
  final int tokenId;
  final String tokenName;
  final String keyPrefix;
  final double balanceUsd;
  final double totalUsedUsd;
  final double tokenUsedUsd;
  final double? tokenQuotaUsd;
  final int maxDevices;
  final int boundDevices;
  final String forcedModel;
  final String forcedModelDisplayName;
  final bool alipayEnabled;

  /// M6 / REQ-16：峰谷时段与预计可聊轮数（/v1/auth/me 带回，缺省为空）
  final String period; // 'peak' | 'offpeak' | ''
  final int? nextSwitchAtMs;
  final int? estimatedTurnsPeak;
  final int? estimatedTurnsOffpeak;

  factory RelayAccountInfo.fromJson(Map<String, dynamic> j) => RelayAccountInfo(
    userId: (j['userId'] as num?)?.toInt() ?? 0,
    accountEmailMasked: (j['accountEmailMasked'] as String?) ?? '',
    tokenId: (j['tokenId'] as num?)?.toInt() ?? 0,
    tokenName: (j['tokenName'] as String?) ?? '专属 Key',
    keyPrefix: (j['keyPrefix'] as String?) ?? '',
    balanceUsd: (j['balanceUsd'] as num?)?.toDouble() ?? 0,
    totalUsedUsd: (j['totalUsedUsd'] as num?)?.toDouble() ?? 0,
    tokenUsedUsd: (j['tokenUsedUsd'] as num?)?.toDouble() ?? 0,
    tokenQuotaUsd: (j['tokenQuotaUsd'] as num?)?.toDouble(),
    maxDevices: (j['maxDevices'] as num?)?.toInt() ?? 3,
    boundDevices: (j['boundDevices'] as num?)?.toInt() ?? 1,
    forcedModel: (j['forcedModel'] as String?) ?? kRelayDefaultModel,
    forcedModelDisplayName:
        (j['forcedModelDisplayName'] as String?) ?? 'DeepSeek V4.1 1214',
    alipayEnabled: j['alipayEnabled'] == true,
    period: (j['period'] as String?) ?? '',
    nextSwitchAtMs: (j['nextSwitchAtMs'] as num?)?.toInt(),
    estimatedTurnsPeak: (j['estimatedTurnsPeak'] as num?)?.toInt(),
    estimatedTurnsOffpeak: (j['estimatedTurnsOffpeak'] as num?)?.toInt(),
  );
}

class RelayAlipayOrder {
  const RelayAlipayOrder({
    required this.orderNo,
    required this.amountCny,
    required this.creditUsd,
    required this.payUrl,
  });

  final String orderNo;
  final double amountCny;
  final double creditUsd;
  final String payUrl;
}

class RelayAlipayOrderStatus {
  const RelayAlipayOrderStatus({
    required this.orderNo,
    required this.status,
    required this.amountCny,
    required this.creditUsd,
  });

  final String orderNo;
  final String status;
  final double amountCny;
  final double creditUsd;
  RelayPaymentState get paymentState => RelayPaymentState.parse(status);
}

class RelayForcedUpdateInfo {
  const RelayForcedUpdateInfo({
    required this.hasUpdate,
    required this.forceUpdate,
    required this.latestVersion,
    required this.changelog,
    required this.downloadUrl,
    this.backupUrl = '',
    this.sha256 = '',
    this.sizeBytes,
    this.minVersion = '',
  });

  final bool hasUpdate;
  final bool forceUpdate;
  final String latestVersion;
  final String changelog;

  /// Direct APK link (served by our own site / CDN). Never a netdisk page.
  final String downloadUrl;

  /// Backup link (e.g. a netdisk page). Opened in the browser only; never used for the in-app download.
  final String backupUrl;

  /// Lowercase/any-case hex SHA-256 of the APK at [downloadUrl]. Empty when the server did not send one.
  final String sha256;
  final int? sizeBytes;
  final String minVersion;

  Uri? get downloadUri => relayHttpsUri(downloadUrl);
  Uri? get backupUri => relayHttpsUri(backupUrl);
  bool get hasDownloadOption =>
      (downloadUri != null &&
          RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(sha256.trim())) ||
      backupUri != null;

  /// Parses the `/v1/app/update-check` body; null when there is nothing to offer.
  static RelayForcedUpdateInfo? tryParse(Map<String, dynamic> body) {
    if (body['ok'] != true || body['hasUpdate'] != true) return null;
    return RelayForcedUpdateInfo(
      hasUpdate: true,
      forceUpdate: (body['forceUpdate'] as bool?) ?? true,
      latestVersion: (body['latestVersion'] as String?) ?? '',
      changelog: (body['changelog'] as String?) ?? '',
      downloadUrl: (body['downloadUrl'] as String?) ?? '',
      backupUrl: (body['backupUrl'] as String?) ?? '',
      sha256: (body['sha256'] as String?) ?? '',
      sizeBytes: (body['sizeBytes'] as num?)?.toInt(),
      minVersion: (body['minVersion'] as String?) ?? '',
    );
  }
}

class RelayService {
  static Future<String>? _deviceId;

  static Future<String> getDeviceId() => _deviceId ??= _loadDeviceId()
      .catchError((Object error, StackTrace trace) {
        _deviceId = null;
        Error.throwWithStackTrace(error, trace);
      });

  static Future<String> _loadDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString(_kDeviceIdPref);
    if (id == null || id.isEmpty) {
      final rnd = Random.secure();
      final hex = List.generate(
        16,
        (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      id = 'dsh-$hex';
      await prefs.setString(_kDeviceIdPref, id);
    }
    return id;
  }

  static Future<String> getForcedModel() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_kForcedModelPref) ?? kRelayDefaultModel;
  }

  static Future<Map<String, String>> buildClientHeaders() async => {
    'X-Client-Device-Id': await getDeviceId(),
    'X-Client-Device-Label': 'DSH-Relay-Android',
  };

  static Future<Map<String, String>> buildAuthHeaders(String rawKey) async => {
    'Authorization': 'Bearer ${rawKey.trim()}',
    'Content-Type': 'application/json',
    ...await buildClientHeaders(),
  };

  static Future<http.Response> _request(
    String method,
    String path, {
    Map<String, String> query = const {},
    String? key,
    Map<String, Object>? data,
    Duration timeout = const Duration(seconds: 15),
    http.Client? transport,
  }) async {
    final uri = Uri.parse('$kRelayApiBaseUrl$path')
        .replace(queryParameters: query.isEmpty ? null : query);
    final client = transport ?? http.Client();
    try {
      final req = http.Request(method, uri)..followRedirects = false;
      if (key != null) req.headers.addAll(await buildAuthHeaders(key));
      if (data != null) {
        req.headers['Content-Type'] = 'application/json';
        req.body = jsonEncode(data);
      }
      return await client
          .send(req)
          .then(http.Response.fromStream)
          .timeout(timeout);
    } finally {
      if (transport == null) client.close();
    }
  }

  static Map<String, dynamic> _body(http.Response res, String fallback) {
    Map<String, dynamic>? body;
    try {
      final value = jsonDecode(utf8.decode(res.bodyBytes));
      if (value is Map<String, dynamic>) body = value;
    } on FormatException {
      // A CDN or proxy may answer with a non-JSON error page.
    }
    if (res.statusCode == 200 && body != null && body['ok'] == true)
      return body;
    final raw = body?['error'];
    final detail = raw is Map ? raw['message'] : raw;
    throw Exception(
      detail is String && detail.trim().isNotEmpty
          ? detail
          : '$fallback (HTTP ${res.statusCode})',
    );
  }

  /// This verifies the key type with the station; only the station authorizes it.
  static Future<RelayAccountInfo> verifyKey(
    String rawKey, {
    http.Client? transport,
  }) async {
    final clean = rawKey.trim();
    if (!RegExp(r'^sk-relay-[0-9a-fA-F]{48}$').hasMatch(clean)) {
      throw Exception('请输入中转站签发的客户端 Key (sk-relay-...)');
    }
    final res = await _request(
      'GET',
      '/auth/me',
      key: clean,
      transport: transport,
    );
    final info = RelayAccountInfo.fromJson(_body(res, 'Key 校验失败'));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kForcedModelPref, info.forcedModel);
    return info;
  }

  static Future<RelayAlipayOrder> createAlipayOrder(
    String rawKey,
    double amountCny, {
    http.Client? transport,
  }) async {
    final body = _body(
      await _request(
        'POST',
        '/pay/alipay/create',
        key: rawKey,
        data: {'amountCny': amountCny, 'isMobile': true},
        timeout: const Duration(seconds: 20),
        transport: transport,
      ),
      '创建支付宝订单失败',
    );
    return RelayAlipayOrder(
      orderNo: body['orderNo'] as String,
      amountCny: (body['amountCny'] as num).toDouble(),
      creditUsd: (body['creditUsd'] as num).toDouble(),
      payUrl: body['payUrl'] as String,
    );
  }

  static Future<RelayAlipayOrderStatus> queryAlipayOrderStatus(
    String rawKey,
    String orderNo, {
    http.Client? transport,
  }) async {
    final body = _body(
      await _request(
        'GET',
        '/pay/alipay/status/${Uri.encodeComponent(orderNo)}',
        key: rawKey,
        transport: transport,
      ),
      '查询订单失败',
    );
    if (body['orderNo'] != orderNo) throw Exception('返回的订单号不一致，请稍后查询。');
    return RelayAlipayOrderStatus(
      orderNo: orderNo,
      status: (body['status'] as String?) ?? '',
      amountCny: (body['amountCny'] as num?)?.toDouble() ?? 0,
      creditUsd: (body['creditUsd'] as num?)?.toDouble() ?? 0,
    );
  }

  static Future<RelayCheckoutConfig> fetchCheckoutConfig({
    http.Client? transport,
  }) async => RelayCheckoutConfig.fromJson(
    _body(
      await _request('GET', '/client/bootstrap', transport: transport),
      '充值设置暂不可用',
    ),
  );

  static Future<RelayForcedUpdateInfo?> checkForcedUpdate(
    String rawKey, {
    String? abi,
    String? installedVersion,
  }) async {
    final clean = rawKey.trim();
    if (clean.isEmpty) return null;
    try {
      final actual = installedVersion?.trim();
      final ver =
          (actual != null && actual.isNotEmpty ? actual : kRelayAppVersion)
              .split('+')
              .first;
      final res = await _request(
        'GET',
        '/app/update-check',
        key: clean,
        query: {'version': ver, if (abi != null && abi.isNotEmpty) 'abi': abi},
        timeout: const Duration(seconds: 12),
      );
      if (res.statusCode != 200) return null;
      return RelayForcedUpdateInfo.tryParse(_body(res, '版本检查失败'));
    } catch (_) {
      return null;
    }
  }

  // === L0 Permanent Pinned Memory & On-Demand Story Summary ===

  static Future<List<String>> loadPinnedMemories() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList(_kPinnedMemoriesPref) ?? const [];
  }

  static Future<void> savePinnedMemories(List<String> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _kPinnedMemoriesPref,
      items.where((e) => e.trim().isNotEmpty).toList(),
    );
  }

  static Future<String> loadCompressedSummary() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_kCompressedSummaryPref) ?? '';
  }

  static Future<void> saveCompressedSummary(String summary) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCompressedSummaryPref, summary.trim());
  }

  /// Generates a structured story memory summary via the relay model on demand
  /// (never truncates active conversation history unless the user explicitly asks).
  static Future<String> compressStoryMemory(
    String rawKey,
    String existingSummary,
    String recentExcerpt,
  ) async {
    final headers = await buildAuthHeaders(rawKey);
    final model = await getForcedModel();
    final res = await http
        .post(
          Uri.parse('$kRelayApiBaseUrl/chat/completions'),
          headers: headers,
          body: jsonEncode({
            'model': model,
            'stream': false,
            'max_tokens': 800,
            'messages': [
              {
                'role': 'system',
                'content': '你是专业长篇小说记忆归档助手。请将已有剧情纪要与新增对话合并压缩成清晰的结构化中文记忆备忘，保留：人物称呼、关系进展、核心事件时间线、关键承诺、情感与亲密里程碑、未完伏笔。只输出整理后的记忆正文。',
              },
              {
                'role': 'user',
                'content':
                    '【已有记忆纪要】\n${existingSummary.isEmpty ? "（无）" : existingSummary}\n\n【需要归档的剧情内容】\n$recentExcerpt',
              },
            ],
          }),
        )
        .timeout(const Duration(seconds: 45));
    final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    if (res.statusCode != 200) {
      throw Exception('记忆压缩请求失败 (HTTP ${res.statusCode})');
    }
    final choices = body['choices'] as List<dynamic>? ?? const [];
    final first = choices.isNotEmpty
        ? choices.first as Map<String, dynamic>
        : const {};
    final msg = first['message'] as Map<String, dynamic>? ?? const {};
    final text = (msg['content'] as String?)?.trim() ?? '';
    if (text.isEmpty) throw Exception('未生成有效记忆摘要');
    await saveCompressedSummary(text);
    return text;
  }

  static Future<String> exportMemoryBackupJson() async {
    final pins = await loadPinnedMemories();
    final summary = await loadCompressedSummary();
    return const JsonEncoder.withIndent('  ').convert({
      'format': 'dsh_relay_memory_backup_v1',
      'exportedAt': DateTime.now().toIso8601String(),
      'pinnedMemories': pins,
      'compressedSummary': summary,
    });
  }

  static Future<void> importMemoryBackupJson(String rawJson) async {
    final parsed = jsonDecode(rawJson) as Map<String, dynamic>;
    final pins = (parsed['pinnedMemories'] as List<dynamic>? ?? const [])
        .map((e) => e.toString())
        .toList();
    final summary = (parsed['compressedSummary'] as String?) ?? '';
    await savePinnedMemories(pins);
    await saveCompressedSummary(summary);
  }
}

class RelayAccountNotifier extends Notifier<RelayAccountInfo?> {
  int _refreshEpoch = 0;
  @override
  RelayAccountInfo? build() {
    final key = ref.watch(settingsProvider.select((s) => s.apiKey.trim()));
    final epoch = ++_refreshEpoch;
    if (key.isNotEmpty) {
      Future.microtask(() async {
        if (!ref.mounted) return;
        try {
          final info = await RelayService.verifyKey(key);
          if (ref.mounted &&
              epoch == _refreshEpoch &&
              ref.read(settingsProvider).apiKey.trim() == key) {
            state = info;
          }
        } catch (_) {}
      });
    }
    return null;
  }

  void setAccount(RelayAccountInfo? value) {
    _refreshEpoch++;
    state = value;
  }
}

final relayStationAccountProvider =
    NotifierProvider<RelayAccountNotifier, RelayAccountInfo?>(
      RelayAccountNotifier.new,
    );
