import 'dart:typed_data';

import 'session_import_inbox_stub.dart'
    if (dart.library.io) 'session_import_inbox_io.dart' as platform;

/// A staged encrypted file. Retain it until import has been persisted.
abstract interface class PendingSessionImport {
  Future<Uint8List> read();

  /// Deletes only the unchanged file most recently read by this handle.
  /// Call only after successful token persistence. I/O failures propagate.
  Future<bool> deleteAfterImport();
}

Future<PendingSessionImport?> findPendingSessionImport() =>
    platform.findPendingSessionImport();

/// A bounded file-triggered request to export an encrypted session.
abstract interface class PendingSessionExport {
  /// Writes once without overwriting an existing artifact. Returns false when
  /// the request changed or an artifact already exists. I/O failures propagate.
  Future<bool> write(Uint8List encryptedBytes);
}

Future<PendingSessionExport?> findPendingSessionExport() =>
    platform.findPendingSessionExport();
