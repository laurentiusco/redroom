#!/bin/zsh
# Installs native macOS Finder Quick Actions ("Compress to Size with Redroom"
# and "Convert File Type with Redroom") into ~/Library/Services/.
set -euo pipefail
SERVICES="$HOME/Library/Services"

make_qa() {
  local name="$1" title="$2" action="$3"
  local dir="$SERVICES/${name}.workflow/Contents"
  mkdir -p "$dir"
  cat > "$dir/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>NSServices</key><array><dict>
<key>NSBackgroundColorName</key><string>background</string>
<key>NSIconName</key><string>NSActionTemplate</string>
<key>NSMenuItem</key><dict><key>default</key><string>${title}</string></dict>
<key>NSMessage</key><string>runWorkflowAsService</string>
<key>NSRequiredContext</key><dict><key>NSApplicationIdentifier</key><string>com.apple.finder</string></dict>
<key>NSSendFileTypes</key><array><string>public.item</string></array>
</dict></array></dict></plist>
EOF
  cat > "$dir/document.wflow" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>AMApplicationBuild</key><string>534</string>
<key>AMApplicationVersion</key><string>2.10</string>
<key>AMDocumentVersion</key><string>2</string>
<key>actions</key><array><dict><key>action</key><dict>
<key>AMAccepts</key><dict><key>Container</key><string>List</string><key>Optional</key><true/>
<key>Types</key><array><string>com.apple.cocoa.path</string></array></dict>
<key>AMActionVersion</key><string>2.0.3</string>
<key>AMApplication</key><array><string>Automator</string></array>
<key>AMProvides</key><dict><key>Container</key><string>List</string>
<key>Types</key><array><string>com.apple.cocoa.path</string></array></dict>
<key>ActionBundlePath</key><string>/System/Library/Automator/Run Shell Script.action</string>
<key>ActionName</key><string>Run Shell Script</string>
<key>ActionParameters</key><dict>
<key>COMMAND_STRING</key><string>f=\$(mktemp -t redroom-qa)
printf '%s\n' "\$@" &gt; "\$f"
open "redroom://${action}?list=\$f"</string>
<key>CheckedForUserDefaultShell</key><true/>
<key>inputMethod</key><integer>1</integer>
<key>shell</key><string>/bin/zsh</string>
<key>source</key><string></string></dict>
<key>BundleIdentifier</key><string>com.apple.RunShellScript</string>
<key>CFBundleVersion</key><string>2.0.3</string>
<key>CanShowSelectedItemsWhenRun</key><false/>
<key>CanShowWhenRun</key><true/>
<key>Class Name</key><string>RunShellScriptAction</string>
<key>InputUUID</key><string>1A2B3C4D-1111-4000-8000-000000000001</string>
<key>OutputUUID</key><string>1A2B3C4D-1111-4000-8000-000000000002</string>
<key>UUID</key><string>1A2B3C4D-1111-4000-8000-000000000003</string>
</dict></dict></array>
<key>connectors</key><dict/>
<key>workflowMetaData</key><dict>
<key>applicationBundleID</key><string>com.apple.finder</string>
<key>applicationBundleIDsByPath</key><dict><key>/System/Library/CoreServices/Finder.app</key><string>com.apple.finder</string></dict>
<key>applicationPath</key><string>/System/Library/CoreServices/Finder.app</string>
<key>inputTypeIdentifier</key><string>com.apple.Automator.fileSystemObject</string>
<key>outputTypeIdentifier</key><string>com.apple.Automator.nothing</string>
<key>presentationMode</key><integer>15</integer>
<key>processesInput</key><integer>0</integer>
<key>serviceApplicationBundleID</key><string>com.apple.finder</string>
<key>serviceApplicationPath</key><string>/System/Library/CoreServices/Finder.app</string>
<key>serviceInputTypeIdentifier</key><string>com.apple.Automator.fileSystemObject</string>
<key>serviceOutputTypeIdentifier</key><string>com.apple.Automator.nothing</string>
<key>serviceProcessesInput</key><integer>0</integer>
<key>systemImageName</key><string>NSActionTemplate</string>
<key>useAutomaticInputType</key><integer>0</integer>
<key>workflowTypeIdentifier</key><string>com.apple.Automator.servicesMenu</string>
</dict></dict></plist>
EOF
}

make_qa "Compress with Redroom" "Compress to Size with Redroom" "compress"
make_qa "Convert File Type with Redroom" "Convert File Type with Redroom" "convert"
/System/Library/CoreServices/pbs -flush 2>/dev/null || true
echo "Installed Finder Quick Actions in $SERVICES"
