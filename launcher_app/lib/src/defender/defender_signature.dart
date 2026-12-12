import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:otzaria_l10n/otzaria_l10n.dart';
import 'package:win32/win32.dart';

import 'defender_models.dart';

/// מה ש-Windows מדווח על קובץ אחד. [trustResult] אפס — חתימה תקפה.
class DefenderSignatureReport {
  const DefenderSignatureReport({
    required this.trustResult,
    this.subject,
    this.root,
    this.originalFilename,
    this.fileVersion,
  });

  final int trustResult;
  final String? subject;
  final String? root;
  final String? originalFilename;
  final String? fileVersion;
}

typedef DefenderSignatureProbe = Future<DefenderSignatureReport> Function(
  String path,
);

/// בודק שקובץ הוא חבילת Defender שמיקרוסופט חתמה עליה, בשני צדי הכונן.
class DefenderVerifier {
  DefenderVerifier({DefenderSignatureProbe? probe, bool? isWindows})
      : _probe = probe ?? probeNative,
        _isWindows = isWindows ?? Platform.isWindows;

  final DefenderSignatureProbe _probe;
  final bool _isWindows;

  static const String microsoftSubject =
      'CN=Microsoft Corporation, O=Microsoft Corporation, '
      'L=Redmond, S=Washington, C=US';

  static final RegExp microsoftRoot = RegExp(
    r'^CN=Microsoft Root Certificate Authority [^,]*, '
    r'(.*, )?O=Microsoft Corporation(,|$)',
  );

  /// הסיבה לדחייה, או `null` כשהקובץ תקין. מחוץ ל-Windows נבדקת רק
  /// כותרת ה-EXE: אין שם מי שיאמת Authenticode. [strict] שקרי — בדיקה
  /// שלא הצליחה לרוץ אינה דחייה (הצד המנותק בודק שוב לפני הרצה).
  Future<String?> verify(
    String path, {
    required String fileName,
    required String version,
    bool strict = true,
  }) async {
    final t = AppL10n.strings.defender;
    if (!await isExecutable(path)) return t.notExecutable;
    if (!_isWindows) return null;
    final DefenderSignatureReport report;
    try {
      report = await _probe(path);
    } on Object {
      return strict ? t.signatureCheckUnavailable : null;
    }
    return judge(report, fileName: fileName, version: version);
  }

  /// דף חסימה של מסנן מגיע לפעמים עם קוד 200; קובץ הרצה מתחיל ב-`MZ`.
  static Future<bool> isExecutable(String path) async {
    final RandomAccessFile file;
    try {
      file = await File(path).open();
    } on FileSystemException {
      return false;
    }
    try {
      final head = await file.read(2);
      return head.length == 2 && head[0] == 0x4D && head[1] == 0x5A;
    } on FileSystemException {
      return false;
    } finally {
      await file.close();
    }
  }

  static String? judge(
    DefenderSignatureReport report, {
    required String fileName,
    required String version,
  }) {
    final t = AppL10n.strings.defender;
    if (report.trustResult != 0) {
      return t.signatureStatus(hresult(report.trustResult));
    }
    if (report.subject != microsoftSubject) {
      return t.signatureSigner(report.subject ?? '');
    }
    final root = report.root;
    if (root == null || !microsoftRoot.hasMatch(root)) {
      return t.signatureRoot(root ?? '');
    }
    final name = report.originalFilename ?? '';
    if (name.toLowerCase() != fileName) return t.signatureFileName(name);
    final actual = report.fileVersion;
    if (actual == null ||
        !isDefenderVersion(actual) ||
        compareDefenderVersions(actual, version) != 0) {
      return t.signatureVersion(actual ?? '', version);
    }
    return null;
  }

  static String hresult(int code) =>
      '0x${(code & 0xffffffff).toRadixString(16).toUpperCase().padLeft(8, '0')}';

  /// `WinVerifyTrust` בלי בדיקת ביטול ובלי רשת: במחשב המנותק בדיקה מקוונת
  /// רק מעכבת, ו-PowerShell חסום לפעמים במחשבים מנוהלים.
  static Future<DefenderSignatureReport> probeNative(String path) =>
      Isolate.run(() => _probeSync(path));
}

const int _wtdUiNone = 2;
const int _wtdRevokeNone = 0;
const int _wtdChoiceFile = 1;
const int _wtdStateActionVerify = 1;
const int _wtdStateActionClose = 2;
const int _wtdRevocationCheckNone = 0x10;
const int _wtdCacheOnlyUrlRetrieval = 0x1000;
const int _certNameRdnType = 2;
const int _certX500NameStr = 3;
const int _certNameStrReverseFlag = 0x02000000;
const String _genericVerifyV2 = '{00AAC56B-CD44-11D0-8CC2-00C04FC295EE}';

final class _WintrustFileInfo extends Struct {
  @Uint32()
  external int cbStruct;
  external Pointer<Utf16> pcwszFilePath;
  @IntPtr()
  external int hFile;
  external Pointer<GUID> pgKnownSubject;
}

final class _WintrustData extends Struct {
  @Uint32()
  external int cbStruct;
  external Pointer pPolicyCallbackData;
  external Pointer pSIPClientData;
  @Uint32()
  external int dwUIChoice;
  @Uint32()
  external int fdwRevocationChecks;
  @Uint32()
  external int dwUnionChoice;
  external Pointer<_WintrustFileInfo> pFile;
  @Uint32()
  external int dwStateAction;
  @IntPtr()
  external int hWVTStateData;
  external Pointer<Utf16> pwszURLReference;
  @Uint32()
  external int dwProvFlags;
  @Uint32()
  external int dwUIContext;
  external Pointer pSignatureSettings;
}

/// תחילת `CRYPT_PROVIDER_SGNR`; `FILETIME` מפוצל לשני `DWORD`.
final class _ProviderSigner extends Struct {
  @Uint32()
  external int cbStruct;
  @Uint32()
  external int verifyAsOfLow;
  @Uint32()
  external int verifyAsOfHigh;
  @Uint32()
  external int csCertChain;
  external Pointer pasCertChain;
}

/// תחילת `CRYPT_PROVIDER_CERT`.
final class _ProviderCert extends Struct {
  @Uint32()
  external int cbStruct;
  external Pointer pCert;
}

/// מ-System32 בנתיב מלא: שתי הספריות אינן KnownDLLs, ותיקיית ה-exe נבדקת
/// לפניה.
DynamicLibrary _systemLibrary(String name, Arena arena) {
  final buffer = arena<Uint16>(MAX_PATH + 1).cast<Utf16>();
  final length = GetSystemDirectory(buffer, MAX_PATH + 1);
  if (length == 0 || length > MAX_PATH) throw StateError('GetSystemDirectory');
  return DynamicLibrary.open('${buffer.toDartString()}\\$name');
}

DefenderSignatureReport _probeSync(String path) => using((arena) {
      final wintrust = _systemLibrary('wintrust.dll', arena);
      final crypt32 = _systemLibrary('crypt32.dll', arena);
      final winVerifyTrust = wintrust.lookupFunction<
          Int32 Function(IntPtr, Pointer<GUID>, Pointer<_WintrustData>),
          int Function(int, Pointer<GUID>, Pointer<_WintrustData>)>(
        'WinVerifyTrust',
      );
      final provData = wintrust.lookupFunction<Pointer Function(IntPtr),
          Pointer Function(int)>('WTHelperProvDataFromStateData');
      final signerFromChain = wintrust.lookupFunction<
          Pointer<_ProviderSigner> Function(Pointer, Uint32, Int32, Uint32),
          Pointer<_ProviderSigner> Function(
            Pointer,
            int,
            int,
            int,
          )>('WTHelperGetProvSignerFromChain');
      final certFromChain = wintrust.lookupFunction<
          Pointer<_ProviderCert> Function(Pointer<_ProviderSigner>, Uint32),
          Pointer<_ProviderCert> Function(
            Pointer<_ProviderSigner>,
            int,
          )>('WTHelperGetProvCertFromChain');
      final certName = crypt32.lookupFunction<
          Uint32 Function(
              Pointer, Uint32, Uint32, Pointer<Uint32>, Pointer<Utf16>, Uint32),
          int Function(Pointer, int, int, Pointer<Uint32>, Pointer<Utf16>,
              int)>('CertGetNameStringW');

      String? subjectOf(Pointer<_ProviderCert> cert) {
        if (cert == nullptr || cert.ref.pCert == nullptr) return null;
        final type = arena<Uint32>()
          ..value = _certX500NameStr | _certNameStrReverseFlag;
        final length =
            certName(cert.ref.pCert, _certNameRdnType, 0, type, nullptr, 0);
        if (length <= 1) return null;
        final buffer = arena<Uint16>(length).cast<Utf16>();
        certName(cert.ref.pCert, _certNameRdnType, 0, type, buffer, length);
        return buffer.toDartString();
      }

      final file = arena<_WintrustFileInfo>();
      file.ref
        ..cbStruct = sizeOf<_WintrustFileInfo>()
        ..pcwszFilePath = path.toNativeUtf16(allocator: arena);
      final data = arena<_WintrustData>();
      data.ref
        ..cbStruct = sizeOf<_WintrustData>()
        ..dwUIChoice = _wtdUiNone
        ..fdwRevocationChecks = _wtdRevokeNone
        ..dwUnionChoice = _wtdChoiceFile
        ..pFile = file
        ..dwStateAction = _wtdStateActionVerify
        ..dwProvFlags = _wtdRevocationCheckNone | _wtdCacheOnlyUrlRetrieval;
      final action = GUIDFromString(_genericVerifyV2, allocator: arena);
      final result = winVerifyTrust(INVALID_HANDLE_VALUE, action, data);
      try {
        if (result != 0) return DefenderSignatureReport(trustResult: result);
        final provider = provData(data.ref.hWVTStateData);
        final signer = provider == nullptr
            ? nullptr.cast<_ProviderSigner>()
            : signerFromChain(provider, 0, FALSE, 0);
        final chain = signer == nullptr ? 0 : signer.ref.csCertChain;
        final (originalFilename, fileVersion) = _versionInfo(path, arena);
        return DefenderSignatureReport(
          trustResult: 0,
          subject: chain == 0 ? null : subjectOf(certFromChain(signer, 0)),
          root: chain == 0 ? null : subjectOf(certFromChain(signer, chain - 1)),
          originalFilename: originalFilename,
          fileVersion: fileVersion,
        );
      } finally {
        data.ref.dwStateAction = _wtdStateActionClose;
        winVerifyTrust(INVALID_HANDLE_VALUE, action, data);
      }
    });

/// `OriginalFilename` ומספר הגרסה המספרי (`VS_FIXEDFILEINFO`).
(String?, String?) _versionInfo(String path, Arena arena) {
  final name = path.toNativeUtf16(allocator: arena);
  final size = GetFileVersionInfoSize(name, arena<Uint32>());
  if (size == 0) return (null, null);
  final block = arena<Uint8>(size);
  if (GetFileVersionInfo(name, 0, size, block) == 0) return (null, null);
  final value = arena<Pointer>();
  final length = arena<Uint32>();
  bool query(String key) =>
      VerQueryValue(
              block, key.toNativeUtf16(allocator: arena), value, length) !=
          0 &&
      length.value > 0;

  String? version;
  if (query(r'\') && length.value >= sizeOf<VS_FIXEDFILEINFO>()) {
    final info = value.value.cast<VS_FIXEDFILEINFO>().ref;
    version = '${info.dwFileVersionMS >> 16}.${info.dwFileVersionMS & 0xffff}.'
        '${info.dwFileVersionLS >> 16}.${info.dwFileVersionLS & 0xffff}';
  }

  String? original;
  if (query(r'\VarFileInfo\Translation')) {
    final pairs = value.value.cast<Uint16>();
    final count = length.value ~/ 4;
    String hex(int v) => v.toRadixString(16).padLeft(4, '0');
    for (var i = 0; i < count && original == null; i++) {
      final key = '\\StringFileInfo\\${hex(pairs[i * 2])}'
          '${hex(pairs[i * 2 + 1])}\\OriginalFilename';
      if (query(key)) original = value.value.cast<Utf16>().toDartString();
    }
  }
  return (original, version);
}
