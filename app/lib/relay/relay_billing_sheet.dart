import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../state/settings_state.dart';
import 'relay_service.dart';

Future<void> showRelayBillingSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (_) => const _RelayBillingSheet(),
  );
}

class _RelayBillingSheet extends ConsumerStatefulWidget {
  const _RelayBillingSheet();

  @override
  ConsumerState<_RelayBillingSheet> createState() => _RelayBillingSheetState();
}

class _RelayBillingSheetState extends ConsumerState<_RelayBillingSheet> {
  double _selectedCny = 20;
  String _supportContact = '';
  bool _loading = false;
  String? _statusMsg;
  String? _pendingOrderNo;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _refreshAccount();
    RelayService.fetchSupportContact().then((c) {
      if (mounted) setState(() => _supportContact = c);
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  String get _apiKey => ref.read(settingsProvider).apiKey.trim();

  Future<void> _refreshAccount() async {
    if (_apiKey.isEmpty) return;
    try {
      final info = await RelayService.verifyKey(_apiKey);
      if (mounted) ref.read(relayStationAccountProvider.notifier).setAccount(info);
    } catch (_) {}
  }

  Future<void> _startAlipayPayment() async {
    final amountCny = _selectedCny;
    setState(() {
      _loading = true;
      _statusMsg = null;
    });
    try {
      final order = await RelayService.createAlipayOrder(_apiKey, amountCny);
      if (!mounted) return;
      setState(() {
        _pendingOrderNo = order.orderNo;
        _statusMsg = '已创建订单 ${order.orderNo}（¥${order.amountCny.toStringAsFixed(2)}），正在跳转支付宝...';
      });
      await launchUrl(Uri.parse(order.payUrl), mode: LaunchMode.externalApplication);
      _startPolling(order.orderNo);
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMsg = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _startPolling(String orderNo) {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) => _checkOrderOnce(orderNo, silent: true));
  }

  Future<void> _checkOrderOnce(String orderNo, {bool silent = false}) async {
    try {
      final st = await RelayService.queryAlipayOrderStatus(_apiKey, orderNo);
      if (!mounted) return;
      if (st.isPaid) {
        _pollTimer?.cancel();
        setState(() {
          _pendingOrderNo = null;
          _statusMsg = '支付宝到账已确认，已自动充值到余额。';
        });
        await _refreshAccount();
      } else if (!silent) {
        setState(() => _statusMsg = '订单 $orderNo 尚未检测到到账，完成支付宝付款后请稍候再点核验。');
      }
    } catch (e) {
      if (!silent && mounted) {
        setState(() => _statusMsg = e.toString().replaceFirst('Exception: ', ''));
      }
    }
  }

  Future<void> _logoutAndSwitchKey() async {
    // Only clears the credential; NEVER touches local chats, tavern cards, or memories.
    // RootGate listens to hasApiKey -> false, switches to OnboardingStep.apiKey,
    // and pops all routes above it back to the single mandatory RelayKeyLoginPage.
    ref.read(relayStationAccountProvider.notifier).setAccount(null);
    await ref.read(settingsProvider.notifier).setApiKey('');
  }

  @override
  Widget build(BuildContext context) {
    final acc = ref.watch(relayStationAccountProvider);
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.of(context).viewInsets.bottom + 24),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('账户余额与支付宝充值', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                IconButton(onPressed: _refreshAccount, icon: const Icon(Icons.refresh_rounded)),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('当前账户：${acc?.accountEmailMasked ?? "已验证专属 Key"}  (${acc?.tokenName ?? ""})',
                      style: const TextStyle(fontSize: 12)),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text('当前余额：\$${(acc?.balanceUsd ?? 0).toStringAsFixed(4)}',
                          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                      Text('已用 \$${(acc?.tokenUsedUsd ?? 0).toStringAsFixed(4)}',
                          style: TextStyle(fontSize: 12, color: theme.colorScheme.outline)),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '锁定模型：${acc?.forcedModelDisplayName ?? kRelayDefaultModel} · 绑定设备 ${acc?.boundDevices ?? 1}/${acc?.maxDevices ?? 3}',
                    style: TextStyle(fontSize: 11, color: theme.colorScheme.outline),
                  ),
                  if (acc != null && acc.period.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      '当前${acc.period == 'peak' ? '峰时（双倍价）' : '低谷价'} · 预计可聊 ${acc.estimatedTurnsPeak ?? '-'} 轮（峰） / ${acc.estimatedTurnsOffpeak ?? '-'} 轮（谷）',
                      style: TextStyle(fontSize: 11, color: theme.colorScheme.outline),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            if (_supportContact.isNotEmpty) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text('售后客服提醒：$_supportContact', style: const TextStyle(fontSize: 12)),
              ),
              const SizedBox(height: 12),
            ],
            const Text('支付宝实时充值', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [5.0, 10.0, 20.0, 50.0, 100.0].map((v) {
                final selected = _selectedCny == v;
                return ChoiceChip(
                  label: Text('¥${v.toInt()}'),
                  selected: selected,
                  onSelected: (_) => setState(() => _selectedCny = v),
                );
              }).toList(),
            ),
            const SizedBox(height: 10),
            FilledButton.icon(
              onPressed: _loading ? null : _startAlipayPayment,
              icon: const Icon(Icons.payment_rounded, size: 18),
              label: Text('支付宝支付 ¥${_selectedCny.toInt()}'),
            ),
            if (_pendingOrderNo != null) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () => _checkOrderOnce(_pendingOrderNo!),
                icon: const Icon(Icons.verified_outlined, size: 18),
                label: Text('我已完成支付 · 立即核验订单 $_pendingOrderNo'),
              ),
            ],
            if (_statusMsg != null) ...[
              const SizedBox(height: 12),
              Text(_statusMsg!, style: TextStyle(fontSize: 12, color: theme.colorScheme.primary)),
            ],
            const Divider(height: 28),
            OutlinedButton.icon(
              onPressed: _logoutAndSwitchKey,
              icon: const Icon(Icons.swap_horiz_rounded),
              label: const Text('退出并切换 Key 登录'),
            ),
          ],
        ),
      ),
    );
  }
}
