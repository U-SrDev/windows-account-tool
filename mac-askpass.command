#!/bin/zsh
# sudo reads this answer directly; it is never printed in the app log.
/usr/bin/osascript -e 'text returned of (display dialog "Enter your Mac password to prepare the selected Windows drive." default answer "" with hidden answer buttons {"Cancel", "Continue"} default button "Continue" with title "Windows Drive Accounts")'
