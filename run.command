#!/bin/zsh
cd "${0:A:h}"
umask 077
setopt PIPE_FAIL
/usr/bin/python3 ./prepare_windows_drive_direct.py 2>&1 | /usr/bin/tee ./last-run.log
result=$?
echo
read -k 1 '?Press any key to close this window...'
exit $result
