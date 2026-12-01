#!/usr/bin/env bash
# Tests: headprobe avoids slow backends, respects weights and never leaks counters.
set -u
cd "$(dirname "$0")"
mkdir -p logs
pkill -f "nginx -p $PWD" 2>/dev/null; sleep 0.5
nginx -p "$PWD" -c nginx.conf || { echo "nginx failed to start"; exit 1; }
sleep 1

PASS=0; FAIL=0
check() { if [ "$2" = "true" ]; then echo "  PASS  $1"; PASS=$((PASS+1)); else echo "  FAIL  $1"; FAIL=$((FAIL+1)); fi; }
failed() { echo "$1" | awk '/Failed requests/{print $3}'; }

echo "1) Baseline: nginx round robin, one slow backend (9003)"
curl -s localhost:8080/reset >/dev/null
out=$(ab -k -n 3000 -c 40 http://127.0.0.1:8080/rr/ 2>/dev/null)
read a b c <<<"$(curl -s localhost:8080/hits)"
echo "     hits 9001/9002/9003 = $a / $b / $c"
rr_slow=$c

echo "2) headprobe, same slow backend"
curl -s localhost:8080/reset >/dev/null
out=$(ab -k -n 3000 -c 40 http://127.0.0.1:8080/ 2>/dev/null)
read a b c <<<"$(curl -s localhost:8080/hits)"
echo "     hits 9001/9002/9003 = $a / $b / $c"
check "no failed requests"                          "$([ "$(failed "$out")" = 0 ] && echo true || echo false)"
check "all 3000 requests were served"               "$([ $((a+b+c)) -eq 3000 ] && echo true || echo false)"
check "slow backend gets fewer requests than round robin" "$([ "$c" -lt "$rr_slow" ] && echo true || echo false)"
check "slow backend gets under 15% of requests"     "$([ $((c*100/3000)) -lt 15 ] && echo true || echo false)"

echo "3) Weights 3:1 on two equally fast servers (expect about 75% / 25%)"
curl -s localhost:8080/reset >/dev/null
out=$(ab -k -n 4000 -c 40 http://127.0.0.1:8080/weighted/ 2>/dev/null)
read a b c <<<"$(curl -s localhost:8080/hits)"
pct=$(( a * 100 / (a+b) ))
echo "     hits 9001/9002 = $a / $b  (9001 share = ${pct}%)"
check "no failed requests"                          "$([ "$(failed "$out")" = 0 ] && echo true || echo false)"
check "weight 3 server gets 70-80% of requests"     "$([ "$pct" -ge 70 ] && [ "$pct" -le 80 ] && echo true || echo false)"

echo "4) A weight of 0 must be rejected"
check "new() rejects weight 0"                      "$([ "$(curl -s localhost:8080/validate)" = rejected ] && echo true || echo false)"

echo "5) Counters: everything must be back to 0 when the load stops"
sleep 1
read x y z p q <<<"$(curl -s localhost:8080/inflight)"
echo "     in-flight main = $x / $y / $z   weighted = $p / $q"
check "no leaked in-flight counters"                "$([ $((x+y+z+p+q)) -eq 0 ] && echo true || echo false)"

echo; echo "Result: $PASS passed, $FAIL failed"
nginx -p "$PWD" -s stop 2>/dev/null
[ "$FAIL" = 0 ]
