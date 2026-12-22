import 'dart:async';

import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/session_transfer_platform.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/login_page/login_gateway.dart';

class _BarrierBox extends Fake implements Box<dynamic> {
  final entries = <dynamic, dynamic>{};
  String? blockedKey;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  bool get isOpen => true;
  @override
  Future<void> delete(dynamic key) async {
    if (key == blockedKey) {
      entered.complete();
      await release.future;
    }
    entries.remove(key);
  }

  @override
  Future<void> put(dynamic key, dynamic value) async => entries[key] = value;
}

void main() {
  setUp(() => useLegacyDatabases = true);
  tearDown(() => useLegacyDatabases = false);
  Token credential(String name) => Token(
      accessToken: name,
      refreshToken: 'refresh-$name',
      expiresIn: DateTime.utc(2030));
  late _BarrierBox settings;
  setUp(() {
    settings = _BarrierBox();
    app.settingsDatabase = settings;
    app.currentUserDatabase = null;
    app.token = null;
    app.accessToken = null;
    dotenv.loadFromString(
        envString: 'CLIENT_ID=client-fixture\nCLIENT_SECRET=secret-fixture');
  });
  tearDown(() {
    app.settingsDatabase = null;
    app.currentUserDatabase = null;
    app.token = null;
    app.accessToken = null;
    dotenv.clean();
  });

  test(
      'a newer account cannot be overwritten while pending OAuth cleanup waits',
      () async {
    settings.blockedKey = WebexLoginGateway.pendingKey;
    final service = createSessionTransferService();
    final pending = service.save(credential('import'));
    final failure = expectLater(pending, throwsStateError);
    await settings.entered.future;
    app.currentAccountGeneration++;
    app.token = credential('newer-account');
    app.accessToken = 'newer-account';
    settings.release.complete();
    await failure;
    expect(app.accessToken, 'newer-account');
    expect(settings.entries[Constants().tokenSettingsKey], isNull);
  });

  test('closing transfer before its save boundary prevents activation',
      () async {
    settings.blockedKey = WebexLoginGateway.pendingKey;
    final service = createSessionTransferService();
    final pending = service.save(credential('import'));
    final failure = expectLater(pending, throwsStateError);
    await settings.entered.future;
    service.close();
    settings.release.complete();
    await failure;
    expect(app.token, isNull);
    expect(settings.entries[Constants().tokenSettingsKey], isNull);
  });

  test('a newer account cannot be overwritten while identity cleanup waits',
      () async {
    final identity = _BarrierBox()..blockedKey = 'me';
    app.currentUserDatabase = identity;
    final pending = WebexLoginGateway().saveToken(credential('import'));
    final failure = expectLater(pending, throwsStateError);
    await identity.entered.future;
    app.currentAccountGeneration++;
    app.token = credential('newer-account');
    app.accessToken = 'newer-account';
    identity.release.complete();
    await failure;
    expect(app.accessToken, 'newer-account');
    expect(settings.entries[Constants().tokenSettingsKey], isNull);
  });
}
