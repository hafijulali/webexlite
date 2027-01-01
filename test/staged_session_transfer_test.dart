import 'dart:async';
import 'dart:typed_data';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/session_import_inbox.dart';
import 'package:webexlite/core/services/session_transfer.dart';
import 'package:webexlite/core/services/session_transfer_codec.dart';
import 'package:webexlite/custom/widgets/staged_session_transfer.dart';
import 'package:webexlite/init.dart' as app;

class _StagedImport implements PendingSessionImport {
  _StagedImport(this.bytes, this.didPersist);
  final Uint8List bytes;
  final bool Function() didPersist;
  var reads = 0;
  var deletions = 0;
  @override
  Future<Uint8List> read() async {
    reads++;
    return bytes;
  }

  @override
  Future<bool> deleteAfterImport() async {
    expect(didPersist(), isTrue,
        reason: 'Never delete before successful saving');
    deletions++;
    return true;
  }
}

class _StagedExport implements PendingSessionExport {
  Uint8List? bytes;
  @override
  Future<bool> write(Uint8List value) async {
    bytes = value;
    return true;
  }
}

void main() {
  const secret = 'developer-fixture';
  const password = 'file-password-fixture';
  final token = Token(
      accessToken: 'fixture-access',
      refreshToken: 'fixture-refresh',
      expiresIn: DateTime.utc(2030));
  late SessionTransferService service;
  late _StagedImport stagedImport;
  late _StagedExport stagedExport;
  late Uint8List encrypted;
  var persisted = false;
  var verified = false;
  var failSave = false;
  setUpAll(() async {
    encrypted = await SessionTransferCodec().encrypt(
        SessionTransferData(
            clientId: 'client-1',
            accountId: 'person-1',
            token: token,
            exportedAt: DateTime.now().toUtc()),
        password);
  });
  setUp(() {
    persisted = false;
    verified = false;
    failSave = false;
    app.token = token;
    stagedImport = _StagedImport(encrypted, () => persisted);
    stagedExport = _StagedExport();
    service = SessionTransferService(
        clientId: 'client-1',
        clientSecret: secret,
        verify: (value) async {
          verified = true;
          return SessionAccount(
              id: 'person-1', label: 'Test Person', token: value);
        },
        save: (_) async {
          if (failSave) throw StateError('fixture-storage-failure');
          persisted = true;
        });
  });
  tearDown(() {
    app.token = null;
  });

  Future<void> open(WidgetTester tester,
      {bool exporting = false, bool staged = true}) async {
    await tester.pumpWidget(MaterialApp(
        home: StagedSessionTransfer(
            signedIn: exporting,
            findImport: () async => staged ? stagedImport : null,
            findExport: () async => staged ? stagedExport : null,
            serviceFactory: () => service,
            child: const Scaffold(body: Text('Ordinary app')))));
    await tester.pumpAndSettle();
  }

  Future<void> enterCredentials(WidgetTester tester,
      {String clientSecret = secret, bool exporting = false}) async {
    await tester.enterText(
        find.widgetWithText(TextField, 'Client secret'), clientSecret);
    await tester.enterText(
        find.widgetWithText(TextField, 'File password'), password);
    if (exporting) {
      await tester.enterText(
          find.widgetWithText(TextField, 'Confirm file password'), password);
    }
  }

  Future<void> finishCrypto(
      WidgetTester tester, bool Function() complete) async {
    for (var i = 0; i < 1000 && !complete(); i++) {
      await tester.pump(const Duration(milliseconds: 10));
      // Browser WebCrypto completes through real event-loop turns, whereas
      // the Dart fallback yields on the widget test's fake timer clock.
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
    }
    expect(complete(), isTrue);
    await tester.pumpAndSettle();
  }

  testWidgets('ordinary UI exposes no transfer controls without staged files',
      (tester) async {
    await open(tester, staged: false);
    expect(find.text('Ordinary app'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Verify session'), findsNothing);
    expect(find.text('Export encrypted file'), findsNothing);
  });

  testWidgets('staged import requires secret and never echoes wrong secret',
      (tester) async {
    await open(tester);
    await enterCredentials(tester, clientSecret: 'wrong-private-value');
    await tester.tap(find.text('Verify session'));
    await tester.pumpAndSettle();
    expect(find.textContaining('did not match'), findsOneWidget);
    expect(find.text('wrong-private-value'), findsNothing);
    expect(stagedImport.reads, 0);
    expect(persisted, isFalse);
  });

  testWidgets('closing staged prompt keeps the import file', (tester) async {
    await open(tester);
    expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'File password'))
            .obscureText,
        isTrue);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(stagedImport.deletions, 0);
    expect(persisted, isFalse);
    expect(find.text('Ordinary app'), findsOneWidget);
  });

  testWidgets('verified account needs confirmation before save and deletion',
      (tester) async {
    await open(tester);
    await enterCredentials(tester);
    await tester.tap(find.text('Verify session'));
    await finishCrypto(tester, () => verified);
    expect(find.text('Test Person'), findsOneWidget);
    expect(persisted, isFalse);
    expect(stagedImport.deletions, 0);
    await tester.tap(find.text('Import this account'));
    await tester.pumpAndSettle();
    expect(persisted, isTrue);
    expect(stagedImport.deletions, 1);
    expect(find.text('ADB staged session import'), findsNothing);
  });

  testWidgets('declining verified account keeps the file and session',
      (tester) async {
    await open(tester);
    await enterCredentials(tester);
    await tester.tap(find.text('Verify session'));
    await finishCrypto(tester, () => verified);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(persisted, isFalse);
    expect(stagedImport.deletions, 0);
  });

  testWidgets('failed token saving never deletes staged file', (tester) async {
    failSave = true;
    await open(tester);
    await enterCredentials(tester);
    await tester.tap(find.text('Verify session'));
    await finishCrypto(tester, () => verified);
    await tester.tap(find.text('Import this account'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not save'), findsOneWidget);
    expect(persisted, isFalse);
    expect(stagedImport.deletions, 0);
  });

  testWidgets(
      'successful import still cleans up after login subtree is replaced',
      (tester) async {
    final saveFinished = Completer<void>();
    service = SessionTransferService(
        clientId: 'client-1',
        clientSecret: secret,
        verify: (value) async {
          verified = true;
          return SessionAccount(
              id: 'person-1', label: 'Test Person', token: value);
        },
        save: (_) async {
          persisted = true;
          await saveFinished.future;
        });
    await open(tester);
    await enterCredentials(tester);
    await tester.tap(find.text('Verify session'));
    await finishCrypto(tester, () => verified);
    await tester.tap(find.text('Import this account'));
    await tester.pumpWidget(const MaterialApp(home: Text('Signed in')));
    saveFinished.complete();
    await tester.pumpAndSettle();
    expect(stagedImport.deletions, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('staged export writes encrypted data without normal export UI',
      (tester) async {
    await open(tester, exporting: true);
    await enterCredentials(tester, exporting: true);
    await tester.tap(find.text('Export encrypted file'));
    await finishCrypto(tester, () => stagedExport.bytes != null);
    expect(find.textContaining('Encrypted session saved'), findsOneWidget);
    final data = await tester.runAsync(() => SessionTransferCodec()
        .decrypt(stagedExport.bytes!, password, expectedClientId: 'client-1'));
    expect(data!.token.accessToken, token.accessToken);
    expect(persisted, isFalse);
    expect(find.text('Export encrypted file'), findsNothing);
  });
}
