#!/bin/bash
# ==============================================================================
# Script di Disinstallazione - Docker Container Resolution Service
# ==============================================================================
# Questo script rimuove completamente il servizio dal sistema e ripristina
# il file /etc/hosts originale tramite il backup.
# Deve essere eseguito con privilegi di root (sudo).
# ==============================================================================

set -e

# Verifichiamo se l'utente è root
if [ "$EUID" -ne 0 ]; then
    echo "Errore: Questo script deve essere eseguito come root (usa sudo)." >&2
    exit 1
fi

# Permette di sovrascrivere la cartella d'installazione passandola come argomento
INSTALL_DIR="${1:-/opt/docker-resolution-proxy}"
SERVICE_NAME="docker-monitor.service"

echo "Avvio della disinstallazione di Docker Resolution Proxy..."
echo "Cartella di installazione da rimuovere: $INSTALL_DIR"

# 1. Arresto e disabilitazione del servizio Systemd
if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo "Arresto del servizio $SERVICE_NAME in corso..."
    systemctl stop "$SERVICE_NAME"
fi

if systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null; then
    echo "Disabilitazione del servizio $SERVICE_NAME..."
    systemctl disable "$SERVICE_NAME"
fi

# 2. Rimozione del file di servizio Systemd
if [ -f "/etc/systemd/system/$SERVICE_NAME" ]; then
    echo "Rimozione del file di servizio Systemd..."
    rm "/etc/systemd/system/$SERVICE_NAME"
fi

# Ricarica della configurazione systemd per rimuovere i riferimenti al servizio
echo "Ricaricamento del gestore di sistema Systemd..."
systemctl daemon-reload
systemctl reset-failed

# 3. Ripristino del file hosts originale
if [ -f /etc/hosts.bak ]; then
    echo "Ripristino di /etc/hosts da /etc/hosts.bak..."
    cp /etc/hosts.bak /etc/hosts
    rm /etc/hosts.bak
    echo "File /etc/hosts ripristinato allo stato originale."
else
    echo "Avviso: /etc/hosts.bak non trovato. Rimozione manuale delle righe con marcatore..."
    # Se il backup non esiste, rimuoviamo almeno le righe inserite da monitor.py
    if [ -f /etc/hosts ]; then
        sed -i '/# docker-monitor/d' /etc/hosts
        echo "Righe marcate con '# docker-monitor' rimosse da /etc/hosts."
    fi
fi

# 4. Rimozione della cartella di installazione (con protezione del repository Git)
if [ -d "$INSTALL_DIR" ]; then
    if [ -d "$INSTALL_DIR/.git" ]; then
        echo "Rilevato repository Git (.git) in $INSTALL_DIR."
        echo "Per evitare di cancellare il codice sorgente, verranno rimossi solo i file generati (venv, .env)..."
        rm -rf "$INSTALL_DIR/venv"
        rm -f "$INSTALL_DIR/.env"
        echo "Rimozione completata preservando la cartella di lavoro."
    else
        echo "Rimozione della cartella di installazione $INSTALL_DIR..."
        rm -rf "$INSTALL_DIR"
    fi
fi

echo "========================================================================"
echo " Disinstallazione completata con successo!"
echo "========================================================================"
