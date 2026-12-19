#!/bin/bash
# Install "Send to NAS" on this Mac. Safe to run repeatedly.
#
#   ./install.sh
#
# Commands are SYMLINKED out of this repo, so editing the repo edits the live
# tool — there is no second copy to drift out of date. Only the compiled app is
# a build artefact (it is rebuilt from gui/main.swift, never committed).

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$HOME/.local/bin"
APP="$HOME/Applications/Send to NAS.app"
SERVICES="$HOME/Library/Services"
STATE="$HOME/.local/share/send-to-nas"
CONFIG="$HOME/.config/send-to-nas/config"
# host alias comes from the user's config; "nas" is only the default
NAS_ALIAS=$( [ -f "$CONFIG" ] && sed -n 's/^[[:space:]]*NAS[[:space:]]*=[[:space:]]*//p' "$CONFIG" | tail -1 )
NAS_ALIAS=${NAS_ALIAS:-nas}
ok(){ printf '  \033[32m✓\033[0m %s\n' "$1"; }
warn(){ printf '  \033[33m!\033[0m %s\n' "$1"; }

echo "Installing Send to NAS…"

# 1. dependencies
for dep in pv trash; do
  if command -v "$dep" >/dev/null 2>&1; then ok "$dep present"
  else
    if command -v brew >/dev/null 2>&1; then brew install "$dep" >/dev/null 2>&1 && ok "$dep installed"
    else warn "$dep missing and Homebrew not found — install $dep manually"; fi
  fi
done

# 2. command-line tools (symlinks into the repo)
mkdir -p "$BIN"
for f in send-to-nas send-to-nas-rollback; do
  chmod +x "$HERE/bin/$f"
  ln -sfn "$HERE/bin/$f" "$BIN/$f"
done
ok "commands symlinked into $BIN"
case ":$PATH:" in *":$BIN:"*) ;; *) warn "$BIN is not on your PATH (fine for the GUI, needed for terminal use)";; esac

# 3. GUI app (compiled from source — this is the only build step)
if command -v swiftc >/dev/null 2>&1; then
  mkdir -p "$APP/Contents/MacOS"
  cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Send to NAS</string>
  <key>CFBundleDisplayName</key><string>Send to NAS</string>
  <key>CFBundleIdentifier</key><string>local.aik.sendtonas</string>
  <key>CFBundleExecutable</key><string>SendToNAS</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
  # Some Command Line Tools releases ship an SDK whose SwiftUI needs a macro
  # plugin they lack (@State fails). Fall back to the older SDKs that sit next to it.
  built=""; built_sdk=""
  for sdk in "" $(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX[0-9]*.sdk 2>/dev/null | sort -rV); do
    if swiftc -parse-as-library -O -target arm64-apple-macos13 ${sdk:+-sdk "$sdk"} \
         -o "$APP/Contents/MacOS/SendToNAS" "$HERE/gui/main.swift" 2>/tmp/stn-build.log; then
      built=1; built_sdk=$sdk; ok "GUI compiled → $APP${sdk:+ (SDK $(basename "$sdk"))}"; break
    fi
  done
  [ -n "$built" ] || warn "GUI failed to compile — see /tmp/stn-build.log"
  # icon: drawn by gui/make-icon.swift, so the repo holds no binary artwork
  mkdir -p "$APP/Contents/Resources"
  iconset="$(mktemp -d)/AppIcon.iconset"
  if swift "$HERE/gui/make-icon.swift" "$iconset" 2>>/tmp/stn-build.log \
     && iconutil -c icns "$iconset" -o "$APP/Contents/Resources/AppIcon.icns"; then
    touch "$APP"   # make Finder and the Dock pick up the new icon
    ok "app icon drawn"
  else
    warn "app icon failed — see /tmp/stn-build.log"
  fi
  rm -rf "$(dirname "$iconset")"

  # Finder right-click item (a Finder Sync extension, like BetterZip's). It sits
  # inside the app and needs a signature; an ad-hoc one is enough on this Mac.
  # Order matters: sign the extension first, then the app that contains it.
  APPEX="$APP/Contents/PlugIns/SendToNASFinder.appex"
  rm -rf "$APPEX"; mkdir -p "$APPEX/Contents/MacOS"
  cp "$HERE/finder/Info.plist" "$APPEX/Contents/Info.plist"
  if [ -n "$built" ] && swiftc -O -target arm64-apple-macos13 ${built_sdk:+-sdk "$built_sdk"} \
       -module-name SendToNASFinder -application-extension -Xlinker -e -Xlinker _NSExtensionMain \
       -o "$APPEX/Contents/MacOS/SendToNASFinder" "$HERE/finder/FinderSync.swift" 2>>/tmp/stn-build.log \
     && codesign -f -s - --entitlements "$HERE/finder/extension.entitlements" "$APPEX" 2>>/tmp/stn-build.log \
     && codesign -f -s - "$APP" 2>>/tmp/stn-build.log; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R "$APP"
    pluginkit -a "$APPEX" && pluginkit -e use -i local.aik.sendtonas.finder
    ok "Finder right-click item installed"
  else
    rm -rf "$APP/Contents/PlugIns"
    warn "Finder right-click item failed to build — see /tmp/stn-build.log (the Quick Action still works)"
  fi
else
  warn "swiftc not found — install Xcode Command Line Tools (xcode-select --install)"
fi

# 4. Finder Quick Action (copied, not symlinked: the Services system dislikes symlinked bundles)
mkdir -p "$SERVICES"
rm -rf "$SERVICES/Send to NAS.workflow"
cp -R "$HERE/quickaction/Send to NAS.workflow" "$SERVICES/"
/System/Library/CoreServices/pbs -flush 2>/dev/null
ok "Quick Action installed (enable once in System Settings → … → Finder extensions)"

# 4b. first-run config
if [ ! -f "$CONFIG" ]; then
  mkdir -p "$(dirname "$CONFIG")"
  cp "$HERE/config.example" "$CONFIG"
  warn "created $CONFIG from the example — set NAS= and BASE= for your setup"
else
  ok "config present at $CONFIG"
fi

# 5. runtime state (never in the repo — it is data, not code)
mkdir -p "$STATE"/{queue,events,manifests}
ok "state directories ready under $STATE"

# 6. prerequisites this tool cannot install for you
if ssh -o BatchMode=yes -o ConnectTimeout=5 "$NAS_ALIAS" true 2>/dev/null; then
  ok "ssh alias '$NAS_ALIAS' reachable"
else
  warn "ssh alias '$NAS_ALIAS' not reachable — add a Host entry to ~/.ssh/config, e.g.:
        Host $NAS_ALIAS
            HostName nas.local        # your NAS hostname or IP
            Port 22
            User <your-nas-user>
            IdentityFile ~/.ssh/<your-key>
            IdentityAgent none        # if you use the 1Password SSH agent

        It must work non-interactively: ssh $NAS_ALIAS true"
fi

echo
echo "Done. Select files in Finder → right-click → Send to NAS"
