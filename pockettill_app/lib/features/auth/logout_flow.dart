import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/auth_service.dart';
import '../../core/sync/reachability_service.dart';
import '../../shared/repositories/store_config_provider.dart';
import '../../shared/theme/app_theme.dart';
import 'welcome_screen.dart';

bool _logoutInProgress = false;

/// The one logout path for every "Logout" button (drawer and Settings).
///
/// Logging out can take a while - with unsynced changes it first tries to push
/// them - and the confirmation dialog has already closed by the time this
/// runs. Without anything on screen it looked like the tap did nothing, so
/// people tapped Logout again and again, and the "you have unsynced changes"
/// message only appeared once the sync attempt finally gave up (reported
/// 2026-12-02, offline after making sales). So: a blocking "Logging out…"
/// spinner stays up for the whole attempt, further taps are ignored, and
/// [AuthService.logout] is given the reachability service so an offline device
/// with pending changes is told straight away instead of after a doomed sync.
Future<void> runLogout(BuildContext context, WidgetRef ref) async {
  if (_logoutInProgress) return;
  _logoutInProgress = true;

  final navigator = Navigator.of(context, rootNavigator: true);
  final reachability = ref.read(reachabilityServiceProvider);

  // Not awaited: it completes only when popped below.
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const PopScope(
      canPop: false,
      child: Dialog(
        backgroundColor: AppTheme.surface,
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              SizedBox(width: 20),
              Flexible(child: Text('Logging out…')),
            ],
          ),
        ),
      ),
    ),
  );

  var unsynced = false;
  try {
    await AuthService.logout(reachability: reachability);
  } on UnsyncedChangesException {
    unsynced = true;
  } finally {
    navigator.pop(); // the spinner
    _logoutInProgress = false;
  }

  if (!context.mounted) return;
  if (unsynced) {
    await _showUnsyncedChangesDialog(context);
    return;
  }
  await ref.read(storeConfigProvider.notifier).refresh();
  if (!context.mounted) return;
  navigator.pushAndRemoveUntil(
    MaterialPageRoute(builder: (_) => const WelcomeScreen()),
    (route) => false,
  );
}

Future<void> _showUnsyncedChangesDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      icon: const Icon(Icons.cloud_off, size: 48, color: AppTheme.syncGrey),
      title: const Text('Unsynced Changes'),
      content: const Text(
        "You have sales or changes that haven't synced yet. Connect to "
        'the internet and try again, so this device can save them '
        'before you log out.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}
