import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../state/balance_state.dart';
import '../state/settings_state.dart';
import 'relay_release_policy.dart';
import 'relay_service.dart';

Future<void> showRelayBillingSheet(BuildContext context) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => const _RelayBillingSheet(),
    );

class _RelayBillingSheet extends ConsumerStatefulWidget {
  const _RelayBillingSheet();

  @override
  ConsumerState<_RelayBillingSheet> createState() => _RelayBillingSheetState();
}

class _RelayBillingSheetState extends ConsumerState<_RelayBillingSheet> {
  RelayCheckoutConfig? _config;
  double? _selectedCny;
  bool _refreshing = false;
  bool _creating = false;
  bool _checking = false;
  bool _checkoutUnavailable = false;
  String? _status;
  String? _orderNo;
  Uri? _paymentUri;
  Timer? _poll;
  AppLifecycleListener? _lifecycle;
  int _remainingPolls = 0;
  bool _foreground = true;

  String get _key => ref.read(settingsProvider).apiKey.trim();
  RelayAccountInfo? get _account => ref.read(relayStationAccountProvider);

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        _foreground = true;
        if (_orderNo != null) _startPolling();
        unawaited(_refresh());
      },
      onPause: () {
        _foreground = false;
        _poll?.cancel();
      },
    );
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }

  String? _pendingPref(RelayAccountInfo? account) =>
      account == null || account.userId <= 0
      ? null
      : 'relay_checkout_pending_${account.userId}';

  Future<void> _rememberOrder(String? pref, String? order) async {
    if (pref == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (order == null) {
        await prefs.remove(pref);
      } else {
        // No Key, personal data or signed payment URL is stored with the order.
        await prefs.setString(pref, order);
      }
    } catch (_) {
      // Server orders remain available in the account even if this device can't save a shortcut.
    }
  }

  Future<void> _refresh() async {
    if (_refreshing || !mounted) return;
    final key = _key;
    if (key.isEmpty) return;
    setState(() => _refreshing = true);
    try {
      final account = await RelayService.verifyKey(key);
      if (!mounted || key != _key) return;
      ref.read(relayStationAccountProvider.notifier).setAccount(account);
      ref.read(balanceProvider.notifier).acceptRelayAccount(key, account);
      if (_status == '已核实到账，正在刷新余额。') setState(() => _status = '已核实到账，余额已刷新。');
      if (_orderNo == null && !_creating && !_checking) {
        final pref = _pendingPref(account);
        if (pref != null) {
          try {
            final last = (await SharedPreferences.getInstance()).getString(
              pref,
            );
            if (!mounted || key != _key) return;
            if (_orderNo == null &&
                !_creating &&
                !_checking &&
                last != null &&
                last.isNotEmpty) {
              setState(() => _orderNo = last);
              _startPolling();
            }
          } catch (_) {}
        }
      }
      final config = await RelayService.fetchCheckoutConfig();
      if (!mounted || key != _key) return;
      setState(() {
        _config = config;
        _checkoutUnavailable = false;
        if (!config.packages.any((p) => p.amountCny == _selectedCny))
          _selectedCny = config.packages.firstOrNull?.amountCny;
      });
    } catch (_) {
      if (mounted && key == _key) setState(() => _checkoutUnavailable = true);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  bool _canCreate(RelayAccountInfo? account, RelayCheckoutConfig? config) =>
      account?.alipayEnabled == true &&
      config?.alipayEnabled == true &&
      config!.packages.any((p) => p.amountCny == _selectedCny) &&
      !_checkoutUnavailable &&
      !_refreshing &&
      !_creating &&
      _orderNo == null;

  Future<void> _createOrder() async {
    final config = _config;
    final account = _account;
    if (!_canCreate(account, config)) return;
    final key = _key;
    final amount = _selectedCny!;
    final pref = _pendingPref(account);
    setState(() {
      _creating = true;
      _status = null;
    });
    try {
      final reply = await RelayService.createAlipayOrder(key, amount);
      if (!mounted || key != _key) return;
      final url = relayAlipayUri(reply.payUrl);
      setState(() {
        _orderNo = reply.orderNo;
        _paymentUri = url;
        _status = url == null
            ? '订单已创建，但支付链接无效。不要重复下单，请先查订单。'
            : '已创建订单，付款后回到这里核验。';
      });
      await _rememberOrder(pref, reply.orderNo);
      if (!mounted || key != _key || _orderNo != reply.orderNo) return;
      _startPolling();
      if (url != null) await _openPayment(url);
    } catch (e) {
      if (mounted && key == _key)
        setState(() => _status = _message(e, '暂时无法创建订单，请先查网站订单再重试。'));
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _openPayment(Uri url) async {
    try {
      if (await launchUrl(url, mode: LaunchMode.externalApplication)) return;
    } catch (_) {}
    if (mounted && _orderNo != null)
      setState(() => _status = '没能打开支付宝。可以重开同一笔订单，不用再下单。');
  }

  void _startPolling() {
    if (!_foreground) return;
    _poll?.cancel();
    _remainingPolls = 20;
    unawaited(_checkOrder(silent: true));
    _poll = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (!_foreground || _orderNo == null || _remainingPolls == 0) {
        timer.cancel();
        return;
      }
      if (_checking) return;
      _remainingPolls--;
      unawaited(_checkOrder(silent: true));
    });
  }

  Future<void> _checkOrder({bool silent = false}) async {
    final order = _orderNo;
    if (_checking || order == null || _key.isEmpty) return;
    final key = _key;
    final pref = _pendingPref(_account);
    setState(() => _checking = true);
    try {
      final reply = await RelayService.queryAlipayOrderStatus(key, order);
      if (!mounted || key != _key || _orderNo != order) return;
      final state = reply.paymentState;
      if (state.isTerminal) {
        _poll?.cancel();
        setState(() {
          _orderNo = null;
          _paymentUri = null;
          _status = switch (state) {
            RelayPaymentState.paid => '已核实到账，正在刷新余额。',
            RelayPaymentState.refunded => '这笔订单已退款。',
            RelayPaymentState.expired => '订单已过期，未确认到账。',
            _ => '这笔订单已关闭，未确认到账。',
          };
        });
        await _rememberOrder(pref, null);
        if (mounted && key == _key && state == RelayPaymentState.paid)
          await _refresh();
      } else if (!silent) {
        setState(
          () => _status = state == RelayPaymentState.pending
              ? '还未确认到账，请稍后再查这笔订单。'
              : '暂时无法确认订单状态，请稍后再查。',
        );
      }
    } catch (e) {
      if (!silent && mounted && key == _key && _orderNo == order) {
        setState(() => _status = _message(e, '查不到订单状态，请联网后重试。'));
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  static String _message(Object e, String fallback) {
    final text = e.toString();
    return text.startsWith('Exception: ')
        ? text.substring('Exception: '.length)
        : fallback;
  }

  Future<void> _switchKey() async {
    ref.read(relayStationAccountProvider.notifier).setAccount(null);
    await ref.read(settingsProvider.notifier).setApiKey('');
  }

  String _cny(double v) =>
      v == v.truncateToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

  @override
  Widget build(BuildContext context) {
    final account = ref.watch(relayStationAccountProvider);
    final config = _config;
    final selected = config?.packages
        .where((p) => p.amountCny == _selectedCny)
        .firstOrNull;
    final checkout =
        account?.alipayEnabled == true &&
        config?.alipayEnabled == true &&
        !_checkoutUnavailable;
    final theme = Theme.of(context);
    final period = account?.period ?? '';
    final next = account?.nextSwitchAtMs;
    final nextBeijing = next == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            next,
            isUtc: true,
          ).add(const Duration(hours: 8));
    final nextTime = nextBeijing == null
        ? ''
        : ' · 下次切换 ${nextBeijing.hour.toString().padLeft(2, '0')}:${nextBeijing.minute.toString().padLeft(2, '0')}（北京时间）';
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        16,
        20,
        MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('账户与充值', style: theme.textTheme.titleLarge),
                ),
                IconButton(
                  tooltip: '刷新账户',
                  onPressed: _refreshing ? null : _refresh,
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
            if (_refreshing) const LinearProgressIndicator(),
            const SizedBox(height: 8),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      account?.accountEmailMasked ?? '账户暂未刷新',
                      style: theme.textTheme.labelLarge,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      account == null
                          ? '余额未读取'
                          : '余额  \$${account.balanceUsd.toStringAsFixed(4)}',
                      style: theme.textTheme.headlineSmall,
                    ),
                    if (account != null) ...[
                      Text(
                        '${account.forcedModelDisplayName} · 绑定设备 ${account.boundDevices}/${account.maxDevices}',
                      ),
                      if (period == 'peak' || period == 'offpeak')
                        Text('${period == 'peak' ? '峰时' : '低谷'}$nextTime'),
                      if (account.estimatedTurnsPeak != null ||
                          account.estimatedTurnsOffpeak != null)
                        Text(
                          '预计可聊 ${account.estimatedTurnsPeak ?? '—'} 轮（峰）／${account.estimatedTurnsOffpeak ?? '—'} 轮（谷）',
                        ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            if (_orderNo != null) ...[
              Text('待核验订单：$_orderNo', style: theme.textTheme.titleSmall),
              if (_paymentUri case final uri?)
                TextButton(
                  onPressed: _creating ? null : () => _openPayment(uri),
                  child: const Text('重新打开同一笔支付'),
                ),
              OutlinedButton(
                onPressed: _checking ? null : _checkOrder,
                child: const Text('查询到账'),
              ),
            ] else if (checkout && config!.packages.isNotEmpty) ...[
              Text('充值档位', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final pkg in config.packages)
                    ChoiceChip(
                      label: Text('¥${_cny(pkg.amountCny)}'),
                      selected: pkg.amountCny == _selectedCny,
                      onSelected: _creating
                          ? null
                          : (_) => setState(() => _selectedCny = pkg.amountCny),
                    ),
                ],
              ),
              if (selected != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    '预计到账  \$${selected.creditUsd.toStringAsFixed(4)}',
                  ),
                ),
              FilledButton(
                onPressed: _canCreate(account, config) ? _createOrder : null,
                child: const Text('用支付宝充值'),
              ),
            ] else if (!_refreshing)
              Text(_checkoutUnavailable ? '暂时无法读取充值配置，联网后再刷新。' : '当前未开放客户端充值。'),
            if (_status != null) ...[
              const SizedBox(height: 8),
              Semantics(liveRegion: true, child: Text(_status!)),
            ],
            if (config?.supportContact.isNotEmpty == true) ...[
              const SizedBox(height: 10),
              Text(
                '客服：${config!.supportContact}',
                style: theme.textTheme.bodySmall,
              ),
            ],
            const Divider(height: 28),
            TextButton(
              onPressed: _creating ? null : _switchKey,
              child: const Text('退出并切换 Key'),
            ),
          ],
        ),
      ),
    );
  }
}
