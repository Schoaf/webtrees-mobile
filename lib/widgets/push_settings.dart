import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/app_localizations.dart';
import '../services/push_service.dart';
import '../state/app_providers.dart';

/// "Push notifications" on the account screen: on or off for this device,
/// then which events. Only where the site has the webtrees-mobile-push
/// module; the same switches are on the site's "My account" page.
class PushSettings extends ConsumerStatefulWidget {
  const PushSettings({super.key});

  @override
  ConsumerState<PushSettings> createState() => _PushSettingsState();
}

class _PushSettingsState extends ConsumerState<PushSettings> {
  PushStatus? _status;
  bool _isBusy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final status = await PushService.instance.status(ref.read(webtreesClientProvider));
    if (mounted) setState(() => _status = status);
  }

  Future<void> _switch(bool isOn) async {
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final client = ref.read(webtreesClientProvider);
    setState(() => _isBusy = true);
    if (isOn) {
      final error = await PushService.instance.switchOn(
        client,
        deviceName: 'webtrees-mobile (${Platform.isIOS ? 'iOS' : 'Android'})',
      );
      if (error != null) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(error == PushError.permissionDenied ? l10n.pushErrorPermission : l10n.pushErrorGeneric),
          ),
        );
      }
    } else {
      await PushService.instance.switchOff(client);
    }
    await _load();
    if (mounted) setState(() => _isBusy = false);
  }

  Future<void> _setEvent(PushEvent event, bool isEnabled) async {
    final client = ref.read(webtreesClientProvider);
    setState(() => _isBusy = true);
    await PushService.instance.setEvent(client, event.type, isEnabled);
    await _load();
    if (mounted) setState(() => _isBusy = false);
  }

  Future<void> _sendTest() async {
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final isSent = await PushService.instance.sendTest(ref.read(webtreesClientProvider));
    messenger.showSnackBar(SnackBar(content: Text(isSent ? l10n.pushTestSent : l10n.pushTestFailed)));
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    if (status == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final canSwitchOn = status.isAvailable || status.isThisDeviceOn;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        SwitchListTile(
          key: const Key('pushSetting'),
          contentPadding: EdgeInsets.zero,
          title: Text(l10n.pushSettingTitle, style: const TextStyle(fontSize: 14)),
          subtitle: Text(
            status.isAvailable ? l10n.pushSettingSubtitle : l10n.pushNotAvailable,
            style: const TextStyle(fontSize: 12),
          ),
          value: status.isThisDeviceOn,
          onChanged: _isBusy || !canSwitchOn ? null : _switch,
        ),
        if (status.isThisDeviceOn) ...[
          for (final event in status.events)
            SwitchListTile(
              contentPadding: const EdgeInsets.only(left: 16),
              dense: true,
              title: Text(event.label, style: const TextStyle(fontSize: 13)),
              value: event.isEnabled,
              onChanged: _isBusy ? null : (isEnabled) => _setEvent(event, isEnabled),
            ),
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: TextButton.icon(
              onPressed: _isBusy || !status.isAvailable ? null : _sendTest,
              icon: const Icon(Icons.notifications_active_outlined, size: 16),
              label: Text(l10n.pushTestButton),
            ),
          ),
        ],
      ],
    );
  }
}
