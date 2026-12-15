import 'dart:convert';
import 'dart:typed_data';

import 'package:open_authenticator/core/app_links/otpauth_totp.dart';
import 'package:open_authenticator/core/crypto/store.dart';
import 'package:open_authenticator/core/totp/algorithm.dart';
import 'package:open_authenticator/core/totp/decrypted.dart';
import 'package:open_authenticator/core/totp/totp.dart';
import 'package:open_authenticator/i18n/localizable_exception.dart';
import 'package:open_authenticator/i18n/translations.g.dart';
import 'package:open_authenticator/utils/result/reporter.dart';
import 'package:open_authenticator/utils/string.dart';

/// The content of a plain text Proton Authenticator export.
class ProtonAuthenticatorExport {
  /// The supported export version.
  static const int _kVersion = 1;

  /// The entry type of the TOTPs.
  static const String _kTotpEntryType = 'Totp';

  /// The minimum number of digits, which is the same as in the TOTP form.
  static const int _kMinDigits = 6;

  /// The TOTPs that can be imported.
  final List<DecryptedTotp> totps;

  /// The number of entries that cannot be imported.
  final int unsupportedCount;

  /// The number of TOTPs that have a note, which cannot be kept.
  final int noteCount;

  /// Creates a new Proton Authenticator export instance.
  const ProtonAuthenticatorExport._({
    required this.totps,
    required this.unsupportedCount,
    required this.noteCount,
  });

  /// Reads the [bytes] of an export, and encrypts its TOTPs using the [cryptoStore].
  /// Parsing errors are never forwarded because they may contain some secrets.
  factory ProtonAuthenticatorExport.read(Uint8List bytes, CryptoStore cryptoStore) {
    final List entries = _readEntries(bytes);
    final List<DecryptedTotp> totps = [];
    int noteCount = 0;
    for (final Object? entry in entries) {
      final DecryptedTotp? totp = _readTotp(entry, cryptoStore);
      if (totp == null) {
        continue;
      }
      totps.add(totp);
      if (entry case {'note': final String note} when note.trim().isNotEmpty) {
        noteCount++;
      }
    }
    return ProtonAuthenticatorExport._(
      totps: totps,
      unsupportedCount: entries.length - totps.length,
      noteCount: noteCount,
    );
  }

  /// Reads the export envelope.
  static List _readEntries(Uint8List bytes) {
    try {
      if (jsonDecode(utf8.decode(bytes)) case {'version': _kVersion, 'entries': final List entries}) {
        return entries;
      }
    } on FormatException {
      throw InvalidProtonAuthenticatorExportException();
    }
    throw InvalidProtonAuthenticatorExportException();
  }

  /// Reads a TOTP, or returns `null` if the [entry] would not generate the same codes as Proton Authenticator.
  static DecryptedTotp? _readTotp(Object? entry, CryptoStore cryptoStore) {
    if (entry case {'content': {'entry_type': _kTotpEntryType, 'uri': final String rawUri} && final Map content}) {
      try {
        final Uri? uri = Uri.tryParse(rawUri);
        if (uri == null) {
          return null;
        }
        final link = OtpAuthTotpLink(uri);
        if (!link.isValid) {
          return null;
        }
        final String secret = _clearUnusedBits(link.encodedSecret.toUpperCase());
        if (secret.isEmpty || !isValidBase32(secret)) {
          return null;
        }
        // An unreadable parameter must not be silently replaced by its default value.
        final Map<String, String> parameters = uri.queryParameters;
        final Algorithm? algorithm = link.algorithm;
        final int? digits = link.digits;
        final Duration? validity = link.validity;
        if ((parameters.containsKey('algorithm') && algorithm == null) || (parameters.containsKey('digits') && digits == null) || (parameters.containsKey('period') && validity == null)) {
          return null;
        }
        if (digits != null && digits < _kMinDigits) {
          return null;
        }
        final String? issuer = _nonEmpty(link.issuer);
        final String? label = _nonEmpty(link.label) ?? _nonEmpty(content['name']) ?? issuer;
        if (label == null) {
          return null;
        }
        return DecryptedTotp.create(
          cryptoStore: cryptoStore,
          secret: secret,
          label: label,
          issuer: issuer,
          algorithm: algorithm,
          digits: digits,
          validity: validity,
        );
      } on FormatException {
        // Malformed percent-encoding is only detected when reading the URI components.
        return null;
      } on ArgumentError {
        return null;
      }
    }
    return null;
  }

  /// Clears the bits of the last character that do not belong to the key.
  /// Other authenticators ignore them, but our decoder rejects the secrets where they are set.
  static String _clearUnusedBits(String secret) {
    const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
    final String unpadded = secret.replaceFirst(RegExp(r'=+$'), '');
    final int unusedBits = unpadded.length * 5 % 8;
    final int last = unpadded.isEmpty ? -1 : alphabet.indexOf(unpadded[unpadded.length - 1]);
    // With five bits or more, the secret is truncated.
    if (last == -1 || unusedBits >= 5) {
      return secret;
    }
    return unpadded.substring(0, unpadded.length - 1) + alphabet[last >> unusedBits << unusedBits];
  }

  /// Returns the [value] if this is a non-empty string.
  static String? _nonEmpty(Object? value) => value is String && value.trim().isNotEmpty ? value : null;

  /// Returns the [totps] that are not already in the [existing] list, without any duplicate.
  List<DecryptedTotp> withoutDuplicates(List<Totp> existing) {
    final seen = <(String, String, String)>{
      for (final Totp totp in existing)
        if (totp is DecryptedTotp) _identity(totp),
    };
    return [
      for (final DecryptedTotp totp in totps)
        if (seen.add(_identity(totp))) totp,
    ];
  }

  /// Returns what identifies an account.
  static (String, String, String) _identity(DecryptedTotp totp) => (
    totp.secret.toUpperCase().replaceAll('=', ''),
    totp.issuer ?? '',
    totp.label ?? '',
  );
}

/// Thrown when the file is not a plain text Proton Authenticator export.
class InvalidProtonAuthenticatorExportException extends LocalizableException with UserError {
  /// Creates a new invalid Proton Authenticator export exception instance.
  InvalidProtonAuthenticatorExportException()
    : super(
        localizedErrorMessage: translations.error.protonAuthenticatorImport.invalidFile,
      );
}
