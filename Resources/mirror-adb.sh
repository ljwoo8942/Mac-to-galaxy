#!/bin/sh
set -eu

# scrcpy 5.2 also handles dropped files and APKs when input is enabled.
# Only its bundled server needs a file transfer during USB mirroring.
case "$1" in
    start-server|devices) ;;
    -s)
        case "$3" in
            forward|reverse|shell) ;;
            push)
                test "$#" -eq 5
                test "$4" = "$SCRCPY_SERVER_PATH"
                test "$5" = /data/local/tmp/scrcpy-server.jar
                ;;
            *) exit 1 ;;
        esac
        ;;
    *) exit 1 ;;
esac
exec "${0%/*}/../Helpers/adb" "$@"
