# Guida: Preload immagini in cluster Kind dietro Zscaler

Guida di riferimento per importare immagini Docker in un cluster Kind (`tesi-cluster`) quando l'accesso diretto al registry è bloccato da Zscaler (blocco TLS in fase di pull), con particolare attenzione al caso `ingress-nginx`, il cui chart Helm richiede un riferimento immagine combinato `tag@digest`.

---

## Perché serve questa procedura

Il chart Helm di `ingress-nginx` specifica nel proprio manifest un riferimento immagine nella forma:

```
registry.k8s.io/ingress-nginx/controller:v1.15.1@sha256:<digest>
```

Un pull normale via `docker pull` o `helm install` fallisce perché Zscaler intercetta il traffico HTTPS verso `registry.k8s.io` e il nodo Kind non si fida del certificato per quella specifica richiesta (`x509: certificate signed by unknown authority`).

La soluzione è **scaricare l'immagine una volta sull'host** (dove Zscaler è già configurato correttamente per Docker) e **importarla manualmente in containerd**, il runtime usato dai nodi Kind — evitando così qualunque pull di rete dal pod.

---

## Concetto chiave: servono TRE riferimenti, non uno

Questo è il punto che causa più confusione, ed è la causa più comune di `ImagePullBackOff` anche dopo un import apparentemente riuscito. Un'immagine con tag e digest deve essere registrata in containerd sotto **tre nomi diversi**, perché componenti diversi del sistema la cercano in modi diversi:

| # | Riferimento | Chi lo usa |
|---|---|---|
| 1 | `registry.k8s.io/ingress-nginx/controller:v1.15.1` | Riferimento "umano", usato per il pull iniziale |
| 2 | `registry.k8s.io/ingress-nginx/controller:v1.15.1@sha256:<digest>` | Il riferimento **esatto** che compare nel manifest del pod (come lo vedi in `kubectl describe pod` o Headlamp) |
| 3 | `registry.k8s.io/ingress-nginx/controller@sha256:<digest>` | Il riferimento che **containerd usa internamente** per risolvere l'immagine: quando riceve tag+digest, normalizza la richiesta scartando il tag e cercando solo per digest |

**Se manca anche solo uno di questi tre alias, il pod finisce in `ImagePullBackOff`**, perché containerd non trova corrispondenza esatta e tenta un pull di rete, che Zscaler blocca.

---

## Metodo 1 (consigliato): script automatico `preload-images.sh`

Lo script estrae automaticamente tutte le immagini da un chart Helm, le scarica, le importa in containerd su tutti i nodi del cluster e **crea da solo entrambi gli alias digest** quando necessario (tag@digest e solo-digest).

### Uso

```bash
./preload-images.sh <release-name> <chart-name> [file-values.yaml]
```

Esempio:

```bash
./preload_helm_images.sh ingress-nginx ingress-nginx/ingress-nginx ingress-rules.yaml
```

### Cosa fa internamente (in ordine)

1. Estrae le immagini dal chart con `helm template`
2. Individua i nodi del cluster Kind in automatico via `docker ps`
3. Per ogni immagine:
   - Se il riferimento contiene tag **e** digest, scompone repo/tag/digest e fa il pull per **solo digest** (più affidabile di un pull combinato)
   - Salva l'immagine su un file temporaneo (non più in pipe diretta) e verifica che il file non sia anomalmente piccolo
   - Importa il file in containerd su ogni nodo (namespace `k8s.io`)
   - Se il riferimento originale conteneva un digest, crea **entrambi** gli alias mancanti (tag@digest e solo-digest)

### Verifica dopo l'esecuzione

```bash
docker exec -it tesi-cluster-control-plane ctr --namespace=k8s.io images ls | grep -i <nome-immagine>
```

Per un'immagine con digest dovresti vedere **tre righe** (tag, tag@digest, solo-digest). Se lo script segnala `ATTENZIONE: alias ... non creato`, passa alla procedura diagnostica più sotto.

Poi forza il pod a ripartire se era già in `ImagePullBackOff` da un tentativo precedente:

```bash
kubectl delete pod -n ingress-nginx -l app.kubernetes.io/component=controller
kubectl get pods -n ingress-nginx -w
```

---

## Metodo 2: procedura manuale (fallback/diagnosi)

Utile se lo script fallisce, se l'immagine non proviene da un chart Helm (quindi non estraibile con `helm template`), o per capire esattamente dove si inceppa il processo.

Sostituisci `IMMAGINE`, `TAG` e `DIGEST` con i valori reali (nell'esempio: `registry.k8s.io/ingress-nginx/controller`, `v1.15.1`, `594ceea76b01c592858f803f9ff4d2cb40542cae2060410b2c95f75907d659e1`).

### 1. Pull dell'immagine sull'host (per digest, non per riferimento combinato)

```bash
docker pull --platform linux/amd64 IMMAGINE@sha256:DIGEST
```

### 2. Assegna il tag locale

```bash
docker tag IMMAGINE@sha256:DIGEST IMMAGINE:TAG
```

### 3. Salva l'immagine su file (non in pipe diretta)

```bash
docker save IMMAGINE:TAG -o /tmp/immagine.tar
ls -lh /tmp/immagine.tar   # verifica che il peso sia coerente con la dimensione attesa
```

> ⚠️ Evita `docker save ... | docker exec -i NODO ctr images import -` in un'unica pipe: se `docker save` fallisce silenziosamente, lo stdin di `ctr import` resta vuoto, l'importazione non produce errori bloccanti, e sembra tutto andato a buon fine anche se non è stato importato nulla.

### 4. Individua i nodi del cluster

```bash
docker ps --filter "label=io.x-k8s.kind.cluster=tesi-cluster" --format "{{.Names}}"
```

Per `ingress-nginx`, essendo vincolato da `nodeSelector: ingress-ready: "true"`, basta il nodo `tesi-cluster-control-plane`. Per altre immagini, ripeti su tutti i nodi restituiti.

### 5. Importa il tar in containerd (namespace `k8s.io`)

```bash
docker exec -i tesi-cluster-control-plane ctr --namespace=k8s.io images import - < /tmp/immagine.tar
```

### 6. Verifica che sia presente

```bash
docker exec -it tesi-cluster-control-plane ctr --namespace=k8s.io images ls | grep -i NOME_IMMAGINE
```

### 7. Crea i DUE alias mancanti

```bash
# Alias 1: tag + digest combinato (come appare nel pod spec)
docker exec -it tesi-cluster-control-plane ctr --namespace=k8s.io images tag \
  IMMAGINE:TAG \
  IMMAGINE:TAG@sha256:DIGEST

# Alias 2: solo digest (come containerd normalizza internamente la ricerca)
docker exec -it tesi-cluster-control-plane ctr --namespace=k8s.io images tag \
  IMMAGINE:TAG \
  IMMAGINE@sha256:DIGEST
```

> Nota: `ctr images tag` non sopprime gli errori — se il digest è incompleto o sbagliato (es. copiato troncato dal terminale), lo segnala subito con `invalid checksum digest length`. Controlla sempre che il digest abbia **64 caratteri esadecimali**.

### 8. Verifica finale: devono comparire tutti e tre i riferimenti

```bash
docker exec -it tesi-cluster-control-plane ctr --namespace=k8s.io images ls | grep -i NOME_IMMAGINE
```

Output atteso (tre righe):
```
IMMAGINE:TAG
IMMAGINE:TAG@sha256:DIGEST
IMMAGINE@sha256:DIGEST
```

### 9. Forza il pod a ripartire

```bash
kubectl delete pod -n ingress-nginx -l app.kubernetes.io/component=controller
kubectl get pods -n ingress-nginx -w
```

Il pod dovrebbe passare a `1/1 Running` senza eventi `Pulling`/`ErrImagePull`.

---

## Diagnosi rapida se il pod resta in `ImagePullBackOff`

```bash
kubectl describe pod -n ingress-nginx -l app.kubernetes.io/component=controller
```

Guarda con attenzione la sezione **Events**, in particolare la riga `Failed to pull image`:

- Se il messaggio cita il riferimento **con** tag e digest insieme → manca l'alias `IMMAGINE:TAG@sha256:DIGEST` (alias 1)
- Se il messaggio cita il riferimento **solo con digest** (senza tag prima della `@`) → manca l'alias `IMMAGINE@sha256:DIGEST` (alias 2) — **questo è facile da non notare**, perché il messaggio d'errore viene spesso troncato nell'interfaccia e il tag "sparisce" dalla vista
- Se l'errore è `x509: certificate signed by unknown authority` → conferma che containerd sta comunque tentando un pull di rete: vuol dire che nessuno dei tre alias corrisponde esattamente

Controlla sempre anche:

```bash
docker exec -it tesi-cluster-control-plane ctr --namespace=k8s.io images ls | grep -i NOME_IMMAGINE
```

per avere la lista esatta di cosa è effettivamente presente in containerd, senza fidarti a memoria di cosa "dovrebbe" esserci.

Altri errori comuni riscontrati durante il debug:

- `permission denied` su `/run/containerd/containerd.sock` → hai eseguito `ctr` da dentro il container del nodo senza privilegi sufficienti, oppure sul tuo host invece che dentro il nodo. Usa sempre `docker exec -it <nodo> ctr ...` dall'esterno.
- `invalid checksum digest length` → il digest SHA256 copiato è troncato (deve avere esattamente 64 caratteri esadecimali). Spesso capita per via del wrapping del terminale che taglia l'ultimo carattere in fase di copia-incolla.

---

## Script aggiornato

Lo script `preload-images.sh` include già tutte le correzioni descritte in questa guida (pipefail, save su file, doppio aliasing automatico). Se in futuro emergono nuovi casi limite, aggiorna questa guida di conseguenza.