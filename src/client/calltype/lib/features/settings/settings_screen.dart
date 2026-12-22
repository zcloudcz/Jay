import '../../core/app_version.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../core/network/webrtc_manager.dart';
import '../../l10n/l10n.dart';
import '../devices/devices_screen.dart' show LinkWebTile;
import '../privacy/legal_links.dart';

/// Main settings screen with navigation to sub-settings.
///
/// Organized into sections:
///   - Security: App Lock (PIN + biometrics)
///   - Account: Registration, login, multi-device
///   - Data: Cloud backup
///   - Identity: Contact invite and QR code
///   - About: Version info
///
/// Each row navigates to a dedicated sub-screen. The settings screen itself
/// has no state — it's purely a navigation hub.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsTitle)),
      body: ListView(
        children: [
          // Link UX A2: the phone's entry into linking, first so it is found.
          const LinkWebTile(),

          // -- Security section ------------------------------------------------
          _SettingsTile(
            icon: Icons.lock_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsAppLock,
            subtitle: l10n.settingsAppLockSubtitle,
            onTap: () => context.push('/settings/lock'),
          ),

          // -- Notifications ----------------------------------------------------
          _SettingsTile(
            icon: Icons.notifications_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsNotifications,
            subtitle: l10n.settingsNotificationsSubtitle,
            onTap: () => context.push('/settings/notifications'),
          ),

          _SettingsTile(
            icon: Icons.download_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsMedia,
            subtitle: '${l10n.mediaKindImage} · ${l10n.mediaKindVoice}',
            onTap: () => context.push('/settings/media'),
          ),

          // -- Account section ------------------------------------------------
          _SettingsTile(
            icon: Icons.person_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsAccount,
            subtitle: l10n.settingsAccountSubtitle,
            onTap: () => context.push('/settings/account'),
          ),

          // -- Privacy (spec 2026-11-14-go-live A4) ---------------------------
          _SettingsTile(
            icon: Icons.privacy_tip_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsPrivacy,
            subtitle: l10n.settingsPrivacySubtitle,
            onTap: () => context.push('/settings/privacy'),
          ),

          // -- Data section ---------------------------------------------------
          _SettingsTile(
            icon: Icons.cloud_upload_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsBackup,
            subtitle: l10n.settingsBackupSubtitle,
            onTap: () => context.push('/settings/backup'),
          ),

          // -- Devices section ------------------------------------------------
          _SettingsTile(
            icon: Icons.devices_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsIdentity,
            subtitle: l10n.settingsIdentitySubtitle,
            onTap: () => context.push('/settings/identity'),
          ),
          _SettingsTile(
            icon: Icons.phonelink_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsDevices,
            subtitle: l10n.settingsDevicesSubtitle,
            onTap: () => context.push('/settings/devices'),
          ),

          // -- Bots (spec 2026-11-09-bot-factory) ----------------------------
          _SettingsTile(
            icon: Icons.smart_toy_outlined,
            iconColor: colorScheme.primary,
            title: l10n.botsTitle,
            subtitle: l10n.botsSubtitle,
            onTap: () => context.push('/settings/bots'),
          ),

          // -- Channels section -----------------------------------------------
          // Blocking a channel is local to this device, so the only place
          // to undo it has to be reachable without the (blocked) channel.
          _SettingsTile(
            icon: Icons.block_rounded,
            iconColor: colorScheme.primary,
            title: l10n.settingsBlockedChannels,
            subtitle: l10n.settingsBlockedChannelsSubtitle,
            onTap: () => context.push('/channels/blocked'),
          ),

          // -- Business mode (Jay) ---------------------------------------------
          _SettingsTile(
            icon: Icons.verified_user_rounded,
            iconColor: colorScheme.primary,
            title: l10n.orgSettingsTitle,
            subtitle: l10n.orgJoinTitle,
            onTap: () => context.push('/settings/organization'),
          ),

          const Divider(indent: 16, endIndent: 16),

          // -- Diagnostics section --------------------------------------------
          // Beta acceptance needs proof that calls really work through the
          // TURN relay (not just direct P2P). This forces relay-only ICE for
          // the next calls; it is in-memory and resets on app restart.
          SwitchListTile(
            secondary: Icon(Icons.alt_route_rounded, color: colorScheme.tertiary),
            title: Text(l10n.settingsForceRelay),
            subtitle: Text(l10n.settingsForceRelaySubtitle),
            value: context.watch<WebRTCManager>().forceIceRelay,
            onChanged: context.read<WebRTCManager>().setForceIceRelay,
          ),

          const Divider(indent: 16, endIndent: 16),

          // -- About section --------------------------------------------------
          // Spec 2026-11-14-go-live A5: the legal pages and support.
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(
              l10n.settingsAbout,
              style: theme.textTheme.titleSmall?.copyWith(
                color: colorScheme.primary,
              ),
            ),
          ),
          const LegalPageTile(page: LegalPage.privacy),
          const LegalPageTile(page: LegalPage.terms),
          const LegalPageTile(page: LegalPage.support),
          ListTile(
            leading: const Icon(Icons.bug_report_outlined),
            title: Text(l10n.bugReportTitle),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => context.push('/settings/report-bug'),
          ),
          // Version is hardcoded here to match pubspec.yaml. In production,
          // use package_info_plus to read the version dynamically.
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
            child: Center(
              child: Text(
                l10n.settingsVersion(appVersion),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Reusable list tile for settings navigation rows.
///
/// Provides a consistent look: leading colored icon, title + subtitle,
/// and a trailing chevron to indicate navigation.
class _SettingsTile extends StatelessWidget {
  const _SettingsTile({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon, color: iconColor),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: onTap,
    );
  }
}
