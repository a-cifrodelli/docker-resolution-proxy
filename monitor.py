import docker
import datetime
import os
import shutil
import time
import sys
import threading

# Caricamento configurazioni da file .env
script_dir = os.path.dirname(os.path.abspath(__file__))
dotenv_path = os.path.join(script_dir, ".env")

def load_dotenv(dotenv_path):
    """Carica le variabili d'ambiente da un file .env se presente."""
    if os.path.exists(dotenv_path):
        try:
            with open(dotenv_path, "r", encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    # Salta righe vuote o commenti
                    if not line or line.startswith("#"):
                        continue
                    if "=" in line:
                        key, val = line.split("=", 1)
                        key = key.strip()
                        val = val.strip()
                        # Rimuove virgolette se presenti
                        if (val.startswith('"') and val.endswith('"')) or (val.startswith("'") and val.endswith("'")):
                            val = val[1:-1]
                        os.environ[key] = val
        except Exception as e:
            print(f"Errore durante il caricamento del file .env: {e}", file=sys.stderr)

load_dotenv(dotenv_path)

# Configurazione percorsi file hosts
HOSTS_FILE_PATH = os.getenv("HOSTS_FILE_PATH", "/etc/hosts")
HOSTS_BACKUP_PATH = os.getenv("HOSTS_BACKUP_PATH", "/etc/hosts.bak")
MARKER = os.getenv("MARKER", "# docker-monitor")

# Configurazione intervallo di debounce (in secondi)
try:
    DEBOUNCE_INTERVAL = float(os.getenv("DEBOUNCE_INTERVAL", "0.6"))
except ValueError:
    DEBOUNCE_INTERVAL = 0.6

# Dizionario per tracciare i timer di debounce (evita flodding di letture/scritture)
pending_events = {}
pending_lock = threading.Lock()

def log(message, level="INFO"):
    """Utility di logging centralizzata con timestamp e flush immediato."""
    timestamp = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
    print(f"[{timestamp}] [{level}] {message}", flush=True)

def restore_hosts_file():
    """Ripristina il file hosts dal backup all'avvio per ripulire residui precedenti."""
    if os.path.exists(HOSTS_BACKUP_PATH):
        try:
            shutil.copy2(HOSTS_BACKUP_PATH, HOSTS_FILE_PATH)
            log(f"HOSTS: Ripristinato correttamente da {HOSTS_BACKUP_PATH}")
        except PermissionError:
            log(f"HOSTS Errore: Permessi insufficienti per il ripristino. Esegui come root/sudo.", "ERROR")
        except Exception as e:
            log(f"HOSTS Errore durante il ripristino: {e}", "ERROR")
    else:
        log(f"HOSTS: File di backup {HOSTS_BACKUP_PATH} not found. Salto il ripristino.", "WARN")

def update_hosts_file(hostname, ip, action='add'):
    """Aggiorna il file /etc/hosts aggiungendo o rimuovendo voci in modo atomico."""
    try:
        lines = []
        if os.path.exists(HOSTS_FILE_PATH):
            with open(HOSTS_FILE_PATH, 'r') as f:
                lines = f.readlines()

        new_lines = []
        for line in lines:
            if MARKER in line and hostname in line.split():
                continue
            new_lines.append(line)

        if action == 'add' and ip:
            new_lines.append(f"{ip}\t{hostname} {MARKER}\n")
            log(f"HOSTS Scrittura: {hostname} -> {ip}")
        elif action == 'remove':
            log(f"HOSTS Rimozione: {hostname}")

        with open(HOSTS_FILE_PATH, 'w') as f:
            f.writelines(new_lines)

    except PermissionError:
        log(f"HOSTS Errore: Permessi insufficienti per modificare {HOSTS_FILE_PATH}.", "ERROR")
    except Exception as e:
        log(f"HOSTS Errore generico: {e}", "ERROR")

def get_container_ip(container):
    """Estrae l'indirizzo IP del container analizzando tutte le reti disponibili."""
    try:
        container.reload()
        nm = container.attrs.get('NetworkSettings', {})
        
        # 1. Tenta la lettura dalla rete bridge di default
        ip_address = nm.get('IPAddress')
        if ip_address:
            return ip_address
            
        # 2. Tenta la lettura ciclica da reti custom/user-defined
        networks = nm.get('Networks', {})
        for net_name, net_info in networks.items():
            ip = net_info.get('IPAddress')
            if ip:
                return ip
                
        return None
    except Exception as e:
        log(f"Errore ispezione IP per container {container.name}: {e}", "ERROR")
        return None

def process_container_event(container_id, name, action, client):
    """Esegue l'azione effettiva dopo il periodo di stabilizzazione (debounce)."""
    with pending_lock:
        if container_id in pending_events:
            del pending_events[container_id]

    if action == 'start':
        try:
            container = client.containers.get(container_id)
            ip = get_container_ip(container)
            if ip:
                update_hosts_file(name, ip, 'add')
            else:
                log(f"START: Container '{name}' avviato ma nessun IP trovato.", "WARN")
        except docker.errors.NotFound:
            log(f"START: Container '{name}' non trovato (si è spento subito).", "WARN")
        except Exception as e:
            log(f"START Errore durante la gestione di {name}: {e}", "ERROR")
    elif action == 'stop':
        update_hosts_file(name, None, 'remove')

def debounce_event(container_id, name, action, client):
    """Pianifica l'evento cancellando quelli duplicati arrivati troppo in fretta."""
    with pending_lock:
        # Se c'è già un timer attivo per questo container, lo cancelliamo
        if container_id in pending_events:
            pending_events[container_id].cancel()
        
        # Creiamo un nuovo timer (attende il tempo di debounce configurato)
        t = threading.Timer(DEBOUNCE_INTERVAL, process_container_event, args=[container_id, name, action, client])
        pending_events[container_id] = t
        t.start()

def monitor_events():
    """Loop principale di monitoraggio degli eventi Docker con estrazione ID robusta."""
    try:
        client = docker.from_env()
        api_client = docker.APIClient() 
    except Exception as e:
        log(f"Impossibile stabilire una connessione al socket di Docker: {e}", "CRITICAL")
        sys.exit(1)

    restore_hosts_file()
    sync_initial_state(client)

    log("In ascolto sul socket degli eventi Docker... (Premere Ctrl+C per uscire)")
    event_filters = {'type': 'container'}

    try:
        event_stream = api_client.events(decode=True, filters=event_filters)
        for event in event_stream:
            action = event.get('Action') or event.get('action') or event.get('status')
            if not action:
                continue

            # 🛠️ FIX: Estrazione ultra-robusta dell'ID del container da più posizioni possibili
            container_id = event.get('id') or event.get('ID') or event.get('Actor', {}).get('ID')
            if not container_id:
                # Salta l'evento se manca completamente l'identificativo della risorsa
                continue

            actor_attributes = event.get('Actor', {}).get('Attributes', {})
            name = actor_attributes.get('name', 'unknown')

            # Raggruppiamo le raffiche di micro-eventi in macro-azioni 'start' o 'stop'
            if action in ['start', 'restart', 'unpause']:
                debounce_event(container_id, name, 'start', client)
            elif action in ['die', 'stop', 'kill']:
                debounce_event(container_id, name, 'stop', client)

        # Se usciamo dal loop for senza eccezioni, significa che lo stream si è concluso (es. socket chiuso)
        log("Lo stream degli eventi Docker si è interrotto inaspettatamente.", "CRITICAL")
        sys.exit(1)
                
    except KeyboardInterrupt:
        log("Rilevato Ctrl+C. Spegnimento del monitor in corso...")
    except Exception as e:
        log(f"Errore critico durante lo streaming degli eventi: {e}", "CRITICAL")
        sys.exit(1)

def sync_initial_state(client):
    """Sincronizza lo stato iniziale registrando tutti i container già attivi all'avvio."""
    log("STARTUP: Allineamento dei container attualmente in esecuzione...")
    try:
        for container in client.containers.list():
            ip = get_container_ip(container)
            if ip:
                update_hosts_file(container.name, ip, 'add')
        log("STARTUP: Allineamento completato con successo.")
    except Exception as e:
        log(f"STARTUP Errore durante il sync iniziale: {e}", "ERROR")

if __name__ == "__main__":
    if os.getuid() != 0 and HOSTS_FILE_PATH == "/etc/hosts":
        print(f"[{datetime.datetime.now()}] [CRITICAL] Questo script richiede privilegi di root per modificare {HOSTS_FILE_PATH}. Rilancia con sudo.", file=sys.stderr)
        sys.exit(1)
        
    monitor_events()

