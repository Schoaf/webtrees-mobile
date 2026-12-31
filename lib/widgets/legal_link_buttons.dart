import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_localizations.dart';
import '../state/app_providers.dart';

/// Buttons for the website's legal pages (legal notice, privacy policy ...),
/// as the server lists them in Info `legalLinks` - the app needn't know which
/// module provides them. From a server too old to say: webtrees' own privacy
/// policy, when that module is on (the behaviour before api4webtrees 1.50.0).
List<Widget> legalLinkButtons(BuildContext context, WidgetRef ref) {
  final links = ref.watch(legalLinksProvider).value;
  if (links == null) {
    if (!isModuleAvailable(ref, privacyPolicyModule)) return const [];
    return [
      _button(
        icon: Icons.privacy_tip_outlined,
        label: AppLocalizations.of(context)!.privacyPolicy,
        url: siteUrl(privacyPolicyUrl(ref), mobile: true),
      ),
    ];
  }
  final serverUrl = ref.read(serverUrlProvider);
  return [
    for (final link in links)
      _button(
        icon: link.types.contains('privacy') ? Icons.privacy_tip_outlined : Icons.gavel_outlined,
        label: link.title,
        // Pages of this webtrees in its theme for mobile devices; pages elsewhere as they are.
        url: link.url.toString().startsWith(serverUrl) ? siteUrl(link.url.toString(), mobile: true) : link.url,
      ),
  ];
}

Widget _button({required IconData icon, required String label, required Uri url}) => TextButton.icon(
  onPressed: () => launchUrl(url, mode: LaunchMode.externalApplication),
  icon: Icon(icon, size: 16),
  label: Text(label),
);
