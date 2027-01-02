#!/bin/zsh
# A stream to the other side of the world, on this Mac: a test host and client with far-away-line.py between them
# (300 ms round trip, 2% of packets lost, 6 Mbps). The picture must keep moving, without reconnecting.
# BB1_SYNTHETIC_DETAIL=4k streams a 4K screen. Options go to the line: --delay 190 --mbps 3 --loss 7
# Needs a second loopback address; it asks for your password to add it: sudo ifconfig lo0 alias 127.0.0.2
set -uo pipefail
cd "${0:A:h:h}"
swift build >/dev/null || exit 1
bin=.build/debug/bb1
ifconfig lo0 | grep -q "127.0.0.2" || sudo ifconfig lo0 alias 127.0.0.2 || exit 1
export BB1_NO_PROMPT=1 BB1_NO_CLIPBOARD=1 BB1_NO_AUDIO=1 BB1_LOG_NAME=test BB1_SYNTHETIC_DETAIL=${BB1_SYNTHETIC_DETAIL:-1} BB1_TEST_AWAY=1
[[ -n ${NEARBY:-} ]] && unset BB1_TEST_AWAY # NEARBY=1: as on a home network (with --delay 2 --loss 0 --mbps 300)
T=$(mktemp -d)
port=$((48000 + RANDOM % 1000 * 2)) # a new one each time: while the last run's is still taken, the client finds the host without the line
seconds=${SECONDS_TO_RUN:-60}
BB1_SUPPORT_DIR=$T/host $bin host --headless --synthetic --port $port >$T/host.log 2>&1 &
host=$!
for i in {1..40}; do nc -z 127.0.0.1 $port 2>/dev/null && break; sleep 0.5; done
sleep 2
python3 scripts/far-away-line.py 127.0.0.2 127.0.0.1 $port "$@" >$T/line.log 2>&1 &
line=$!
trap 'kill $host $line 2>/dev/null; wait' EXIT
sleep 1
kill -0 $line 2>/dev/null || { echo "The line didn't start:"; cat $T/line.log; exit 1; }
key=$(BB1_SUPPORT_DIR=$T/host $bin host --show-key)
BB1_SUPPORT_DIR=$T/client perl -e 'alarm 200; exec @ARGV' $bin client --headless --seconds $seconds --host 127.0.0.2:$port --key "$key" >$T/client.log 2>&1

grep -E "stats: shown" $T/client.log | sed -E 's/^.*stats: //; s/ · sound.*//'
echo "---- host"
grep -E "of full quality|recover|rebuild|ended" $T/host.log | sed 's/^20[0-9-]* //'
echo "---- line: $(tail -1 $T/line.log)"
python3 - $T/client.log <<'PY'
import re, sys
log = open(sys.argv[1]).read()
fps = [int(x) for x in re.findall(r"stats: shown (\d+) fps", log)]
settled = fps[10:]
frozen = sum(f == 0 for f in settled)
average = sum(settled) / max(1, len(settled))
reconnects = len(re.findall(r"client: reconnecting", log))
reopened = log.count("reopening the video path")
keyframes = sum(int(x) for x in re.findall(r"keyframe req (\d+) · decode", log))
latency = sorted(int(x) for x in re.findall(r"capture→shown avg (\d+)", log)[10:])
pauses = sorted(int(x) for x in re.findall(r"longest pause (\d+) ms", log)[10:])
print(f"RESULT: {average:.0f} fps, {frozen} of {len(settled)} seconds frozen, longest pause {pauses[-1] if pauses else '-'} ms (usually {pauses[len(pauses) // 2] if pauses else '-'}), "
      f"{latency[len(latency) // 2] if latency else '-'} ms behind, "
      f"{reconnects} reconnects, video path reopened {reopened} times, {keyframes} keyframes asked for")
sys.exit(0 if len(settled) > 20 and frozen <= len(settled) * 0.1 and average >= 20 and reconnects == 0 else 1)
PY
result=$?
[[ $result == 0 ]] && echo PASS || { echo FAIL; tail -40 $T/client.log; tail -20 $T/host.log; tail -5 $T/line.log; }
exit $result
