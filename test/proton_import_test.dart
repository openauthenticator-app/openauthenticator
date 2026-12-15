import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:hashlib/hashlib.dart' as hashlib;
import 'package:material_ui/material_ui.dart';
import 'package:open_authenticator/core/backend/user.dart';
import 'package:open_authenticator/core/crypto/salt.dart';
import 'package:open_authenticator/core/crypto/store.dart';
import 'package:open_authenticator/core/database/database.dart';
import 'package:open_authenticator/core/import/proton_authenticator.dart';
import 'package:open_authenticator/core/settings/cache_totp_pictures.dart';
import 'package:open_authenticator/core/settings/storage_type.dart';
import 'package:open_authenticator/core/totp/algorithm.dart';
import 'package:open_authenticator/core/totp/decrypted.dart';
import 'package:open_authenticator/core/totp/repository.dart';
import 'package:open_authenticator/core/totp/totp.dart';
import 'package:open_authenticator/i18n/translations.g.dart';
import 'package:open_authenticator/pages/settings/entries/import_proton_authenticator.dart';
import 'package:open_authenticator/themes.dart';
import 'package:open_authenticator/widgets/clickable.dart';
import 'package:open_authenticator/widgets/dialog/totp_limit_dialog.dart';
import 'package:share_plus/share_plus.dart';

/// The secret of the RFC 6238 test vectors.
const String _kSecret = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';

/// Creates an entry, as exported by Proton Authenticator.
Map<String, Object?> _entry(String uri, {String type = 'Totp', String name = 'Account', String note = ''}) => {
  'id': 'fixture',
  'content': {'uri': uri, 'entry_type': type, 'name': name},
  'note': note,
};

/// Encodes an export.
Uint8List _export(List<Object?> entries, {Object? version = 1}) => utf8.encode(jsonEncode({'version': version, 'entries': entries}));

/// Returns a document without any filesystem path, as on Android.
class _DocumentPicker extends FilePickerPlatform {
  /// The document content, or `null` if the user cancels.
  final Uint8List? bytes;

  /// Whether the temporary files have been cleared.
  bool cleared = false;

  /// Creates a new document picker instance.
  _DocumentPicker(this.bytes);

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => bytes == null ? null : _Document(bytes!);

  @override
  Future<void> clearTemporaryFiles() async => cleared = true;
}

/// An in-memory document.
final class _Document extends PlatformFile {
  /// The document content.
  final Uint8List bytes;

  /// Creates a new document instance.
  _Document(this.bytes);

  @override
  String get name => 'export.json';

  @override
  Uri get uri => Uri.parse('content://test.documents/export.json');

  @override
  XFile get xFile => throw UnimplementedError();

  @override
  int? lengthSync() => bytes.length;

  @override
  Future<int?> length() async => bytes.length;

  @override
  Future<Uint8List> readAsBytes() async => bytes;

  @override
  Stream<Uint8List> readAsByteStream() => Stream.value(bytes);
}

/// Generates the code of the given time step.
String _codeAt(DecryptedTotp totp, int step) {
  final hashlib.TOTP generator = totp.generator;
  generator.adjustClock(step * generator.period.inMilliseconds - DateTime.now().millisecondsSinceEpoch);
  return generator.valueString();
}

/// Lets the database, the providers and the animations progress.
Future<void> _settle(WidgetTester tester) async {
  for (int i = 0; i < 20; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Checks that Proton Authenticator exports are merged without any loss nor any wrong code.
void main() {
  late CryptoStore cryptoStore;

  setUpAll(() async => cryptoStore = await CryptoStore.fromPasswordInIsolate('password', Salt.generate()));

  ProtonAuthenticatorExport read(List<Object?> entries) => ProtonAuthenticatorExport.read(_export(entries), cryptoStore);

  group('export parsing', () {
    test('reads every field and encrypts the secret', () {
      final ProtonAuthenticatorExport export = read([
        _entry('otpauth://totp/me%40example.com?secret=${_kSecret.toLowerCase()}&issuer=Example%20Inc&algorithm=SHA256&digits=8&period=60'),
        _entry('otpauth://totp/Example:other?secret=$_kSecret', note: 'a note'),
      ]);
      expect(export.unsupportedCount, 0);
      expect(export.noteCount, 1);
      final DecryptedTotp totp = export.totps.first;
      expect(totp.secret, _kSecret);
      expect(totp.label, 'me@example.com');
      expect(totp.issuer, 'Example Inc');
      expect(totp.algorithm, Algorithm.sha256);
      expect(totp.digits, 8);
      expect(totp.validity, const Duration(seconds: 60));
      expect(cryptoStore.decrypt(totp.encryptedData.encryptedSecret), _kSecret);
      expect(export.totps.last.label, 'other');
      expect(export.totps.last.issuer, 'Example');
      expect(export.totps.first.uuid, isNot(export.totps.last.uuid));
    });

    test('generates the RFC 6238 codes', () {
      final DecryptedTotp totp = read([_entry('otpauth://totp/rfc?secret=$_kSecret&issuer=RFC&algorithm=SHA1&digits=8&period=30')]).totps.single;
      expect(_codeAt(totp, 1), '94287082');
      expect(_codeAt(totp, 1111111109 ~/ 30), '07081804');
    });

    test('accepts unpadded secrets of any valid length', () {
      for (final secret in ['JBSWY3DPEHPK3PXP', 'JBSWY3DPEHPK3PXPJBSQ', 'JBSWY3DPEHPK3PXPJA', 'JBSWY3DPEHPK3PXPJBSWY3A']) {
        final ProtonAuthenticatorExport export = read([_entry('otpauth://totp/a?secret=$secret&issuer=b')]);
        expect(export.totps.single.generateCode(), hasLength(6), reason: secret);
      }
    });

    test('ignores the unused bits of the secrets', () {
      for (final (String secret, String expected) in [
        ('JBSWY3DPJB', 'JBSWY3DPJA'),
        ('JBSWY3DPJBSX', 'JBSWY3DPJBSQ'),
        ('JBSWY3DPJBSWZ', 'JBSWY3DPJBSWY'),
        ('JBSWY3DPJBSWY3H', 'JBSWY3DPJBSWY3A'),
        ('JBSWY3DPJB======', 'JBSWY3DPJA'),
      ]) {
        final DecryptedTotp totp = read([_entry('otpauth://totp/a?secret=$secret&issuer=b')]).totps.single;
        expect(totp.secret, expected);
        expect(totp.generateCode(), hasLength(6));
      }
    });

    test('falls back to the entry name when the URI has no label', () {
      expect(read([_entry('otpauth://totp/?secret=$_kSecret&issuer=b', name: 'Fallback')]).totps.single.label, 'Fallback');
    });

    test('skips the entries that would generate wrong codes', () {
      const base = 'otpauth://totp/a?issuer=b&secret=';
      final entries = <Object?>[
        _entry('$base$_kSecret&algorithm=MD5'),
        _entry('$base$_kSecret&digits=six'),
        _entry('$base$_kSecret&digits=5'),
        _entry('$base$_kSecret&digits=16'),
        _entry('$base$_kSecret&period=soon'),
        _entry('$base$_kSecret&period=0'),
        _entry('${base}not-base-32!'),
        _entry('${base}JBSWY3DPJBS'),
        _entry(base),
        _entry('otpauth://totp/a?issuer=b'),
        _entry('otpauth://hotp/a?secret=$_kSecret&counter=1'),
        _entry('otpauth://totp/%FF?secret=$_kSecret'),
        _entry('steam://$_kSecret', type: 'Steam'),
        _entry('$base$_kSecret', type: 'Steam'),
        {'id': 'no content'},
        null,
        'text',
      ];
      for (final entry in entries) {
        expect(read([entry]).totps, isEmpty, reason: '$entry');
      }
      final ProtonAuthenticatorExport export = read([...entries, _entry('$base$_kSecret')]);
      expect(export.totps, hasLength(1));
      expect(export.unsupportedCount, entries.length);
    });

    test('rejects other files without exposing their content', () {
      for (final Uint8List bytes in [
        utf8.encode('{"secret": "$_kSecret"'),
        utf8.encode('[]'),
        utf8.encode('{"version": 1, "salt": "a", "content": "$_kSecret"}'),
        utf8.encode('{"version": 1, "entries": {}}'),
        _export([_entry('otpauth://totp/a?secret=$_kSecret')], version: 2),
        Uint8List.fromList([0xFF, 0xFE, 0x00]),
        Uint8List(0),
      ]) {
        expect(
          () => ProtonAuthenticatorExport.read(bytes, cryptoStore),
          throwsA(
            isA<InvalidProtonAuthenticatorExportException>()
                .having((ex) => ex.localizedErrorMessage, 'message', isNot(contains(_kSecret)))
                .having((ex) => ex.toString(), 'description', isNot(contains(_kSecret)))
                .having((ex) => ex.reportToSentry, 'reportToSentry', isFalse),
          ),
        );
      }
    });

    test('ignores duplicates in the export and in the vault', () {
      final ProtonAuthenticatorExport export = read([
        _entry('otpauth://totp/a?secret=$_kSecret&issuer=b'),
        _entry('otpauth://totp/b:a?secret=${_kSecret.toLowerCase()}&issuer=b'),
        _entry('otpauth://totp/other?secret=$_kSecret&issuer=b'),
      ]);
      expect(export.withoutDuplicates([]).map((totp) => totp.label), ['a', 'other']);
      expect(export.withoutDuplicates([export.totps.first]).map((totp) => totp.label), ['other']);
      expect(export.withoutDuplicates(export.totps), isEmpty);
    });
  });

  group('settings entry', () {
    late AppDatabase database;
    late DecryptedTotp existing;

    /// Displays the entry, above a vault that contains one TOTP.
    Future<_DocumentPicker> pump(WidgetTester tester, Uint8List? bytes, {int? totpsLimit}) async {
      final picker = _DocumentPicker(bytes);
      final FilePickerPlatform originalPicker = FilePickerPlatform.instance;
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = originalPicker);
      existing = DecryptedTotp.create(cryptoStore: cryptoStore, secret: 'JBSWY3DPEHPK3PXP', label: 'existing', issuer: 'vault')!;
      await tester.runAsync(() async {
        database = AppDatabase.forTesting(NativeDatabase.memory());
        await database.saveTotps([existing]);
      });
      addTearDown(() => tester.runAsync(database.close));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(database),
            cryptoStoreProvider.overrideWithBuild((ref, notifier) => cryptoStore),
            cacheTotpPicturesSettingsEntryProvider.overrideWithBuild((ref, notifier) => false),
            storageTypeSettingsEntryProvider.overrideWithBuild((ref, notifier) => totpsLimit == null ? StorageType.localOnly : StorageType.shared),
            userProvider.overrideWithBuild((ref, notifier) => totpsLimit == null ? null : User.fromJson({'id': 'fixture', 'contributorPlan': true, 'totpsLimit': totpsLimit})),
          ],
          child: MaterialApp(
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            builder: (context, child) => FTheme(
              data: greenTheme.light.touch,
              child: FToaster(child: child!),
            ),
            home: Scaffold(
              // The home page always keeps the vault loaded.
              body: Consumer(
                builder: (context, ref, child) {
                  ref.watch(totpRepositoryProvider);
                  return child!;
                },
                child: const ImportProtonAuthenticatorSettingsEntryWidget(),
              ),
            ),
          ),
        ),
      );
      await _settle(tester);
      return picker;
    }

    /// Taps on the entry.
    Future<void> import(WidgetTester tester) async {
      await tester.tap(find.byType(ClickableTile));
      await _settle(tester);
    }

    /// Lists what is really stored.
    Future<List<String?>> storedLabels(WidgetTester tester) async {
      final List<Totp> totps = (await tester.runAsync(database.listTotps))!;
      return [for (final Totp totp in totps) (totp.decrypt(cryptoStore) as DecryptedTotp).label]..sort();
    }

    final Uint8List export = _export([
      _entry('otpauth://totp/first?secret=$_kSecret&issuer=b', note: 'a note'),
      _entry('otpauth://totp/second?secret=$_kSecret&issuer=b'),
      _entry('steam://$_kSecret', type: 'Steam'),
    ]);

    testWidgets('merges the export, and does nothing the second time', (tester) async {
      final _DocumentPicker picker = await pump(tester, export);
      await import(tester);
      expect(find.text(translations.settings.backups.importProtonAuthenticator.result.imported(count: 2)), findsOneWidget);
      expect(find.text(translations.settings.backups.importProtonAuthenticator.result.unsupported(count: 1)), findsOneWidget);
      expect(find.text(translations.settings.backups.importProtonAuthenticator.result.notes(count: 1)), findsOneWidget);
      expect(find.text(translations.settings.backups.importProtonAuthenticator.result.deleteFile), findsOneWidget);
      expect(await storedLabels(tester), ['existing', 'first', 'second']);
      expect(picker.cleared, isTrue);

      await tester.tap(find.byType(ClickableButton));
      await _settle(tester);
      await import(tester);
      expect(find.text(translations.settings.backups.importProtonAuthenticator.result.imported(count: 0)), findsOneWidget);
      expect(find.text(translations.settings.backups.importProtonAuthenticator.result.duplicates(count: 2)), findsOneWidget);
      expect(await storedLabels(tester), ['existing', 'first', 'second']);
    });

    testWidgets('does nothing when the user cancels', (tester) async {
      await pump(tester, null);
      await import(tester);
      expect(find.byType(FDialog), findsNothing);
      expect(await storedLabels(tester), ['existing']);
    });

    testWidgets('keeps the vault when the file is invalid', (tester) async {
      await pump(tester, utf8.encode('{}'));
      await import(tester);
      expect(find.textContaining(translations.error.protonAuthenticatorImport.invalidFile), findsOneWidget);
      expect(await storedLabels(tester), ['existing']);
    });

    testWidgets('does not import anything above the synchronization limit', (tester) async {
      await pump(tester, export, totpsLimit: 2);
      await import(tester);
      expect(find.byType(TotpLimitDialog), findsOneWidget);
      await tester.tap(find.text(translations.totpLimit.actions.cancel));
      await _settle(tester);
      expect(find.byType(FDialog), findsNothing);
      expect(await storedLabels(tester), ['existing']);
    });
  });
}
