#!/usr/bin/env bash
set -e

cd frontend

if command -v flutter >/dev/null 2>&1; then
  FLUTTER_BIN=$(command -v flutter)
elif [ -x "$PWD/.flutter-sdk/bin/flutter" ]; then
  FLUTTER_BIN="$PWD/.flutter-sdk/bin/flutter"
else
  git clone https://github.com/flutter/flutter.git --depth 1 -b stable .flutter-sdk
  FLUTTER_BIN="$PWD/.flutter-sdk/bin/flutter"
fi

"$FLUTTER_BIN" config --enable-web
"$FLUTTER_BIN" pub get
"$FLUTTER_BIN" build web --release --dart-define=API_BASE_URL="${API_BASE_URL:-https://api.yourdomain.com}"

# the online quote page (web/quote.html) reads the API base from this file
printf 'window.ANCHOR_API_BASE = "%s";\n' "${API_BASE_URL:-}" > build/web/quote-config.js
