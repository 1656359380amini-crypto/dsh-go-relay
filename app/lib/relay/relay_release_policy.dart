/// The launch actions are fed from station configuration, not fixed APK values.
class RelayRechargePackage {
  const RelayRechargePackage(this.amountCny, this.creditUsd);

  final double amountCny;
  final double creditUsd;
}

class RelayCheckoutConfig {
  const RelayCheckoutConfig({required this.alipayEnabled, required this.packages, required this.supportContact});

  factory RelayCheckoutConfig.fromJson(Map<String, dynamic> body) {
    final packages = <double, RelayRechargePackage>{};
    final items = body['rechargePackages'];
    if (items is List) {
      for (final row in items) {
        if (row is! Map) continue;
        final amount = row['amountCny'];
        final credit = row['creditUsd'];
        if (amount is! num || credit is! num || !amount.isFinite || !credit.isFinite || amount <= 0 || credit <= 0) {
          continue;
        }
        packages.putIfAbsent(amount.toDouble(), () => RelayRechargePackage(amount.toDouble(), credit.toDouble()));
      }
    }
    return RelayCheckoutConfig(
      alipayEnabled: body['alipayEnabled'] == true,
      packages: List.unmodifiable(packages.values),
      supportContact: body['supportContact'] is String ? (body['supportContact'] as String).trim() : '',
    );
  }

  final bool alipayEnabled;
  final List<RelayRechargePackage> packages;
  final String supportContact;
}

/// No custom app schemes, cleartext or credentials in a clickable update URL.
Uri? relayHttpsUri(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || !uri.hasAuthority || uri.scheme != 'https' || uri.host.isEmpty || uri.authority.contains('@')) {
    return null;
  }
  return uri;
}

Uri? relayAlipayUri(String raw) {
  final uri = relayHttpsUri(raw);
  const hosts = {'openapi.alipay.com', 'openapi-sandbox.dl.alipaydev.com'};
  if (uri == null ||
      uri.port != 443 ||
      !hosts.contains(uri.host.toLowerCase()) ||
      uri.path != '/gateway.do' ||
      !uri.hasQuery) {
    return null;
  }
  return uri;
}

/// An in-place update must be strictly newer than the running build.
bool isRelayUpgradeBuild({required int? installedCode, required int? archiveCode}) =>
    installedCode != null && archiveCode != null && archiveCode > installedCode;

enum RelayPaymentState {
  pending,
  paid,
  refunded,
  expired,
  closed,
  unknown;

  static RelayPaymentState parse(Object? raw) => switch (raw) {
    'PENDING' => pending,
    'PAID' => paid,
    'REFUNDED' => refunded,
    'EXPIRED' => expired,
    'CLOSED' || 'FAILED' || 'CANCELLED' => closed,
    _ => unknown,
  };

  bool get isTerminal => this != pending && this != unknown;
}
