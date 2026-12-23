import 'package:flutter/foundation.dart';

import '../constants/constants.dart';

int _lastExportMicros = 0;

String exportZipName(String descriptor) {
  // A browser clock may report millisecond precision even for successive exports.
  final now = DateTime.now().microsecondsSinceEpoch;
  _lastExportMicros = now > _lastExportMicros ? now : _lastExportMicros + 1;
  final stamp =
      DateTime.fromMicrosecondsSinceEpoch(_lastExportMicros, isUtc: true)
          .toIso8601String()
          .replaceAll(':', '-');
  final appName = Constants().appName.toLowerCase();
  final platform = kIsWeb ? 'web' : defaultTargetPlatform.name.toLowerCase();
  return '$appName-$descriptor-$platform-$stamp.zip';
}
