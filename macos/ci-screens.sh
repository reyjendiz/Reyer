#!/bin/sh
# CI check: opens Reyer empty, with a test video and with a test track, and screenshots each.
# usage: ci-screens.sh <Reyer.app> <output folder>
set -u
app=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
out=$2
mkdir -p "$out"
cd "$out"
ffmpeg -y -loglevel error -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440 -t 30 -pix_fmt yuv420p -shortest video.mp4
ffmpeg -y -loglevel error -f lavfi -i sine=frequency=330 -t 30 -metadata title="Test Track" -metadata artist="Reyer" -metadata album="CI" audio.mp3

shoot() {
    name=$1; shift
    open --env REYER_DEBUG=1 --stdout "$PWD/$name.log" --stderr "$PWD/$name.log" -a "$app" "$@"
    sleep 6
    screencapture -x "$name.png" || true
    pkill -x Reyer || true
    sleep 2
    echo "== $name"
    grep -E "^\[reyer\]|Error|error|VO:|Video:|failed" "$name.log" | head -20
}

shoot idle
shoot video "$PWD/video.mp4"
shoot audio "$PWD/audio.mp3"
