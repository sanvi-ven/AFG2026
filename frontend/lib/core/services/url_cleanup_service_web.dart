// ignore_for_file: deprecated_member_use, avoid_web_libraries_in_flutter

import 'dart:html' as html;

/// web: swap the current history entry's URL in place
void replaceBrowserUrlImpl(String path) {
  html.window.history.replaceState(null, '', path);
}
