export 'app_update_contract.dart';
export 'app_update_platform_native.dart'
    if (dart.library.js_interop) 'app_update_platform_web.dart'
    show createAppUpdatePlatform;
