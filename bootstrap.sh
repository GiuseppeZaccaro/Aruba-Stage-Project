#!/usr/bin/env bash
# ferma l'esecuzione dello scirpt al primo comando errato per evitare instllazioni appese
set -e
set -o pipefail

# ================= VARIABILI E PATH =================
export CLUSTER_NAME="${CLUSTER_NAME:-tesi-cluster}"
KIND_CONFIG="${KIND_CONFIG:-platform/kind/kind.yaml}"

# Namespaces
NS_INGRESS="${NS_INGRESS:-ingress-nginx}"
NS_OPENPROJECT="${NS_OPENPROJECT:-openproject}"
NS_N8N="${NS_N8N:-n8n}"
NS_ARGO_EVENTS="${NS_ARGO_EVENTS:-argo-events}"
NS_MONITORING="${NS_MONITORING:-monitoring}"

# Values Files
VAL_INGRESS="${VAL_INGRESS:-apps/ingress-nginx/values.yaml}"
VAL_OPENPROJECT="${VAL_OPENPROJECT:-apps/openproject/values.yaml}"
VAL_N8N="${VAL_N8N:-apps/N8N/values.yaml}"
VAL_ARGO_EVENTS="${VAL_ARGO_EVENTS:-apps/argo-events/values-secrets.yaml}"
# ATTENZIONE: i nomi dei file in apps/monitoring/ vanno verificati
VAL_GRAFANA="${VAL_GRAFANA:-apps/monitoring/grafana-values.yaml}"
VAL_MYSQL="${VAL_MYSQL:-apps/monitoring/mysql-values.yaml}"

# Chart e versioni (identici a quelli in uso nel cluster, come da README)
CHART_INGRESS="ingress-nginx/ingress-nginx"
CHART_OPENPROJECT="openproject/openproject"
CHART_N8N="oci://8gears.container-registry.com/library/n8n"
CHART_ARGO_EVENTS="argo/argo-events"
CHART_GRAFANA="grafana/grafana"
CHART_MYSQL="oci://registry-1.docker.io/bitnamicharts/mysql"

VER_INGRESS="4.15.1"
VER_OPENPROJECT="13.10.2"
VER_N8N="0.23.0"
VER_ARGO_EVENTS="2.4.23"
VER_GRAFANA="10.5.15"
VER_MYSQL="14.0.3"

REL_GRAFANA="grafana"
REL_MYSQL="mysql"

# Storage Manifests (volumi persistenti: dipendono dalla macchina, quindi sono un layer opzionale)
# Vengono applicati se il file esiste; con SKIP_STORAGE=true si saltano tutti e i volumi li gestisce chi esegue lo script
STORAGE_OP="${STORAGE_OP:-apps/openproject/postgre-storage.yaml}"
STORAGE_N8N_DATA="${STORAGE_N8N_DATA:-apps/N8N/persistence.yaml}"
STORAGE_N8N_PG="${STORAGE_N8N_PG:-apps/N8N/postgre.yaml}"
STORAGE_MONITORING="${STORAGE_MONITORING:-apps/monitoring/storage.yaml}"
SCHEMA_SQL="${SCHEMA_SQL:-apps/monitoring/schema.sql}"

# Argo Events Manifests
DIR_ARGO_EVENTBUS="${DIR_ARGO_EVENTBUS:-apps/argo-events/eventbus}"
DIR_ARGO_SOURCES="${DIR_ARGO_SOURCES:-apps/argo-events/eventsources}"
DIR_ARGO_SENSORS="${DIR_ARGO_SENSORS:-apps/argo-events/sensor}"

# Database delle metriche (MySQL)
MYSQL_POD="${MYSQL_POD:-mysql-0}"
MYSQL_DB="${MYSQL_DB:-metriche_db}"

# Script di preload delle immagini di un chart (argomenti: release, chart, file values; versione in CHART_VERSION)
SCRIPT_PRELOAD="${SCRIPT_PRELOAD:-./preload_helm_images.sh}"

# Flag
FORCE_RECREATE="${FORCE_RECREATE:-false}"
SKIP_PRELOAD="${SKIP_PRELOAD:-false}"
SKIP_MONITORING="${SKIP_MONITORING:-false}"
SKIP_STORAGE="${SKIP_STORAGE:-false}"

# ================= FUNZIONI DI UTILITY =================
# log, warn ed err stampano messaggi colorati
log()  { echo -e "\n\033[1;36m==> $1\033[0m"; }
warn() { echo -e "\033[1;33m[ATTENZIONE] $1\033[0m"; }
err()  { echo -e "\033[1;31m[ERRORE] $1\033[0m" >&2; }

# ferma lo script se un comando richiesto non c'è
require_cmd() {
    if ! command -v "$1" >/dev/null 2>&1; then
        err "Comando richiesto non trovato nel PATH: $1"
        exit 1
    fi
}

# ferma lo script se un file non richiesto non c'è
require_file() {
    if [ ! -f "$1" ]; then
        err "File richiesto non trovato: $1 ($2)"
        exit 1
    fi
}

# Applica un manifest di storage in un namespace, se presente e se lo storage non e' escluso
# Uso: apply_storage <namespace> <file>
apply_storage() {
    local ns="$1" file="$2"
    if [ "$SKIP_STORAGE" = "true" ]; then
        warn "Salto $file (SKIP_STORAGE=true): i volumi persistenti vanno forniti separatamente."
    elif [ ! -f "$file" ]; then
        warn "Manifest di storage non trovato: $file (salto)."
    else
        kubectl apply -n "$ns" -f "$file"
    fi
}

# Esegue il client mysql dentro il pod come root.
# La password e' letta da MYSQL_ROOT_PASSWORD oppure, con il chart Bitnami, dal file MYSQL_ROOT_PASSWORD_FILE.
# Uso: mysql_exec [argomenti di mysql...]   (lo stdin viene inoltrato al client)
mysql_exec() {
    kubectl exec -i -n "$NS_MONITORING" "$MYSQL_POD" -- sh -c \
        'P="$MYSQL_ROOT_PASSWORD"; [ -z "$P" ] && P=$(cat "$MYSQL_ROOT_PASSWORD_FILE"); exec mysql -uroot -p"$P" "$@"' sh "$@"
}

# ================= 1. VERIFICA PREREQUISITI =================
log "1. Verifica prerequisiti ambiente locale"
require_cmd kind
require_cmd docker
require_cmd kubectl
require_cmd helm

require_file "$KIND_CONFIG"      "configurazione Kind"
require_file "$VAL_INGRESS"      "values ingress-nginx"
require_file "$VAL_OPENPROJECT"  "values OpenProject"
require_file "$VAL_N8N"          "values n8n"
require_file "$VAL_ARGO_EVENTS"  "values Argo Events con i Secret (non versionato?)"

if [ "$SKIP_PRELOAD" != "true" ]; then
    require_file "$SCRIPT_PRELOAD"   "script di preload delle immagini dei chart"
fi

if [ "$SKIP_MONITORING" != "true" ]; then
    require_file "$VAL_GRAFANA"  "values Grafana"
    require_file "$VAL_MYSQL"    "values MySQL"
    require_file "$SCHEMA_SQL"   "schema del database delle metriche"
fi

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

# Eventuali extraMounts e CA aziendali sono definiti in KIND_CONFIG: le cartelle host
# da montare vanno create prima di lanciare lo script, secondo la propria configurazione
kind create cluster --name "$CLUSTER_NAME" --config "$KIND_CONFIG"

log "Attesa stato Ready dei nodi Kind..."
kubectl wait --for=condition=Ready nodes --all --timeout=120s

# ================= 3. PRELOAD IMMAGINI (utile dietro proxy che intercettano il TLS) =================
log "3. Preload delle immagini nei nodi Kind"

# Importa nei nodi un'immagine singola, non derivata da un chart: pull sull'host, save su file e import in containerd
# Uso: preload_image <immagine>
preload_image() {
    local img="$1" full tar size node
    if [[ "$img" != *"/"* ]]; then
        full="docker.io/$img"
    else
        full="$img"
    fi

    # i riferimenti con digest sono gestiti dallo script dei chart: qui non sono previsti
    if [[ "$full" == *"@sha256:"* ]]; then
        warn "Immagine con digest non gestita da preload_image: $full (salto)."
        return 0
    fi

    # Il pull avviene solo se l'immagine non e' gia' presente sull'host
    if ! docker image inspect "$full" >/dev/null 2>&1; then
        echo "--> Pulling (linux/amd64): $full"
        docker pull --platform linux/amd64 "$full"
    fi

    tar=$(mktemp --suffix=.tar)
    docker save "$full" -o "$tar"

    size=$(stat -c%s "$tar" 2>/dev/null || stat -f%z "$tar")
    if [ "$size" -lt 1000 ]; then
        err "'docker save' vuoto per $full ($size byte). Interrompo."
        rm -f "$tar"
        exit 1
    fi

    for node in $NODES; do
        echo "--> Import in containerd ($node): $full"
        docker exec -i "$node" ctr --namespace=k8s.io images import - < "$tar"
    done

    rm -f "$tar"
}

if [ "$SKIP_PRELOAD" = "true" ]; then
    warn "Salto il pre-caricamento delle immagini (SKIP_PRELOAD=true)."
else
    helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null 2>&1 || true
    helm repo add openproject https://charts.openproject.org >/dev/null 2>&1 || true
    helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
    helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
    helm repo update >/dev/null 2>&1 || true

    NODES=$(docker ps --filter "label=io.x-k8s.kind.cluster=$CLUSTER_NAME" --format "{{.Names}}")
    if [ -z "$NODES" ]; then
        err "Nessun nodo trovato per il cluster Kind '$CLUSTER_NAME'."
        exit 1
    fi

    # 3.1 Immagini dei chart: lo script le estrae con 'helm template', le scarica e le importa in ogni nodo
    # (CLUSTER_NAME e' esportato in cima allo script; la versione del chart passa da CHART_VERSION)
    log "3.1 Immagini dei chart Helm..."
    CHART_VERSION="$VER_INGRESS"     bash "$SCRIPT_PRELOAD" ingress-nginx "$CHART_INGRESS"     "$VAL_INGRESS"
    CHART_VERSION="$VER_OPENPROJECT" bash "$SCRIPT_PRELOAD" openproject   "$CHART_OPENPROJECT" "$VAL_OPENPROJECT"
    CHART_VERSION="$VER_N8N"         bash "$SCRIPT_PRELOAD" my-n8n        "$CHART_N8N"         "$VAL_N8N"
    CHART_VERSION="$VER_ARGO_EVENTS" bash "$SCRIPT_PRELOAD" argo-events   "$CHART_ARGO_EVENTS" "$VAL_ARGO_EVENTS"
    if [ "$SKIP_MONITORING" != "true" ]; then
        CHART_VERSION="$VER_GRAFANA" bash "$SCRIPT_PRELOAD" "$REL_GRAFANA" "$CHART_GRAFANA" "$VAL_GRAFANA"
        CHART_VERSION="$VER_MYSQL"   bash "$SCRIPT_PRELOAD" "$REL_MYSQL"   "$CHART_MYSQL"   "$VAL_MYSQL"
    fi

    # 3.2 Immagini che non compaiono nei chart: manifest YAML locali e pod creati a runtime da Argo Events
    log "3.2 Immagini dei manifest locali e dell'EventBus..."
    MANIFEST_IMAGES=$(grep -rhE '^\s*image:' --exclude=kind.yaml apps/ platform/ 2>/dev/null \
        | awk '{print $2}' | tr -d '"' | tr -d "'" || true)

    # NATS JetStream dell'EventBus: Argo Events crea questi pod a runtime, quindi non sono in nessun template
    EVENTBUS_IMAGES="
nats:2.10.10
natsio/nats-server-config-reloader:0.14.0
natsio/prometheus-nats-exporter:0.14.0
"

    EXTRA_IMAGES=$(echo -e "${MANIFEST_IMAGES}\n${EVENTBUS_IMAGES}" | sed '/^$/d' | sort -u)
    for IMG in $EXTRA_IMAGES; do
        preload_image "$IMG"
    done

    log "Preload completato. Tutte le immagini sono disponibili localmente in containerd."
fi

# ================= 4. NAMESPACE E INGRESS-NGINX =================
log "4. Creazione namespace e installazione Ingress-Nginx"

# I namespace esistono prima di qualsiasi release: values-secrets.yaml crea Secret
# anche in n8n, quindi devono esserci prima dell'installazione di Argo Events.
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
log "6. Setup OpenProject (volume persistente di PostgreSQL e Helm Release)"

apply_storage "$NS_OPENPROJECT" "$STORAGE_OP"

# --timeout alto: il chart include il job di seed del database
helm upgrade --install openproject "$CHART_OPENPROJECT" \
    --version "$VER_OPENPROJECT" \
    --namespace "$NS_OPENPROJECT" \
    --timeout 20m \
    -f "$VAL_OPENPROJECT"

# ================= 7. N8N: STORAGE & RELEASE =================
log "7. Setup n8n (volumi persistenti, PostgreSQL e Helm Release my-n8n)"

apply_storage "$NS_N8N" "$STORAGE_N8N_DATA"
apply_storage "$NS_N8N" "$STORAGE_N8N_PG"

helm upgrade --install my-n8n "$CHART_N8N" \
    --version "$VER_N8N" \
    --namespace "$NS_N8N" \
    -f "$VAL_N8N"

# ================= 8. RISORSE EVENT-DRIVEN (CRDs) =================
log "8. Distribuzione EventBus, EventSources e Sensors"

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

# 8.3 Sensors (ricorsione sulle sottocartelle per dominio)
if [ -d "$DIR_ARGO_SENSORS" ]; then
    log "Applicazione ricorsiva dei Sensors..."
    kubectl apply -n "$NS_ARGO_EVENTS" -R -f "$DIR_ARGO_SENSORS"
fi

# ================= 9. MONITORING: GRAFANA E MYSQL =================
if [ "$SKIP_MONITORING" = "true" ]; then
    warn "Salto lo stack di monitoring (SKIP_MONITORING=true)."
else
    log "9. Setup monitoring (Grafana, MySQL e schema delle metriche)"

    # 9.1 Namespace
    kubectl create namespace "$NS_MONITORING" --dry-run=client -o yaml | kubectl apply -f -

    # 9.2 Grafana
    helm upgrade --install "$REL_GRAFANA" "$CHART_GRAFANA" \
        --version "$VER_GRAFANA" \
        --namespace "$NS_MONITORING" \
        --timeout 10m \
        -f "$VAL_GRAFANA"

    # 9.3 MySQL: storage (opzionale) e release
    apply_storage "$NS_MONITORING" "$STORAGE_MONITORING"

    helm upgrade --install "$REL_MYSQL" "$CHART_MYSQL" \
        --version "$VER_MYSQL" \
        --namespace "$NS_MONITORING" \
        --timeout 10m \
        -f "$VAL_MYSQL"

    log "Attesa che MySQL sia Ready..."
    kubectl rollout status statefulset/"$REL_MYSQL" -n "$NS_MONITORING" --timeout=300s

    # 9.4 Database delle metriche (tabella wp_status_events e viste v_wp_clean_events, v_wp_time_in_state)
    log "Creazione del database '$MYSQL_DB' e applicazione di $SCHEMA_SQL..."
    mysql_exec -e "CREATE DATABASE IF NOT EXISTS $MYSQL_DB"
    mysql_exec "$MYSQL_DB" < "$SCHEMA_SQL"
fi

# ================= 10. STATO FINALE DEL SISTEMA =================
log "10. Riepilogo Stato del Cluster"

echo "=== HELM RELEASES ==="
helm list -A

echo -e "\n=== PERSISTENZA (PV & PVC) ==="
kubectl get pv,pvc -A

echo -e "\n=== ARGO EVENTS (EVENTBUS, EVENTSOURCES, SENSORS) ==="
kubectl get eventbus,eventsource,sensor -n "$NS_ARGO_EVENTS"

echo -e "\n=== STATO POD COMPLESSIVO ==="
kubectl get pods -A -o wide

log "Bootstrap completato con successo! L'architettura è pronta ed operativa."

echo -e "\nPassi manuali rimasti (quando OpenProject è pronto):"
echo "  1. make azzerare-ritardo-op"
echo "  2. make sblocco-protezione-SSRF-op"
echo "  3. importare i workflow di n8n_workflows/ in n8n e configurare le credenziali (GitLab, OpenProject)"
echo "  4. configurare in OpenProject ruoli, workflow di stato, campi personalizzati e webhook"