import 'dart:typed_data';
import 'recovery_data_page.dart';
import 'recovery_storage_page.dart';

RecoveryDataOperations? androidRecoveryDataOperations(
        {Future<Uint8List> Function()? exportLogical}) =>
    null;

Future<T> withAndroidRecoveryMaintenance<T>(Future<T> Function() work) =>
    work();

Future<String?> measureAndroidAppFiles(String documents) async => null;

RecoveryStorageOperations? androidRecoveryStorageOperations(
        Future<String> Function()? findDirectory) =>
    null;
