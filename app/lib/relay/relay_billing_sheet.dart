import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../state/settings_state.dart';
import 'relay_key_login_page.dart';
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
  final _redeemController = TextEditingController();
  final _customCnyController = TextEditingController();
  double _selectedCny = 30;
  bool _loading = false;
  String? _statusMsg;
  String? _pendingOrderNo;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _refreshAccount();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _redeemController.dispose();
    _customCnyController.dispose();
    super.dispose();
  }

  String get _apiKey => ref.read(settingsProvider).apiKey.trim();

  Future<void> _refreshAccount() async {
    if (_apiKey.isEmpty) return;
    try {
      final info = await RelayService.verifyKey(_apiKey);
      if (mounted) ref.read(relayAccountProvider.notifier).state = info;
    } catch (_) {}
  }

  Future<void> _startAlipayPayment() async {
    final customVal = double.tryParse(_customCnyController.text.trim());
    final amountCny = (customVal != null && customVal >= 1) ? customVal : _selectedCny;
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
          _statusMsg = '支付宝到账已确认！';
        });
        if (st.activationCode != null && st.activationCode!.isNotEmpty) {
          await _showMandatoryCopyActivationDialog(st.activationCode!, st.creditUsd, st.amountCny);
        } else {
          setState(() => _statusMsg = '该订单激活码已完成核销并自动销毁。');
        }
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

  /// Mandatory copy modal: user MUST tap Copy before the dialog can be dismissed.
  Future<void> _showMandatoryCopyActivationDialog(String code, double creditUsd, double amountCny) async {
    var copied = false;
    var redeeming = false;
    String? dialogTip;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => PopScope(
          canPop: copied,
          child: AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.verified_rounded, color: Colors.green),
                SizedBox(width: 8),
                Text('到账成功 · 一次性防伪激活码'),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '已核验支付宝付款 ¥${amountCny.toStringAsFixed(2)}（对应额度 \$${creditUsd.toStringAsFixed(2)}）。\n请务必先复制下方一次性防伪激活码，核销入账后系统将立即自动销毁该码！',
                  style: const TextStyle(fontSize: 13, height: 1.5),
                ),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: SelectableText(
                    code,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 14, fontWeight: FontWeight.w700),
                  ),
                ),
                if (dialogTip != null) ...[
                  const SizedBox(height: 10),
                  Text(dialogTip!, style: const TextStyle(fontSize: 12, color: Colors.green)),
                ],
              ],
            ),
            actions: [
              FilledButton.tonalIcon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: code));
                  setDialogState(() {
                    copied = true;
                    dialogTip = '已复制到剪贴板，现在可以立即核销或退出弹窗。';
                  });
                },
                icon: const Icon(Icons.copy_rounded, size: 18),
                label: Text(copied ? '已复制激活码' : '一键复制激活码（必点）'),
              ),
              FilledButton(
                onPressed: redeeming
                    ? null
                    : () async {
                        await Clipboard.setData(ClipboardData(text: code));
                        setDialogState(() {
                          copied = true;
                          redeeming = true;
                        });
                        try {
                          final res = await RelayService.redeemActivationCode(_apiKey, code);
                          await _refreshAccount();
                          if (ctx.mounted) Navigator.of(ctx).pop();
                          if (mounted) {
                            setState(
                              () => _statusMsg =
                                  '核销成功！已到账 \$${res.creditedUsd.toStringAsFixed(2)}，该激活码已在云端永久销毁。',
                            );
                          }
                        } catch (e) {
                          setDialogState(() {
                            redeeming = false;
                            dialogTip = e.toString().replaceFirst('Exception: ', '');
                          });
                        }
                      },
                child: Text(redeeming ? '核销中...' : '复制并立即核销入账'),
              ),
              TextButton(
                onPressed: copied ? () => Navigator.of(ctx).pop() : null,
                child: Text(copied ? '退出弹窗' : '请先复制'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _redeemManual() async {
    final code = _redeemController.text.trim();
    if (code.isEmpty) return;
    setState(() {
      _loading = true;
      _statusMsg = null;
    });
    try {
      final res = await RelayService.redeemActivationCode(_apiKey, code);
      _redeemController.clear();
      await _refreshAccount();
      if (!mounted) return;
      setState(
        () => _statusMsg = '兑换成功！到账 \$${res.creditedUsd.toStringAsFixed(2)}，激活码已自动销毁。',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMsg = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _logoutAndSwitchKey() async {
    // Only clears the credential; NEVER touches local chats, tavern cards, or memories.
    await ref.read(settingsProvider.notifier).setApiKey('');
    ref.read(relayAccountProvider.notifier).state = null;
    if (!mounted) return;
    Navigator.of(context).pop();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const RelayKeyLoginPage()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final acc = ref.watch(relayAccountProvider);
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
                ],
              ),
            ),
            const SizedBox(height: 16),
            const Text('支付宝实时充值（支付后自动弹出一次性防伪激活码）', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [10.0, 30.0, 50.0, 100.0].map((v) {
                final selected = _selectedCny == v && _customCnyController.text.trim().isEmpty;
                return ChoiceChip(
                  label: Text('¥${v.toInt()}'),
                  selected: selected,
                  onSelected: (_) => setState(() {
                    _selectedCny = v;
                    _customCnyController.clear();
                  }),
                );
              }).toList(),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _customCnyController,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '或输入自定义金额 (元)',
                      border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed: _loading ? null : _startAlipayPayment,
                  icon: const Icon(Icons.payment_rounded, size: 18),
                  label: const Text('支付宝支付'),
                ),
              ],
            ),
            if (_pendingOrderNo != null) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () => _checkOrderOnce(_pendingOrderNo!),
                icon: const Icon(Icons.verified_outlined, size: 18),
                label: Text('我已完成支付 · 立即核验订单 $_pendingOrderNo'),
              ),
            ],
            const SizedBox(height: 16),
            const Text('激活码核销（用后自动物理销毁）', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _redeemController,
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '粘贴 RLY-... 激活码',
                      border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.tonal(
                  onPressed: _loading ? null : _redeemManual,
                  child: const Text('立即兑换'),
                ),
              ],
            ),
            if (_statusMsg != null) ...[
              const SizedBox(height: 12),
              Text(_statusMsg!, style: TextStyle(fontSize: 12, color: theme.colorScheme.primary)),
            ],
            const Divider(height: 28),
            OutlinedButton.icon(
              onPressed: _logoutAndSwitchKey,
              icon: const Icon(Icons.swap_horiz_rounded),
              label: const Text('退出并切换 Key 登录（本地全部对话记录完整保留）'),
            ),
          ],
        ),
      ),
    );
  }
}
