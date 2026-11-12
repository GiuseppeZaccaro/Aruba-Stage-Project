# Configurazione manuale di OpenProject

Questa guida descrive, passo per passo e nell'ordine corretto, come configurare OpenProject per il sistema SDLC event-driven. La configurazione è **manuale**: chi vuole riprodurre il sistema deve seguire gli stessi passi, nello stesso ordine, perché i workflow n8n e i Sensor di Argo Events fanno riferimento a ID e nomi che dipendono dalla sequenza di creazione.

Punti chiave:

- Esiste **un solo tipo di work package, `Rilascio`**, creato appositamente (non è un tipo predefinito di OpenProject) e condiviso da tutti i ruoli. Il comportamento diverso per ciascun ruolo è dato dal **flusso di lavoro** (matrice di transizioni) associato al ruolo.
- Gli **stati** non presenti di default nell'installazione di OpenProject vanno **creati manualmente**.
- I ruoli sono tre (**Sviluppatore**, **QA**, **Product Owner**), più l'utente tecnico **Automation Bot**, che ha permessi di amministratore e il cui token API consente l'automazione.
- Le matrici dei flussi di lavoro contengono **solo le transizioni manuali**, cioè quelle che un utente esegue dall'interfaccia. Gli altri passaggi di stato sono eseguiti automaticamente dall'Automation Bot in risposta agli eventi (creazione del branch, build, esito dei deploy, chiusura).

## Indice

1. [Prerequisiti](#1-prerequisiti)
2. [Stati](#2-stati)
3. [Campi personalizzati](#3-campi-personalizzati)
4. [Tipo di work package `Rilascio`](#4-tipo-di-work-package-rilascio)
5. [Ruoli e utente Automation Bot](#5-ruoli-e-utente-automation-bot)
6. [Flussi di lavoro](#6-flussi-di-lavoro)
7. [Progetto template e progetti](#7-progetto-template-e-progetti)
8. [Webhook](#8-webhook)
9. [Verifica finale](#9-verifica-finale)

---

## 1. Prerequisiti

- OpenProject **17.7.2** installato tramite `make platform` e raggiungibile.
- Eseguiti i due comandi di configurazione iniziale:
  - `make azzerare-ritardo-op` (azzera il buffer di 5 minuti con cui OpenProject aggrega le modifiche);
  - `make sblocco-protezione-SSRF-op` (consente i webhook verso gli IP privati del cluster).
- Accesso come **amministratore**.
- Argo Events già installato, con l'EventSource di OpenProject attivo (serve per i webhook al passo 8).

Le impostazioni si trovano nel menu **Amministrazione**. I percorsi indicati sotto seguono l'interfaccia in italiano.

## 2. Stati

*Amministrazione → Macro-attività → Stato.*

Creare gli stati prima dei flussi di lavoro, che vi fanno riferimento. Nell'istanza di riferimento gli stati sono **24**: 11 sono quelli predefiniti di OpenProject (da lasciare com'è) e 13 vanno creati a mano.

I nomi vanno scritti **esattamente** come in tabella, maiuscole, minuscole e trattini compresi, perché i Sensor e i workflow n8n riconoscono gli stati per nome. Come "chiuso" è impostato solo `Closed`; lo stato predefinito è `New`.

| Stato | Origine | % completamento | Come ci si arriva |
|-------|---------|-----------------|-------------------|
| New | predefinito | 0 | stato iniziale |
| In specification | predefinito | 10 | non usato dai flussi |
| Specified | predefinito | 20 | non usato dai flussi |
| Confirmed | predefinito | 20 | manuale (Sviluppatore) |
| To be scheduled | predefinito | 20 | non usato dai flussi |
| Scheduled | predefinito | 20 | non usato dai flussi |
| In progress | predefinito | 50 | automatica (creazione del branch) |
| In testing | predefinito | 60 | manuale (QA) |
| Closed | predefinito | 100 | automatica (a rilascio completato) |
| On hold | predefinito | 0 | non usato dai flussi |
| Rejected | predefinito | 0 | manuale (tutti i ruoli) e automatica (validazione) |
| Ready to test | **da creare** | 20 | automatica (fine build); manuale (QA) dopo Bug Fix o Deploy failed |
| Deployed | **da creare** | 50 | automatica (esito deploy di test) |
| Deploy failed | **da creare** | 50 | automatica (esito deploy di test) |
| Bug Fix | **da creare** | 0 | manuale (QA) |
| QA Completed | **da creare** | 10 | manuale (QA) |
| Ready for DEMO | **da creare** | 30 | manuale (PO) |
| Deploying demo | **da creare** | 60 | manuale (PO) |
| DEMO deployed | **da creare** | 90 | automatica (esito deploy di demo) |
| Ready for prod | **da creare** | 11 | manuale (PO) |
| Deploying prod | **da creare** | 70 | manuale (PO) |
| PROD Deployed | **da creare** | 99 | automatica (esito deploy di produzione) |
| Demo-deploy-failed | **da creare** | 10 | automatica (esito deploy di demo) |
| Prod-deploy-failed | **da creare** | 20 | automatica (esito deploy di produzione) |

Note:

- Il colore è puramente estetico e non influisce sul funzionamento.
- Gli stati predefiniti `Developed`, `Tested` e `Test failed` sono stati eliminati dall'istanza di riferimento perché non usati. Su un'installazione nuova possono essere eliminati oppure ignorati.

## 3. Campi personalizzati

OpenProject assegna gli ID dei campi personalizzati in ordine di creazione (`customField1`, `customField2`, ...), con **un'unica sequenza** condivisa tra i campi dei work package e gli attributi di progetto e non permette di sceglierli. I workflow n8n (`n8n_workflows/`) e i Sensor (`apps/argo-events/sensor/`) leggono i campi tramite questi ID, quindi vanno creati nell'ordine indicato.

| ID atteso | Nome | Formato | Richiesto | Valori | Dove si crea |
|-----------|------|---------|-----------|--------|--------------|
| `customField1` | Ambiente Target | Elenco | sì | INTEGRATION, TEST, DEMO, PRODUZIONE | *Campo personalizzato → Macro-attività* |
| `customField3` | Release type | Elenco | no | PATCH, MINOR, MAJOR | *Campo personalizzato → Macro-attività* |
| `customField7` | Image Tag | Testo | no | tag dell'immagine prodotta dalla build | *Campo personalizzato → Macro-attività* |
| `customField9` | Path GitLab | Testo | sì | URL del repository GitLab | *Campo personalizzato → Macro-attività* |
| `customField11` | Ambiente Target (attributo di progetto) | Elenco | sì | INTEGRATION, TEST, PERFORMANCE, DEMO, PRODUZIONE, DA CONFIGURARE | *Progetti → Attributi del progetto* |
| `customField13` | dev-tag-verified | Booleano | no | flag di controllo sulla verifica del tag di sviluppo | *Campo personalizzato → Macro-attività* |
| `customField14` | deployed | Booleano | no | flag che indica se il deploy è avvenuto correttamente | *Campo personalizzato → Macro-attività* |

Impostazioni comuni ai campi dei work package: **Per tutti i progetti** attivo e contenuto nel tipo **Rilascio** (vedi passo 4).

Note:

- `customField11` è un **attributo di progetto**, non un campo dei work package: elenca gli ambienti abilitati per il progetto (selezione multipla). Ha lo stesso nome di `customField1` ma una lista di valori diversa, che comprende il valore segnaposto `DA CONFIGURARE` (vedi passo 7).
- **`PERFORMANCE`** è presente solo nell'attributo di progetto e non nel campo `Ambiente Target` dei work package. È una scelta voluta (concordata con il tutor): l'ambiente può essere abilitato nel progetto, ma non è selezionabile come ambiente target di un work package.

### Validazione di `Path GitLab`

Nella scheda *Dettagli* del campo `Path GitLab` impostare questa espressione regolare:

```
^https:\/\/[a-zA-Z0-9_\-.]+\/[a-zA-Z0-9_\-.]+(\/[a-zA-Z0-9_\-.]+)+(\.git)?$
```

Accetta URL `https` con host, gruppo e progetto (più eventuali sottogruppi) e un suffisso `.git` facoltativo, ad esempio `https://gitlab.example.com/gruppo/progetto`. Il formato è quindi validato già all'inserimento in OpenProject, e i workflow n8n si limitano a controlli ulteriori.

### Allineamento degli ID

Nell'istanza di riferimento gli ID 2, 4, 5, 6, 8, 10 e 12 sono assenti dalla tabella (campi creati e poi eliminati durante lo sviluppo). Gli ID non vengono riutilizzati, quindi su un'istanza nuova i campi avrebbero ID diversi (1, 2, 3, ...). Ci sono due modi per procedere:

1. **Allineare gli ID.** Prima di creare un campo, creare e poi eliminare campi temporanei fino a "consumare" gli ID mancanti. Esempio: creare `Ambiente Target` (ID 1), poi un campo temporaneo (ID 2) da eliminare, poi `Release type` (ID 3), e così via.
2. **Usare gli ID che OpenProject assegna** e aggiornarli nei workflow n8n e nei Sensor. L'ID di un campo si legge dall'URL della sua pagina di modifica (ad esempio `/custom_fields/1`).

In entrambi i casi verificare gli ID prima di procedere (vedi passo 9).

## 4. Tipo di work package `Rilascio`

*Amministrazione → Macro-attività → Tipi.*

1. Creare un nuovo tipo chiamato **`Rilascio`**. Non è un tipo predefinito: tutti i work package del sistema usano questo tipo.
2. In **Configurazione del modulo** (*Form configuration*) aggiungere i campi personalizzati dei work package del passo 3 (`customField1`, `3`, `7`, `9`, `13`, `14`), in modo che compaiano nel modulo e nel payload dei webhook.
3. Abilitare il tipo nei progetti (passo 7).

## 5. Ruoli e utente Automation Bot

*Amministrazione → Utenti e autorizzazioni → Ruoli e autorizzazioni.* I ruoli sono di tipo *Ruolo di progetto*.

| Ruolo | Ambienti | Responsabilità |
|-------|----------|----------------|
| Sviluppatore | `INTEGRATION` | Sviluppo, senza potere decisionale |
| QA | `TEST`, `PERFORMANCE` | Test del prodotto realizzato dallo Sviluppatore |
| Product Owner | `DEMO`, `PRODUZIONE` | Amministra Sviluppatore e QA, gestisce i deploy in demo e produzione |

Gli ambienti non sono un permesso di OpenProject: la coerenza tra ruolo, assegnatario e ambiente target è verificata dal workflow n8n `wp_validation`.

### Automation Bot

L'utente **Automation Bot** è un utente tecnico con **permessi di amministratore**. Serve per ricavare il token API usato dall'automazione (n8n e Argo Events) per aggiornare i work package, cambiare stato e inserire commenti.

1. Creare l'utente (*Amministrazione → Utenti e autorizzazioni → Utenti*) con il flag amministratore.
2. Accedere come Automation Bot e generare il token (*Il mio account → Token di accesso → API*).
3. Inserire il token nel Secret Kubernetes definito in `apps/argo-events/values-secrets.yaml` e nelle credenziali di n8n.

## 6. Flussi di lavoro

*Amministrazione → Macro-attività → Flussi di lavoro → `Rilascio`.*

Le matrici rappresentano **solo le transizioni manuali**, cioè quelle che il ruolo può eseguire dall'interfaccia. Gli stati che non compaiono come riga di una matrice, o che non sono raggiungibili da nessun ruolo, sono impostati automaticamente dall'Automation Bot (vedi 6.4).

Per ciascun ruolo:

1. selezionare il ruolo dal menù **Ruolo** in alto;
2. aggiungere con **+ Stato** gli stati che compaiono nella matrice del ruolo (le tabelle sotto);
3. nella scheda **Transizioni predefinite** spuntare, per ogni **stato attuale** (riga), i **nuovi stati consentiti** (colonne);
4. premere **Salva**.

Le tabelle seguenti riportano, per ogni riga della matrice, gli stati verso cui il ruolo può muovere un work package.

### 6.1 Sviluppatore

Stati della matrice: New, Confirmed, In progress, Rejected, Ready to test.

| Da stato | A stati consentiti |
|----------|--------------------|
| New | Confirmed, Rejected |
| Confirmed | Rejected |
| In progress | Rejected |
| Rejected | New, Confirmed, In progress, Ready to test |
| Ready to test | Rejected |

### 6.2 QA

Stati della matrice: In testing, Rejected, Ready to test, Deployed, Deploy failed, Bug Fix, QA Completed.

| Da stato | A stati consentiti |
|----------|--------------------|
| In testing | Rejected |
| Rejected | tutti gli stati della matrice |
| Ready to test | In testing |
| Deployed | Rejected, Bug Fix, QA Completed |
| Deploy failed | Rejected, Bug Fix |
| Bug Fix | Rejected, Ready to test |
| QA Completed | Rejected |

### 6.3 Product Owner

Stati della matrice: New, Rejected, QA Completed, Ready for DEMO, Deploying demo, DEMO deployed, Ready for prod, Deploying prod, Demo-deploy-failed, Prod-deploy-failed.

| Da stato | A stati consentiti |
|----------|--------------------|
| New | Rejected |
| Rejected | tutti gli stati della matrice |
| QA Completed | Rejected, Ready for DEMO, Ready for prod |
| Ready for DEMO | Rejected, Deploying demo |
| Deploying demo | Rejected |
| DEMO deployed | Rejected, Ready for prod |
| Ready for prod | Rejected, Deploying prod |
| Deploying prod | Rejected |
| Demo-deploy-failed | Rejected, Ready for DEMO |
| Prod-deploy-failed | Rejected, Ready for prod |

Dopo `QA Completed` il PO decide se passare dalla demo (`Ready for DEMO`) o andare direttamente in produzione (`Ready for prod`). In caso di errore di deploy il PO ritenta tornando allo stato `Ready for ...` corrispondente.

### 6.4 Amministratore (Automation Bot) e transizioni automatiche

Per l'amministratore sono configurate **tutte le transizioni possibili** tra tutti gli stati.

Le transizioni automatiche, assenti dalle matrici dei ruoli, sono eseguite dall'Automation Bot in risposta agli eventi dei sistemi esterni, come descritto nel flusso di rilascio del README:

- Confirmed → In progress, alla creazione del branch su GitLab;
- In progress → Ready to test, a fine build con tag dell'immagine verificato;
- In testing → Deployed / Deploy failed, all'esito del deploy di test;
- Deploying demo → DEMO deployed / Demo-deploy-failed, all'esito del deploy di demo;
- Deploying prod → PROD Deployed / Prod-deploy-failed, all'esito del deploy di produzione;
- i ritorni allo stato precedente in caso di errore.

### Ruolo di Rejected

Da ogni stato di ogni matrice è consentita la transizione verso `Rejected`, mentre da `Rejected` si può tornare agli stati della matrice del ruolo. È coerente con il comportamento di `wp_validation`, che porta in `Rejected` i work package non validi.

## 7. Progetto template e progetti

### Progetto template

Il progetto template contiene l'attributo di progetto **Ambiente Target** (`customField11`, obbligatorio) valorizzato con il segnaposto **`DA CONFIGURARE`**. I progetti creati copiando il template ereditano così la configurazione (tipo, campi, bacheche).

Dopo la copia, il segnaposto va sostituito con gli ambienti realmente previsti dal progetto. Finché nel progetto c'è solo il segnaposto, `wp_validation` rifiuta ogni work package; se è affiancato da ambienti reali, viene aggiunto solo un avviso non bloccante.

### Configurare un progetto

1. Creare il progetto copiando il template.
2. In *Impostazioni progetto → Macro-attività → Tipi* verificare che sia abilitato `Rilascio`.
3. In *Impostazioni progetto → Campi personalizzati* verificare che i campi del passo 3 siano attivi.
4. Impostare **Ambiente Target** (attributo di progetto) con il sottoinsieme di ambienti previsti: `INTEGRATION`, `TEST`, `PERFORMANCE`, `DEMO`, `PRODUZIONE`. Le transizioni e i ruoli coinvolti si adattano di conseguenza (ad esempio, un progetto con solo `TEST` coinvolge solo il QA).
5. In *Membri* aggiungere gli utenti con il ruolo corretto (Sviluppatore, QA, Product Owner) e l'Automation Bot.

## 8. Webhook

*Amministrazione → API e webhooks → Webhook → Nuovo webhook.*

| Parametro | Valore |
|-----------|--------|
| URL | `http://openproject-eventsource-svc.argo-events.svc.cluster.local:12000/notify`  |
| Eventi | work package: creato, aggiornato; progetto: creato, aggiornato |
| Progetti | tutti / selezionati |

Il campo URL accetta indirizzi privati solo dopo `make sblocco-protezione-SSRF-op`.

OpenProject emette `work_package:updated` per **ogni** modifica, non solo per i cambi di stato: il filtro sullo stato e la validazione della transizione sono a carico dei Sensor e di n8n.

## 9. Verifica finale

1. **Stati.** Controllare che in *Stato* compaiano i 24 stati con i nomi esatti del passo 2.
2. **ID dei campi.** Aprire la pagina di ciascun campo personalizzato e controllare che l'ID nell'URL (`/custom_fields/<id>`) coincida con quello atteso nella tabella del passo 3.
3. **Work package di prova.** Creare un work package di tipo `Rilascio` in un progetto configurato, valorizzare i campi richiesti e portarlo in `Confirmed` come Sviluppatore.
4. **Payload.** Verificare che l'evento arrivi al Sensor e che nel payload compaiano i campi personalizzati attesi:
   ```bash
   make explore-json SENSOR=<nome-sensor> FILTER=customField
   ```
   Se un campo manca, controllare la configurazione del modulo del tipo, l'attivazione sul progetto e che il campo abbia un valore (vedi Troubleshooting nel README).
5. **n8n.** Controllare in *Executions* che il workflow `wp_validation` sia stato eseguito.