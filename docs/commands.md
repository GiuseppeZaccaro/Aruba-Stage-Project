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

- **Vedere tutti i cluster Kind**:
  ```bash
  kind get clusters

- **Creare un cluster Kind partendo da un file di configurazione**:
  ```bash
  kind create cluster --config cluster-config.yaml

- **Eliminare un cluster Kind specifico**:
  ```bash
  kind delete cluster --name <nome-cluster>

- **Esecuzione shell script**:
  ```bash
  1) chmod +x nome_script.sh
  2) ./import-images.sh mia-release mia-repo/mio-chart (opzionale il file values)

- **Aggiornare la release di un chart**:
  ```bash
  helm upgrade mia-release mia-repo/mio-chart -f nome-file-values

## 3. Ispezione e troubleshooting del CLuster (kubectl)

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

### Documentazione e schema delle risorse

- **Interrogare il cluster per vedere quali campi accetta ogni singola risorsa**:
  ```bash
  kubectl explain <tipo_risorsa>.<campo>.<sottocampo>

### Debubbing, Log e connettività

- **Vedere i dettagli e gli errori di un Pod**:
  ```bash
  kubectl describe pod -n <nome-namespace> <nome-pod>

- **Leggere i log generati da un Pod**:
  ```bash
  kubectl logs -n <nome-namespace> <nome-pod>

- **Creare un tunnel di rete temporaneo (Port-Forwarding) tra il browser e il container**:
  ```bash
  kubectl port-forward svc/mio-sito-nginx 8080:80 <!-- svc/mio-sito-nginx definisce il punto di arrivo del tunnel (svc + nome svc); 8080:80 mappa la porta locale su quella del container -->


