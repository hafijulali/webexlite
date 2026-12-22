import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/app_updates.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/init.dart' as app;

class _FlushBox implements Box<dynamic> {
  _FlushBox({this.open = true});
  bool open;
  int flushes = 0;
  @override
  bool get isOpen => open;
  @override
  Future<void> flush() async {
    flushes++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUp(() {
    app.settingsDatabase = null;
    app.accountsDatabase = null;
    app.accountCoordinator = null;
    app.legacyDatabaseBoxes.clear();
    app.databaseRestoreInProgress.value = false;
  });
  tearDown(() {
    app.settingsDatabase = null;
    app.legacyDatabaseBoxes.clear();
    app.databaseRestoreInProgress.value = false;
  });

  test('update handoff flushes legacy stores without closing or resetting them',
      () async {
    final box = _FlushBox();
    final legacyWasEnabled = useLegacyDatabases;
    useLegacyDatabases = true;
    addTearDown(() => useLegacyDatabases = legacyWasEnabled);
    app.legacyDatabaseBoxes['messages'] = box;
    await prepareForAppUpdateHandoff();
    expect(box.flushes, 1);
    expect(box.open, isTrue);
  });

  test('update handoff aborts during database restore', () async {
    final box = _FlushBox();
    app.settingsDatabase = box;
    app.databaseRestoreInProgress.value = true;
    await expectLater(prepareForAppUpdateHandoff(), throwsStateError);
    expect(box.flushes, 0);
  });

  test('update handoff refuses closed settings storage', () async {
    app.settingsDatabase = _FlushBox(open: false);
    await expectLater(prepareForAppUpdateHandoff(), throwsStateError);
  });
}
