# Cheatsheet comandi

Documento di riferimento per la gestione del repository localmente, dell'infrastruttura di containerizzazione (Docker e Kind) e dei comandi Kubernetes ('kubectl')


## 1. Gestione Filesystem e Git WOrkflow

- **Vedere tutti i file della cartella corrente**:
  ```bash
  ls

- **Verificare lo stato dei file e il ramo corrente**:
  ```bash
  git status

- **Vedere la lista dei branch locali**:
  ```bash
  git branch

- **Creare e spostarsi su un nuovo branch di lavoro**:
  ```bash
  git checkout -b <categoria>/<nome-branch>

- **Salvare le modifiche locali**:
  ```bash
  git add .
  git commit -m "<tipo>: <messaggio>" 

- **Inviare il branch al repository remoto**:
  ```bash
  git push -u origin <nome-branch>

- **Unire due branch per portare le modifiche da un branch a uno principale. Spostarsi sul branch principale e inserire nel comando il branch da mergare**:
  ```bash
  git merge <nome-branch>

- **Scaricare le novità remote e riapplicare i commit locali in cima alla cronologia per mantenere la storia pulita e lineare (da usare quando si effettuando dei commit locali, ma non si hanno scaricate tutte le modifiche del server remoto**:
  ```bash
  git pull --rebase origin <nome-branch>

## 2. Gestione Docker e Kind (Infrastruttura)

- **Vedere tutti i container attivi**:
  ```bash
  docker ps

- **Vedere tutti i container (compresi quelli fermi/non attivi)**:
  ```bash
  docker ps -a

- **Impostare il riavvio automatico dei nodi kind**:
  ```bash
  docker update --restart=unless-stopped $(docker ps -aq --filter "name=kind-")

- **L'intero comando permette di avere la lista dei container gestiti dal Container Runtime Interface, inclusi quelli in pause e quelli di sistema di Kubernetes. Utile per verificare i container sull'host se non rispondono a kubectl (docker exec serve ad eseguire un comando nel container in esecuzione)**:
  ```bash
  docker exec -it <nome-nodo-kind> crictl ps

- **Restituisce il manifesto JSON completo di basso livello (bind mount fisisci, path cgroup per CPU/RAM, capability Linux, PID dei processi host di Linux) e serve a capire dove sono fisicamente mappati i file sull'hard disk dell'host o diagnosticare problemi di permessi del file system**:
  ```bash
  docker exec -it <nome-nodo-kind> crictl inspect <id-container>

- **Fornisce una tabella con CPU%, memoria residente e utilizzo di dischi I/O letti direttamente dl runtime del nodo**:
  ```bash
  docker exec -it <nome-nodo-kind> crictl stats

- **Il comando docker inspect restituisce l'intero JSON di configurazione e stato a runtime, ma con la sintassi Go-template si possono estrarre selettivamente i campi.**:
  ```bash
  docker inspect --format 'Stato: {{.State.Status}} | ExitCode: {{.State.ExitCode}} | OOMKilled: {{.State.OOMKilled}} | Errore: {{.State.Error}}' <nome-o-id-container>

- **Scaricare e importare immagini nel cluster**:
  ```bash
  docker pull <immagine>:<tag> && docker save <immagine>:<tag> | docker exec -i <nome-nodo> ctr -n k8s.io images import -

  Impostare tra le spec questo:
   template:
    container:
      imagePullPolicy: IfNotPresent

- **Riavviare in sequenza i nodi**:
  ```bash
  docker restart <nome-container-control-plane> <nome-container-worker>

- **Vedere tutti i cluster Kind**:
  ```bash
  kind get clusters

- **Creare un cluster Kind partendo da un file di configurazione**:
  ```bash
  kind create cluster --config cluster-config.yaml

- **Eliminare un cluster Kind specifico**:
  ```bash
  kind delete cluster --name <nome-cluster>

- **Caricare immagini Docker locali direttamente nei nodi kind senza passare da un registry**:
  ```bash
  kind load docker-image <immagine:tag> --name <cluster>

- **Esecuzione shell script**:
  ```bash
  1) chmod +x nome_script.sh
  2) ./import-images.sh mia-release mia-repo/mio-chart (opzionale il file values)

## 3. Helm
- **Gestione repository**:
  ```bash
  helm repo add <nome-repo> <url> / helm repo update

- **Installazione release**:
  ```bash
  helm install <release> <chart> -f values.yaml -n <ns> --create-namespace

- **Lista di tutte le release installate**:
  ```bash
  helm list -A

- **Stato e nota della release**:
  ```bash
  helm status <release> -n <ns>

- **Disinstallare release**:
  ```bash
  helm uninstall <release> -n <ns>

- **Ispezione dei valori di default di un chart**:
  ```bash
  helm show values <repo/chart>

- **Aggiornare la release di un chart**:
  ```bash
  helm upgrade mia-release mia-repo/mio-chart -f nome-file-values

## 4. Ispezione e troubleshooting del CLuster (kubectl)

### Flag e opzioni utili (`kubectl`)

| Flag | Forma Estesa | Descrizione / Utilizzo |

| :--- | :--- | :--- |

| `-n <ns>` | `--namespace <ns>` | Specifica il namespace target su cui eseguire il comando. |

| `-A` | `--all-namespaces` | Esegue il comando su tutti i namespace del cluster. |

| `-o wide` | `--output wide` | Mostra colonne e dettagli aggiuntivi nelle tabelle (IP, Nodo assegnato, ecc.). |

| `-o yaml` | `--output yaml` | Esporta la configurazione completa della risorsa in formato YAML. |

| `-o json` | `--output json` | Esporta la configurazione completa della risorsa in formato JSON. |

| `-w` | `--watch` | Monitora i cambiamenti di stato della risorsa in tempo reale (es. da `Pending` a `Running`). |

| `-l <k>=<v>` | `--selector` | Filtra le risorse in base alle Label assegnate. |

| `--field-selector` | `--field-selector` | Filtra per attributi di sistema (es. `--field-selector status.phase=Pending`). |

| `--force` | `--force` | Forza la rimozione o l'esecuzione immediata della risorsa dall'etcd del cluster. |

| `--grace-period=0` | `--grace-period=0` | Annulla il tempo di attesa per lo spegnimento dei Pod (usato insieme a `--force`). | 



### Monitoraggio risorse e componenti

- **Osservare i nodi del cluster e controllarne lo stato**:
  ```bash
  kubectl get nodes

- **Osservare tutti i Pod di tutti i namesapace dell'intero cluster**:
  ```bash
  kubectl get pods -A

- **Vedere tutti i Service creati**:
  ```bash
  kubectl get svc

- **Verificare stato dei volumi persistenti**:
  ```bash
  kubectl get pvc,pv -n <ns>

- **Controllo routing ingress**:
  ```bash
  kubectl get ingress -n <ns>

- **Verificare su quale porta ascoltano i container di un Pod**:
  ```bash
  kubectl get pod <nome-pod> -n <namespace> -o jsonpath='{.spec.containers[*].ports}'


### Documentazione e schema delle risorse

- **Interrogare il cluster per vedere quali campi accetta ogni singola risorsa**:
  ```bash
  kubectl explain <tipo_risorsa>.<campo>.<sottocampo>

### Debubbing, Log e connettività

- **Vedere i dettagli e gli errori di un Pod**:
  ```bash
  kubectl describe pod -n <nome-namespace> <nome-pod>

- **Visualizzare cronologia ordinata di tutti gli errori ed eventi del namespace**:
  ```bash
  kubectl get events -n <ns> --sort-by='.lastTimestamp'
  
- **Leggere i log generati da un Pod**:
  ```bash
  kubectl logs -n <nome-namespace> <nome-pod>

- **Creare un tunnel di rete temporaneo (Port-Forwarding) tra il browser e il container**:
  ```bash
  kubectl port-forward svc/mio-sito-nginx 8080:80 <!-- svc/mio-sito-nginx definisce il punto di arrivo del tunnel (svc + nome svc); 8080:80 mappa la porta locale su quella del container -->

- **Riavvio graduale dei pod senza cancellare i manifest**:
  ```bash
  kubectl rollout restart deployment <nome-deployment> -n <namespace>

- **Stream dei log specificando il singolo container**:
  ```bash
  kubectl logs -n <namespace> <pod> -c <container> -f

- **Stream dei log specificando il container precedente (utile quando l'istanza appena avviata si trova in CrashLoopBackOff)**:
  ```bash
  kubectl logs <nome-pod> -n <namespace> -c <nome-container> --previous

- **Interroga il Metrics Server per mostrare l'utilizzo istantaneo di CPU e memoria suddiviso per ciascun container del pod**:
  ```bash
kubectl top pod <nome-pod> -n <namespace> --containers

- **Stampa tutte le variabili d'ambiente caricate permettendo di verificare se password, parametri ecc sono stati popolati correttamente**:
  ```bash
kubectl top pod <nome-pod> -n <namespace> --containers

- **Esecuzione comandi diretti nel container (es. curl, sh)**:
  ```bash
  kubectl exec -it -n <namespace> <pod> -c <container> -- <comando>

- **Forzare l'eliminazione di pod bloccati**:
  ```bash
  kubectl delete pod <nome-pod> -n <namespace> --force --grace-period=0

- **Attendere che tutti i nodi tornino operativi**:
  ```bash
  kubectl wait --for=condition=Ready nodes --all --timeout=60s

- **Vedere la lista degli IP reali associati ad un Service**:
  ```bash
  kubectl get endpoints <nome-service>

- **Visualizzare il corpo JSON ricevuto da Openproject**:
  ```bash
  kubectl -n argo-events logs -l sensor-name=<nome-sensor> -f

- **Settare una variabile d'ambiente**:
<--!il comando kubectl set env modifica i Deployment a runtime, ma al primo helm upgrade verrebbero sovrascritti -->
  ```bash
  kubectl set env deployment/<nome-deplyment> <nome-variabile>=<valore> -n <namespace>



