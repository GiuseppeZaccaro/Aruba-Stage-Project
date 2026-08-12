#!/usr/bin/env bash
#dice al os di eseguire lo script con bash
set -e #misura di sicurezza che interrompe l'esecuzione in caso di errore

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
IMAGES=$(helm template "$RELEASE_NAME" "$CHART_NAME" $VALUES_ARG | \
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

    echo "--> Scaricamento (linux/amd64): $FULL_IMG"
    #forzo l'architettura a 64bit per evitare l'estrazione di manifest multi-architettura che causerebbero errori in containerd
    docker pull --platform linux/amd64 "$FULL_IMG" #pull dell'immagine sulla macchina host

    for NODE in $NODES; do
        echo "--> Importazione diretta nel nodo containerd: $NODE ..."
        #esporta l'immagine scaricata generandone lo stream compresso (.tar)
        #kubernetes legge esclusivamente le immagini nel namespace k8s.io
        #il trattino finale dice a ctr di leggere l'archivio dallo stdin (ovvero il flusso inviato da docker save attraverso la pipe)
        docker save "$FULL_IMG" | docker exec -i "$NODE" ctr --namespace=k8s.io images import - #ctr = utility CLI per interagire direttamente con la daemon containerd
    done

    echo "✓ Completato per $FULL_IMG"
    echo "--------------------------------------------------"
done

echo "Tutte le immagini per '$RELEASE_NAME' sono state caricate con successo nel cluster Kind '$CLUSTER_NAME'!"