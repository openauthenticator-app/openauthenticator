import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:open_authenticator/core/crypto/store.dart';
import 'package:open_authenticator/core/import/proton_authenticator.dart';
import 'package:open_authenticator/core/totp/decrypted.dart';
import 'package:open_authenticator/core/totp/limit.dart';
import 'package:open_authenticator/core/totp/repository.dart';
import 'package:open_authenticator/core/totp/totp.dart';
import 'package:open_authenticator/i18n/localizable_exception.dart';
import 'package:open_authenticator/i18n/translations.g.dart';
import 'package:open_authenticator/utils/result/handler.dart';
import 'package:open_authenticator/utils/result/reporter.dart';
import 'package:open_authenticator/utils/result/result.dart';
import 'package:open_authenticator/widgets/button_text.dart';
import 'package:open_authenticator/widgets/clickable.dart';
import 'package:open_authenticator/widgets/dialog/app_dialog.dart';
import 'package:open_authenticator/widgets/dialog/totp_limit_dialog.dart';
import 'package:open_authenticator/widgets/waiting_overlay.dart';

/// Allows the user to import the TOTPs of a Proton Authenticator export.
class ImportProtonAuthenticatorSettingsEntryWidget extends ConsumerWidget with FTileMixin {
  /// Creates a new import from Proton Authenticator settings entry widget instance.
  const ImportProtonAuthenticatorSettingsEntryWidget({
    super.key,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) => ClickableTile(
    prefix: const Icon(FLucideIcons.import),
    title: Text(translations.settings.backups.importProtonAuthenticator.title),
    subtitle: Text(translations.settings.backups.importProtonAuthenticator.subtitle),
    onPress: () async {
      Result<_ImportSummary> result;
      try {
        final Uint8List? bytes = await showWaitingOverlay(
          context,
          future: _pickExport(),
        );
        if (bytes == null || !context.mounted) {
          return;
        }
        result = await _import(context, ref, bytes);
      } catch (ex, stackTrace) {
        result = ResultError(exception: ex, stackTrace: stackTrace);
      }
      if (!context.mounted) {
        return;
      }
      handleResult(context, result, presentation: .errorDialog);
      if (result is ResultSuccess<_ImportSummary>) {
        await _ImportSummaryDialog.show(context, result.value);
      }
    },
  );

  /// Asks the user for an export and reads it.
  Future<Uint8List?> _pickExport() async {
    try {
      final PlatformFile? file = await FilePicker.pickFile(
        dialogTitle: translations.settings.backups.importProtonAuthenticator.pickerDialogTitle,
        type: FileType.custom,
        allowedExtensions: ['json'],
        windowsOptions: const WindowsOptions(lockParentWindow: true),
        linuxOptions: const LinuxOptions(lockParentWindow: true),
      );
      return await file?.readAsBytes();
    } finally {
      await _clearTemporaryFiles();
    }
  }

  /// Removes the unencrypted copies that the picker may have created. The file selected by the user is kept.
  Future<void> _clearTemporaryFiles() async {
    try {
      await FilePicker.clearTemporaryFiles();
    } catch (ex, stackTrace) {
      printException(ex, stackTrace);
    }
  }

  /// Adds the TOTPs of the export to the existing ones.
  Future<Result<_ImportSummary>> _import(BuildContext context, WidgetRef ref, Uint8List bytes) async {
    while (context.mounted) {
      // Everything is read again after the limit dialog, because it may have changed the storage type.
      final CryptoStore? cryptoStore = await ref.read(cryptoStoreProvider.future);
      if (cryptoStore == null) {
        throw LocalizableException(localizedErrorMessage: translations.error.backup.crypto);
      }
      if (!context.mounted) {
        break;
      }
      final export = ProtonAuthenticatorExport.read(bytes, cryptoStore);
      final List<Totp> existing = await ref.read(totpRepositoryProvider.future);
      if (!context.mounted) {
        break;
      }
      final List<DecryptedTotp> totps = export.withoutDuplicates(existing);
      final _ImportSummary summary = (
        imported: totps.length,
        duplicates: export.totps.length - totps.length,
        unsupported: export.unsupportedCount,
        notes: export.noteCount,
      );
      if (totps.isEmpty) {
        return ResultSuccess(value: summary);
      }
      final TotpLimit limit = await ref.read(totpLimitProvider.future);
      if (!context.mounted) {
        break;
      }
      if (limit.willExceedIfAddMore(count: totps.length)) {
        if (await TotpLimitDialog.show(context)) {
          continue;
        }
        break;
      }
      final Result<List<Totp>> result = await showWaitingOverlay(
        context,
        future: ref.read(totpRepositoryProvider.notifier).addTotps(totps),
      );
      return result.to((_) => summary);
    }
    return const ResultCancelled();
  }
}

/// What has been done with the entries of an export.
typedef _ImportSummary = ({int imported, int duplicates, int unsupported, int notes});

/// Displays an [_ImportSummary].
class _ImportSummaryDialog extends StatelessWidget {
  /// The summary to display.
  final _ImportSummary summary;

  /// Creates a new import summary dialog instance.
  const _ImportSummaryDialog({
    required this.summary,
  });

  @override
  Widget build(BuildContext context) => AppDialog(
    title: Text(translations.settings.backups.importProtonAuthenticator.title),
    actions: [
      ClickableButton(
        onPress: () => Navigator.pop(context),
        child: ButtonText(MaterialLocalizations.of(context).okButtonLabel),
      ),
    ],
    children: [
      Text(translations.settings.backups.importProtonAuthenticator.result.imported(count: summary.imported)),
      if (summary.duplicates > 0) //
        Text(translations.settings.backups.importProtonAuthenticator.result.duplicates(count: summary.duplicates)),
      if (summary.unsupported > 0) //
        Text(translations.settings.backups.importProtonAuthenticator.result.unsupported(count: summary.unsupported)),
      if (summary.notes > 0) //
        Text(translations.settings.backups.importProtonAuthenticator.result.notes(count: summary.notes)),
      Text(translations.settings.backups.importProtonAuthenticator.result.deleteFile),
    ],
  );

  /// Shows the dialog.
  static Future<void> show(BuildContext context, _ImportSummary summary) => showFDialog<void>(
    context: context,
    builder: (context, style, animation) => _ImportSummaryDialog(summary: summary),
  );
}
