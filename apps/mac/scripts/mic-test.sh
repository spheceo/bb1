#!/bin/zsh
# The client's microphone, end to end on one Mac: a test client sends a tone as its mic, a test host plays it into
# bb1 mic, and a third copy records from bb1 mic like any app would. Needs build/bb1.app (scripts/bundle.sh).
# On GitHub's throwaway Macs it installs the driver itself; on yours, add it in bb1's Settings first.
set -uo pipefail
cd "${0:A:h:h}"
bin=build/bb1.app/Contents/MacOS/bb1
driver=/Library/Audio/Plug-Ins/HAL/bb1-mic.driver
export BB1_NO_PROMPT=1 BB1_NO_CLIPBOARD=1 BB1_NO_AUDIO=1 BB1_LOG_NAME=mic-test
T=$(mktemp -d)
port=47980
fail=0
result() { if [[ $1 == 0 ]]; then echo "PASS  $2"; else echo "FAIL  $2"; fail=1; fi; }

if [[ ! -d $driver && "${GITHUB_ACTIONS:-}" == true ]]; then
  installed_here=1
  sudo perl -e 'alarm 60; exec @ARGV' $bin mic install; result $? "bb1 installs it"
  ls -ld $driver
fi
codesign -d --entitlements - build/bb1.app 2>/dev/null | grep -q "device.audio-input"
result $? "macOS will let bb1 ask for the microphone"
for i in {1..30}; do
  devices=$(system_profiler SPAudioDataType 2>/dev/null)
  grep -q "bb1 mic:" <<< "$devices" && break
  sleep 1
done
echo "$devices"
grep -q "bb1 mic:" <<< "$devices"; result $? "macOS lists bb1 mic"
! grep -q "bb1 mic feed" <<< "$devices"; result $? "its other half is hidden"

BB1_SUPPORT_DIR=$T/host $bin host --headless --synthetic --port $port >$T/host.log 2>&1 &
host=$!
trap 'kill $host 2>/dev/null' EXIT
sleep 3
key=$(BB1_SUPPORT_DIR=$T/host $bin host --show-key)
BB1_SUPPORT_DIR=$T/client perl -e 'alarm 60; exec @ARGV' $bin client --headless --mic-tone --seconds 14 --host 127.0.0.1:$port --key "$key" >$T/client.log 2>&1 &
client=$!
sleep 5
perl -e 'alarm 40; exec @ARGV' $bin mic listen 4; heard=$?
result $heard "an app recording from bb1 mic hears the client's tone"
wait $client
sleep 1
perl -e 'alarm 40; exec @ARGV' $bin mic listen 2; after=$?
[[ $after == 3 ]]; result $? "silent again once the client has left"
if [[ -n "${installed_here:-}" ]]; then
  sudo perl -e 'alarm 60; exec @ARGV' $bin mic remove; result $? "bb1 removes it"
  [[ ! -e $driver ]]; result $? "and leaves nothing behind"
fi
grep "mic" $T/host.log | sed 's/^/host:   /'
grep "mic" $T/client.log | sed 's/^/client: /'
if (( fail )); then tail -30 $T/host.log; tail -30 $T/client.log; fi
exit $fail
