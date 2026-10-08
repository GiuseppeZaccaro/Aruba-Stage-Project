#!/usr/bin/env bash
#dice al os di eseguire lo script con bash
set -e #misura di sicurezza che interrompe l'esecuzione in caso di errore

# --- MODIFICA: pipefail ---
# Senza questa opzione, in una pipe tipo "docker save X | ctr images import -"
# bash controlla SOLO il codice di uscita dell'ULTIMO comando della pipe (ctr import).
# Se "docker save" fallisce (es. su un riferimento combinato tag@digest) ma "ctr import"
# riceve stdin vuoto e comunque esce con codice 0, lo script prosegue come se tutto
# fosse andato bene, senza importare nulla. pipefail fa fallire la pipe intera se
# QUALSIASI comando al suo interno fallisce.
set -o pipefail
# --- FINE MODIFICA ---

CLUSTER_NAME="${CLUSTER_NAME:-tesi-cluster}"

#stampa un messaggio guida nel caso in cui vengano forniti meno di 2 parametri
if [ "$#" -lt 2 ]; then #$#controlla il numero di parametri passati
    echo "Uso: $0   [file-values.yaml]"
    echo "Esempio: $0 openproject openproject/openproject values-openproject.yaml"
    exit 1
fi

#parametri
RELEASE_NAME="$1"
CHART_NAME="$2"
VALUES_FILE="$3"

#verifica la presenza di un values e se esiste sul PC compone il flag -f
VALUES_ARG=""
if [ -n "$VALUES_FILE" ] && [ -f "$VALUES_FILE" ]; then
    VALUES_ARG="-f $VALUES_FILE"
fi

echo "=================================================="
echo " 1. Estrazione automatica immagini dal chart: $CHART_NAME"
echo "=================================================="

#
VERSION_ARG=""
if [ -n "$CHART_VERSION" ]; then
    VERSION_ARG="--version $CHART_VERSION"
fi

IMAGES=$(helm template "$RELEASE_NAME" "$CHART_NAME" $VERSION_ARG $VALUES_ARG | \
  #grep filtra l'output
  grep -E '^\s*image:' | \
  #awk estrae la seconda colonna e isola il nome dell'immagine col relativo tag
  awk '{print $2}' | \
  #tr -d rimuove doppi apici o singoli apici
  tr -d '"' | tr -d "'" | \
  #ordina l'elenco in ordine alfabetico ed elimina i duplicati (-u)
  sort -u)

if [ -z "$IMAGES" ]; then
    echo "Nessuna immagine trovata nel chart."
    exit 0
fi

echo "Immagini individuate:"
echo "$IMAGES"
echo ""

# Individua i nodi del cluster Kind in automatico
NODES=$(docker ps --filter "label=io.x-k8s.kind.cluster=$CLUSTER_NAME" --format "{{.Names}}")

if [ -z "$NODES" ]; then
    echo "ERRORE: Nessun nodo trovato per il cluster Kind '$CLUSTER_NAME'."
    exit 1
fi

echo "=================================================="
echo " 2. Scaricamento (docker pull) e Caricamento Diretto nei Nodi"
echo "=================================================="


for IMG in $IMAGES; do
#normalizzazione nome immagine
#garntisce la presenza del nome host del registro anteponendo docker.io/ se 
#il nome dell'immagine non contiene uno slash o fa riferimento a repository ufficiali
    if [[ "$IMG" != *"/"* ]] || [[ "$IMG" == "postgres"* ]] || [[ "$IMG" == "memcached"* ]]; then
        FULL_IMG="docker.io/$IMG"
    else
        FULL_IMG="$IMG"
    fi

    # --- MODIFICA: scomposizione repo/tag/digest ---
    # Se FULL_IMG contiene sia tag che digest (es. repo:tag@sha256:hash), lo scomponiamo
    # nelle sue parti. Il pull viene fatto per SOLO digest (repo@sha256:hash), che è più
    # affidabile del riferimento combinato per "docker save" (lezione imparata sul campo:
    # il riferimento combinato causava un "docker save" silenziosamente vuoto).
    HAS_DIGEST=false
    if [[ "$FULL_IMG" == *:*@sha256:* ]]; then
        HAS_DIGEST=true
        DIGEST="${FULL_IMG##*@sha256:}"          #solo l'hash, dopo "@sha256:"
        TAG_ONLY="${FULL_IMG%@sha256:*}"          #repo:tag, senza la parte digest
        REPO="${TAG_ONLY%:*}"                     #solo il repository, senza tag
        PULL_REF="${REPO}@sha256:${DIGEST}"       #riferimento di pull: repo@sha256:hash (no tag)
    else
        PULL_REF="$FULL_IMG"
        TAG_ONLY="$FULL_IMG"
    fi
    # --- FINE MODIFICA ---

    echo "--> Scaricamento (linux/amd64): $PULL_REF"
    #forzo l'architettura a 64bit per evitare l'estrazione di manifest multi-architettura che causerebbero errori in containerd
    docker pull --platform linux/amd64 "$PULL_REF" #pull dell'immagine sulla macchina host

    # --- MODIFICA: tag locale + save su file (non più in pipe diretta) ---
    if [ "$HAS_DIGEST" = true ]; then
        docker tag "$PULL_REF" "$TAG_ONLY" #assicura che esista anche il tag "umano" repo:tag in locale
    fi

    TMP_TAR=$(mktemp --suffix=.tar)
    echo "--> Salvataggio locale su file temporaneo: $TMP_TAR"
    docker save "$TAG_ONLY" -o "$TMP_TAR"

    #verifica che il file non sia vuoto/anomalo prima di procedere con l'import
    TAR_SIZE=$(stat -c%s "$TMP_TAR" 2>/dev/null || stat -f%z "$TMP_TAR")
    if [ "$TAR_SIZE" -lt 1000 ]; then
        echo "ERRORE: il file salvato ($TMP_TAR) è troppo piccolo ($TAR_SIZE byte)."
        echo "        'docker save' potrebbe essere fallito silenziosamente. Interrompo."
        rm -f "$TMP_TAR"
        exit 1
    fi
    # --- FINE MODIFICA ---

    for NODE in $NODES; do
        echo "--> Importazione diretta nel nodo containerd: $NODE ..."
        #kubernetes legge esclusivamente le immagini nel namespace k8s.io
        # --- MODIFICA: import da file invece che da pipe diretta docker save | ctr import ---
        # Leggere da file garantisce che il contenuto sia completo prima di importarlo,
        # invece di fidarsi ciecamente di una pipe che può fallire in silenzio.
        docker exec -i "$NODE" ctr --namespace=k8s.io images import - < "$TMP_TAR" #ctr = utility CLI per interagire direttamente con la daemon containerd
        # --- FINE MODIFICA ---

        # --- BLOCCO CORRETTO: doppio aliasing tag@digest + solo-digest ---
        # Alcuni chart Helm (es. ingress-nginx) generano nel manifest un riferimento
        # combinato "tag@digest" (es. controller:v1.15.1@sha256:...). MA containerd,
        # quando risolve internamente quel riferimento, normalizza la richiesta
        # scartando il tag e cercando SOLO per digest (repo@sha256:hash, senza tag).
        # Serve quindi creare DUE alias distinti, non uno solo:
        #   1) repo:tag@sha256:hash  -> il riferimento esatto che appare nel pod spec
        #   2) repo@sha256:hash      -> il riferimento che containerd usa per la resolve interna
        # Se manca anche solo uno dei due, containerd non trova corrispondenza esatta
        # e tenta un pull di rete, che Zscaler blocca (ImagePullBackOff).
        if [ "$HAS_DIGEST" = true ]; then
            echo "--> Creazione alias 1/2 (tag@digest) su $NODE ..."
            if ! docker exec -i "$NODE" ctr --namespace=k8s.io images tag "$TAG_ONLY" "$FULL_IMG"; then
                echo "ATTENZIONE: alias tag@digest non creato su $NODE (potrebbe già esistere)."
            fi

            echo "--> Creazione alias 2/2 (solo digest) su $NODE ..."
            if ! docker exec -i "$NODE" ctr --namespace=k8s.io images tag "$TAG_ONLY" "${REPO}@sha256:${DIGEST}"; then
                echo "ATTENZIONE: alias solo-digest non creato su $NODE (potrebbe già esistere)."
            fi
        fi
        # --- FINE BLOCCO CORRETTO ---
    done

    rm -f "$TMP_TAR" #pulizia del file temporaneo, non serve più dopo l'import su tutti i nodi

    echo "✓ Completato per $FULL_IMG"
    echo "--------------------------------------------------"
done

echo "Tutte le immagini per '$RELEASE_NAME' sono state caricate con successo nel cluster Kind '$CLUSTER_NAME'!"