#!/usr/bin/env sh

cd "$(dirname "$0")"

usage() {
    cat >&2 <<EOF
Usage: $0 <environment> [testcase...]
  environment  BASELINE, IPVS_LC or EWMA (case insensitive)
  testcase     testcase numbers to run, default: all of them
Environment variables:
  REPETITIONS       how many times every testcase runs (default 3); each
                    repetition sweeps all testcases before the next begins
  DURATION_SECONDS  length of each testcase (default 420)
  SEED              arrival trace seed of the first repetition, repetition N
                    uses SEED + N - 1; keep it equal across environments (default 42)
  PROMETHEUS_URL    remote-write to this Prometheus instead of writing CSV,
                    e.g. http://localhost:9090
Runs whose compressed CSV already exists are skipped, so rerunning the same
command after a failure resumes where it stopped.
Example: $0 ewma
Example: PROMETHEUS_URL=http://localhost:9090 $0 ewma 7 8
EOF
}

# Mean req/s per node from docs/TEST_SCENARIOS.md, positional to ./config.json nodes[]
testcase_rates() {
    case "$1" in
        1) echo "200,0,0,0" ;;
        2) echo "1600,0,0,0" ;;
        3) echo "200,200,200,200" ;;
        4) echo "800,800,800,800" ;;
        5) echo "800,400,400,400" ;;
        6) echo "3200,400,400,400" ;;
        7) echo "1600,800,800,400" ;;
        8) echo "1200,800,800,800" ;;
        *) return 1 ;;
    esac
}

if [ $# -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
    usage
    exit 1
fi

fail() {
    echo "Error: $*" >&2
    exit 1
}

CONFIG="config.json"

command -v jq > /dev/null || fail "jq is required to validate $CONFIG"
[ -f "$CONFIG" ] || fail "$CONFIG not found; copy config.json.example to $CONFIG and fill in every worker node"
jq -e . "$CONFIG" > /dev/null 2>&1 || fail "$CONFIG is not valid JSON"

NODE_COUNT="$(jq '.nodes | length' "$CONFIG")"
RATE_COUNT="$(testcase_rates 1 | awk -F, '{ print NF }')"
[ "$NODE_COUNT" = "$RATE_COUNT" ] ||
    fail "$CONFIG has $NODE_COUNT nodes but every testcase sends traffic to $RATE_COUNT"

jq -e '[.nodes[] | .hostname, .ip, .netinterface, .latency] | all(type == "string" and length > 0)' \
    "$CONFIG" > /dev/null ||
    fail "every node in $CONFIG needs a non-empty hostname, ip, netinterface and latency"

for field in hostname ip; do
    jq -e --arg field "$field" '[.nodes[][$field]] | length == (unique | length)' "$CONFIG" > /dev/null ||
        fail "every node in $CONFIG needs a distinct $field (still the config.json.example values?)"
done

# A wrong ip still gets traffic, just not to the node the results are attributed to
jq -r '.nodes[] | "\(.hostname) \(.ip)"' "$CONFIG" | while read -r hostname ip; do
    internal_ip="$(kubectl get node "$hostname" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')" ||
        fail "$CONFIG hostname $hostname is not a node of the cluster"
    [ "$internal_ip" = "$ip" ] ||
        fail "$CONFIG says $hostname is $ip but its InternalIP is $internal_ip"
done || exit 1

# k6 opens a new connection per request, so at a few thousand req/s the default
# table fills within seconds and requests fail with dial timeouts
conntrack_max="$(cat /proc/sys/net/netfilter/nf_conntrack_max 2> /dev/null || echo 524288)"
time_wait_seconds="$(cat /proc/sys/net/netfilter/nf_conntrack_tcp_timeout_time_wait 2> /dev/null || echo 30)"
[ "$conntrack_max" -ge 524288 ] && [ "$time_wait_seconds" -le 30 ] ||
    fail "conntrack on this host is too small for the load, run:
  sudo sysctl -w net.netfilter.nf_conntrack_max=524288 net.netfilter.nf_conntrack_tcp_timeout_time_wait=30"

SSH_USER="member"

# Delays on cni0 are lost whenever a worker reboots
verify_delays() {
    jq -r '.nodes[] | "\(.hostname) \(.ip) \(.latency)"' "$CONFIG" | while read -r hostname ip latency; do
        ssh "$SSH_USER@$ip" sudo -n tc qdisc show dev cni0 < /dev/null | grep -q "delay $latency" ||
            fail "$hostname has no $latency delay on cni0, run setup-nodes.sh"
    done
}

PROBERV2_TABLE="mirzaganteng"

# Results are attributed to the environment, so every worker has to route
# NodePort traffic through that environment's datapath
verify_datapath() {
    jq -r '.nodes[] | "\(.hostname) \(.ip)"' "$CONFIG" | while read -r hostname ip; do
        proxy_mode="$(ssh "$SSH_USER@$ip" curl -s --max-time 5 localhost:10249/proxyMode < /dev/null)"
        [ "$proxy_mode" = "$EXPECTED_PROXY_MODE" ] ||
            fail "$hostname runs kube-proxy in ${proxy_mode:-unknown} mode but $ENVIRONMENT needs $EXPECTED_PROXY_MODE, run setup-nodes.sh --proxy-mode $EXPECTED_PROXY_MODE"

        if [ "$ENVIRONMENT" = "IPVS_LC" ]; then
            ssh "$SSH_USER@$ip" sudo -n ipvsadm -Ln -t "$ip:30000" < /dev/null | grep -q " lc" ||
                fail "$hostname does not schedule NodePort 30000 with IPVS least connection"
        fi

        proberv2_rules="$(ssh "$SSH_USER@$ip" sudo -n nft list table ip "$PROBERV2_TABLE" < /dev/null 2> /dev/null)"
        if [ "$ENVIRONMENT" = "EWMA" ]; then
            printf '%s' "$proberv2_rules" | grep -q "numgen random" ||
                fail "$hostname has no proberv2 load balancing rule in nftables table $PROBERV2_TABLE"
        else
            [ -z "$proberv2_rules" ] ||
                fail "$hostname still has the proberv2 nftables table $PROBERV2_TABLE, remove proberv2 first"
        fi
    done
}

ENVIRONMENT="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
shift

case "$ENVIRONMENT" in
    BASELINE | EWMA) EXPECTED_PROXY_MODE="iptables" ;;
    IPVS_LC) EXPECTED_PROXY_MODE="ipvs" ;;
    *) fail "unknown environment: $ENVIRONMENT" ;;
esac

TESTCASES="${*:-1 2 3 4 5 6 7 8}"

for testcase in $TESTCASES; do
    testcase_rates "$testcase" > /dev/null || {
        echo "Error: unknown testcase: $testcase" >&2
        exit 1
    }
done

REPETITIONS="${REPETITIONS:-3}"
[ "$REPETITIONS" -gt 0 ] 2> /dev/null || fail "REPETITIONS must be a positive integer (got: $REPETITIONS)"

export DURATION_SECONDS="${DURATION_SECONDS:-420}"
FIRST_SEED="${SEED:-42}"

if [ -z "$PROMETHEUS_URL" ]; then
    # About 1 KB of CSV per request, so a suite fills the disk unless every run is compressed
    command -v zstd > /dev/null || fail "zstd is required to compress the k6 CSV, run: sudo apt install zstd"
else
    export K6_PROMETHEUS_RW_SERVER_URL="${PROMETHEUS_URL%/}/api/v1/write"
fi

mkdir -p dataset

# tmux scrollback is unreliable once k6 floods it, so the times also land on disk
RUN_TIMES_CSV="dataset/RUN_TIMES.csv"
[ -f "$RUN_TIMES_CSV" ] || echo "environment,testcase,repetition,started_at,ended_at" > "$RUN_TIMES_CSV"

# Recreates proberv2's nftables table and resets its in-memory EWMA scores, so a
# testcase does not inherit the routing weights of the previous one
restart_proberv2() {
    echo "Restarting proberv2"
    kubectl -n riset rollout restart daemonset/proberv2 &&
        kubectl -n riset rollout status daemonset/proberv2 --timeout=5m
}

for repetition in $(seq 1 "$REPETITIONS"); do
    # A fresh arrival trace per repetition, identical across environments
    export SEED=$((FIRST_SEED + repetition - 1))

    for testcase in $TESTCASES; do
        RUN_NAME="${ENVIRONMENT}_TESTCASE_${testcase}_REPETITION_${repetition}"
        K6_CSV="dataset/RPS_DATASET_${RUN_NAME}.csv"

        if [ -z "$PROMETHEUS_URL" ] && [ -f "$K6_CSV.zst" ]; then
            echo "Skipping testcase $testcase repetition $repetition on $ENVIRONMENT, $K6_CSV.zst already exists"
            continue
        fi

        if [ "$ENVIRONMENT" = "EWMA" ]; then
            restart_proberv2 || fail "proberv2 restart failed before testcase $testcase repetition $repetition"
        fi

        # Cooldown from the previous testcase, and settling time for fresh EWMA scores
        sleep 60

        verify_delays || exit 1
        verify_datapath || exit 1

        RATES="$(testcase_rates "$testcase")"
        export RATES

        if [ -n "$PROMETHEUS_URL" ]; then
            set -- -o experimental-prometheus-rw \
                --tag environment="$ENVIRONMENT" \
                --tag testcase="$testcase" \
                --tag repetition="$repetition"
        else
            set -- --out "csv=$K6_CSV"
        fi

        echo "Running testcase $testcase repetition $repetition/$REPETITIONS on $ENVIRONMENT, mean req/s per node: $RATES"
        started_at="$(date --iso-8601=seconds)"
        # A saturated load generator drops requests and inflates response times,
        # so its CPU is recorded every second to find and discard such runs. The
        # sample count stops the recorder on its own if the suite is killed mid-run.
        vmstat -n -t 1 $((DURATION_SECONDS + 120)) > "dataset/LOADGEN_CPU_${RUN_NAME}.txt" &
        cpu_recorder=$!
        # The load generator's CPU caps the load; these cut k6's own share of it
        GOGC=200 GOMEMLIMIT=3000MiB k6 run "$@" --no-thresholds --no-summary traffic-load.js
        kill "$cpu_recorder"
        ended_at="$(date --iso-8601=seconds)"

        if [ -z "$PROMETHEUS_URL" ]; then
            zstd -q --rm "$K6_CSV" || fail "compressing $K6_CSV failed"
        fi
        echo "$ENVIRONMENT,$testcase,$repetition,$started_at,$ended_at" >> "$RUN_TIMES_CSV"

        # Printed after k6 so the k6 error log can't bury it
        echo "Finished testcase $testcase repetition $repetition started=$started_at ended=$ended_at"
    done
done
