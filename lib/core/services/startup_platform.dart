export 'startup_platform_contract.dart';
export 'startup_platform_native.dart'
    if (dart.library.js_interop) 'startup_platform_web.dart'
    show createStartupPlatformActions;
