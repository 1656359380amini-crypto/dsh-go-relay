import 'dart:convert';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../state/settings_state.dart';

/// Locked 24/7 Cloudflare Workers relay station base URL (CN direct custom domain).
const String kRelayOrigin = 'https://relay.creamai.top';
const String kRelayApiBaseUrl = '$kRelayOrigin/v1';
const String kRelayDefaultModel = 'deepseek-v4.1-flash-1214';
const String kRelayProviderId = 'relay_station_locked';
const String kRelayRouteId = 'relay-station';
const String kRelayApiKeyRef = 'RELAY_STATION_API_KEY';
const String kRelayAppVersion = String.fromEnvironment('DSH_APP_VERSION', defaultValue: '2.0.1');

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
        forcedModelDisplayName: (j['forcedModelDisplayName'] as String?) ?? 'DeepSeek V4.1 1214',
        alipayEnabled: (j['alipayEnabled'] as bool?) ?? true,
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
    required this.activationCode,
    required this.codeStatus,
  });

  final String orderNo;
  final String status;
  final double amountCny;
  final double creditUsd;
  final String? activationCode;
  final String codeStatus;

  bool get isPaid => status == 'PAID';
}

class RelayRedeemResult {
  const RelayRedeemResult({
    required this.creditedUsd,
    required this.balanceUsd,
    required this.destroyed,
  });

  final double creditedUsd;
  final double? balanceUsd;
  final bool destroyed;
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
  static String? _cachedDeviceId;

  static Future<String> getDeviceId() async {
    if (_cachedDeviceId != null && _cachedDeviceId!.isNotEmpty) return _cachedDeviceId!;
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString(_kDeviceIdPref);
    if (id == null || id.isEmpty) {
      final rnd = Random.secure();
      final hex = List.generate(16, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      id = 'dsh-$hex';
      await prefs.setString(_kDeviceIdPref, id);
    }
    _cachedDeviceId = id;
    return id;
  }

  static Future<String> getForcedModel() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_kForcedModelPref) ?? kRelayDefaultModel;
  }

  static Future<Map<String, String>> buildAuthHeaders(String rawKey) async {
    final deviceId = await getDeviceId();
    return {
      'Authorization': 'Bearer ${rawKey.trim()}',
      'Content-Type': 'application/json',
      'X-Client-Device-Id': deviceId,
      'X-Client-Device-Label': 'DSH-Relay-Android',
    };
  }

  /// Strictly verifies that [rawKey] belongs to this relay station and respects device limits.
  static Future<RelayAccountInfo> verifyKey(String rawKey) async {
    final clean = rawKey.trim();
    if (!clean.startsWith('sk-relay-')) {
      throw Exception('仅允许使用本中转站签发的专属 Key (sk-relay-...) 登录');
    }
    final headers = await buildAuthHeaders(clean);
    final res = await http
        .get(Uri.parse('$kRelayApiBaseUrl/auth/me'), headers: headers)
        .timeout(const Duration(seconds: 15));
    final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    if (res.statusCode != 200 || body['ok'] != true) {
      final errObj = body['error'];
      final msg = errObj is Map ? (errObj['message'] as String?) : (errObj as String?);
      throw Exception(msg ?? 'Key 校验失败 (HTTP ${res.statusCode})');
    }
    final info = RelayAccountInfo.fromJson(body);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kForcedModelPref, info.forcedModel);
    return info;
  }

  static Future<RelayAlipayOrder> createAlipayOrder(String rawKey, double amountCny) async {
    final headers = await buildAuthHeaders(rawKey);
    final res = await http
        .post(
          Uri.parse('$kRelayApiBaseUrl/pay/alipay/create'),
          headers: headers,
          body: jsonEncode({'amountCny': amountCny, 'isMobile': true}),
        )
        .timeout(const Duration(seconds: 20));
    final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    if (res.statusCode != 200 || body['ok'] != true) {
      throw Exception((body['error'] as String?) ?? '创建支付宝订单失败');
    }
    return RelayAlipayOrder(
      orderNo: body['orderNo'] as String,
      amountCny: (body['amountCny'] as num).toDouble(),
      creditUsd: (body['creditUsd'] as num).toDouble(),
      payUrl: body['payUrl'] as String,
    );
  }

  static Future<RelayAlipayOrderStatus> queryAlipayOrderStatus(String rawKey, String orderNo) async {
    final headers = await buildAuthHeaders(rawKey);
    final res = await http
        .get(Uri.parse('$kRelayApiBaseUrl/pay/alipay/status/${Uri.encodeComponent(orderNo)}'), headers: headers)
        .timeout(const Duration(seconds: 15));
    final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    if (res.statusCode != 200 || body['ok'] != true) {
      throw Exception((body['error'] as String?) ?? '查询订单失败');
    }
    return RelayAlipayOrderStatus(
      orderNo: body['orderNo'] as String,
      status: (body['status'] as String?) ?? 'PENDING',
      amountCny: (body['amountCny'] as num?)?.toDouble() ?? 0,
      creditUsd: (body['creditUsd'] as num?)?.toDouble() ?? 0,
      activationCode: body['activationCode'] as String?,
      codeStatus: (body['codeStatus'] as String?) ?? 'NONE',
    );
  }

  static Future<RelayRedeemResult> redeemActivationCode(String rawKey, String code) async {
    final headers = await buildAuthHeaders(rawKey);
    final res = await http
        .post(
          Uri.parse('$kRelayApiBaseUrl/billing/redeem'),
          headers: headers,
          body: jsonEncode({'code': code.trim()}),
        )
        .timeout(const Duration(seconds: 15));
    final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    if (res.statusCode != 200 || body['ok'] != true) {
      throw Exception((body['error'] as String?) ?? '激活码兑换失败');
    }
    return RelayRedeemResult(
      creditedUsd: (body['creditedUsd'] as num).toDouble(),
      balanceUsd: (body['balanceUsd'] as num?)?.toDouble(),
      destroyed: (body['destroyed'] as bool?) ?? true,
    );
  }

  static Future<RelayForcedUpdateInfo?> checkForcedUpdate(String rawKey, {String? abi}) async {
    final clean = rawKey.trim();
    if (clean.isEmpty) return null;
    try {
      final headers = await buildAuthHeaders(clean);
      final ver = kRelayAppVersion.split('+').first;
      final res = await http
          .get(Uri.parse('$kRelayApiBaseUrl/app/update-check?version=${Uri.encodeQueryComponent(ver)}${abi == null || abi.isEmpty ? '' : '&abi=${Uri.encodeQueryComponent(abi)}'}'), headers: headers)
          .timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) return null;
      final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      return RelayForcedUpdateInfo.tryParse(body);
    } catch (_) {
      return null;
    }
  }

  static Future<String> fetchSupportContact() async {
    try {
      final res = await http.get(Uri.parse('$kRelayApiBaseUrl/client/bootstrap')).timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return '';
      final body = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      return (body['supportContact'] as String?) ?? '';
    } catch (_) {
      return '';
    }
  }

  // === L0 Permanent Pinned Memory & On-Demand Story Summary ===

  static Future<List<String>> loadPinnedMemories() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList(_kPinnedMemoriesPref) ?? const [];
  }

  static Future<void> savePinnedMemories(List<String> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kPinnedMemoriesPref, items.where((e) => e.trim().isNotEmpty).toList());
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
  static Future<String> compressStoryMemory(String rawKey, String existingSummary, String recentExcerpt) async {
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
                'content': '【已有记忆纪要】\n${existingSummary.isEmpty ? "（无）" : existingSummary}\n\n【需要归档的剧情内容】\n$recentExcerpt',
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
    final first = choices.isNotEmpty ? choices.first as Map<String, dynamic> : const {};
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
    final pins = (parsed['pinnedMemories'] as List<dynamic>? ?? const []).map((e) => e.toString()).toList();
    final summary = (parsed['compressedSummary'] as String?) ?? '';
    await savePinnedMemories(pins);
    await saveCompressedSummary(summary);
  }
}

class RelayAccountNotifier extends Notifier<RelayAccountInfo?> {
  @override
  RelayAccountInfo? build() {
    final key = ref.watch(settingsProvider.select((s) => s.apiKey.trim()));
    if (key.isNotEmpty) {
      Future.microtask(() async {
        if (!ref.mounted) return;
        try {
          final info = await RelayService.verifyKey(key);
          if (ref.mounted) state = info;
        } catch (_) {}
      });
    }
    return null;
  }

  void setAccount(RelayAccountInfo? value) => state = value;
}

final relayStationAccountProvider = NotifierProvider<RelayAccountNotifier, RelayAccountInfo?>(
  RelayAccountNotifier.new,
);
