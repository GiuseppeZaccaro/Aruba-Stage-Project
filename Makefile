#l'operatore ?= dice di usare questo valore di default, a meno che l'utente non lo sovrascriva da terminale

# --- VARIABILI GENERALI ---
CLUSTER_NAME ?= tesi-cluster
KIND_CONFIG  ?= platform/kind/kind.yaml

# --- NAMESPACES DEDICATI ---
NS_OPENPROJECT ?= openproject
NS_ARGO_EVENTS  ?= argo-events
NS_INGRESS_NGINX  ?= ingress-nginx

# --- PATHS HELM VALUES ---
VAL_OPENPROJECT ?= apps/openproject/values.yaml
VAL_ARGO_EVENTS ?= apps/argo-events/values.yaml
VAL_INGRESS_NGINX ?= apps/ingress-nginx/values.yaml

#la direttiva .PHONY dice a Make che questi comandi sono virtuali, 
#eseguibili sempre a prescindere dalla presenza sul disco di file con lo stesso nome
#ad esempio nel caso in cui esistesse una cartella "status" che impedirebbe di eseguire il comando 
.PHONY: help cluster-up cluster-down helm-openproject status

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
		-f $(VAL_ARGO_EVENTS)

status: ## Verifica lo stato di nodi e pod nel cluster
#-o wide (sta per output esteso) serve a mostrare informazioni aggiuntive
# 2>/dev/null dice a Linux di nascondere e zittire qualsiasi messaggio di errore inviandolo ad un dispositivo "cestino"
# perchè nel caso in cui il namespace non esistesse, kubectl restituirebbe errore
	@echo "=== NODI KUBERNETES ==="
	kubectl get nodes -o wide
	@echo "\n=== PODS OPENPROJECT ==="
	kubectl get pods -n $(NS_OPENPROJECT) 2>/dev/null || echo "Namespace '$(NS_OPENPROJECT)' non ancora esistente."