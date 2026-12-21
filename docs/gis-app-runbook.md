# GIS per un'app: da zero ai tile pubblici (runbook)

Caso reale: l'app `caj` su `prod`, dicembre 2026. Sostituisci `prod`, `caj` e i nomi host con i tuoi.
Un comando alla volta; vai avanti solo se il precedente è andato bene.

**Modello:** ogni app GIS ha il **suo** Martin (`martin-<app>`), con porta, config, password e host pubblico
propri. Il vecchio Martin condiviso (`martin`, porta 8091, `martin-config.yaml`) non serve più: come toglierlo
è nella sezione "Rimuovere il vecchio Martin condiviso".

Cosa si ottiene:

- schema `gis` nel database dell'app, con PostGIS;
- ruolo `caj_martin` (sola lettura su `gis`) usato solo da `martin-caj`;
- ruolo `caj_gis` (lettura/scrittura, solo schema `gis`) per QGIS;
- tile su `https://vtiles-caj.<dominio>` con password per app, senza catalogo né pagina web pubblici.

I passi 1–6 sono sulla **app VM** (bdus-ops), i passi 7–10 sul **proxy** (proxy-ops), il passo 11 da QGIS.

## Una tantum per istanza (già fatto su `prod`)

Si fa una volta sola, in `config.env` della checkout bdus-ops (non nel `.env` dell'istanza):

| Cosa | Chiave | Esempio prod |
|---|---|---|
| Martin abilitato | `INSTANCE_prod_MARTIN=1` | |
| Range di porte per i Martin delle app | `INSTANCE_prod_MARTIN_PORTS=<ip>:<da>-<a>` | `192.168.4.39:8100-8139` |
| Postgres pubblicato (solo per QGIS, abilita il TLS) | `INSTANCE_prod_POSTGRES_PORT=<ip>:<porta>` | `192.168.4.39:5433` |

`demo` usa un altro range (`192.168.4.39:8140-8179`) e un'altra porta Postgres (5434).
La porta di ogni app la sceglie `bdus app gis` (la prima libera nel range) e la scrive nel `.env`
dell'istanza come `MARTIN_<APP>_PORT=<ip>:<porta>`: non va mai messa a mano in `config.env`.

Prerequisiti: CPU con AVX2 (`grep -q avx2 /proc/cpuinfo`), app con engine `pgsql` (`bdus app list prod`),
`bdus setup host` eseguito dopo l'aggiornamento di dicembre 2026 (il firewall deve riconoscere le porte
con cifre nel nome, per esempio `MARTIN_SITI2_PORT`).

Dopo aver cambiato `config.env` (solo la prima volta, o se manca `MARTIN_PORTS`):

```bash
bdus backup prod                                    # ~25 min per prod
bdus init prod && sudo systemctl restart bdus-fw    # Postgres può riavviarsi: momento tranquillo
```

`.env exists — kept` è normale (non rigenera le password). **Mai** `bdus init --force`: ruota la password
di Postgres.

## Per ogni nuova app

### 1. Stato (non modifica nulla)

```bash
bdus app list prod
bdus status prod
ss -ltn | grep -E ':(81[0-3][0-9])\b'     # porte già in uso nel range dei Martin
```

### 2. Provisioning e Martin dell'app (un solo comando)

```bash
bdus app gis prod caj --write
```

Il comando è idempotente (puoi rilanciarlo) e fa tutto:

1. crea l'estensione `postgis`, lo schema `gis` e la funzione no-op `gis.bdus_martin_bootstrap`
   (Martin non parte con zero sorgenti);
2. crea i ruoli `caj_martin` e, con `--write`, `caj_gis`; le password sono stampate **una volta sola**
   e restano in `/srv/bradypus/prod/data/projects/caj/gis-config.json` (0600);
3. assegna una porta (`MARTIN_CAJ_PORT` nel `.env`), scrive `martin/caj/config.yaml` (0600) e
   `bdus.martin.yml`, avvia `martin-caj` (senza toccare Postgres) e aspetta `/health`;
4. aggiorna il firewall (`bdus-fw`): la porta risulta aperta solo all'IP del proxy.

Opzioni: `--no-martin` salta il punto 3 e 4 (solo database e ruoli).
Se `sudo` non è disponibile l'ultimo passo è solo un avviso: esegui `sudo systemctl restart bdus-fw`.

### 3. Verifica interna (sulla app VM)

```bash
bdus status prod && bdus doctor prod
PORT=$(grep '^MARTIN_CAJ_PORT=' /srv/bradypus/prod/.env | cut -d= -f2)
curl -s http://$PORT/health                 # OK
curl -s http://$PORT/catalog                # solo caj.<tabella> (più caj.bdus_martin_bootstrap)
sudo iptables -S DOCKER-USER | grep "${PORT##*:}"   # una regola RETURN per il proxy e una DROP
```

Un catalogo con solo `caj.bdus_martin_bootstrap` è normale finché nello schema `gis` non c'è nessuna tabella.

### 4. Creare i layer (da QGIS o con SQL)

Le tabelle spaziali vanno create nello schema `gis` (connessione QGIS: passo 11). Martin le pubblica
entro 10 minuti dalla creazione, oppure subito con `docker compose restart martin-caj` in
`/srv/bradypus/prod`. I nomi diventano `caj.<tabella>`; un nome con un punto (`caj.gek.elevations`)
funziona ma è quasi sempre un refuso della tabella `gis.gek.elevations`.

### 5. Stili (facoltativo)

Metti i file di stile MapLibre in `/srv/bradypus/prod/gis-data/caj/styles/` (la cartella è visibile solo
a `martin-caj`), poi `docker compose restart martin-caj`. Compaiono in `/catalog` sotto `"styles"` e
pubblicamente come `/style/caj…`. Senza file la sezione resta `{}`: è corretto.

### 6. Backup

`bdus backup prod` salva già `gis-data/` (snapshot `gis`) e `gis-config.json` (dentro `projects/`).
`martin/<app>/config.yaml` e `bdus.martin.yml` sono stato derivato e **non** si salvano: dopo un
ripristino si rigenerano con `bdus app gis prod caj`, che riusa la porta già scritta nel `.env`.

## Accesso pubblico (proxy-ops, sul proxy)

Un host per app, `vtiles-<app>.<dominio istanza>`. Gli underscore non sono ammessi nel DNS: l'app
`siti_scavo` diventa `vtiles-siti-scavo.…`. Un certificato Let's Encrypt per host.

### 7. DNS

Record A `vtiles-caj.bdus.lad-sapienza.it` → IP pubblico del proxy. Controlla che il proxy lo veda,
perché il suo resolver può tenere la risposta negativa per un po':

```bash
getent ahostsv4 vtiles-caj.bdus.lad-sapienza.it      # deve stampare l'IP pubblico del proxy
```

Se è vuoto aspetta; non lanciare `proxy apply` prima (fallisce con "DNS resolves to nothing").

### 8. Dichiarare il sito

In `proxy-ops/sites.conf` una riga per app (backend = IP e porta del Martin di quell'app, dal passo 3):

```
vtiles-caj.bdus.lad-sapienza.it  192.168.4.39:8100  proxy  vtiles-caj.bdus.lad-sapienza.it  @profile=martin @martin-apps=caj  Martin di caj (prod), Basic Auth, niente catalogo
```

Il profilo `martin` è un *default deny*: passano solo `/<app>.<sorgente>…`, `/style/<app>…`, `/sprite/<app>…`
(con Basic Auth) e `/font/…`; il resto (`/`, `/catalog`, `/collections`, `/_/metrics`, percorsi con
virgola) risponde 404. In locale: `bin/proxy render --show vtiles-caj.bdus.lad-sapienza.it`, poi commit e push.

### 9. Password e apply (sul proxy)

La password va creata **prima** di `apply` (senza il file nginx risponde 500 sui percorsi protetti).
Il file si chiama `<host>-<app>`, l'utente è il nome dell'app:

```bash
sudo mkdir -p /etc/nginx/htpasswd
sudo htpasswd -c /etc/nginx/htpasswd/vtiles-caj.bdus.lad-sapienza.it-caj caj    # la chiede a video
sudo chgrp www-data /etc/nginx/htpasswd/vtiles-caj.bdus.lad-sapienza.it-caj
sudo chmod 640 /etc/nginx/htpasswd/vtiles-caj.bdus.lad-sapienza.it-caj
proxy self-update
proxy apply vtiles-caj.bdus.lad-sapienza.it --dry-run
proxy apply vtiles-caj.bdus.lad-sapienza.it      # certificato + vhost, con rollback se qualcosa non va
```

`htpasswd` è nel pacchetto `apache2-utils` (`sudo apt install apache2-utils` se manca).

### 10. Verifica da fuori

```bash
H=https://vtiles-caj.bdus.lad-sapienza.it
curl -s -o /dev/null -w '%{http_code}\n' $H/caj.gek_detail                          # 401
curl -s -o /dev/null -w '%{http_code}\n' -u caj:<password> $H/caj.gek_detail        # 200
curl -s -o /dev/null -w '%{http_code}\n' $H/catalog                                  # 404
curl -s -o /dev/null -w '%{http_code}\n' $H/                                         # 404
curl -s -o /dev/null -w '%{http_code}\n' -u caj:<password> "$H/caj.gek_detail,caj.gek_contexts"   # 404
proxy check
```

Dopo qualche giorno: `sudo certbot renew --cert-name vtiles-caj.bdus.lad-sapienza.it --dry-run`.
Nei client MapLibre/QGIS l'URL dei tile è `https://vtiles-caj…/caj.<tabella>/{z}/{x}/{y}` con utente `caj`
e la password del passo 9.

## QGIS sul database (passo 11): tunnel SSH

La porta Postgres pubblicata (5433 su prod) è aperta in firewall solo all'IP del proxy, quindi da un
computer qualsiasi non si raggiunge direttamente. Il modo previsto è un **tunnel SSH che passa dal proxy**
(`jumpusr`, vedi "SSH access" in proxy-ops). Servono le credenziali `caj_gis` (da `gis-config.json`) e una
delle due strade qui sotto. Il tunnel regge perché il proxy è l'unico IP ammesso verso la 5433.

### Strada A: amministratore (hai già l'alias `GBdus5`)

Con `~/.ssh/config` com'è (`GBdus5` raggiunge la app VM via `ProxyJump GProxy`):

```bash
ssh -N -L 15433:192.168.4.39:5433 GBdus5
```

`-N` non apre una shell; il comando resta in primo piano finché il tunnel è attivo (Ctrl+C lo chiude).
La porta locale è 15433 per non scontrarsi con un Postgres locale su 5432/5433. Per averlo sempre pronto,
aggiungi a `Host GBdus5` le righe `LocalForward 15433 192.168.4.39:5433`, `ExitOnForwardFailure yes` e
`ServerAliveInterval 30`; poi `ssh -fN GBdus5` lo apre in background (`pkill -f 'ssh -fN GBdus5'` lo chiude).

### Strada B: un collaboratore (senza shell sulla app VM)

Il collaboratore apre il tunnel direttamente dal proxy, senza account sulla app VM. In
`proxy-ops/access.conf` si aggiunge la sua chiave (`keys/<chi>.pub`) e una riga con la sola porta Postgres,
account `-`, e una scadenza:

```
caj-gis   192.168.4.39:5433   -   2027-06-30   QGIS per caj
```

Commit e push, poi sul proxy `proxy self-update && proxy access apply --dry-run && proxy access apply`.
Il collaboratore, dal suo computer (la `DEST` va scritta come IP, non come nome):

```bash
ssh -N -L 15433:192.168.4.39:5433 jumpusr@<proxy>
```

Per toglierlo: cancella la riga e la chiave, stessi passi. Una chiave così può aprire solo quella porta
(`permitopen`); a lui servono anche le credenziali `caj_gis`, mai il superuser.

### Connessione in QGIS

Layer → Aggiungi layer → PostgreSQL → Nuova:

| Campo | Valore |
|---|---|
| Host | `localhost` |
| Porta | `15433` |
| Database | `caj` (il nome del database dell'app) |
| Autenticazione | utente `caj_gis` e password da `gis-config.json` |
| Modalità SSL | `require` |

Nel browser di QGIS espandi lo schema `gis`: le tabelle create lì sono quelle pubblicate da Martin.
Prova prima da riga di comando:
`psql "host=localhost port=15433 dbname=caj user=caj_gis sslmode=require" -c '\dt gis.*'`.
Il certificato è autofirmato: `require` cifra il canale senza bisogno di distribuirlo.

### Provare i tile senza passare dal proxy pubblico

Per un controllo diretto di un Martin (saltando DNS, nginx e password):

```bash
ssh -N -L 18100:192.168.4.39:8100 GBdus5
curl -s http://localhost:18100/catalog
```

Nei client si usa sempre l'host pubblico del passo 10, non il tunnel.

## Rimuovere il vecchio Martin condiviso

Da fare quando **nessun client** usa più `vtiles.bdus…` (per `caj`: QGIS e MapLibre spostati su
`vtiles-caj…`). Prima di cominciare:

```bash
bdus backup prod
bdus status prod && bdus doctor prod                              # martin caj healthy
curl -s -o /dev/null -w '%{http_code}\n' -u caj:<password> https://vtiles-caj.bdus.lad-sapienza.it/caj.gek_detail   # 200
```

Il vecchio Martin si può togliere anche con client ancora da spostare, ma da quel momento quei client smettono di funzionare.

### A. Sul proxy: togliere il vecchio host

`proxy apply` crea e aggiorna i siti ma non li cancella: la rimozione si fa a mano.

1. In `proxy-ops/sites.conf` cancella la riga `vtiles.bdus.lad-sapienza.it …`, commit e push.
2. Sul proxy:
   ```bash
   proxy self-update
   ls /etc/nginx/sites-enabled /etc/nginx/sites-available | grep vtiles    # controlla i nomi
   sudo rm /etc/nginx/sites-enabled/vtiles.bdus.lad-sapienza.it /etc/nginx/sites-available/vtiles.bdus.lad-sapienza.it
   sudo nginx -t && sudo systemctl reload nginx
   proxy check                  # niente "is in nginx but not in sites.conf" per il vecchio host
   ```
3. Tieni per ora il certificato e il file `/etc/nginx/htpasswd/vtiles.bdus.lad-sapienza.it-caj`; si cancellano
   dopo il passo D, quando il rollback non serve più.
4. Il record DNS `vtiles.bdus…` si toglie alla fine: finché esiste, chi usa ancora il vecchio nome riceve
   un errore di connessione o di certificato, non NXDOMAIN.

### B. Sulla app VM: fermare e togliere il servizio

L'ordine è obbligatorio: il servizio `martin` si rimuove **mentre il `.env` ha ancora `MARTIN_PORT`**. Il suo
compose lo richiede: senza quella riga `docker compose` fallisce con "required variable MARTIN_PORT is
missing" e il servizio non si ferma. Non toccare `.env` e `config.env` prima di aver finito questo passo.

```bash
cd /srv/bradypus/prod
grep -c '^MARTIN_PORT=' .env                       # deve stampare 1
docker compose rm -sf martin
docker compose ps | grep martin                    # resta solo martin-caj (e gli altri martin-<app>)
```

Se `rm -sf martin` si lamenta di `MARTIN_PORT` (hai già toccato il `.env`) o il container è rimasto, toglilo per
nome: `docker rm -f bdus-prod-martin-1` (il nome esatto è nell'elenco di `docker ps`).

### C. Togliere la configurazione

1. Metti al sicuro la config vecchia (contiene password in chiaro) e poi eliminala dopo il passo D:
   ```bash
   cd /srv/bradypus/prod
   sudo install -m 600 martin-config.yaml /root/martin-config.yaml.bak
   mv martin-config.yaml martin-config.yaml.old
   ```
2. Trova il `config.env` che `bdus init` legge davvero. Non è il `.env` dell'istanza e non sempre è in
   `~/bdus-ops`: su `prod` è `/srv/bradypus/ops/config.env`.
   ```bash
   echo "${BDUS_OPS_CONFIG:-$(dirname "$(readlink -f "$(command -v bdus)")")/../config.env}"
   ```
   Nel file togli la riga `INSTANCE_prod_MARTIN_PORT=…` (senza S finale: si commenta con `#` o si cancella).
   **Lascia** `INSTANCE_prod_MARTIN=1` e `INSTANCE_prod_MARTIN_PORTS=…`. Verifica prima di andare avanti:
   ```bash
   grep -n '^INSTANCE_prod_MARTIN' /srv/bradypus/ops/config.env
   ```
   Devono comparire **solo** `INSTANCE_prod_MARTIN=1` e `INSTANCE_prod_MARTIN_PORTS=…`. Se vedi
   `…_MARTIN_PORT=` attivo (non commentato), `init` rifà lo scaffold e rilancia il vecchio Martin.
3. Rigenera il compose, senza `--force`:
   ```bash
   bdus init prod
   ```
   Nell'output **non** devono comparire `martin-config.yaml (bootstrap scaffold)` né
   `martin bootstrap function ready`; devono esserci `bdus.override.yml`, `bdus.martin.yml (N per-app Martin)` e
   `.env exists — kept`. Postgres non si ricrea. Se compaiono le due righe vietate: torna al punto 2, poi
   ripeti il passo B (`docker compose rm -sf martin`, perché `MARTIN_PORT` è ancora nel `.env`) e cancella
   `martin-config.yaml` ricreato (la copia vera è nel `.bak`).
   Un avviso "Found orphan containers (bdus-prod-martin-1)" significa che il container vecchio c'è ancora:
   `docker rm -f bdus-prod-martin-1`.
4. **Solo dopo** un `init` pulito, togli la riga ormai inutile dal `.env` dell'istanza (è anche quella che
   `status`/`doctor` usano per cercare il vecchio Martin):
   ```bash
   sed -i '/^MARTIN_PORT=/d' /srv/bradypus/prod/.env
   grep -c '^MARTIN_PORT=' /srv/bradypus/prod/.env      # 0
   ```
5. Firewall: `bdus-fw` aggiunge regole per le porte che trova nei `.env` ma non toglie quelle di porte
   sparite, quindi la regola della 8091 resta finché non riavvii il server. È innocua (la porta non è più
   in ascolto); per toglierla subito:
   ```bash
   sudo iptables -S DOCKER-USER | grep -- '--ctorigdstport 8091 '
   sudo iptables -D DOCKER-USER -p tcp -m conntrack --ctstate NEW --ctorigdstport 8091 -j DROP
   sudo iptables -D DOCKER-USER -p tcp -m conntrack --ctstate NEW --ctorigdstport 8091 -s 192.168.3.186 -j RETURN
   ```
   (adatta l'IP del proxy a quello che vedi nell'elenco; nessun'altra porta va toccata).

### D. Verifica

```bash
bdus status prod; bdus doctor prod         # solo martin-caj; "&&" fermerebbe doctor se status esce con errore
(cd /srv/bradypus/prod && docker compose ps)     # martin-caj su, nessun servizio 'martin'
curl -s http://192.168.4.39:8100/health    # OK: martin-caj ancora su
curl -s -o /dev/null -w '%{http_code}\n' http://192.168.4.39:8091/health   # 000: il vecchio Martin è sparito
curl -s -o /dev/null -w '%{http_code}\n' -u caj:<password> https://vtiles-caj.bdus.lad-sapienza.it/caj.gek_detail   # 200
proxy check                                 # sul proxy, tutto verde
```

Dopo qualche giorno senza problemi:

```bash
sudo rm /root/martin-config.yaml.bak /srv/bradypus/prod/martin-config.yaml.old
# sul proxy: cancella la password e il certificato del vecchio host
sudo rm /etc/nginx/htpasswd/vtiles.bdus.lad-sapienza.it-caj
sudo certbot delete --cert-name vtiles.bdus.lad-sapienza.it
```

Facoltativo, funzione di bootstrap del vecchio Martin nel database di manutenzione:

```bash
cd /srv/bradypus/prod && docker compose exec -T postgres sh -c \
  'psql -U "$POSTGRES_USER" -d postgres -c "DROP FUNCTION IF EXISTS public.bdus_martin_bootstrap(integer,integer,integer,json)"'
```

### Rollback (finché non cancelli la copia di `martin-config.yaml`)

```bash
# 1. config.env: rimetti INSTANCE_prod_MARTIN_PORT=192.168.4.39:8091
mv /srv/bradypus/prod/martin-config.yaml.old /srv/bradypus/prod/martin-config.yaml
bdus init prod            # mai --force; rigenera il servizio martin e scrive MARTIN_PORT nel .env
sudo systemctl restart bdus-fw
# 2. proxy-ops: rimetti la riga vtiles.bdus… in sites.conf, push, proxy self-update, proxy apply
```

`martin-caj` non viene toccato da nessuno dei due percorsi.

## Togliere un'app

`bdus app delete prod caj` ferma `martin-caj`, ne cancella `martin/caj/` e la riga `MARTIN_CAJ_PORT` (la porta
si libera), poi rimuove ruoli e database. Resta da fare a mano, sul proxy: la riga in `sites.conf`,
la rimozione del vhost (come al passo A della sezione precedente), il file `/etc/nginx/htpasswd/vtiles-caj…-caj`, `sudo certbot delete --cert-name vtiles-caj…`
e il record DNS. `gis-data/caj/` non viene toccata: cancellala a mano se non serve più.

## Promemoria e trappole

- `bdus app gis` non fa `bdus init`: non riscarica il compose, non aggiorna PostGIS, non tocca Postgres.
- Mai `bdus init --force`: rigenera le password. Mai consegnare il superuser: solo `<app>_gis` / `<app>_martin`.
- Il prefisso `<app>.` e la password sono denominazione e cancello, non isolamento dei dati: l'isolamento
  lo danno il Martin dedicato (vede solo il suo database) e il ruolo `<app>_martin` (solo schema `gis`).
- Un database creato da `bdus app add`/`import` nasce già senza `CONNECT` per `PUBLIC`. `bdus app gis` lo
  riafferma e lo dà solo ai ruoli dell'app (utente dell'app, `<app>_martin`, `<app>_gis`), anche per i
  database più vecchi o creati a mano: il Martin di un'app non può collegarsi al database di un'altra.
  Per una verifica su `prod`: `SELECT datname, datacl FROM pg_database` non deve mostrare `=Tc/…` (PUBLIC con
  `c` = CONNECT) sui database delle app. Restano apribili a tutti i database `postgres` e `template1`. Se per un'app
  aggiungi a mano un altro ruolo che deve collegarsi, dagli `GRANT CONNECT ON DATABASE <app> TO <ruolo>`.
- Pool: ogni Martin tiene al massimo 4 connessioni a Postgres (`pool_size: 4`); con molte app controlla
  `max_connections` (100 di default, condivise con PHP).
- Catalogo e pagina web di Martin non si disattivano in Martin ma sul proxy (profilo `martin`); dall'interno
  restano raggiungibili.
- Aggiornare PostGIS o Martin: `git pull && bdus backup prod && bdus init prod`. Ricrea tutti i
  `martin-<app>` (i tile sono giù per qualche secondo).
- Dopo un disaster recovery: ripristina i file, poi `bdus app gis prod <app>` per ogni app GIS.

## Esito su `caj` (prod)

- 2026-12-20: PostGIS 3.5, Martin 2.1.0, ruoli e layer `caj.gek_*` con il Martin condiviso;
  `vtiles.bdus…` creato con `proxy apply`.
- 2026-12-21: `martin-caj` su `192.168.4.39:8100`, `bdus status`/`doctor` verdi, firewall con RETURN per il
  proxy e DROP per 8100 e 8091. Host `vtiles-caj.bdus…` in attesa della propagazione DNS al resolver del proxy.
