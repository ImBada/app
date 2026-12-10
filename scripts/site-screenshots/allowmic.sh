#!/bin/zsh
# allowmic.sh [seconds]: watch for the microphone prompt of the "VJDeck Shots" copy and allow it.
# Auto Sync listens through the microphone permission. A copy with a new ad-hoc signature
# asks again; the prompt can come at launch or when Auto Sync starts. Other prompts are left alone.
local seconds=${1:-15}
local end=$(( SECONDS + seconds ))
while (( SECONDS < end )); do
  r=$(osascript -e 'tell application "System Events"
    if not (exists process "UserNotificationCenter") then return ""
    tell process "UserNotificationCenter"
      repeat with w in windows
        set t to ""
        try
          set t to (value of static texts of w) as text
        end try
        if t contains "VJDeck Shots" then
          repeat with b in buttons of w
            if name of b is in {"허용", "Allow", "許可"} then
              click b
              return "allowed: " & t
            end if
          end repeat
        end if
      end repeat
    end tell
    return ""
  end tell' 2>/dev/null)
  [[ -n $r ]] && echo "$r"
  sleep 0.3
done
