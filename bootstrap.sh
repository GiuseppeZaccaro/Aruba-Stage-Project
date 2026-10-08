#!/usr/bin/env bash

set -e
set -o pipefail

# ================= VARIABILI E PATH =================
export CLUSTER_NAME="${CLUSTER_NAME:-tesi-cluster}"
KIND_CONFIG="${KIND_CONFIG:-platform/kind/kind.yaml}"

# Certificato Zscaler montato da kind.yaml (extraMounts) nei nodi
ZSCALER_CERT="${ZSCALER_CERT:-/mnt/c/certificato/zscaler.cer}"

# Namespaces
NS_INGRESS="${NS_INGRESS:-ingress-nginx}"
NS_OPENPROJECT="${NS_OPENPROJECT:-openproject}"
NS_N8N="${NS_N8N:-n8n}"
NS_ARGO_EVENTS="${NS_ARGO_EVENTS:-argo-events}"

# Values Files
VAL_INGRESS="${VAL_INGRESS:-apps/ingress-nginx/values.yaml}"
VAL_OPENPROJECT="${VAL_OPENPROJECT:-apps/openproject/values.yaml}"
VAL_N8N="${VAL_N8N:-apps/N8N/values.yaml}"
VAL_ARGO_EVENTS="${VAL_ARGO_EVENTS:-apps/argo-events/values-secrets.yaml}"

# Chart e versioni (identici a quelli in uso nel cluster)
CHART_INGRESS="ingress-nginx/ingress-nginx"
CHART_OPENPROJECT="openproject/openproject"
CHART_N8N="oci://8gears.container-registry.com/library/n8n"
CHART_ARGO_EVENTS="argo/argo-events"

VER_INGRESS="4.15.1"
VER_OPENPROJECT="13.10.2"
VER_N8N="0.23.0"
VER_ARGO_EVENTS="2.4.23"

# Storage Manifests
STORAGE_OP="${STORAGE_OP:-apps/openproject/postgre-storage.yaml}"
STORAGE_N8N_DATA="${STORAGE_N8N_DATA:-apps/N8N/persistence.yaml}"
STORAGE_N8N_PG="${STORAGE_N8N_PG:-apps/N8N/postgre.yaml}"

# Argo Events Manifests
DIR_ARGO_EVENTBUS="${DIR_ARGO_EVENTBUS:-apps/argo-events/eventbus}"
DIR_ARGO_SOURCES="${DIR_ARGO_SOURCES:-apps/argo-events/eventsources}"
DIR_ARGO_SENSORS="${DIR_ARGO_SENSORS:-apps/argo-events/sensor}"
INGRESS_ARGO="${INGRESS_ARGO:-apps/argo-events/ingress.yaml}"

# Persistenza dati host (WSL). DEVE coincidere con l'extraMount del worker in
# kind.yaml (/home/zaccaro/tirocinio-data -> /data) e con gli hostPath dei PV:
#   /data/openproject-postgresql, /data/n8n, /data/n8n-postgresql
HOST_DATA_BASE="${HOST_DATA_BASE:-$HOME/tirocinio-data}"
HOST_DATA_OP_PG="$HOST_DATA_BASE/openproject-postgresql"
HOST_DATA_N8N_DATA="$HOST_DATA_BASE/n8n"
HOST_DATA_N8N_PG="$HOST_DATA_BASE/n8n-postgresql"

# UID:GID utenti container
PG_UID_GID="1001:1001"
N8N_UID_GID="1000:1000"

# Flag
FORCE_RECREATE="${FORCE_RECREATE:-false}"
SKIP_PRELOAD="${SKIP_PRELOAD:-false}"

# ================= FUNZIONI DI UTILITY =================
log()  { echo -e "\n\033[1;36m==> $1\033[0m"; }
warn() { echo -e "\033[1;33m[ATTENZIONE] $1\033[0m"; }
err()  { echo -e "\033[1;31m[ERRORE] $1\033[0m" >&2; }

require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        err "Comando richiesto non trovato nel PATH: $1"
        exit 1
    fi
}

require_file() {
    if [ ! -f "$1" ]; then
        err "File richiesto non trovato: $1 ($2)"
        exit 1
    fi
}

# Estrae le immagini di un chart; segnala (senza interrompere) se il risultato e' vuoto
chart_images() {
    local label="$1"; shift
    local out
    out=$(helm template "$@" 2>/dev/null | grep -E '^\s*image:' | awk '{print $2}' | tr -d '"' | tr -d "'" || true)
    if [ -z "$out" ]; then
        warn "Nessuna immagine estratta dal chart '$label' (repo/rete non raggiungibili?)." >&2
    fi
    echo "$out"
}

# chown con fallback a sudo (le cartelle hostPath devono appartenere all'UID del container)
fix_owner() {
    local owner="$1" dir="$2"
    chown "$owner" "$dir" 2>/dev/null || sudo chown "$owner" "$dir" || \
        warn "chown $owner su $dir fallito: il pod potrebbe non riuscire a scrivere."
}

# ================= 1. VERIFICA PREREQUISITI =================
log "1. Verifica prerequisiti ambiente locale"
require_cmd kind
require_cmd docker
require_cmd kubectl
require_cmd helm

require_file "$KIND_CONFIG"      "configurazione Kind"
require_file "$ZSCALER_CERT"     "CA Zscaler montata nei nodi da kind.yaml"
require_file "$VAL_INGRESS"      "values ingress-nginx"
require_file "$VAL_OPENPROJECT"  "values OpenProject"
require_file "$VAL_N8N"          "values n8n"
require_file "$VAL_ARGO_EVENTS"  "values Argo Events con i Secret (non versionato?)"

# ================= 2. CREAZIONE CLUSTER KIND =================
log "2. Verifica e creazione cluster Kind '$CLUSTER_NAME'"

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
    if [ "$FORCE_RECREATE" = "true" ]; then
        warn "Cluster '$CLUSTER_NAME' esistente: eliminazione (FORCE_RECREATE=true)."
        kind delete cluster --name "$CLUSTER_NAME"
    else
        read -r -p "Il cluster '$CLUSTER_NAME' esiste già. Ricrearlo da 0? [y/N] " CONFIRM
        if [[ "$CONFIRM" =~ ^[Yy]$ ]]; then
            kind delete cluster --name "$CLUSTER_NAME"
        else
            err "Bootstrap interrotto per preservare il cluster."
            exit 1
        fi
    fi
fi

# Le cartelle hostPath devono esistere PRIMA della creazione del cluster (extraMounts)
mkdir -p "$HOST_DATA_OP_PG" "$HOST_DATA_N8N_DATA" "$HOST_DATA_N8N_PG"
fix_owner "$PG_UID_GID"  "$HOST_DATA_OP_PG"
fix_owner "$N8N_UID_GID" "$HOST_DATA_N8N_DATA"
fix_owner "$PG_UID_GID"  "$HOST_DATA_N8N_PG"

kind create cluster --name "$CLUSTER_NAME" --config "$KIND_CONFIG"

log "Attesa stato Ready dei nodi Kind..."
kubectl wait --for=condition=Ready nodes --all --timeout=120s

# ================= 3. PRELOAD IMMAGINI (Zscaler-proof) =================
log "3. Rilevamento e iniezione immagini nei nodi Kind (bypass Zscaler)"

if [ "$SKIP_PRELOAD" = "true" ]; then
    warn "Salto il pre-caricamento delle immagini (SKIP_PRELOAD=true)."
else
    helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null 2>&1 || true
    helm repo add openproject https://charts.openproject.org >/dev/null 2>&1 || true
    helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
    helm repo update >/dev/null 2>&1 || true

    log "Scansione immagini dai template Helm..."
    HELM_IMAGES="$(
        chart_images ingress-nginx ingress-nginx "$CHART_INGRESS"       --version "$VER_INGRESS"     -f "$VAL_INGRESS"
        chart_images openproject   openproject   "$CHART_OPENPROJECT"   --version "$VER_OPENPROJECT" -f "$VAL_OPENPROJECT"
        chart_images n8n           my-n8n        "$CHART_N8N"           --version "$VER_N8N"         -f "$VAL_N8N"
        chart_images argo-events   argo-events   "$CHART_ARGO_EVENTS"   --version "$VER_ARGO_EVENTS" -f "$VAL_ARGO_EVENTS"
    )"

    log "Scansione immagini dai manifest YAML locali (kind.yaml escluso)..."
    MANIFEST_IMAGES=$(grep -rhE '^\s*image:' --exclude=kind.yaml apps/ platform/ 2>/dev/null \
        | awk '{print $2}' | tr -d '"' | tr -d "'" || true)

    # Immagini runtime generate da Argo Events / NATS JetStream + rete di sicurezza
    RUNTIME_EXTRA_IMAGES="
nats:2.10.10
nats:2.10.29
natsio/nats-server-config-reloader:0.14.0
natsio/prometheus-nats-exporter:0.14.0
ghcr.io/jkroepke/kube-webhook-certgen:1.8.5
badouralix/curl-jq:latest
curlimages/curl:latest
busybox:latest
n8nio/n8n:1.33.1
"

    ALL_IMAGES=$(echo -e "${HELM_IMAGES}\n${MANIFEST_IMAGES}\n${RUNTIME_EXTRA_IMAGES}" | \
        sed '/^$/d' | sort -u)

    NODES=$(docker ps --filter "label=io.x-k8s.kind.cluster=$CLUSTER_NAME" --format "{{.Names}}")
    if [ -z "$NODES" ]; then
        err "Nessun nodo trovato per il cluster Kind '$CLUSTER_NAME'."
        exit 1
    fi

    for IMG in $ALL_IMAGES; do
        if [[ "$IMG" != *"/"* ]] || [[ "$IMG" == "postgres"* ]] || [[ "$IMG" == "memcached"* ]] || [[ "$IMG" == "nats"* ]] || [[ "$IMG" == "busybox"* ]] || [[ "$IMG" == "nginx"* ]]; then
            FULL_IMG="docker.io/$IMG"
        else
            FULL_IMG="$IMG"
        fi

        HAS_DIGEST=false
        if [[ "$FULL_IMG" == *:*@sha256:* ]]; then
            HAS_DIGEST=true
            DIGEST="${FULL_IMG##*@sha256:}"
            TAG_ONLY="${FULL_IMG%@sha256:*}"
            REPO="${TAG_ONLY%:*}"
            PULL_REF="${REPO}@sha256:${DIGEST}"
        else
            PULL_REF="$FULL_IMG"
            TAG_ONLY="$FULL_IMG"
        fi

        # Il pull avviene solo se l'immagine non e' gia' presente sull'host
        if ! docker image inspect "$TAG_ONLY" >/dev/null 2>&1 && ! docker image inspect "$PULL_REF" >/dev/null 2>&1; then
            echo "--> Pulling (linux/amd64): $PULL_REF"
            docker pull --platform linux/amd64 "$PULL_REF"
        fi

        if [ "$HAS_DIGEST" = true ]; then
            docker tag "$PULL_REF" "$TAG_ONLY" >/dev/null 2>&1 || true
        fi

        TMP_TAR=$(mktemp --suffix=.tar)
        docker save "$TAG_ONLY" -o "$TMP_TAR"

        TAR_SIZE=$(stat -c%s "$TMP_TAR" 2>/dev/null || stat -f%z "$TMP_TAR")
        if [ "$TAR_SIZE" -lt 1000 ]; then
            err "'docker save' vuoto per $TAG_ONLY ($TAR_SIZE byte). Interrompo."
            rm -f "$TMP_TAR"
            exit 1
        fi

        for NODE in $NODES; do
            echo "--> Import in containerd ($NODE): $TAG_ONLY"
            docker exec -i "$NODE" ctr --namespace=k8s.io images import - < "$TMP_TAR"

            if [ "$HAS_DIGEST" = true ]; then
                docker exec -i "$NODE" ctr --namespace=k8s.io images tag "$TAG_ONLY" "$FULL_IMG" >/dev/null 2>&1 || true
                docker exec -i "$NODE" ctr --namespace=k8s.io images tag "$TAG_ONLY" "${REPO}@sha256:${DIGEST}" >/dev/null 2>&1 || true
            fi
        done

        rm -f "$TMP_TAR"
    done
    log "Preload completato. Tutte le immagini sono disponibili localmente in containerd."
fi

# ================= 4. NAMESPACE E INGRESS-NGINX =================
log "4. Creazione namespace e installazione Ingress-Nginx"

# I namespace esistono prima di qualsiasi release: values-secrets.yaml crea Secret
# anche in n8n/openproject, quindi devono esserci prima dell'installazione di Argo Events.
for NS in "$NS_OPENPROJECT" "$NS_N8N" "$NS_ARGO_EVENTS"; do
    kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
done

helm upgrade --install ingress-nginx "$CHART_INGRESS" \
    --version "$VER_INGRESS" \
    --namespace "$NS_INGRESS" \
    --create-namespace \
    -f "$VAL_INGRESS"

log "Attesa che Ingress Controller sia Ready..."
kubectl wait --namespace "$NS_INGRESS" \
    --for=condition=ready pod \
    --selector=app.kubernetes.io/component=controller \
    --timeout=180s

# ================= 5. ARGO EVENTS (controller + Secret) =================
log "5. Setup Controller Argo Events (con Secret da $VAL_ARGO_EVENTS)"

helm upgrade --install argo-events "$CHART_ARGO_EVENTS" \
    --version "$VER_ARGO_EVENTS" \
    --namespace "$NS_ARGO_EVENTS" \
    -f "$VAL_ARGO_EVENTS"

log "Attesa che Argo Events Controller Manager sia Ready..."
kubectl wait --namespace "$NS_ARGO_EVENTS" \
    --for=condition=ready pod \
    --selector=app.kubernetes.io/component=controller-manager \
    --timeout=120s

# ================= 6. OPENPROJECT: STORAGE & RELEASE =================
log "6. Setup OpenProject (Persistent Volume e Helm Release)"

require_file "$STORAGE_OP" "manifest storage OpenProject"
kubectl apply -n "$NS_OPENPROJECT" -f "$STORAGE_OP"
log "Attesa binding PVC OpenProject..."
kubectl wait --for=jsonpath='{.status.phase}'=Bound \
    pvc/data-openproject-postgresql -n "$NS_OPENPROJECT" --timeout=30s

helm upgrade --install openproject "$CHART_OPENPROJECT" \
    --version "$VER_OPENPROJECT" \
    --namespace "$NS_OPENPROJECT" \
    -f "$VAL_OPENPROJECT"

# ================= 7. N8N: STORAGE & RELEASE =================
log "7. Setup n8n (Storage e Helm Release my-n8n)"

require_file "$STORAGE_N8N_DATA" "manifest storage n8n"
require_file "$STORAGE_N8N_PG"   "manifest PostgreSQL n8n (include n8n-postgresql-credentials)"
kubectl apply -n "$NS_N8N" -f "$STORAGE_N8N_DATA"
kubectl apply -n "$NS_N8N" -f "$STORAGE_N8N_PG"

log "Attesa binding PVC per n8n e n8n-postgresql..."
kubectl wait --for=jsonpath='{.status.phase}'=Bound \
    pvc/data-n8n -n "$NS_N8N" --timeout=30s
kubectl wait --for=jsonpath='{.status.phase}'=Bound \
    pvc/data-n8n-postgresql -n "$NS_N8N" --timeout=30s

# Il Secret gitlab-api-token (letto da extraEnvSecrets) e' creato allo step 5
if ! kubectl get secret gitlab-api-token -n "$NS_N8N" >/dev/null 2>&1; then
    err "Secret 'gitlab-api-token' assente nel namespace '$NS_N8N': verifica namespace e nome in $VAL_ARGO_EVENTS"
    exit 1
fi

helm upgrade --install my-n8n "$CHART_N8N" \
    --version "$VER_N8N" \
    --namespace "$NS_N8N" \
    -f "$VAL_N8N"

# ================= 8. RISORSE EVENT-DRIVEN (CRDs) =================
log "8. Distribuzione EventBus, EventSources, Sensors e Ingress"

# 8.1 EventBus (NATS JetStream)
if [ -d "$DIR_ARGO_EVENTBUS" ]; then
    log "Applicazione EventBus..."
    kubectl apply -n "$NS_ARGO_EVENTS" -f "$DIR_ARGO_EVENTBUS"

    log "Attesa avvio pod NATS JetStream (eventbus-default-js)..."
    kubectl wait --namespace "$NS_ARGO_EVENTS" \
        --for=condition=ready pod \
        --selector=eventbus-name=default \
        --timeout=180s || warn "JetStream sta completando l'avvio..."
fi

# 8.2 EventSources (n8n, openproject)
if [ -d "$DIR_ARGO_SOURCES" ]; then
    log "Applicazione EventSources (n8n, openproject)..."
    kubectl apply -n "$NS_ARGO_EVENTS" -R -f "$DIR_ARGO_SOURCES"
fi

# 8.3 Sensors (ricorsione sulle sottocartelle)
if [ -d "$DIR_ARGO_SENSORS" ]; then
    log "Applicazione ricorsiva dei Sensors..."
    kubectl apply -n "$NS_ARGO_EVENTS" -R -f "$DIR_ARGO_SENSORS"
fi

# 8.4 Ingress Argo Events
if [ -f "$INGRESS_ARGO" ]; then
    log "Applicazione Ingress per Argo Events..."
    kubectl apply -n "$NS_ARGO_EVENTS" -f "$INGRESS_ARGO"
fi

# ================= 9. STATO FINALE DEL SISTEMA =================
log "9. Riepilogo Stato del Cluster"

echo "=== HELM RELEASES ==="
helm list -A

echo -e "\n=== PERSISTENZA (PV & PVC) ==="
kubectl get pv,pvc -A

echo -e "\n=== ARGO EVENTS (EVENTBUS, EVENTSOURCES, SENSORS) ==="
kubectl get eventbus,eventsource,sensor -n "$NS_ARGO_EVENTS"
echo "Sensor attesi: 19 - trovati: $(kubectl get sensor -n "$NS_ARGO_EVENTS" --no-headers 2>/dev/null | wc -l)"

echo -e "\n=== STATO POD COMPLESSIVO ==="
kubectl get pods -A -o wide

log "Bootstrap completato con successo! L'architettura è pronta ed operativa."