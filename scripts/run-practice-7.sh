#!/usr/bin/env bash
set -euo pipefail

mode=${1:-normal}
if [[ "$mode" != normal && "$mode" != bugs ]]; then
    echo 'Usage: bash scripts/run-practice-7.sh [normal|bugs]' >&2
    exit 2
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
project="smp-practice7-$(date +%s)-$$"
output="$root/target/practice-7/$mode-$project"
mkdir -p "$output"
printf 'Practice 7 artifacts: %s\n' "$output"

maven=${MVN:-}
if [[ -z "$maven" ]]; then
    if command -v mvn >/dev/null 2>&1; then
        maven=mvn
    elif [[ -x "$root/mvnw" ]]; then
        maven="$root/mvnw"
    else
        echo 'Maven is required (mvn or MVN).' >&2
        exit 2
    fi
fi

normal=(docker compose --env-file /dev/null -p "$project" -f "$root/services/e2e-tests/compose.yaml")
compose=("${normal[@]}")
if [[ "$mode" == bugs ]]; then
    compose+=(-f "$root/docker-compose.practice-7-bugs.yml")
fi

filter="label=com.docker.compose.project=$project"
if [[ -n "$(docker ps -aq --filter "$filter")" || -n "$(docker volume ls -q --filter "$filter")" ]]; then
    echo "Docker Compose project $project already exists." >&2
    exit 2
fi

cleanup() {
    result=$?
    trap - EXIT
    "${compose[@]}" logs --no-color > "$output/compose.log" 2>&1 || true
    "${compose[@]}" ps -a > "$output/compose-status.txt" 2>&1 || true
    if ! "${compose[@]}" down -v --remove-orphans > "$output/cleanup.log" 2>&1; then
        cat "$output/cleanup.log" >&2
        result=1
    fi
    exit "$result"
}
trap cleanup EXIT

export PRACTICE7_PLATFORM=${PRACTICE7_PLATFORM:-linux/amd64}
if [[ "$mode" == bugs && "$PRACTICE7_PLATFORM" != linux/amd64 ]]; then
    echo 'The course images for practice-7-bugs require linux/amd64.' >&2
    exit 2
fi

build_services=(gateway transaction-logger bin-lookup merchant-acquirer notification-service)
if [[ "$mode" == normal ]]; then
    build_services+=(authorization card-management switch)
else
    "${compose[@]}" pull authorization card-management switch 2>&1 | tee "$output/course-images.log"
fi

modules=$(IFS=,; echo "${build_services[*]}")
"$maven" -B -ntp -f services/pom.xml -Pall -pl "$modules" -am -DskipTests package 2>&1 | tee "$output/package.log"
"${normal[@]}" build "${build_services[@]}" 2>&1 | tee "$output/build.log"

"${compose[@]}" up -d --no-build --wait --wait-timeout 180 postgres rabbitmq toxiproxy
export PRACTICE7_PROXY_URL="http://$("${compose[@]}" port toxiproxy 8474)"
curl --silent --show-error --fail --retry 8 --retry-connrefused --retry-max-time 25 \
    "$PRACTICE7_PROXY_URL/version" > "$output/toxiproxy-version.txt"
curl --silent --show-error --fail -H 'Content-Type: application/json' \
    -d '[{"name":"switch-amqp","listen":"0.0.0.0:5672","upstream":"rabbitmq:5672","enabled":true}]' \
    "$PRACTICE7_PROXY_URL/populate" > "$output/toxiproxy-config.json"

"${compose[@]}" up -d --no-build --wait --wait-timeout 300
for service in authorization card-management switch; do
    container=$("${compose[@]}" ps -q "$service")
    image=$(docker inspect --format '{{.Image}}' "$container")
    printf '%s ' "$service"
    docker image inspect --format '{{.Id}} {{json .RepoDigests}}' "$image"
done | tee "$output/images.txt"

export PRACTICE7_GATEWAY_URL="http://$("${compose[@]}" port gateway 8080)"
export PRACTICE7_NOTIFICATION_URL="http://$("${compose[@]}" port notification-service 8080)"
export PRACTICE7_JDBC_URL="jdbc:postgresql://$("${compose[@]}" port postgres 5432)/smp_e2e"
export PRACTICE7_EVIDENCE_DIR="$output/scenarios"

result=0
if ! "$maven" -B -ntp -f services/pom.xml -Pall,practice-7 -pl e2e-tests -am \
    clean verify 2>&1 | tee "$output/tests.log"; then
    result=1
fi

reports=services/e2e-tests/target/failsafe-reports
report=TEST-com.processing.e2e.tests.Practice7IT.xml
if [[ -f "$reports/$report" ]]; then
    cp -R "$reports" "$output/failsafe-reports"
    python3 - "$output" "$report" <<'PY' || result=1
from pathlib import Path
import sys
from xml.etree import ElementTree as ET

root = Path(sys.argv[1])
report = root / 'failsafe-reports' / sys.argv[2]
suite = ET.parse(report).getroot()
counts = {key: int(suite.attrib[key]) for key in ('tests', 'failures', 'errors', 'skipped')}
expected = {f'SC-00{index}.json' for index in range(1, 6)}
evidence = {path.name for path in (root / 'scenarios').glob('SC-*.json')}
print(counts)
if counts['tests'] != 5 or counts['skipped'] or evidence != expected:
    sys.exit('Expected five executed scenarios and evidence for each one.')
if counts['failures'] or counts['errors']:
    sys.exit(1)
PY
else
    echo 'Practice 7 Failsafe report is missing.' >&2
    result=1
fi
exit "$result"
