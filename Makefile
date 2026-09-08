#l'operatore ?= dice di usare questo valore di default, a meno che l'utente non lo sovrascriva da terminale

# --- VARIABILI GENERALI ---
CLUSTER_NAME ?= tesi-cluster
KIND_CONFIG  ?= platform/kind/kind.yaml

# --- NAMESPACES DEDICATI ---
NS_OPENPROJECT ?= openproject
NS_ARGO_EVENTS  ?= argo-events
NS_INGRESS_NGINX  ?= ingress-nginx
NS_GITLAB ?= gitlab

FILTER ?= .

# --- PATHS HELM VALUES ---
VAL_OPENPROJECT ?= apps/openproject/values.yaml
VAL_ARGO_EVENTS ?= apps/argo-events/values.yaml
VAL_INGRESS_NGINX ?= apps/ingress-nginx/values.yaml

#la direttiva .PHONY dice a Make che questi comandi sono virtuali, 
#eseguibili sempre a prescindere dalla presenza sul disco di file con lo stesso nome
#ad esempio nel caso in cui esistesse una cartella "status" che impedirebbe di eseguire il comando 
.PHONY: help cluster-up cluster-down helm-openproject status explore-json azzerare-ritardo-op sblocco-protezione-SSRF-op

help: ## Mostra l'elenco dei comandi disponibili
#si tratta di uno script che legge il Makefile e stampa a schermo un menù con la spiegazione dei comandi
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-18s\033[0m %s\n", $$1, $$2}'

cluster-up: ## Crea il cluster Kind
	kind create cluster --config $(KIND_CONFIG)

cluster-down: ## Elimina il cluster Kind
	kind delete cluster --name $(CLUSTER_NAME)

helm-ingress-nginx: ## Installa/Aggiorna Ingress-NGINX su Kubernetes tramite Helm
	helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx || true
	helm repo update
	@if [ -f $(VAL_INGRESS_NGINX) ]; then \
		helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
			--namespace $(NS_INGRESS_NGINX) \
			--create-namespace \
			-f $(VAL_INGRESS_NGINX); \
	else \
		helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
			--namespace $(NS_INGRESS_NGINX) \
			--create-namespace; \
	fi

helm-openproject: ## Installa/Aggiorna OpenProject su Kubernetes tramite Helm (nome repo/nome chart)
	helm repo add openproject https://charts.openproject.org || true
	helm repo update
	helm upgrade --install openproject openproject/openproject \
		--namespace $(NS_OPENPROJECT) \
		--create-namespace \
		-f $(VAL_OPENPROJECT)

helm-argo-events: ## Installa/Aggiorna Argo Events su Kubernetes tramite Helm
	helm repo add argo https://argoproj.github.io/argo-helm || true
	helm repo update
	helm upgrade --install argo-events argo/argo-events \
		--namespace $(NS_ARGO_EVENTS) \
		--create-namespace \
		-f $(VAL_ARGO_EVENTS) \
		--version 2.4.23

explore-json: ## Mostra TUTTE le coppie chiave-valore del payload (senza _links e HTML). Uso: make explore-json SENSOR=<nome> [FILTER=parola]
    # @ dice di eseguire questo comando ma di non stamparlo prima di eseguirlo
    # condizione che verifica che la variabile SENSOR non sia vuota tramite -z (test di stringa vuota)
	@if [ -z "$(SENSOR)" ]; then \
		echo "Uso: make explore-json SENSOR=<nome-sensor> [FILTER=parola-chiave]"; \
		exit 1; \
	fi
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
	kubectl logs -n $(NS_ARGO_EVENTS) -l sensor-name=$(SENSOR) -f 2>/dev/null \
	  | jq --unbuffered -r 'select(.triggerType == "Log") | (try (.msg | fromjson | .body) catch null) as $$b | select($$b != null) | "\n════════ [ EVENTO: " + ($$b.action // "N/D") + " ] ════════", ($$b | paths as $$p | select($$p | any(. == "html" or . == "attachments" or . == "relations" or . == "schema" or . == "customActions" or . == "targetVersions" or . == "fileLinks") | not) | ($$b | getpath($$p)) as $$v | select($$v | type != "object" and type != "array") | "\($$p | join(".")): \($$v)")' \
	  | grep --line-buffered -E "$(or $(FILTER),.)"

azzerare-ritardo-op: ## Azzera il buffer di aggregazione journal (5 min) sui deployment Web e Worker di OpenProject
    # Elimina il buffer di 5 minuti sui processi Web e Worker
	kubectl set env deployment/openproject-web -n openproject OPENPROJECT_JOURNAL_AGGREGATION_TIME_MINUTES="0"
	kubectl set env deployment/openproject-worker-default -n openproject OPENPROJECT_JOURNAL_AGGREGATION_TIME_MINUTES="0"

    # Attendi che i nuovi pod siano attivi
	kubectl rollout status deployment/openproject-web -n openproject
	kubectl rollout status deployment/openproject-worker-default -n openproject


sblocco-protezione-SSRF-op:## Imposta l'allowlist IP per bypassare la protezione SSRF di OpenProject (Web e Worker)
    # Imposta la allowlist per il deployment Web
	kubectl set env deployment/openproject-web -n openproject OPENPROJECT_SSRF_PROTECTION_IP_ALLOWLIST="10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"

    # Imposta la allowlist per il deployment Worker (chi spedisce i job)
	kubectl set env deployment/openproject-worker-default -n openproject OPENPROJECT_SSRF_PROTECTION_IP_ALLOWLIST="10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"


status: ## Verifica lo stato di nodi e pod nel cluster
#-o wide (sta per output esteso) serve a mostrare informazioni aggiuntive
# 2>/dev/null dice a Linux di nascondere e zittire qualsiasi messaggio di errore inviandolo ad un dispositivo "cestino"
# perchè nel caso in cui il namespace non esistesse, kubectl restituirebbe errore
	@echo "=== NODI KUBERNETES ==="
	kubectl get nodes -o wide
	@echo "\n=== PODS OPENPROJECT ==="
	kubectl get pods -n $(NS_OPENPROJECT) 2>/dev/null || echo "Namespace '$(NS_OPENPROJECT)' non ancora esistente."