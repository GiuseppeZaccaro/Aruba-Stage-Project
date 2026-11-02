# L'operatore ?= dice di usare questo valore di default, a meno che l'utente non lo sovrascriva da terminale

# --- VARIABILI GENERALI ---
CLUSTER_NAME ?= tesi-cluster
KIND_CONFIG  ?= platform/kind/kind.yaml

# --- NAMESPACES DEDICATI ---
NS_OPENPROJECT   ?= openproject
NS_N8N           ?= n8n
NS_ARGO_EVENTS   ?= argo-events
NS_INGRESS_NGINX ?= ingress-nginx
NS_MONITORING    ?= monitoring

FILTER ?= .

# --- CHART E VERSIONI HELM (identiche a quelle del cluster e di bootstrap.sh) ---
VER_INGRESS_NGINX ?= 4.15.1
VER_OPENPROJECT   ?= 13.10.2
VER_N8N           ?= 0.23.0
VER_ARGO_EVENTS   ?= 2.4.23
VER_GRAFANA       ?= 10.5.15
VER_MYSQL         ?= 14.0.3
# il chart di n8n si installa da registry OCI, non da un repo Helm classico
CHART_N8N         ?= oci://8gears.container-registry.com/library/n8n
CHART_GRAFANA     ?= grafana/grafana
# anche il chart di MySQL (che ospita il database delle metriche letto da Grafana) si installa da registry OCI
CHART_MYSQL       ?= oci://registry-1.docker.io/bitnamicharts/mysql
REL_GRAFANA       ?= grafana
REL_MYSQL         ?= mysql

# --- PATHS HELM VALUES ---
VAL_INGRESS_NGINX ?= apps/ingress-nginx/values.yaml
VAL_OPENPROJECT   ?= apps/openproject/values.yaml
VAL_N8N           ?= apps/N8N/values.yaml
# contiene anche i Secret creati nei namespace argo-events e n8n
VAL_ARGO_EVENTS   ?= apps/argo-events/values-secrets.yaml
# ATTENZIONE: i nomi dei file in apps/monitoring/ vanno verificati
VAL_GRAFANA       ?= apps/monitoring/grafana-values.yaml
VAL_MYSQL         ?= apps/monitoring/mysql-values.yaml

# --- MANIFEST DI STORAGE, EVENTBUS, EVENTSOURCE E SENSOR ---
STORAGE_OP         ?= apps/openproject/postgre-storage.yaml
STORAGE_N8N_DATA   ?= apps/N8N/persistence.yaml
STORAGE_N8N_PG     ?= apps/N8N/postgre.yaml
STORAGE_MONITORING ?= apps/monitoring/storage.yaml
SCHEMA_SQL         ?= apps/monitoring/schema.sql
DIR_ARGO_EVENTBUS  ?= apps/argo-events/eventbus
DIR_ARGO_SOURCES   ?= apps/argo-events/eventsources
DIR_ARGO_SENSORS   ?= apps/argo-events/sensor

# --- MYSQL: DATABASE DELLE METRICHE ---
MYSQL_POD ?= mysql-0
MYSQL_DB  ?= metriche_db

# --- PRELOAD IMMAGINI E CA ZSCALER (stack monitoring) ---
SCRIPT_PRELOAD    ?= ./preload_helm_images.sh
CA_ZSCALER        ?= /mnt/c/certificato/zscaler.cer
CM_ZSCALER        ?= zscaler-ca-cert
# immagine MySQL usata da preload-mysql (come da README)
IMG_MYSQL         ?= bitnami/mysql:9.4.0-debian-12-r1

# la direttiva .PHONY dice a Make che questi comandi sono virtuali,
# eseguibili sempre a prescindere dalla presenza sul disco di file con lo stesso nome
# ad esempio nel caso in cui esistesse una cartella "status" che impedirebbe di eseguire il comando
.PHONY: help platform app cluster-up cluster-down namespaces \
        helm-ingress-nginx helm-argo-events \
        storage-openproject helm-openproject storage-n8n helm-n8n \
        eventbus eventsources sensors \
        ca-monitoring preload-grafana helm-grafana monitoring \
        storage-monitoring preload-mysql helm-mysql mysql-schema mysql \
        azzerare-ritardo-op sblocco-protezione-SSRF-op \
        status explore-json

help: ## Mostra l'elenco dei comandi disponibili
# si tratta di uno script che legge il Makefile e stampa a schermo un menù con la spiegazione dei comandi
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-26s\033[0m %s\n", $$1, $$2}'

# --- FLUSSO COMPLETO (consigliato: include il preload delle immagini dietro Zscaler) ---
# le variabili passate da terminale arrivano a bootstrap.sh, es.: make platform SKIP_STORAGE=true SKIP_MONITORING=true
platform: ## Monta tutta l'infrastruttura (cluster, chart, DB, EventBus, EventSource, Sensor, monitoring) tramite bootstrap.sh
	./bootstrap.sh

app: eventsources sensors ## Applica il livello event-driven (EventSource e Sensor)

# --- PASSI SINGOLI (non fanno il preload delle immagini: usare 'make platform' dietro proxy) ---
cluster-up: ## Crea il cluster Kind
	kind create cluster --name $(CLUSTER_NAME) --config $(KIND_CONFIG)

cluster-down: ## Elimina il cluster Kind
	kind delete cluster --name $(CLUSTER_NAME)

namespaces: ## Crea i namespace (devono esistere prima di Argo Events, che crea Secret anche in n8n)
	@for ns in $(NS_OPENPROJECT) $(NS_N8N) $(NS_ARGO_EVENTS); do \
		kubectl create namespace $$ns --dry-run=client -o yaml | kubectl apply -f -; \
	done

helm-ingress-nginx: ## Installa/Aggiorna Ingress-NGINX tramite Helm
	helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx || true
	helm repo update
	helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
		--version $(VER_INGRESS_NGINX) \
		--namespace $(NS_INGRESS_NGINX) \
		--create-namespace \
		-f $(VAL_INGRESS_NGINX)

helm-argo-events: namespaces ## Installa/Aggiorna Argo Events (controller + Secret da values-secrets.yaml)
	helm repo add argo https://argoproj.github.io/argo-helm || true
	helm repo update
	helm upgrade --install argo-events argo/argo-events \
		--version $(VER_ARGO_EVENTS) \
		--namespace $(NS_ARGO_EVENTS) \
		-f $(VAL_ARGO_EVENTS)

storage-openproject: namespaces ## Applica PV/PVC di PostgreSQL per OpenProject
	kubectl apply -n $(NS_OPENPROJECT) -f $(STORAGE_OP)

helm-openproject: storage-openproject ## Installa/Aggiorna OpenProject tramite Helm (include il job di seed, --timeout alto)
	helm repo add openproject https://charts.openproject.org || true
	helm repo update
	helm upgrade --install openproject openproject/openproject \
		--version $(VER_OPENPROJECT) \
		--namespace $(NS_OPENPROJECT) \
		--timeout 20m \
		-f $(VAL_OPENPROJECT)

storage-n8n: namespaces ## Applica PV/PVC di n8n e il PostgreSQL di n8n
	kubectl apply -n $(NS_N8N) -f $(STORAGE_N8N_DATA)
	kubectl apply -n $(NS_N8N) -f $(STORAGE_N8N_PG)

# i Secret nel namespace n8n sono creati da Argo Events: eseguire prima 'make helm-argo-events'
helm-n8n: storage-n8n ## Installa/Aggiorna n8n (release my-n8n) da registry OCI
	helm upgrade --install my-n8n $(CHART_N8N) \
		--version $(VER_N8N) \
		--namespace $(NS_N8N) \
		-f $(VAL_N8N)

# --- RISORSE EVENT-DRIVEN (Custom Resource di Argo Events) ---
eventbus: ## Applica l'EventBus (NATS JetStream) di Argo Events
	kubectl apply -n $(NS_ARGO_EVENTS) -f $(DIR_ARGO_EVENTBUS)

# -R applica ricorsivamente anche le sottocartelle
eventsources: ## Applica gli EventSource di Argo Events (n8n, openproject)
	kubectl apply -n $(NS_ARGO_EVENTS) -R -f $(DIR_ARGO_SOURCES)

sensors: ## Applica ricorsivamente tutti i Sensor (sottocartelle argo-CD, gitlab, notifiche, openproject)
	kubectl apply -n $(NS_ARGO_EVENTS) -R -f $(DIR_ARGO_SENSORS)

# --- MONITORING: Grafana ---
ca-monitoring: ## Crea il namespace monitoring e il ConfigMap con la CA Zscaler (il file deve essere in formato PEM)
	kubectl create namespace $(NS_MONITORING) --dry-run=client -o yaml | kubectl apply -f -
	kubectl create configmap $(CM_ZSCALER) -n $(NS_MONITORING) --from-file=zscaler.crt=$(CA_ZSCALER) --dry-run=client -o yaml | kubectl apply -f -

preload-grafana: ## Scarica e importa nei nodi Kind le immagini del chart Grafana (dietro Zscaler)
	CHART_VERSION=$(VER_GRAFANA) $(SCRIPT_PRELOAD) $(REL_GRAFANA) $(CHART_GRAFANA) $(VAL_GRAFANA)

helm-grafana: ## Installa/Aggiorna Grafana (release grafana); richiede il ConfigMap della CA Zscaler
	@kubectl get configmap $(CM_ZSCALER) -n $(NS_MONITORING) >/dev/null 2>&1 || { echo "ConfigMap $(CM_ZSCALER) assente in $(NS_MONITORING): esegui prima 'make ca-monitoring'"; exit 1; }
	helm repo add grafana https://grafana.github.io/helm-charts || true
	helm repo update
	helm upgrade --install $(REL_GRAFANA) $(CHART_GRAFANA) \
		--version $(VER_GRAFANA) \
		--namespace $(NS_MONITORING) \
		--create-namespace \
		--timeout 10m \
		-f $(VAL_GRAFANA)

# --- MONITORING: MySQL con il database delle metriche (letto da Grafana) ---
storage-monitoring: ca-monitoring ## Applica PV/PVC del namespace monitoring (volumi persistenti di MySQL)
	kubectl apply -n $(NS_MONITORING) -f $(STORAGE_MONITORING)

preload-mysql: ## Scarica e importa nei nodi Kind l'immagine di MySQL (dietro Zscaler)
	docker pull --platform linux/amd64 $(IMG_MYSQL)
	@for node in $$(docker ps --filter "label=io.x-k8s.kind.cluster=$(CLUSTER_NAME)" --format "{{.Names}}"); do \
		echo "--> Importazione MySQL nel nodo $$node"; \
		docker save $(IMG_MYSQL) | docker exec -i $$node ctr --namespace=k8s.io images import -; \
	done

helm-mysql: storage-monitoring ## Installa/Aggiorna MySQL (release mysql) da registry OCI e attende che sia pronto
	helm upgrade --install $(REL_MYSQL) $(CHART_MYSQL) \
		--version $(VER_MYSQL) \
		--namespace $(NS_MONITORING) \
		--timeout 10m \
		-f $(VAL_MYSQL)
	kubectl rollout status statefulset/$(REL_MYSQL) -n $(NS_MONITORING) --timeout=300s

# con il chart Bitnami la password di root è nel file indicato da MYSQL_ROOT_PASSWORD_FILE (oppure nella variabile MYSQL_ROOT_PASSWORD)
# lo schema viene applicato dentro il pod, quindi non serve nessun client mysql sull'host
# $$ evita che Make interpreti il simbolo come variabile: arriva alla shell del pod così com'è
mysql-schema: ## Crea il database metriche_db e applica schema.sql (tabella wp_status_events e viste)
	kubectl exec -i -n $(NS_MONITORING) $(MYSQL_POD) -- sh -c 'P="$$MYSQL_ROOT_PASSWORD"; [ -z "$$P" ] && P=$$(cat "$$MYSQL_ROOT_PASSWORD_FILE"); mysql -uroot -p"$$P" -e "CREATE DATABASE IF NOT EXISTS $(MYSQL_DB)"'
	kubectl exec -i -n $(NS_MONITORING) $(MYSQL_POD) -- sh -c 'P="$$MYSQL_ROOT_PASSWORD"; [ -z "$$P" ] && P=$$(cat "$$MYSQL_ROOT_PASSWORD_FILE"); mysql -uroot -p"$$P" $(MYSQL_DB)' < $(SCHEMA_SQL)

mysql: preload-mysql helm-mysql mysql-schema ## Installa MySQL e applica lo schema del database delle metriche

monitoring: ca-monitoring preload-grafana helm-grafana mysql ## Installa tutto lo stack di monitoring (CA, preload immagini, Grafana, MySQL, schema)

# --- OPENPROJECT: CONFIGURAZIONI POST-INSTALLAZIONE (da lanciare quando OpenProject è pronto) ---
azzerare-ritardo-op: ## Azzera il buffer di aggregazione journal (5 min) sui deployment Web e Worker di OpenProject
# elimina il buffer di 5 minuti sui processi Web e Worker
	kubectl set env deployment/openproject-web -n $(NS_OPENPROJECT) OPENPROJECT_JOURNAL_AGGREGATION_TIME_MINUTES="0"
	kubectl set env deployment/openproject-worker-default -n $(NS_OPENPROJECT) OPENPROJECT_JOURNAL_AGGREGATION_TIME_MINUTES="0"
# attende che i nuovi pod siano attivi
	kubectl rollout status deployment/openproject-web -n $(NS_OPENPROJECT)
	kubectl rollout status deployment/openproject-worker-default -n $(NS_OPENPROJECT)

sblocco-protezione-SSRF-op: ## Imposta l'allowlist IP per bypassare la protezione SSRF di OpenProject (Web e Worker)
# imposta la allowlist per il deployment Web (consente i webhook verso gli IP privati del cluster)
	kubectl set env deployment/openproject-web -n $(NS_OPENPROJECT) OPENPROJECT_SSRF_PROTECTION_IP_ALLOWLIST="10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
# imposta la allowlist per il deployment Worker (chi spedisce i job)
	kubectl set env deployment/openproject-worker-default -n $(NS_OPENPROJECT) OPENPROJECT_SSRF_PROTECTION_IP_ALLOWLIST="10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"

# -o wide (sta per output esteso) serve a mostrare informazioni aggiuntive
# 2>/dev/null dice a Linux di nascondere e zittire qualsiasi messaggio di errore inviandolo ad un dispositivo "cestino"
# perchè nel caso in cui il namespace non esistesse, kubectl restituirebbe errore
status: ## Verifica lo stato di nodi e pod di OpenProject
	@echo "=== NODI KUBERNETES ==="
	kubectl get nodes -o wide
	@echo ""
	@echo "=== PODS OPENPROJECT ==="
	kubectl get pods -n $(NS_OPENPROJECT) 2>/dev/null || echo "Namespace '$(NS_OPENPROJECT)' non ancora esistente."

# --- DEBUG: ISPEZIONE DEI PAYLOAD ---
# @ dice di eseguire questo comando ma di non stamparlo prima di eseguirlo
# la condizione verifica che la variabile SENSOR non sia vuota tramite -z (test di stringa vuota)
# il simbolo | è detto pipe e fa in modo che l'output del comando a sinistra diventi l'input di quello a destra
# usa unbuffered perchè evita ritardi dovuti al buffering a blocchi del programma jq in modo che ogni risultato venga subito scritto
# il flag -r (raw) fa si che le virgolette in cui jq avrebbe avvolto le stringhe non vi siano
# usare $$ permette di scrivere un simbolo letterale evitando la confusione con le variabili
# .msg accede al campo msg del JSON; fromjson prende una stringa di testo grezzo e la reinterpreta come JSON vero
# il blocco try/catch permette di non bloccare l'esecuzione nel caso in cui due stringhe si mischino a livello di byte durante la scrittura sul pod
# as $$b salva il risultato in b; paths è una funzione che genera ogni possibile percorso presente nel JSON
# la funzione any per ogni percorso controlla se almeno un elemento dell'array $p soddisfa una delle condizioni elencate
# questa funzione permette di far passare solo le coppie chiave-valore di interesse
# la funzione type restituisce una stringa che descrive il tipo del valore e serve a evitare di stampare percorsi intermedi e illegibili
# la funzione join prende l'array del percorso e lo trasforma in una stringa unendo gli elementi con un punto
# forzo il grep a scrivere subito le righe per evitare ritardi legati al buffer; -E (extended regular expressions) può tornare utile per pattern più complessi
explore-json: ## Mostra TUTTE le coppie chiave-valore del payload (senza _links e HTML). Uso: make explore-json SENSOR=<nome> [FILTER=parola]
	@if [ -z "$(SENSOR)" ]; then \
		echo "Uso: make explore-json SENSOR=<nome-sensor> [FILTER=parola-chiave]"; \
		exit 1; \
	fi
	kubectl logs -n $(NS_ARGO_EVENTS) -l sensor-name=$(SENSOR) -f 2>/dev/null \
	  | jq --unbuffered -r 'select(.triggerType == "Log") | (try (.msg | fromjson | .body) catch null) as $$b | select($$b != null) | "\n════════ [ EVENTO: " + ($$b.action // "N/D") + " ] ════════", ($$b | paths as $$p | select($$p | any(. == "html" or . == "attachments" or . == "relations" or . == "schema" or . == "customActions" or . == "targetVersions" or . == "fileLinks") | not) | ($$b | getpath($$p)) as $$v | select($$v | type != "object" and type != "array") | "\($$p | join(".")): \($$v)")' \
	  | grep --line-buffered -E "$(or $(FILTER),.)"