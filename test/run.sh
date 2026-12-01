#!/usr/bin/env bash
# Tests: headprobe avoids slow backends, respects weights, retries on other
# servers when one is dead, stops using failing servers and brings them back,
# reports its state with stats(), and never leaks counters.
set -u
cd "$(dirname "$0")"
mkdir -p logs
pkill -f "nginx -p $PWD" 2>/dev/null; sleep 0.5
nginx -p "$PWD" -c nginx.conf || { echo "nginx failed to start"; exit 1; }
sleep 1

PASS=0; FAIL=0
check() { if [ "$2" = "true" ]; then echo "  PASS  $1"; PASS=$((PASS+1)); else echo "  FAIL  $1"; FAIL=$((FAIL+1)); fi; }
# number of bad requests in an ab report: "Failed requests" plus "Non-2xx responses"
bad() { echo "$1" | awk '/Failed requests/{f=$3} /Non-2xx/{n=$3} END{print f+n}'; }
# /hits prints: 9001 9002 9003 dead-server-attempts same-server-twice 9004

echo "1) Baseline: nginx round robin, one slow backend (9003)"
curl -s localhost:8080/reset >/dev/null
out=$(ab -k -n 3000 -c 40 http://127.0.0.1:8080/rr/ 2>/dev/null)
read a b c t d e <<<"$(curl -s localhost:8080/hits)"
echo "     hits 9001/9002/9003 = $a / $b / $c"
rr_slow=$c

echo "2) headprobe, same slow backend"
curl -s localhost:8080/reset >/dev/null
out=$(ab -k -n 3000 -c 40 http://127.0.0.1:8080/ 2>/dev/null)
read a b c t d e <<<"$(curl -s localhost:8080/hits)"
echo "     hits 9001/9002/9003 = $a / $b / $c"
check "no failed requests"                          "$([ "$(bad "$out")" = 0 ] && echo true || echo false)"
check "all 3000 requests were served"               "$([ $((a+b+c)) -eq 3000 ] && echo true || echo false)"
check "slow backend gets fewer requests than round robin" "$([ "$c" -lt "$rr_slow" ] && echo true || echo false)"
check "slow backend gets under 15% of requests"     "$([ $((c*100/3000)) -lt 15 ] && echo true || echo false)"

echo "3) Weights 3:1 on two equally fast servers (expect about 75% / 25%)"
curl -s localhost:8080/reset >/dev/null
out=$(ab -k -n 4000 -c 40 http://127.0.0.1:8080/weighted/ 2>/dev/null)
read a b c t d e <<<"$(curl -s localhost:8080/hits)"
pct=$(( a * 100 / (a+b) ))
echo "     hits 9001/9002 = $a / $b  (9001 share = ${pct}%)"
check "no failed requests"                          "$([ "$(bad "$out")" = 0 ] && echo true || echo false)"
check "weight 3 server gets 70-80% of requests"     "$([ "$pct" -ge 70 ] && [ "$pct" -le 80 ] && echo true || echo false)"

echo "4) Bad options must be rejected (weight 0, max_fails -1)"
check "new() rejects bad options"                   "$([ "$(curl -s localhost:8080/validate)" = rejected ] && echo true || echo false)"

echo "5) Retries: two good servers plus one dead server (9099)"
curl -s localhost:8080/reset >/dev/null
out=$(ab -k -n 3000 -c 40 http://127.0.0.1:8080/retry/ 2>/dev/null)
read a b c t d e <<<"$(curl -s localhost:8080/hits)"
echo "     served by 9001/9002 = $a / $b   dead server tried $t times   same server tried twice: $d"
check "no failed requests despite the dead server"  "$([ "$(bad "$out")" = 0 ] && echo true || echo false)"
check "all 3000 requests were served by the good servers" "$([ $((a+b)) -eq 3000 ] && echo true || echo false)"
check "the dead server really was tried"            "$([ "$t" -gt 0 ] && echo true || echo false)"
check "no request tried the same server twice"      "$([ "$d" -eq 0 ] && echo true || echo false)"
check "health check: dead server tried under 200 times (was about 1960 without it)" "$([ "$t" -lt 200 ] && echo true || echo false)"

echo "6) Health checks: a server breaks, then is fixed (cooldown is 3 seconds)"
curl -s localhost:8080/reset >/dev/null
curl -s localhost:8080/break >/dev/null
out=$(ab -k -n 500 -c 20 http://127.0.0.1:8080/heal/ 2>/dev/null)
read a b c t d e <<<"$(curl -s localhost:8080/hits)"
echo "     while broken: served by 9001/9004 = $a / $e"
check "no failed requests while 9004 is broken"     "$([ "$(bad "$out")" = 0 ] && echo true || echo false)"
check "broken server served nothing"                "$([ "$e" -eq 0 ] && echo true || echo false)"
curl -s localhost:8080/fix >/dev/null
curl -s localhost:8080/reset >/dev/null
ab -k -n 200 -c 20 http://127.0.0.1:8080/heal/ >/dev/null 2>&1
read a b c t d e <<<"$(curl -s localhost:8080/hits)"
echo "     fixed, still in cooldown: 9001/9004 = $a / $e"
check "fixed server stays out during the cooldown"  "$([ "$e" -eq 0 ] && echo true || echo false)"
sleep 4
curl -s localhost:8080/reset >/dev/null
out=$(ab -k -n 400 -c 20 http://127.0.0.1:8080/heal/ 2>/dev/null)
read a b c t d e <<<"$(curl -s localhost:8080/hits)"
echo "     after the cooldown: 9001/9004 = $a / $e"
check "no failed requests after recovery"           "$([ "$(bad "$out")" = 0 ] && echo true || echo false)"
check "fixed server gets traffic again"             "$([ "$e" -gt 50 ] && echo true || echo false)"

echo "7) Retries: every server dead"
code=$(curl -s -o /dev/null --max-time 10 -w '%{http_code}' localhost:8080/alldead/)
echo "     HTTP status = $code"
check "answers with a 5xx error instead of hanging" "$([ "$code" -ge 500 ] 2>/dev/null && echo true || echo false)"

echo "8) stats() and reset()"
echo "     stats after test 7: $(curl -s localhost:8080/stats/alldead)"
r=$(curl -s localhost:8080/selftest_stats)
[ "$r" = ok ] || echo "     problem: $r"
check "stats() shows weights, in-flight and down servers; reset() clears them" "$([ "$r" = ok ] && echo true || echo false)"

echo "9) Counters: everything must be back to 0 when the load stops"
sleep 1
total=$(curl -s localhost:8080/inflight)
echo "     total in-flight across all balancers = $total"
check "no leaked in-flight counters"                "$([ "$total" -eq 0 ] && echo true || echo false)"

echo; echo "Result: $PASS passed, $FAIL failed"
nginx -p "$PWD" -s stop 2>/dev/null
[ "$FAIL" = 0 ]
