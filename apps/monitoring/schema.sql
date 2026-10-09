CREATE TABLE wp_status_events (
    id BIGINT AUTO_INCREMENT PRIMARY KEY, -- identificatore univoco che cresce automaticamente per la riga
    wp_id BIGINT NOT NULL,
    wp_subject VARCHAR(255) NOT NULL,
    project_name VARCHAR(255) NOT NULL,
    status VARCHAR(64) NOT NULL,
    entered_at DATETIME(3) NOT NULL,  -- timestamp in cui il wp entra in un determinato stato - il (3) salava i millisecondi
    lock_version INT NOT NULL,    
    CONSTRAINT uq_wp_lock_version UNIQUE (wp_id, lock_version), -- vincolo che evita l'inserimento dello stesso evento
    INDEX idx_wp_timeline (wp_id, entered_at, id) -- indicie che permette l'ordinamento dei dati in relazione alle chiavi indicate
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- vista che restituisce la sequenza dei cambi di stato 
CREATE OR REPLACE VIEW v_wp_clean_events AS -- se la vista non esiste la creo, altrimenti la aggiorno
WITH ranked_events AS ( -- WITH definisce una CTE(common table expression) che è una tabella temporanea che esiste solo durante l'esecuzione della query
    SELECT 
        id,
        wp_id,
        wp_subject,
        project_name,
        status,
        entered_at,
        lock_version,
        LAG(status) OVER ( -- la funzione LAG permette di recuperare i dati da una riga precedente nello stesso set di risultati
            PARTITION BY wp_id -- segmento i dati in base al wp
            ORDER BY entered_at ASC, id ASC -- definisce che le righe debbano essere giardate dal passato verso il futuro
        ) AS prev_status -- alias assegnato alla funzione LAG
    FROM wp_status_events
)
SELECT 
    id,
    wp_id,
    wp_subject,
    project_name,
    status,
    entered_at,
    lock_version
FROM ranked_events
WHERE prev_status IS NULL OR status <> prev_status; -- se non c'è una riga precedente significa che stiamo esaminando il primo evento di quel wp
-- status <> prev_status dice che se c'è una riga precedente, la teniamo solo se lo stato attuale è diverso da quello precedente
-- se un utente ha aggiunto un commento, lo stato è identico e la riga viene scartata

-- vista che restituisce la sequenza di eventi in intervalli di tempo, affiancando ad ogni stato il momento d'inizio, di fine e la durata esatta in secondi
CREATE OR REPLACE VIEW v_wp_time_in_state AS
SELECT 
    id,
    wp_id,
    wp_subject,
    project_name,
    status,
    entered_at AS state_entered_at,
    
    LEAD(entered_at) OVER ( -- LEAD è la funzione finestra speculare a LAG che recupera i risultati della riga successiva
        PARTITION BY wp_id 
        ORDER BY entered_at ASC, id ASC
    ) AS state_exited_at, -- se non esiste una riga successiva restituisce NULL
    
    TIMESTAMPDIFF( -- funzione che calcola la differenza tra due date
        SECOND, -- sottrazione precisa al secondo
        entered_at, 
        LEAD(entered_at) OVER (
            PARTITION BY wp_id 
            ORDER BY entered_at ASC, id ASC
        )
    ) AS duration_seconds,
    
    ROUND( -- converte i secondi in ore
        TIMESTAMPDIFF(
            MICROSECOND, 
            entered_at, 
            LEAD(entered_at) OVER (
                PARTITION BY wp_id 
                ORDER BY entered_at ASC, id ASC
            )
        ) / 1000000.0, 
        2
    ) AS duration_hours
FROM v_wp_clean_events;