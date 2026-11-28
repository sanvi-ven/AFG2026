import 'url_cleanup_service_stub.dart'
    if (dart.library.html) 'url_cleanup_service_web.dart';

/// replace the browser's current URL with [path] without reloading, so a
/// one-time token in the query string doesn't linger in history. No-op off web.
void replaceBrowserUrl(String path) => replaceBrowserUrlImpl(path);
