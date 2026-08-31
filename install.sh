#!/bin/bash
# ==============================================================================
# Installer Unificato - Docker Container Resolution Service
# ==============================================================================
# Questo script installa il servizio di risoluzione dei nomi dei container.
# Deve essere eseguito con privilegi di root (sudo).
# ==============================================================================

set -e

# Verifichiamo se l'utente è root
if [ "$EUID" -ne 0 ]; then
    echo "Errore: Questo script deve essere eseguito come root (usa sudo)." >&2
    exit 1
fi

SRC_DIR="$(dirname "$(readlink -f "$0")")"
# Permette di sovrascrivere la cartella d'installazione passandola come argomento (es. ./install.sh /percorso/custom)
INSTALL_DIR="${1:-/opt/docker-resolution-proxy}"
SERVICE_NAME="docker-monitor.service"
SERVICE_TEMPLATE="docker-monitor.service.template"

echo "Avvio dell'installazione di Docker Resolution Proxy..."
echo "Cartella di installazione target: $INSTALL_DIR"

# 1. Verifica requisiti di base
if ! command -v docker >/dev/null 2>&1; then
    echo "Errore: Docker non è installato su questo sistema. Installalo prima di procedere." >&2
    exit 1
fi

if ! command -v systemctl >/dev/null 2>&1; then
    echo "Errore: Systemd non è presente o non è attivo su questo sistema." >&2
    exit 1
fi

# 2. Rilevazione e installazione di Python 3 e venv
if ! command -v python3 >/dev/null 2>&1; then
    echo "Python 3 non trovato. Tentativo di installazione in corso..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update && apt-get install -y python3 python3-venv
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y python3
    elif command -v yum >/dev/null 2>&1; then
        yum install -y python3
    else
        echo "Errore: Gestore dei pacchetti non supportato. Installa Python 3 manualmente." >&2
        exit 1
    fi
fi

if ! python3 -m venv --help >/dev/null 2>&1; then
    echo "Il modulo python3-venv non è installato. Tentativo di installazione..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update && apt-get install -y python3-venv
    else
        echo "Avviso: Impossibile installare python3-venv automaticamente. Se la creazione del venv fallisce, installalo manualmente." >&2
    fi
fi

# 3. Funzione di copia e sanificazione sicura (previene la troncatura anche in-place)
safe_copy_and_sanitize() {
    local src="$1"
    local dst="$2"
    local dst_dir
    dst_dir="$(dirname "$dst")"
    mkdir -p "$dst_dir"

    # Copia in un file temporaneo nello stesso path di destinazione per evitare la troncatura della shell
    cp "$src" "$dst.tmp"
    # Rimuove i ritorni a capo Windows (\r) scrivendo sul file di destinazione finale
    tr -d '\r' < "$dst.tmp" > "$dst"
    # Rimuove il file temporaneo
    rm -f "$dst.tmp"
}

# Verifica se il file sorgente monitor.py è vuoto (es. a causa di un troncamento precedente)
if [ ! -s "$SRC_DIR/monitor.py" ]; then
    echo "Errore: Il file sorgente $SRC_DIR/monitor.py è vuoto (0 byte)." >&2
    echo "Questo accade se è stato troncato in precedenza da versioni vecchie dell'installer." >&2
    echo "Ripristinalo prima di riprovare (es. con 'git checkout monitor.py' o ricopiando il file da Windows)." >&2
    exit 1
fi

echo "Preparazione delle directory in $INSTALL_DIR..."
mkdir -p "$INSTALL_DIR"

echo "Copia e sanificazione dei file sorgenti..."
safe_copy_and_sanitize "$SRC_DIR/monitor.py" "$INSTALL_DIR/monitor.py"
safe_copy_and_sanitize "$SRC_DIR/requirements.txt" "$INSTALL_DIR/requirements.txt"
safe_copy_and_sanitize "$SRC_DIR/.env.example" "$INSTALL_DIR/.env.example"

# Gestione del file di configurazione .env
if [ -f "$SRC_DIR/.env" ]; then
    echo "Copia del file .env esistente..."
    safe_copy_and_sanitize "$SRC_DIR/.env" "$INSTALL_DIR/.env"
else
    # Se siamo in-place e il file .env esiste già, non sovrascriverlo con .env.example
    if [ ! -f "$INSTALL_DIR/.env" ]; then
        echo "Creazione del file .env da .env.example..."
        safe_copy_and_sanitize "$SRC_DIR/.env.example" "$INSTALL_DIR/.env"
    fi
fi

# 4. Creazione dell'ambiente virtuale e installazione dipendenze
echo "Creazione dell'ambiente virtuale Python..."
python3 -m venv "$INSTALL_DIR/venv"

echo "Installazione delle dipendenze Python..."
"$INSTALL_DIR/venv/bin/pip" install --upgrade pip
"$INSTALL_DIR/venv/bin/pip" install -r "$INSTALL_DIR/requirements.txt"

# 5. Gestione del file di backup /etc/hosts.bak
if [ ! -f /etc/hosts.bak ]; then
    echo "Creazione del backup iniziale /etc/hosts.bak da /etc/hosts..."
    cp /etc/hosts /etc/hosts.bak
    chmod 644 /etc/hosts.bak
    chown root:root /etc/hosts.bak
else
    echo "File di backup /etc/hosts.bak già esistente. Salto la creazione del backup."
fi

# 6. Messa in sicurezza dei permessi (Prevenzione Privilege Escalation)
# Poiché il servizio gira come root, solo root deve poter modificare i file eseguiti.
echo "Configurazione dei permessi di sicurezza (limitazione scrittura a root)..."
chown -R root:root "$INSTALL_DIR"
chmod 755 "$INSTALL_DIR"
chmod 644 "$INSTALL_DIR/monitor.py"
chmod 644 "$INSTALL_DIR/requirements.txt"
chmod 644 "$INSTALL_DIR/.env.example"
chmod 600 "$INSTALL_DIR/.env" # Solo root può leggere e scrivere le configurazioni reali
# Messa in sicurezza del venv
chmod -R 755 "$INSTALL_DIR/venv"

# 7. Configurazione e abilitazione del servizio Systemd (composizione dinamica dei percorsi)
echo "Installazione del servizio Systemd (con sostituzione dinamica del percorso)..."
sed "s|__INSTALL_DIR__|$INSTALL_DIR|g" "$SRC_DIR/$SERVICE_TEMPLATE" | tr -d '\r' > "/etc/systemd/system/$SERVICE_NAME"
chmod 644 "/etc/systemd/system/$SERVICE_NAME"
chown root:root "/etc/systemd/system/$SERVICE_NAME"

echo "Ricaricamento del gestore di sistema Systemd..."
systemctl daemon-reload

echo "Abilitazione e avvio del servizio docker-monitor..."
systemctl enable docker-monitor.service
systemctl start docker-monitor.service

echo "========================================================================"
echo " Installazione completata con successo!"
echo "========================================================================"
echo "Il servizio docker-monitor è ora attivo e monitora gli eventi Docker."
echo "Installato in: $INSTALL_DIR"
echo ""
echo "Per verificare lo stato del servizio:"
echo "  systemctl status docker-monitor.service"
echo ""
echo "Per visualizzare i log di esecuzione in tempo reale:"
echo "  journalctl -u docker-monitor.service -f"
echo "========================================================================"
