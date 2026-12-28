#!/bin/bash
# start-glpi.sh - starts GLPI (Docker) and checks that it's ready
# Usage: ~/triage-bot/start-glpi.sh

GLPI_DIR=/opt/glpi

echo "== Starting GLPI containers =="
cd "$GLPI_DIR" || { echo "ERROR: $GLPI_DIR not found"; exit 1; }
sudo docker compose up -d || { echo "ERROR: docker compose failed"; exit 1; }

echo
echo "== Waiting for GLPI to answer on http://localhost =="
for i in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w "%{http_code}" http://localhost/)
    if [ "$code" = "200" ] || [ "$code" = "302" ]; then
        echo "GLPI is up (HTTP $code)"
        break
    fi
    printf "."
    sleep 2
done
if [ "$code" != "200" ] && [ "$code" != "302" ]; then
    echo
    echo "WARNING: GLPI did not answer after 60s. Check: cd $GLPI_DIR && sudo docker compose logs --tail 30"
fi

echo
echo "== Container status =="
sudo docker compose ps --format "table {{.Name}}\t{{.Status}}"

echo
echo "== Ollama (AI) status =="
if systemctl is-active --quiet ollama; then
    echo "Ollama is running"
else
    echo "Ollama is not running - starting it"
    sudo systemctl start ollama
fi

IP=$(hostname -I | awk '{print $1}')
echo
echo "GLPI in this VM:      http://localhost"
echo "GLPI from DC01/other: http://$IP"
echo "Start the bot with:   ~/triage-bot/run.sh"
