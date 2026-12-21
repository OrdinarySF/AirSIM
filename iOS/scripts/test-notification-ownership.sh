#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=$(mktemp -d "${TMPDIR:-/tmp}/airsim-notification.XXXXXX")
trap 'rm -rf "$OUT"' EXIT
python3 - "$ROOT" "$OUT" <<'PY'
from pathlib import Path
import sys
root, out = map(Path, sys.argv[1:])
s = (root/'AirSIM/BackgroundStandbyController.swift').read_text()
production = s[s.index('@MainActor\nfinal class SMSNotificationCoordinator'):]
fixture = (root/'NotificationOwnershipSmoke/main.swift').read_text()
extension = (root/'AirSIMNotificationService/NotificationService.swift').read_text().replace('import UserNotifications', '')
keys = (root/'AirSIM/E2EKeyStore.swift').read_text().replace('static let shared = KeychainE2EKeyStore()',
    'static let shared = KeychainE2EKeyStore(accessGroup: "fixture")')
for name, stub in [('CopyMatching','copy'), ('Add','add'), ('Update','update'), ('Delete','delete')]:
    keys = keys.replace('SecItem' + name + '(', 'FixtureKeychain.' + stub + '(')
assert 'SecItem' not in keys.replace('errSecItemNotFound', '')
(out/'Keys.swift').write_text(keys)
(out/'main.swift').write_text(fixture
    .replace('// PRODUCTION_EXTENSION', extension).replace('// PRODUCTION_NOTIFIERS', production))
PY
xcrun swiftc "$ROOT/Shared/PersonalStorage.swift" -parse-as-library "$OUT/main.swift" "$ROOT/AirSIM/E2ESMS.swift" \
  "$OUT/Keys.swift" "$ROOT/NotificationOwnershipSmoke/FixtureKeychain.swift" "$ROOT/AirSIM/E2ESMSPush.swift" \
  "$ROOT/AirSIM/CloudBox.swift" "$ROOT/AirSIM/CloudInbox.swift" -o "$OUT/checks"
"$OUT/checks"
