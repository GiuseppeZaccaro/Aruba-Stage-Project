# gzaccaro-iac

Infrastructure as Code di un sistema di automazione del **Software Development Lifecycle (SDLC)** basato su un'architettura **event-driven**, sviluppato come Proof of Concept per il tirocinio presso Aruba.

Il sistema usa **OpenProject** come unica interfaccia (*single pane of glass*) per gestire e far avanzare un rilascio. Ogni cambio di stato genera eventi che **Argo Events** instrada verso **n8n**, **GitLab**, **Argo CD** e i canali di notifica, senza una pipeline lineare e monolitica.

> **Stato del progetto:** Proof of Concept in sviluppo attivo. Gli ambienti "edge" (deploy, raccolta metriche) possono essere simulati.

---

## Indice

1. [Obiettivi](#obiettivi)
2. [Architettura](#architettura)
3. [Flusso di rilascio](#flusso-di-rilascio)
4. [Componenti e versioni](#componenti-e-versioni)
5. [Struttura del repository](#struttura-del-repository)
6. [Prerequisiti](#prerequisiti)
7. [Quick start](#quick-start)
8. [Configurazione di OpenProject](#configurazione-di-openproject)
9. [Workflow n8n](#workflow-n8n)
10. [Monitoraggio e metriche](#monitoraggio-e-metriche)
11. [Gestione dei secret](#gestione-dei-secret)
12. [Troubleshooting](#troubleshooting)
13. [Documentazione](#documentazione)
14. [Autori](#autori)

---

## Obiettivi

- **Single pane of glass**: l'intero ciclo di vita di un rilascio è gestito da OpenProject, che rispecchia lo stato del sistema e ne governa le transizioni con i relativi flussi.
- **Pipeline event-driven**: al posto di una sequenza lineare di step consecutivi, ogni step è atomico e indipendente, quindi si possono percorrere solo alcune parti del flusso (ad esempio fermarsi in demo senza avere un ambiente di produzione).
- **Orchestrazione su sistemi multipli**: una singola azione in OpenProject può avviare in parallelo attività su strumenti diversi (build, deploy, notifiche, raccolta di metriche DORA).
- **Riproducibilità**: tutto ciò che serve per ricreare l'ambiente fuori dalla macchina di sviluppo è versionato in questo repository (Infrastructure as Code). L'unica parte manuale è la configurazione di OpenProject, documentata passo per passo in [`docs/openproject-setup.md`](docs/openproject-setup.md).

## Architettura

Il cluster Kind gira in locale, mentre GitLab e Argo CD si trovano nella rete aziendale. Il cluster può quindi **solo iniziare le comunicazioni verso l'esterno (egress)** e nessun servizio esterno può chiamarlo in ingresso. Per questo l'architettura effettiva differisce da quella prevista dalla traccia di progetto.

### Architettura effettiva

![Architettura effettiva](docs/img/architettura-effettiva.png)

Dentro il cluster, sul nodo worker, girano OpenProject, Argo Events, n8n, MySQL e Grafana. All'esterno ci sono GitLab, Argo CD e Discord.

- **OpenProject ↔ Argo Events**: OpenProject invia i webhook all'EventSource, e i Sensor aggiornano i work package tramite le API di OpenProject.
- **Argo Events ↔ n8n**: i Sensor inviano gli eventi a n8n, che li valida e li arricchisce e restituisce l'esito ad Argo Events.
- **n8n → GitLab e Argo CD**: n8n comunica con i sistemi esterni tramite chiamate in uscita (creazione del branch, build e tag, deploy).
- **Argo Events → Discord**: tutte le notifiche partono da Argo Events.
- **n8n → MySQL ← Grafana**: n8n registra gli eventi di cambio stato nel database, che Grafana legge per le dashboard.

### Architettura iniziale (da traccia di progetto)

![Architettura iniziale](docs/img/architettura-iniziale.png)

La traccia prevedeva Argo Events come unico punto di contatto con GitLab, Argo CD e Discord. Con la comunicazione solo in uscita, questo non è realizzabile per i flussi di ritorno da GitLab e Argo CD, quindi la comunicazione con questi due sistemi è stata spostata su n8n in quanto necessaria l'elaborazione di logica complessa di dati.

**Principi di progetto**

- **Argo Events è il punto di contatto per OpenProject e per le notifiche.** Gli eventi di OpenProject e n8n passano da qui, e i Sensor decidono quali azioni eseguire (aggiornare un work package, notificare).
- **n8n valida, arricchisce e comunica con i sistemi esterni.** Controlla ruolo, assegnatario, transizione e ambiente, recupera i dati mancanti e restituisce l'esito ad Argo Events.
- **Comunicazione solo via webhook.** Tutti i componenti si scambiano eventi con chiamate HTTP: OpenProject → Argo Events, Argo Events → n8n, n8n → Argo Events e n8n → sistemi esterni.
- **Due soli EventSource**, uno per OpenProject e uno per n8n e Sensor separati per responsabilità, organizzati per dominio in `apps/argo-events/sensor/`.
- **Ambienti indipendenti.** Un progetto può prevedere un sottoinsieme degli ambienti `INTEGRATION`, `TEST`, `PERFORMANCE`, `DEMO`, `PRODUZIONE` e le transizioni e i ruoli coinvolti si adattano di conseguenza.

### Argo Events

![Componenti di Argo Events](docs/img/argo-events-architecture.png)

**Argo Events** è un framework event-driven nativo per Kubernetes: ascolta eventi provenienti da sorgenti diverse (webhook, code di messaggi, storage, ecc.) e li usa per attivare azioni, senza bisogno di codice di integrazione. Lo schema mostra come è organizzato e il suo funzionamento si basa su tre risorse personalizzate (Custom Resource), ciascuna gestita da un proprio controller che ne crea il deployment corrispondente:

- **EventSource**: si mette in ascolto delle sorgenti esterne (nel nostro caso i webhook di OpenProject e di n8n) e scrive gli eventi ricevuti sull'EventBus.
- **EventBus**: è il canale di trasporto, basato su NATS (JetStream), che disaccoppia chi produce gli eventi da chi li consuma e ne garantisce la consegna.
- **Sensor**: legge gli eventi dall'EventBus, applica filtri e dipendenze e quando le condizioni sono soddisfatte, esegue i **trigger**: chiamate HTTP, risorse Kubernetes, notifiche e altre azioni.

**Vantaggi per questa architettura**

- **Disaccoppiamento**: OpenProject non conosce n8n né i canali di notifica. Emette un evento e sono i Sensor a decidere cosa avviare, quindi aggiungere o modificare un comportamento non richiede di toccare gli altri componenti.
- **Atomicità dei passi**: ogni Sensor ha una responsabilità precisa ed è indipendente dagli altri. Questo rende possibile percorrere solo alcune parti del flusso di rilascio, come previsto dagli obiettivi del progetto.
- **Parallelismo**: lo stesso evento può attivare più trigger contemporaneamente (ad esempio validazione in n8n e notifica su Discord) senza una pipeline lineare.
- **Filtraggio degli eventi**: OpenProject emette `work_package:updated` per ogni modifica. I Sensor filtrano sullo stato corrente e scartano gli eventi non rilevanti, evitando esecuzioni inutili.
- **Affidabilità**: l'EventBus persiste gli eventi, riducendo il rischio di perderli se un consumatore è temporaneamente non disponibile.
- **Configurazione dichiarativa**: EventSource, EventBus e Sensor sono manifest YAML versionati nel repository, in linea con l'approccio Infrastructure as Code del progetto.
- **Compatibilità con il vincolo di rete**: il cluster può solo iniziare comunicazioni verso l'esterno. Argo Events riceve i webhook all'interno del cluster e i trigger partono in uscita, quindi si integra senza richiedere callback in ingresso dalla rete aziendale.

## Flusso di rilascio

Il flusso di riferimento che il sistema rende event-driven:

| # | Passo | Strumenti |
|---|-------|-----------|
| 1 | Presa in carico | OpenProject |
| 2 | Build della versione di test | GitLab |
| 3 | Deploy su ambiente di test/perf | Argo CD |
| 4 | Esecuzione dei test | GitLab |
| 5 | Loop di bugfix (merge del fix, ritorno al passo 2) | GitLab |
| 6 | Verifica ticket e chiusura sessione di test | OpenProject |
| 7 | Retag dell'immagine di test | GitLab |
| 8 | Deploy su ambiente di demo | Argo CD |
| 9 | Verifica ticket e approvazione per la produzione | OpenProject |
| 10 | Deploy su ambiente di produzione | Argo CD |

Ogni passo è atomico: l'assenza di un ambiente non blocca il processo.

### Ciclo di vita di un work package

![Ciclo di vita di un work package](docs/img/ciclo-vita-work-package.png)

Ogni work package attraversa gli stati seguenti. Nello schema il ruolo di Product Owner è indicato come PM.

| Fase | Stati | Chi agisce | Come avviene la transizione |
|------|-------|------------|-----------------------------|
| Sviluppo | `New` → `Confirmed` → `In progress` | Sviluppatore | Presa in carico manuale. Alla creazione del branch su GitLab il work package passa a `In progress`, e se la creazione fallisce torna a `New` |
| Build | `In progress` → `Ready to test` | Automatica | Alla build si verifica il tag dell'immagine: se non è corretto, si rifà la build |
| Test | `Ready to test` → `In testing` → `Deployed` / `Deploy failed` | QA | Presa in carico manuale del QA, poi esito automatico del deploy su Argo CD |
| Bugfix | `Deployed` / `Deploy failed` → `Bug Fix` → `Ready to test` | QA, Sviluppatore | Il QA porta il work package in `Bug Fix`. Dopo il fix, il work package torna a `Ready to test` |
| Chiusura test | `Deployed` → `QA Completed` | QA | Chiusura manuale della sessione di test. Alla transizione parte il retag dell'immagine da test a produzione |
| Demo (opzionale) | `Ready for DEMO` → `Deploying demo` → `DEMO deployed` / `Demo-deploy-failed` | PO | Il PO avvia il deploy, l'esito è automatico. In caso di errore si ritenta da `Ready for DEMO` |
| Produzione | `Ready for prod` → `Deploying prod` → `PROD Deployed` / `Prod-deploy-failed` → `Closed` | PO | Il PO avvia il deploy, l'esito e la chiusura sono automatici. In caso di errore si ritenta da `Ready for prod` |

Dopo `QA Completed` il PO decide se passare dalla demo: in caso contrario si va direttamente a `Ready for prod`.

Le transizioni **manuali** sono quelle consentite ai ruoli dai flussi di lavoro di OpenProject. Tutte le altre (creazione del branch, build, esito dei deploy, chiusura) sono eseguite automaticamente dall'utente tecnico **Automation Bot**, in risposta agli eventi.

## Componenti e versioni

Release Helm installate sul cluster:

| Componente | Release | Namespace | Chart | App version |
|------------|---------|-----------|-------|-------------|
| Argo Events | `argo-events` | `argo-events` | `argo-events-2.4.23` | v1.9.11 |
| Ingress NGINX | `ingress-nginx` | `ingress-nginx` | `ingress-nginx-4.15.1` | 1.15.1 |
| n8n | `my-n8n` | `n8n` | `n8n-0.23.0` | 1.33.1 |
| OpenProject | `openproject` | `openproject` | `openproject-13.10.2` | 17.7.2 |
| Grafana | `grafana` | `monitoring` | `grafana-10.5.15` | 12.3.1 |
| MySQL | `mysql` | `monitoring` | `mysql-14.0.3` | 9.4.0 |

Altri componenti:

- **Kind** (Kubernetes in Docker): cluster locale `tesi-cluster`, con un nodo control-plane e un nodo worker.
- **Argo Events EventBus**: JetStream 2.10.10.
- **GitLab**: esterno al cluster (rete aziendale), usato per branch, build e tag delle immagini.
- **Argo CD**: esterno al cluster (rete aziendale), gestisce i deploy applicativi.
- **Discord**: canali di notifica (Discord come canale di test, Webex previsto in seguito).

## Struttura del repository

```text
.
├── Makefile                  # Target per installare e gestire i componenti
├── bootstrap.sh              # Ricrea l'ambiente da zero
├── start-kind.sh             # Avvio dei nodi container
├── preload_helm_images.sh    # Pre-caricamento delle immagini nel cluster
├── dump_cluster.sh           # Dump dello stato del cluster
├── values.yaml
├── zscaler.crt               # CA del proxy aziendale (Zscaler)
├── platform/
│   └── kind/
│       └── kind.yaml         # Configurazione del cluster Kind
├── apps/
│   ├── ingress-nginx/        # values.yaml dell'ingress controller
│   ├── openproject/          # values.yaml + PV/PVC per PostgreSQL
│   ├── N8N/                  # values.yaml + persistenza e PostgreSQL
│   ├── argo-events/
│   │   ├── values-secrets.yaml
│   │   ├── eventbus/         # EventBus (JetStream)
│   │   ├── eventsources/     # EventSource: n8n, openproject
│   │   └── sensor/           # Sensor, organizzati per dominio
│   │       ├── argo-CD/      # esito dei deploy (success / failed)
│   │       ├── gitlab/       # build e tag delle immagini di sviluppo
│   │       ├── notifiche/    # notifiche su GitLab, n8n, work package
│   │       └── openproject/  # transizioni di stato, validazione, chiusura, rollback
│   └── monitoring/           # Grafana, MySQL, schema del DB, storage
├── n8n_workflows/            # Workflow n8n esportati in JSON
└── docs/                     # Documentazione di progetto e di studio
    ├── openproject-setup.md  # Configurazione manuale di OpenProject
    └── img/                  # Schemi di architettura e ciclo di vita
```

### `apps/`

Contiene i `values.yaml` e i manifest per configurare i chart Helm. Per OpenProject e n8n include anche i manifest per la **persistenza locale** (PV/PVC con `hostPath` sul nodo worker). Per Argo Events contiene **solo manifest di Custom Resource** (EventBus, EventSource, Sensor). La cartella `monitoring/` contiene la configurazione di Grafana e MySQL, compreso lo schema del database delle metriche (`schema.sql`).

### `n8n_workflows/`

Workflow n8n esportati in JSON, importabili dall'interfaccia di n8n.

### `platform/kind/`

Configurazione del cluster Kind: un control-plane e un worker, con la CA Zscaler iniettata via `containerdConfigPatches` per i registry usati e un volume `hostPath` del worker montato in `/data` per i volumi persistenti.

### `docs/`

Documentazione di progetto:

- `openproject-setup.md` è la procedura di **configurazione manuale di OpenProject** (stati, campi personalizzati, tipo `Rilascio`, ruoli, flussi di lavoro, webhook), da seguire per riprodurre il sistema;
- `commands.md` e `ingress-controller.md` sono appunti di studio con comandi e concetti utili;
- i documenti `.docx` e `.pdf` (proposta di tesi, stato dell'arte) sono la documentazione teorica del progetto;
- `img/` contiene gli schemi di architettura e del ciclo di vita.

## Prerequisiti

Ambiente di sviluppo: Windows con WSL2 (Ubuntu 22.04). Versioni con cui il progetto è stato sviluppato:

| Strumento | Versione |
|-----------|----------|
| Docker | 29.7.1 |
| [kind](https://kind.sigs.k8s.io/) | v0.27.0 (Kubernetes v1.32.5) |
| `kubectl` | v1.36.3 |
| [Helm](https://helm.sh/) | v3.21.3 |
| `make` | 4.3 |
| `jq` | 1.6 |

Prima del bootstrap servono inoltre:

- l'accesso in VPN alla rete Aruba, per raggiungere GitLab e gli altri strumenti esterni;
- i privilegi `sudo`, usati per assegnare i permessi alle cartelle dei volumi persistenti;
- il file `apps/argo-events/values-secrets.yaml` (vedi [Gestione dei secret](#gestione-dei-secret));
- la CA aziendale Zscaler in formato PEM nel path indicato da `ZSCALER_CERT` in `bootstrap.sh` (di default `/mnt/c/certificato/zscaler.cer`);
- la cartella dei dati sull'host (di default `~/tirocinio-data`, creata dal bootstrap), che deve coincidere con l'`extraMount` del worker in `platform/kind/kind.yaml`. Adatta in `kind.yaml` anche gli altri path che dipendono dalla macchina.

> **Rete aziendale:** dietro il proxy Zscaler il cluster non può scaricare le immagini. Il bootstrap le scarica sull'host e le importa nei nodi Kind, e la CA aziendale è montata nei nodi tramite `platform/kind/kind.yaml`.

## Quick start

```bash
# 1. Clonare il repository
git clone https://gitlab.aruba.it/dev-ops/formazione/tesi/gzaccaro-iac.git
cd gzaccaro-iac

# 2. Creare cluster e architettura (equivale a ./bootstrap.sh)
make platform

# 3. Impostazioni iniziali di OpenProject (quando è pronto)
make azzerare-ritardo-op
make sblocco-protezione-SSRF-op

# 4. Verificare lo stato
make status
```

`make platform` esegue in sequenza:

1. verifica dei prerequisiti e dei file richiesti;
2. creazione del cluster Kind `tesi-cluster` (se esiste già chiede conferma; `FORCE_RECREATE=true` lo ricrea senza chiedere);
3. download delle immagini sull'host e import nei nodi (`SKIP_PRELOAD=true` salta questo passo);
4. namespace e Ingress NGINX;
5. Argo Events, con i Secret definiti in `values-secrets.yaml`;
6. OpenProject, con il volume persistente di PostgreSQL;
7. n8n, con i suoi volumi persistenti e PostgreSQL;
8. EventBus, EventSource e Sensor;
9. Stack di monitoraggio (Grafana, MySQL e applicazione dello schema delle metriche);
10. riepilogo di release, volumi e pod.

I due comandi del passo 3 vanno lanciati quando OpenProject è pronto:

- `azzerare-ritardo-op` azzera il buffer di 5 minuti con cui OpenProject aggrega le modifiche, così ogni modifica genera subito il suo evento.
- `sblocco-protezione-SSRF-op` consente a OpenProject di inviare webhook verso gli IP privati del cluster.

Dopo il bootstrap restano da fare a mano:

1. importare i workflow di `n8n_workflows/` in n8n e configurare le credenziali (GitLab, OpenProject, Argo CD);
2. configurare OpenProject (stati, campi personalizzati, tipo `Rilascio`, ruoli, flussi di lavoro, webhook) seguendo la procedura in [`docs/openproject-setup.md`](docs/openproject-setup.md).

### Comandi utili

| Comando | Effetto |
|---------|---------|
| `make help` | Elenco dei comandi disponibili |
| `make status` | Stato di nodi e pod di OpenProject |
| `make cluster-up` / `make cluster-down` | Crea o elimina il cluster Kind (senza preload delle immagini) |
| `make explore-json SENSOR=<nome> [FILTER=<parola>]` | Mostra le coppie chiave-valore dei payload ricevuti da un Sensor |
| `./start-kind.sh` | Riavvia i nodi Kind e i pod di OpenProject dopo un riavvio del PC |


## Configurazione di OpenProject

La configurazione di OpenProject è **manuale**: la procedura completa, nell'ordine corretto, è in [`docs/openproject-setup.md`](docs/openproject-setup.md). Chi vuole riprodurre il sistema deve seguirla passo per passo, perché i workflow n8n e i Sensor fanno riferimento a ID e nomi che dipendono dalla sequenza di creazione. Qui sotto c'è un riepilogo.

Esiste **un solo tipo di work package, `Rilascio`**, creato appositamente e condiviso da tutti i ruoli, con un workflow di stati distinto per ciascun ruolo.

**Stati:** gli stati non presenti di default in OpenProject (ad esempio `Ready to test`, `Deployed`, `Bug Fix`, `QA Completed`, `Ready for DEMO`) vanno creati manualmente. L'elenco completo, con i nomi esatti, è nel documento di configurazione.

**Ruoli:** ogni ruolo opera solo sugli ambienti assegnati.

| Ruolo | Ambienti | Responsabilità | Transizioni manuali principali |
|-------|----------|----------------|--------------------------------|
| Sviluppatore | `INTEGRATION` | Sviluppo, senza potere decisionale | Presa in carico (`New` → `Confirmed`), rifiuto (`Rejected`) |
| QA | `TEST`, `PERFORMANCE` | Deploy del prodotto realizzato dallo Sviluppatore | `Ready to test` → `In testing`, `Bug Fix`, `QA Completed` |
| PO (Product Owner) | `DEMO`, `PRODUZIONE` | Amministra Sviluppatore e QA, gestisce deploy demo e produzione | Avvio dei deploy (`Ready for DEMO`, `Ready for prod`) e ritentativi dopo un errore |

I flussi di lavoro dei ruoli contengono **solo le transizioni manuali** (presa in carico, avvio di un deploy, ritentativi). Le altre sono automatiche, scatenate da eventi come la creazione del branch o la fine della pipeline GitLab ed eseguite dall'utente tecnico **Automation Bot**. Questo utente ha permessi di amministratore e il suo token API consente all'automazione di aggiornare i work package.


**Campi personalizzati principali**

| ID | Campo | Livello | Uso |
|----|-------|---------|-----|
| `customField1` | Ambiente Target | work package | Ambiente su cui opera l'attività (`INTEGRATION`, `TEST`, `DEMO`, `PRODUZIONE`) |
| `customField3` | Release type (`PATCH` / `MINOR` / `MAJOR`) | work package | Versionamento image tag |
| `customField7` | Image Tag | work package | Tag dell'immagine prodotta dalla build |
| `customField9` | Path GitLab | work package | URL del repository GitLab, validato con un'espressione regolare |
| `customField11` | Ambiente Target (attributo di progetto) | progetto | Ambienti abilitati per il progetto |
| `customField13` | dev-tag-verified | work package | Flag di controllo sulla verifica del tag |
| `customField14` | deployed | work package | Flag che stabilisce se il deploy è avvenuto correttamente |

> Gli ID dei campi sono assegnati da OpenProject in ordine di creazione. Se l'ordine cambia, vanno aggiornati nei workflow n8n e nei Sensor.

## Workflow n8n

Tutti i workflow partono da un webhook, tranne `gitlab_build_tag`, che parte da un form trigger di n8n.

| File | Webhook | Scopo |
|------|---------|-------|
| `wp_validation.json` | `wp-validation` | Valida un work package (ruolo e assegnatario coerenti con l'ambiente target, handover QA, deleghe), lo porta in `rejected` se non valido e gestisce la promozione dell'ambiente target |
| `branch_creation_workflow.json` | `branch-workflow` | Verifica ruolo e transizione di stato, valida il path GitLab, crea il branch e ne verifica l'esito. In caso di errore riporta il work package a `New` e commenta il motivo |
| `gitlab_build_tag.json` | form di n8n | Avvia la pipeline GitLab, valida il tag dell'immagine, lo salva sul work package e, per i tag di test, porta il work package a `Ready to test` |
| `fromDevelopedToBugFix.json` | `developToBugFix` | Reimposta il flag `developed` quando un work package passa a bugfix |
| `Check_TEST_wp.json` | `check-test-wp` | Valida il tag in ambiente di test (formato e collisioni con i tag del repository GitLab) e commenta l'esito |
| `Sync_Request_Test.json` | `sync-test` | Avvia la sincronizzazione del deploy di test, ne controlla la salute e riporta l'esito. In caso di errore riporta il work package a `Ready to test` |
| `retag_image_testToProd.json` | `qaCompletedToRetag` | Alla transizione a `QA Completed` avvia la pipeline di retag, ne controlla l'esito e aggiorna il tag dell'immagine |
| `Deploy_demo.json` | `deploy-demo` | Verifica la transizione, avvia la sincronizzazione, controlla la salute del deploy e riporta l'esito |
| `Deploy_prod.json` | `deploy-prod` | Come `Deploy_demo`, per l'ambiente di produzione |
| `pm_tag_check.json` | `check-pm-wp` | Valida il tag lato PO (formato, duplicati in OpenProject, esistenza e unicità del tag di produzione) e commenta l'esito |
| `wp_auto_close.json` | `auto-close` | Porta il work package a `Closed` dopo il rilascio, attendendo con tentativi ripetuti il completamento del retag |
| `notifiche_updated.json` | `notifiche-updated` | Estrae le modifiche di work package e progetto e le invia per la notifica |
| `send_data_db.json` | `send-data-db` | Scrive gli eventi di cambio stato nel database MySQL delle metriche |

## Monitoraggio e metriche

I cambi di stato dei work package sono registrati nella tabella `wp_status_events` del database MySQL `metriche_db`, con le viste `v_wp_clean_events` e `v_wp_time_in_state`. Grafana (datasource MySQL) li usa per le dashboard sui tempi di permanenza in ciascuno stato e sulla durata totale per progetto e ruolo, come base per le metriche DORA.

## Gestione dei secret

`apps/argo-events/values-secrets.yaml` definisce i Secret Kubernetes creati insieme ad Argo Events nei namespace `argo-events` e `n8n`.

Il token API dell'utente **Automation Bot** di OpenProject, usato dall'automazione, va inserito nei Secret e nelle credenziali di n8n (vedi [`docs/openproject-setup.md`](docs/openproject-setup.md)).

## Troubleshooting

| Sintomo | Causa probabile | Soluzione |
|---------|-----------------|-----------|
| `ImagePullBackOff` / errori TLS nel pull delle immagini | Proxy Zscaler che intercetta il TLS | Scaricare le immagini sull'host e importarle nei nodi Kind; verificare la CA in `kind.yaml` |
| Argo Events ignora `imagePullPolicy: IfNotPresent` | In v1.9.11 il controller forza `imagePullPolicy: Always` | Usare immagini pre-caricate e verificare la policy effettiva sui pod generati |
| GitLab o Argo CD non riescono a contattare il cluster | Il cluster Kind è locale e la rete Aruba non può raggiungerlo in ingresso | Le comunicazioni devono partire dal cluster (egress), tramite n8n; non configurare callback in ingresso |
| Un campo personalizzato non compare nel payload del webhook | Campo non associato al Type, non attivo sul progetto o senza valore | Controllare Form configuration e attivazione sul progetto, e impostare un valore (vedi la sezione "Verifica finale" di `docs/openproject-setup.md`) |
| I workflow o i Sensor non trovano un campo o lo leggono vuoto | Gli ID dei campi personalizzati non coincidono con quelli attesi | Verificare gli ID in OpenProject e allinearli come descritto in `docs/openproject-setup.md` |
| Il trigger scatta su modifiche non di stato | OpenProject emette `work_package:updated` per ogni modifica | Filtrare sullo stato corrente e validare la transizione in n8n |
| Dati persi dopo la ricreazione del cluster | I volumi `hostPath` dipendono dal path montato sul worker | Controllare il mount in `kind.yaml` e i PV in `apps/` |


### Immagini container

Dietro il proxy Zscaler le immagini non vengono scaricate dal cluster: si scaricano sull'host e si importano nei nodi Kind (vedi [Prerequisiti](#prerequisiti)). Le immagini in esecuzione sul cluster sono:

| Componente | Immagine |
|------------|----------|
| Kubernetes v1.32.5 (nodi Kind) | `kindest/node@sha256:e3b2327e3a5ab8c76f5ece68936e4cafaa82edf58486b769727ab0b3b97a5b0d` |
| Sistema Kubernetes | `registry.k8s.io/kube-apiserver:v1.32.5`, `kube-controller-manager:v1.32.5`, `kube-scheduler:v1.32.5`, `kube-proxy:v1.32.5`, `registry.k8s.io/etcd:3.5.16-0`, `registry.k8s.io/coredns/coredns:v1.11.3` |
| Rete e storage di Kind | `kindest/kindnetd:v20250512-df8de77b`, `kindest/local-path-provisioner:v20250214-acbabc1a` |
| Ingress NGINX | `registry.k8s.io/ingress-nginx/controller:v1.15.1` |
| Argo Events | `quay.io/argoproj/argo-events:v1.9.11` |
| EventBus (NATS JetStream) | `nats:2.10.10`, `natsio/nats-server-config-reloader:0.14.0`, `natsio/prometheus-nats-exporter:0.14.0` |
| n8n | `n8nio/n8n:1.33.1` |
| PostgreSQL (n8n) | `postgres:16` |
| OpenProject | `openproject/openproject:17.7.2-slim`, `openproject/hocuspocus:release-338001b2` |
| PostgreSQL (OpenProject) | `bitnamilegacy/postgresql:15.4.0-debian-11-r45` |
| Memcached (OpenProject) | `bitnamilegacy/memcached:1.6.24-debian-12-r0` |
| Grafana | `grafana/grafana:12.3.1` |
| MySQL | `bitnami/mysql:9.4.0-debian-12-r1` |


## Documentazione

- [`docs/openproject-setup.md`](docs/openproject-setup.md): configurazione manuale di OpenProject.
- [`docs/commands.md`](docs/commands.md): comandi utili.
- [`docs/ingress-controller.md`](docs/ingress-controller.md): note sull'ingress controller.
- [`docs/Proposta_tesi_SDLC_event_driven.docx`](docs/Proposta_tesi_SDLC_event_driven.docx): proposta di tesi.
- [`docs/Stato dell'arte definitivo.pdf`](docs/Stato%20dell%27arte%20definitivo.pdf): stato dell'arte.