# Docker Resolution Proxy

[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Python Version](https://img.shields.io/badge/Python-3.6+-blue.svg)](https://www.python.org)
[![Docker Compatibility](https://img.shields.io/badge/Docker-Compatible-blue.svg)](https://www.docker.com)
[![Systemd Hardened](https://img.shields.io/badge/Systemd-Hardened-green.svg)](#sicurezza-e-prevenzione-della-privilege-escalation)
[![Security Mode](https://img.shields.io/badge/Security-No_Privilege_Escalation-brightgreen.svg)](#sicurezza-e-prevenzione-della-privilege-escalation)

Questo progetto fornisce una soluzione leggera, sicura ed efficiente per consentire ai servizi in esecuzione sul sistema host (macchina fisica o VM) di risolvere correttamente i nomi dei container Docker tramite il file `/etc/hosts`. 

Risolve il problema comune in cui i servizi host hanno bisogno di comunicare con i container utilizzando i loro nomi, senza dover configurare server DNS locali complessi (come Dnsmasq), mDNS o pacchetti aggiuntivi invasivi.

---

## Come Funziona

Il sistema è composto da un demone scritto in Python ([monitor.py](file:///f:/repos/docker-resolution-proxy/monitor.py)) che gira come servizio di sistema Systemd ([docker-monitor.service.template](file:///f:/repos/docker-resolution-proxy/docker-monitor.service.template)).

1. **Caricamento Configurazione (.env)**: All'avvio, il demone carica le proprie configurazioni da un file `.env` situato nella cartella del programma. Se mancano alcune impostazioni, utilizza valori di default sicuri.
2. **Monitoraggio degli Eventi Docker**: Utilizza il socket di Docker (`/var/run/docker.sock`) per ascoltare in tempo reale gli eventi legati al ciclo di vita dei container (`start`, `restart`, `unpause`, `die`, `stop`, `kill`).
3. **Estrazione degli Indirizzi IP**: Quando un container viene avviato o modificato, lo script interroga l'API di Docker per estrarre il suo indirizzo IP. Il sistema cerca prima nella rete `bridge` standard di Docker; se non presente, esamina ciclicamente tutte le reti custom/user-defined configurate per il container.
4. **Meccanismo di Debounce (Stabilizzazione)**: Gli eventi di Docker possono essere rapidi e ridondanti (ad esempio, un riavvio genera eventi multipli in frazioni di secondo). Per evitare letture/scritture continue e conflitti sul file `hosts`, viene applicato un debounce configurabile (default **0.6 secondi**) tramite timer asincroni (`threading.Timer`). Eventi ripetuti sullo stesso container resettano il timer, eseguendo la modifica solo quando lo stato si è stabilizzato.
5. **Scrittura Atomica del File Hosts**: Le modifiche su `/etc/hosts` avvengono modificando in modo sicuro e atomico solo le righe marcate con il commento configurabile (default `# docker-monitor`). Questo evita la corruzione di altre voci nel file.
6. **Allineamento Iniziale (Startup Sync)**: All'avvio del servizio, lo script legge lo stato corrente di Docker e registra nel file `hosts` tutti i container già in esecuzione, garantendo l'allineamento anche in caso di riavvio dell'host.

---

## Configurazione tramite `.env`

Il servizio può essere personalizzato creando o modificando il file `.env` nella directory di installazione. Un file modello è fornito in [.env.example](file:///f:/repos/docker-resolution-proxy/.env.example):

* `HOSTS_FILE_PATH`: Percorso del file hosts di sistema (default: `/etc/hosts`).
* `HOSTS_BACKUP_PATH`: Percorso del file di backup utilizzato per ripristinare il file hosts allo startup (default: `/etc/hosts.bak`).
* `MARKER`: Il commento marcatore usato per tracciare le righe gestite dal servizio (default: `# docker-monitor`).
* `DEBOUNCE_INTERVAL`: Il tempo di attesa in secondi per il debounce degli eventi Docker (default: `0.6`).

---

## Sicurezza e Prevenzione della Privilege Escalation

Dato che la modifica del file `/etc/hosts` richiede privilegi di root, il servizio viene eseguito con i privilegi di superutente. In contesti critici, questo potrebbe rappresentare un vettore di **Privilege Escalation** (escalation dei privilegi). Il progetto mitiga questo rischio combinando due strategie fondamentali:

### 1. Limitazione Rigida dei Permessi sui File (Lockdown)
L'installer configura i permessi della cartella di installazione (es. `/opt/docker-resolution-proxy`) e dell'ambiente virtuale (`venv`) in modo che **solo l'utente root possa scrivervi**:
* Proprietario impostato a `root:root` per tutti i file e cartelle.
* Permessi impostati a `755` per le directory e `644` per i file script.
* Il file `.env` contenente le impostazioni di produzione viene salvato con permessi `600` (sola lettura/scrittura per root).
* L'ambiente virtuale Python è interamente protetto da scrittura per utenti non-root.

> [!IMPORTANT]
> Questo impedisce a utenti locali non privilegiati di modificare il codice sorgente del monitor, le configurazioni `.env` o le librerie all'interno del `venv` per far eseguire codice arbitrario al servizio root.

### 2. Hardening a livello di Servizio Systemd (Sandboxing)
Il file di servizio [docker-monitor.service.template](file:///f:/repos/docker-resolution-proxy/docker-monitor.service.template) viene installato implementando funzionalità avanzate di sandboxing di Systemd per limitare drasticamente il raggio d'azione del demone anche qualora venisse compromesso:

* `ProtectSystem=strict`: Monta l'intero filesystem dell'host in modalità **sola lettura** per il servizio. Il processo non può modificare alcun file di sistema.
* `ReadWritePaths=/etc/hosts /etc/hosts.bak /var/run/docker.sock /run/docker.sock`: Sovrascrive la restrizione precedente **esclusivamente** per il file hosts, il suo backup e il socket di comunicazione di Docker. Il servizio ha accesso in scrittura solo a questi specifici file/endpoint.
* `ProtectHome=true`: Rende invisibili e inacessibili al servizio le cartelle personali degli utenti (`/home`, `/root`).
* `PrivateTmp=true`: Crea uno spazio temporaneo `/tmp` isolato per il servizio, che non condivide dati con il `/tmp` reale del sistema.
* `ProtectKernelTunables=true`, `ProtectKernelModules=true`, `ProtectControlGroups=true`: Impediscono al servizio di modificare le impostazioni del kernel, caricare moduli o interagire con i cgroup di sistema.

---

## Gestione dei Backup (`/etc/hosts.bak`)

Per evitare che rimangano voci orfane o sporche in `/etc/hosts` a seguito di arresti anomali o crash del sistema, il servizio adotta la seguente politica:
* **All'avvio**: Il servizio legge il file `/etc/hosts.bak` e lo sovrascrive a `/etc/hosts`, ripristinando lo stato "pulito" originale del sistema. Successivamente esegue il sync iniziale dei container attivi.
* **Backup Iniziale**: Il file `/etc/hosts.bak` viene creato dall'installer al momento dell'installazione copiando il file `hosts` corrente.

> [!WARNING]
> Poiché `/etc/hosts` viene ripristinato da `/etc/hosts.bak` a ogni avvio del servizio, **qualsiasi modifica manuale permanente al file hosts deve essere effettuata su `/etc/hosts.bak`** e non direttamente su `/etc/hosts`, altrimenti andrà persa al riavvio del servizio.

---

## Installazione e Gestione

Il progetto include degli script automatizzati per semplificare l'installazione e la disinstallazione.

### Prerequisiti
* Sistema operativo Linux con `systemd`.
* Docker installato e funzionante.
* Python 3 installato (l'installer cercherà di installare il pacchetto `python3-venv` tramite `apt`, `dnf` o `yum` se non presente).

### Installazione
Per installare il servizio, clona la repository sulla macchina host ed esegui lo script di installazione come root:

```bash
sudo ./install.sh [cartella_installazione]
```

*Se omessa, la `cartella_installazione` di default è `/opt/docker-resolution-proxy`.*
I percorsi all'interno del file di servizio Systemd verranno configurati dinamicamente a runtime in base alla cartella scelta.

Lo script si occuperà di:
1. Verificare i requisiti.
2. Installare Python 3 e `python3-venv` se mancanti.
3. Creare la cartella di destinazione.
4. Copiare e sanificare i file (creando un `.env` a partire da `.env.example` se non pre-esistente).
5. Creare un ambiente virtuale isolato (`venv`) e installare le dipendenze (`docker` SDK).
6. Generare il backup iniziale `/etc/hosts.bak`.
7. Blindare i permessi dei file contro accessi non autorizzati.
8. Configurare dinamicamente i percorsi e registrare/avviare il servizio Systemd.

### Disinstallazione
Se desideri rimuovere completamente il servizio dal sistema e ripristinare il file `/etc/hosts` originale:

```bash
sudo ./uninstall.sh [cartella_installazione]
```

*Se omessa, si assume la cartella di default `/opt/docker-resolution-proxy`.*
Lo script rimuoverà la directory del servizio (preservando il codice se contiene una cartella `.git`), il servizio systemd e ripristinerà il file `hosts` originale usando il file di backup `/etc/hosts.bak`.

---

## Diagnostica e Log

È possibile monitorare lo stato del servizio e leggere i log di esecuzione tramite i comandi standard di systemd.

* **Verifica dello Stato del Servizio**:
  ```bash
  systemctl status docker-monitor.service
  ```
* **Visualizzazione dei Log in Tempo Reale**:
  ```bash
  journalctl -u docker-monitor.service -f
  ```
