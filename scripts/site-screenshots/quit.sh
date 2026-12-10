#!/bin/zsh
# quit.sh <pid>: quit a VJDeck process through its menu and its own "Quit VJDeck?" dialog,
# with Accessibility actions only (no keystrokes reach other apps).
P=${1:?pid}
osascript -e "tell application \"System Events\" to tell (first process whose unix id is $P) to click menu item \"Quit VJDeck\" of menu 1 of menu bar item \"VJDeck\" of menu bar 1" >/dev/null 2>&1 &
for i in {1..40}; do
  sleep 0.3
  osascript -e "tell application \"System Events\" to tell (first process whose unix id is $P)
    repeat with w in windows
      try
        click button \"Quit\" of w
        return
      end try
    end repeat
  end tell" >/dev/null 2>&1
  kill -0 $P 2>/dev/null || exit 0
done
echo "VJDeck ($P) did not quit" >&2
exit 1
