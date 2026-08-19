#l'utilizzo delle virgolette nelle variabili impedisce il word splitting

#!/usr/bin/env bash  #dice al sistema operativo l'interprete da usare

set -e  #interrompe in caso di errore
set -o pipefail #fallisce l'intera pipe se una sola pipe fallisce

#export rende la variabile visibile anche ai processi figli
export CLUSTER_NAME="${CLUSTER_NAME:-tesi-cluster}"  #uso il valore della variabile altrimenti quello di default
KIND_CONFIG="${KIND_CONFIG:-platform/kind/kind.yaml}"

NS_OPENPROJECT="${NS_OPENPROJECT:-openproject}"
NS_ARGO_EVENTS="${NS_ARGO_EVENTS:-argo-events}"
NS_INGRESS="${NS_INGRESS:-ingress-nginx}"

VAL_OPENPROJECT="${VAL_OPENPROJECT:-apps/openproject/values.yaml}"
VAL_ARGO_EVENTS="${VAL_ARGO_EVENTS:-apps/argo-events/values.yaml}"
VAL_INGRESS="${VAL_INGRESS:-apps/ingress-nginx/values.yaml}"

# Manifest PV/PVC: se il file esiste viene applicato così com'è, altrimenti
PV_PVC_MANIFEST="${PV_PVC_MANIFEST:-apps/openproject/postgre-storage.yaml}"

# Script di preload immagini (unico, usato per tutti i componenti)
PRELOAD_SCRIPT="${PRELOAD_SCRIPT:-./preload_helm_images.sh}"

# --- Persistenza dati Postgres ---
HOST_DATA_DIR="${HOST_DATA_DIR:-$HOME/tirocinio_data/openproject-postgresql}"

# DATA_DIR_IN_NODE è invece il path LATO CONTAINER del nodo Kind (containerPath
# dell'extraMounts, tipicamente /data): è quello che va nel campo hostPath del PV,
# perché kubelet gira dentro il container del nodo, non sull'host reale.
DATA_DIR_IN_NODE="${DATA_DIR_IN_NODE:-/data/openproject-postgresql}"
PG_UID_GID="1001:1001"   # uid:gid dell'utente postgres nell'immagine Bitnami

# Flag di controllo
FORCE_RECREATE="${FORCE_RECREATE:-false}"   # true = elimina il cluster esistente senza chiedere conferma
SKIP_PRELOAD="${SKIP_PRELOAD:-false}"       # true = salta il preload immagini (usalo solo se NON sei dietro Zscaler)

# ================= FUNZIONI DI UTILITY =================
#\033[1;36m sono codici ANSI per colorare il testo nel terminale
#$1 ecc indicano gli argomenti passati quando la funzione viene chiamata
#il -e dice di interpretare le sequenze di escape come \n invece di stamparle letteralmente
log()  { echo -e "\n\033[1;36m==> $1\033[0m"; }
warn() { echo -e "\033[1;33m[ATTENZIONE] $1\033[0m"; }
err()  { echo -e "\033[1;31m[ERRORE] $1\033[0m" >&2; }

require_cmd() { #command -v $1 serve a chiedere se quel comando esiste nel path
    if ! command -v "$1" >/dev/null 2>&1; then #>/dev/null 2>&1 butta via l'output normale
        err "Comando richiesto non trovato nel PATH: $1"
        exit 1 #termina lo script
    fi
}

# ================= 1. VERIFICA PREREQUISITI =================
log "1. Verifica prerequisiti (kind, docker, kubectl, helm)"
require_cmd kind
require_cmd docker
require_cmd kubectl
require_cmd helm

#le parentesi quadre fanno riferimento ad un test
if [ ! -f "$KIND_CONFIG" ]; then
    err "File di configurazione Kind non trovato: $KIND_CONFIG"
    echo "Verifica di aver configurato l'extraMounts per la persistenza del DB"
    echo "(vedi note del 12/08/26 - il path host va adattato a Windows o Linux/WSL)."
    exit 1
fi

# ================= 2. CREAZIONE CLUSTER =================
log "2. Creazione cluster Kind '$CLUSTER_NAME'"

#2>/dev/null reinderizza lo standard errore in modo che gli errori non sporchino il terminale
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then #-q (quiet) non stampa nulla a video; -x verifica che ci sia un match totale
    if [ "$FORCE_RECREATE" = "true" ]; then
    #warn permette di scrivere messaggi in giallo
        warn "Cluster '$CLUSTER_NAME' già esistente: lo elimino (FORCE_RECREATE=true)."
        kind delete cluster --name "$CLUSTER_NAME"
    else #-r disabilita l'interpretazione del backslash come carattere di escape
         #-p mostra un prompt all'utente
        read -r -p "Il cluster '$CLUSTER_NAME' esiste già. Eliminarlo e ricrearlo da 0? [y/N] " CONFIRM
        if [[ "$CONFIRM" =~ ^[Yy]$ ]]; then #le doppie parentesi supportano il match con espressione regolare
            kind delete cluster --name "$CLUSTER_NAME"
        else
            err "Bootstrap interrotto per non sovrascrivere il cluster esistente."
            echo "Esegui 'make cluster-down' manualmente, oppure rilancia con FORCE_RECREATE=true."
            exit 1
        fi
    fi
fi

kind create cluster --name "$CLUSTER_NAME" --config "$KIND_CONFIG"

log "Attendo che tutti i nodi siano Ready..."
kubectl wait --for=condition=Ready nodes --all --timeout=120s

# ================= 3. FUNZIONE DI PRELOAD  =================
preload_component() {
    local release_name="$1"
    local chart_name="$2"
    local values_file="$3"

    if [ "$SKIP_PRELOAD" = "true" ]; then
        return 0
    fi

    if [ -f "$PRELOAD_SCRIPT" ]; then
        log "Pre-carico le immagini di '$release_name' in containerd (bypass Zscaler)"
        bash "$PRELOAD_SCRIPT" "$release_name" "$chart_name" "$values_file"
    else
        warn "Script di preload non trovato in '$PRELOAD_SCRIPT': salto il pre-caricamento per '$release_name'."
        warn "Se il pull delle immagini fallisce per via di Zscaler (x509: certificate signed"
        warn "by unknown authority), esegui manualmente lo script di preload e rilancia."
    fi
}

# ================= 4. INGRESS-NGINX: PRELOAD IMMAGINI + INSTALL =================
log "4. ingress-nginx: pre-caricamento immagini e installazione"

helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx || true
helm repo update

preload_component ingress-nginx ingress-nginx/ingress-nginx "$VAL_INGRESS"

#utilizzo i valori di default del chart nel caso in cui non abbia il mio values.yaml
HELM_INGRESS_VALUES_ARG=""
if [ -f "$VAL_INGRESS" ]; then
    HELM_INGRESS_VALUES_ARG="-f $VAL_INGRESS"
fi

helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
    --namespace "$NS_INGRESS" \
    --create-namespace \
    $HELM_INGRESS_VALUES_ARG

log "Attendo che il controller ingress-nginx sia pronto..."
kubectl wait --namespace "$NS_INGRESS" \
    --for=condition=ready pod \
    --selector=app.kubernetes.io/component=controller \
    --timeout=180s || warn "Timeout in attesa del controller: verifica manualmente con 'kubectl get pods -n $NS_INGRESS'"

# ================= 5. NAMESPACE OPENPROJECT + CARTELLA DATI + PV/PVC =================
log "5. Creazione namespace '$NS_OPENPROJECT', cartella dati Postgres e PV/PVC"

# Il namespace va creato PRIMA del PVC: il chart Helm di OpenProject lo creerebbe
# solo al momento dell'installazione, troppo tardi per bindare il PVC ora.
kubectl create namespace "$NS_OPENPROJECT" --dry-run=client -o yaml | kubectl apply -f -

# Cartella dati lato host (dentro WSL). Deve corrispondere esattamente al path
# sorgente configurato nell'extraMounts di kind.yaml, altrimenti il bind mount
# nei nodi Kind non punterà a questa cartella.
mkdir -p "$HOST_DATA_DIR"
if ! chown "$PG_UID_GID" "$HOST_DATA_DIR" 2>/dev/null; then
    warn "chown su '$HOST_DATA_DIR' fallito (probabilmente servono permessi elevati)."
    warn "Rilancia con: sudo chown $PG_UID_GID $HOST_DATA_DIR"
fi
echo "Cartella dati host: $HOST_DATA_DIR (uid:gid $PG_UID_GID)"

if [ -f "$PV_PVC_MANIFEST" ]; then
    kubectl apply -n "$NS_OPENPROJECT" -f "$PV_PVC_MANIFEST"
else
    warn "$PV_PVC_MANIFEST non trovato: genero PV/PVC al volo con i valori standard."
    cat <<EOF | kubectl apply -n "$NS_OPENPROJECT" -f -
apiVersion: v1
kind: PersistentVolume
metadata:
  name: data-openproject-postgresql
  labels:
    type: local
spec:
  storageClassName: manual
  capacity:
    storage: 8Gi
  accessModes:
    - ReadWriteOnce
  hostPath:
    path: "$DATA_DIR_IN_NODE"
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-openproject-postgresql
  namespace: $NS_OPENPROJECT
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 8Gi
  volumeName: data-openproject-postgresql
  storageClassName: manual
  volumeMode: Filesystem
EOF
fi

log "Verifica che il PVC risulti Bound..."
if ! kubectl wait --for=jsonpath='{.status.phase}'=Bound \
        pvc/data-openproject-postgresql -n "$NS_OPENPROJECT" --timeout=30s; then
    err "Il PVC non risulta Bound. Controlla nome, storageClassName e volumeName."
    kubectl get pv,pvc -n "$NS_OPENPROJECT"
    exit 1
fi
kubectl get pv,pvc -n "$NS_OPENPROJECT"

# ================= 6. OPENPROJECT: PRELOAD IMMAGINI + INSTALL =================
log "6. OpenProject: pre-caricamento immagini e installazione"

helm repo add openproject https://charts.openproject.org || true
helm repo update

preload_component openproject openproject/openproject "$VAL_OPENPROJECT"

helm upgrade --install openproject openproject/openproject \
    --namespace "$NS_OPENPROJECT" \
    --create-namespace \
    -f "$VAL_OPENPROJECT"

echo "Suggerimento: verifica che '$VAL_OPENPROJECT' contenga 'existingClaim: data-openproject-postgresql'"

# ================= 7. ARGO EVENTS: PRELOAD IMMAGINI + INSTALL =================
log "7. Argo Events: pre-caricamento immagini e installazione"

helm repo add argo https://argoproj.github.io/argo-helm || true
helm repo update

preload_component argo-events argo/argo-events "$VAL_ARGO_EVENTS"

helm upgrade --install argo-events argo/argo-events \
    --namespace "$NS_ARGO_EVENTS" \
    --create-namespace \
    -f "$VAL_ARGO_EVENTS"

# ================= 8. STATO FINALE =================
log "8. Stato finale del cluster"

echo "=== NODI ==="
kubectl get nodes -o wide

echo -e "\n=== PODS INGRESS-NGINX ==="
kubectl get pods -n "$NS_INGRESS"

echo -e "\n=== PODS OPENPROJECT ==="
kubectl get pods -n "$NS_OPENPROJECT"

echo -e "\n=== PODS ARGO-EVENTS ==="
kubectl get pods -n "$NS_ARGO_EVENTS"

log "Bootstrap completato!"
echo "Se qualche pod non è ancora Running, dagli qualche minuto (es. Postgres al primo avvio"
echo "deve inizializzare il DB) e ricontrolla con 'make status' o 'kubectl get pods -A'."