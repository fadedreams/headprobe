#!/usr/bin/env bash
# Step 1 test: random balancing should spread requests roughly evenly.
set -u
cd "$(dirname "$0")"
mkdir -p logs
pkill -f "nginx -p $PWD" 2>/dev/null; sleep 0.5
nginx -p "$PWD" -c nginx.conf || { echo "nginx failed to start"; exit 1; }
sleep 1

PASS=0; FAIL=0
check() { if [ "$2" = "true" ]; then echo "  PASS  $1"; PASS=$((PASS+1)); else echo "  FAIL  $1"; FAIL=$((FAIL+1)); fi; }

echo "1) 3000 requests, 3 equal backends"
out=$(ab -k -n 3000 -c 20 http://127.0.0.1:8080/ 2>/dev/null)
failed=$(echo "$out" | awk '/Failed requests/{print $3}')
read a b c <<<"$(curl -s localhost:8080/hits)"
echo "     hits 9001/9002/9003 = $a / $b / $c"

check "no failed requests"            "$([ "$failed" = 0 ] && echo true || echo false)"
check "all 3000 requests were served" "$([ $((a+b+c)) -eq 3000 ] && echo true || echo false)"
# random picking: each backend should get about 33%, allow 28%..38%
ok=true
for n in $a $b $c; do [ $((n*100/3000)) -ge 28 ] && [ $((n*100/3000)) -le 38 ] || ok=false; done
check "each backend got between 28% and 38%" "$ok"

echo; echo "Result: $PASS passed, $FAIL failed"
nginx -p "$PWD" -s stop 2>/dev/null
[ "$FAIL" = 0 ]
