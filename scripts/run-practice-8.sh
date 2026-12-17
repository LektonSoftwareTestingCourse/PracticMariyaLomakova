#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || ! $2 =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]]; then
    echo 'Usage: bash scripts/run-practice-8.sh {start|measure|stop} RUN_ID' >&2
    exit 2
fi

cd "$(dirname "${BASH_SOURCE[0]}")/.."
project="smp-practice8-$2"
output="$PWD/target/practice-8/$2"
overlay="$output/compose.override.yaml"
compose=(docker compose --env-file .env.example -p "$project" --profile observability
    -f docker-compose.yaml -f "$overlay")
backend=(gateway switch authorization card-management terminal-simulator merchant-acquirer
    transaction-logger bin-lookup notification-service)

case $1 in
    start)
        filter="label=com.docker.compose.project=$project"
        if [[ -n $(docker ps -aq --filter "$filter") || -n $(docker volume ls -q --filter "$filter") ]]; then
            echo "Docker Compose project $project already exists." >&2
            exit 2
        fi
        mkdir -p "$(dirname "$output")"
        mkdir "$output"

        cat > "$overlay" <<YAML
services:
  postgres:
    container_name: !reset null
    ports: !reset []
  rabbitmq:
    container_name: !reset null
    ports: !override ['127.0.0.1::15672']
  dashboard:
    image: $project-dashboard:local
    container_name: !reset null
    ports: !override ['127.0.0.1::3000']
  prometheus:
    container_name: !reset null
    ports: !override ['127.0.0.1::9090']
  grafana:
    container_name: !reset null
    ports: !override ['127.0.0.1::3000']
  loki:
    container_name: !reset null
    ports: !reset []
YAML
        # Используем в образах JAR-файлы, собранные за один запуск Maven.
        for service in "${backend[@]}"; do
            cat >> "$overlay" <<YAML
  $service:
    container_name: !reset null
    image: $project-$service:local
    build:
      dockerfile: services/api-tests/Dockerfile
      args: {SERVICE: $service}
    environment:
      JAVA_TOOL_OPTIONS: '-Xms32m -Xmx256m -XX:ActiveProcessorCount=2'
YAML
            if [[ $service == terminal-simulator ]]; then
                echo '      SIMULATOR_LOAD_REPORTING: "true"' >> "$overlay"
            fi
            case $service in
                gateway|terminal-simulator|transaction-logger)
                    echo "    ports: !override ['127.0.0.1::8080']" >> "$overlay"
                    ;;
                *)
                    echo '    ports: !reset []' >> "$overlay"
                    ;;
            esac
        done
        "${compose[@]}" down -v
        modules=$(IFS=,; echo "${backend[*]}")
        "${MVN:-./mvnw}" -B -ntp -f services/pom.xml -Pall -pl "$modules" -am -DskipTests package |
            tee "$output/package.log"
        "${compose[@]}" build "${backend[@]}" dashboard | tee "$output/docker-build.log"
        # Перечисляем сервисы явно, чтобы исключить автомасштабирование и Promtail с доступом к сокету Docker.
        "${compose[@]}" up -d --no-build --wait --wait-timeout 240 postgres rabbitmq "${backend[@]}" \
            dashboard prometheus grafana loki
        "${compose[@]}" ps > "$output/compose-status.txt"
        "${compose[@]}" images > "$output/images.txt"
        for pair in gateway:8080 terminal-simulator:8080 transaction-logger:8080 prometheus:9090 grafana:3000 rabbitmq:15672; do
            service=${pair%:*}
            printf '%s http://%s\n' "$service" "$("${compose[@]}" port "$service" "${pair#*:}")"
        done | tee "$output/endpoints.txt"
        ;;
    measure)
        test -f "$output/endpoints.txt"
        test ! -e "$output/summary.json"
        exec python3 scripts/practice-8-load.py "$output" "${PRACTICE8_TPS:-5}" \
            "${PRACTICE8_WARMUP:-60}" "${PRACTICE8_DURATION:-300}" -- "${compose[@]}"
        ;;
    stop)
        test -f "$overlay"
        if ! "${compose[@]}" logs --no-color > "$output/compose.log"; then
            echo 'Failed to save Compose logs. Removing the isolated project.' >&2
        fi
        "${compose[@]}" down -v
        ;;
    *)
        echo 'Expected start, measure or stop.' >&2
        exit 2
        ;;
esac
