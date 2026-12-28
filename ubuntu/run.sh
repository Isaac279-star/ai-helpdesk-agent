#!/bin/bash
# run.sh - loads the GLPI tokens from ~/tokens.txt and starts the triage bot
export GLPI_URL=http://localhost/apirest.php
export GLPI_APP_TOKEN=$(grep '^APP=' ~/tokens.txt | cut -d= -f2)
export GLPI_USER_TOKEN=$(grep '^USER=' ~/tokens.txt | cut -d= -f2)
cd ~/triage-bot && python3 triage_bot.py
