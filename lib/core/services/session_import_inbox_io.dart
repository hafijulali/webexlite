import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'session_import_inbox.dart';

const _maxSessionBytes = 64 * 1024;

// Staging is a sequential developer workflow. Do not modify these paths through
// ADB during a transfer: Dart path checks and deletion are not one atomic action.

Future<PendingSessionImport?> findPendingSessionImport() async {
  if (!Platform.isAndroid) return null;
  final directory = await getExternalStorageDirectory();
  return directory == null
      ? null
      : findPendingSessionImportInDirectory(directory);
}

Future<PendingSessionImport?> findPendingSessionImportInDirectory(
    Directory directory) async {
  final file = File('${directory.path}/session-import.webexsession');
  if (await FileSystemEntity.type(file.path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return null;
  }
  await _validateRegularFile(file, _maxSessionBytes);
  return _PendingSessionImport(file);
}

Future<PendingSessionExport?> findPendingSessionExport() async {
  if (!Platform.isAndroid) return null;
  final directory = await getExternalStorageDirectory();
  return directory == null
      ? null
      : findPendingSessionExportInDirectory(directory);
}

Future<PendingSessionExport?> findPendingSessionExportInDirectory(
    Directory directory) async {
  final request = File('${directory.path}/session-export.request.json');
  if (await FileSystemEntity.type(request.path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return null;
  }
  final snapshot = await _readRegularFile(request, 256);
  try {
    final decoded = jsonDecode(utf8.decode(snapshot));
    if (decoded is! Map<String, dynamic> ||
        decoded.length != 2 ||
        decoded['version'] is! int ||
        decoded['version'] != 1 ||
        decoded['action'] != 'export') {
      throw const FormatException();
    }
  } on FormatException {
    throw const FormatException('Invalid session export request.');
  }
  return _PendingSessionExport(
      request, File('${directory.path}/session-export.webexsession'), snapshot);
}

class _PendingSessionExport implements PendingSessionExport {
  _PendingSessionExport(this._request, this._output, this._snapshot);

  final File _request;
  final File _output;
  final Uint8List _snapshot;
  bool _used = false;

  @override
  Future<bool> write(Uint8List encryptedBytes) async {
    if (_used) return false;
    _used = true;
    if (encryptedBytes.isEmpty || encryptedBytes.length > _maxSessionBytes) {
      throw const FormatException('Session file has an invalid size.');
    }
    final bytes = Uint8List.fromList(encryptedBytes);
    if (!await _matches(_request, _snapshot)) return false;
    if (await FileSystemEntity.type(_output.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return false;
    }
    try {
      // Exclusive creation preserves any previously staged export artifact.
      await _output.create(exclusive: true);
    } on FileSystemException {
      if (await FileSystemEntity.type(_output.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return false;
      }
      rethrow;
    }
    if (await FileSystemEntity.type(_output.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    await _output.writeAsBytes(bytes, flush: true);
    if (!await _matches(_request, _snapshot)) return false;
    await _request.delete();
    return true;
  }
}

class _PendingSessionImport implements PendingSessionImport {
  _PendingSessionImport(this._file);

  final File _file;
  Uint8List? _snapshot;

  @override
  Future<Uint8List> read() async {
    _snapshot = null;
    final bytes = await _readRegularFile(_file, _maxSessionBytes);
    _snapshot = Uint8List.fromList(bytes);
    return bytes;
  }

  @override
  Future<bool> deleteAfterImport() async {
    final snapshot = _snapshot;
    if (snapshot == null || !await _matches(_file, snapshot)) return false;
    await _file.delete();
    _snapshot = null;
    return true;
  }
}

Future<void> _validateRegularFile(File file, int limit) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const FormatException('Session file must be a regular file.');
  }
  final size = await file.length();
  if (size == 0 || size > limit) {
    throw const FormatException('Session file has an invalid size.');
  }
}

Future<Uint8List> _readRegularFile(File file, int limit) async {
  await _validateRegularFile(file, limit);
  final input = await file.open();
  final builder = BytesBuilder(copy: false);
  try {
    while (true) {
      final chunk = await input.read(8192);
      if (chunk.isEmpty) break;
      if (builder.length + chunk.length > limit) {
        throw const FormatException('Session file has an invalid size.');
      }
      builder.add(chunk);
    }
  } finally {
    await input.close();
  }
  await _validateRegularFile(file, limit);
  if (builder.isEmpty) {
    throw const FormatException('Session file has an invalid size.');
  }
  return builder.takeBytes();
}

Future<bool> _matches(File file, Uint8List snapshot) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return false;
  }
  if (await file.length() != snapshot.length) return false;
  final current = await _readRegularFile(file, snapshot.length);
  if (current.length != snapshot.length) return false;
  for (var index = 0; index < current.length; index++) {
    if (current[index] != snapshot[index]) return false;
  }
  return true;
}
