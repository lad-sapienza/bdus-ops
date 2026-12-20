# Attivare PostGIS + tile vettoriali per un'app (runbook)

> **Dal dicembre 2026 ogni app ha il suo Martin.** Il passo 4 qui sotto (voce a mano in
> `martin-config.yaml`) vale solo per il vecchio Martin condiviso. Con
> `INSTANCE_<n>_MARTIN_PORTS=<ip>:<da>-<a>` in `config.env` basta `bdus app gis <inst> <app> [--write]`:
> crea ruoli, container `martin-<app>`, porta (`MARTIN_<APP>_PORT` in `.env`) e config. Sul proxy il nome
> diventa `vtiles-<app>.<dominio>` (una riga di `sites.conf` per app, un certificato per host, la password
> in `/etc/nginx/htpasswd/<host>-<app>`). Migrazione di `caj` dal Martin condiviso: vedi in fondo.

Caso reale: l'app `caj` su `prod` (dicembre 2026). Sostituisci `prod`/`caj` con istanza/app.
Un comando alla volta; vai avanti solo se il precedente è andato bene. I passi 1–7 sono sulla
**app VM** (bdus-ops), i passi 8–11 sul **proxy** (proxy-ops).

Cosa si ottiene: schema `gis` nel database dell'app; `caj_martin` (sola lettura) per Martin;
`caj_gis` (lettura/scrittura, solo schema `gis`) per QGIS; tile su `https://vtiles.…` con
password per app, senza catalogo né pagina web pubblici.

## Una tantum per istanza (già fatto su `prod`)

| Cosa | Dove | Come |
|---|---|---|
| Martin acceso | `config.env` | `INSTANCE_prod_MARTIN=1`, `INSTANCE_prod_MARTIN_PORT=192.168.4.39:8091` |
| Postgres pubblicato (solo per QGIS) | `config.env` | `INSTANCE_prod_POSTGRES_PORT=192.168.4.39:5433` (abilita anche TLS) |
| Immagini PostGIS 3.5 / Martin 2.1 | `bdus init` | pinned in `libexec/bdus-init` |
| Nome pubblico Martin | DNS + proxy | `vtiles.bdus.lad-sapienza.it` → IP del proxy (passo 8) |

Prerequisiti: CPU con AVX2 (`grep -q avx2 /proc/cpuinfo`), app con engine `pgsql`
(`bdus app list prod`).

## Per ogni nuova app

**1. Stato** (non modifica nulla)
```bash
bdus app list prod
bdus status prod
ss -ltn | grep -E ':(8091|5433)\b'      # solo la prima volta: porte libere
```

**2. Se è la prima app GIS dell'istanza: `config.env` → backup → init.**
Ordine importante: con `MARTIN=1` già in `config.env`, `bdus backup` fallisce sullo snapshot
`gis` finché `bdus init` non ha creato `gis-data/` (file e db risultano comunque salvati).
Quindi *prima* `init`, poi il backup, oppure accetta quell'unico errore.
```bash
bdus backup prod                                   # ~25 min per prod
bdus init prod && sudo systemctl restart bdus-fw   # Postgres si riavvia: momento tranquillo
sudo iptables -S DOCKER-USER | grep -E '8091|5433' # una regola RETURN per l'IP del proxy
```
`.env exists — kept` è normale (non rigenera le password). Con l'upgrade 3.5: devono comparire
`PostGIS upgraded from … in database …` e **non** `Postgres TLS cert generated`.

**3. Provisioning dell'app** (idempotente; stampa le password una volta sola)
```bash
bdus app gis prod caj --write
```
Crea estensione `postgis`, schema `gis`, ruoli `caj_martin` e (con `--write`) `caj_gis`.
Le credenziali sono in `/srv/bradypus/prod/data/projects/caj/gis-config.json` (0600).
Avvisa se Martin o la porta Postgres non sono configurati. Non tocca `config.env`.

**4. Collegare Martin all'app** — unico passo a mano, in `/srv/bradypus/prod/martin-config.yaml`,
sotto il placeholder `_bdus_bootstrap`:
```yaml
  - connection_string: postgres://caj_martin:<password da gis-config.json>@postgres:5432/caj
    auto_publish:
      from_schemas: [gis]
      tables:
        source_id_format: "caj.{table}"
      functions:
        source_id_format: "caj.{function}"
```
Il prefisso `caj.` evita collisioni tra app e agganciare il cancello nginx del passo 9.
```bash
cd /srv/bradypus/prod && docker compose restart martin && sleep 10 && curl -s http://192.168.4.39:8091/catalog
```
I layer devono comparire come `caj.<tabella>` (e solo quelli dello schema `gis`).

**5. Layer da QGIS** — connessione PostgreSQL a `192.168.4.39:5433` (da rete autorizzata) o,
dall'esterno, all'indirizzo che esporrai: utente `caj_gis`, SSL mode `require`, schema `gis`.
Le tabelle create lì sono pubblicate da Martin entro 10 minuti (o al restart).

**6. Verifica locale**
```bash
bdus status prod && bdus doctor prod
```

**7. Aggiornamenti futuri di PostGIS/Martin:** `git pull && bdus backup prod && bdus init prod`
(vedi README, "Upgrading PostGIS and Martin").

## Accesso pubblico (proxy-ops, sul proxy)

**8. DNS** — record A `vtiles.bdus.lad-sapienza.it` → IP pubblico del proxy (una volta per istanza;
`demo` userebbe `vtiles.demo.bdus…` → porta 8092).

**9. Dichiarare il sito** in `proxy-ops/sites.conf` (una volta per Martin; per una seconda app
basta aggiungerla a `@martin-apps=caj,survey`):
```
vtiles.bdus.lad-sapienza.it  192.168.4.39:8091  proxy  vtiles.bdus.lad-sapienza.it  @profile=martin @martin-apps=caj  Martin prod
```
Il profilo `martin` genera un *default deny*: passano solo `/<app>.<sorgente>…`, `/style/<app>…`,
`/sprite/<app>…` (con Basic Auth, una password per app) e `/font/…`; tutto il resto
(pagina web `/`, `/catalog`, OGC `/collections`, `/_/metrics`, percorsi con virgola) risponde 404.
In locale: `bin/proxy render --show vtiles.bdus.lad-sapienza.it` e `bin/proxy check`.
Poi commit + push.

**10. Sul proxy** (serve `htpasswd`, pacchetto `apache2-utils`: `proxy init` lo installa; su un proxy
configurato prima: `sudo apt install apache2-utils`). La password la scegli tu: `htpasswd` la chiede a video.
```bash
sudo mkdir -p /etc/nginx/htpasswd
sudo htpasswd -c /etc/nginx/htpasswd/vtiles.bdus.lad-sapienza.it-caj caj    # -c solo la prima volta
sudo chgrp www-data /etc/nginx/htpasswd/*; sudo chmod 640 /etc/nginx/htpasswd/*
proxy self-update
proxy apply vtiles.bdus.lad-sapienza.it --dry-run
proxy apply vtiles.bdus.lad-sapienza.it          # certificato Let's Encrypt + vhost, con rollback se qualcosa non va
```
La password va creata **prima** di `apply` (senza file nginx risponde 500 sui percorsi protetti).
Per una nuova app su un vhost esistente: aggiungi l'app a `@martin-apps`, crea la sua password,
poi `proxy apply vtiles… --dry-run` e `proxy apply vtiles… --accept-changes`.

**11. Verifica da fuori**
```bash
curl -s -o /dev/null -w '%{http_code}\n' https://vtiles.bdus.lad-sapienza.it/caj.gek_detail            # 401
curl -s -o /dev/null -w '%{http_code}\n' -u caj:<password> https://vtiles.bdus.lad-sapienza.it/caj.gek_detail   # 200
curl -s -o /dev/null -w '%{http_code}\n' https://vtiles.bdus.lad-sapienza.it/catalog                    # 404
curl -s -o /dev/null -w '%{http_code}\n' https://vtiles.bdus.lad-sapienza.it/                           # 404 (niente pagina web)
curl -s -o /dev/null -w '%{http_code}\n' -u caj:<password> 'https://vtiles.bdus.lad-sapienza.it/caj.gek_detail,caj.gek_contexts'   # 404
```
Poi `proxy check` e, dopo qualche giorno, `sudo certbot renew --cert-name vtiles.bdus.lad-sapienza.it --dry-run`.

## Promemoria e trappole

- Il catalogo/la pagina web di Martin non si disattivano in Martin ma sul proxy (profilo `martin`):
  dall'interno (porta 8091, solo IP del proxy) restano raggiungibili, per `bdus status`.
- Il prefisso `<app>.` e la password sono *denominazione* e cancello, non isolamento dei dati:
  l'isolamento vero lo dà il ruolo `<app>_martin` (solo schema `gis` di quel database).
- Mai `bdus init --force` per applicare modifiche a Martin (rigenera le password).
- Mai consegnare il superuser condiviso: solo `<app>_gis` / `<app>_martin`.
- Un layer il cui nome contiene punti (`caj.gek.elevations`) funziona, ma è facile che sia un refuso
  della tabella `gis.gek.elevations`: controlla i nomi in QGIS.

## Esito su `caj` (prod), 2026-12-20

- App VM: PostGIS 3.5, Martin 2.1.0, ruoli `caj_martin`/`caj_gis`, layer `caj.gek_*` nel catalogo interno.
- Proxy: `vtiles.bdus.lad-sapienza.it` creato con `proxy apply` (certificato Let's Encrypt a 90 giorni).
- Verificato da fuori: senza password 401 su tile e stili; 404 su `/`, `/catalog`, `/collections`,
  `/_/metrics` e sorgenti con virgola; con password (utente `caj`) il TileJSON si apre; `proxy check` verde.
- Resta da fare solo se serve: QGIS con `caj_gis` (porta 5433, `sslmode=require`) e gli stili in
  `gis-data/caj/styles/`.

## Migrare `caj` dal Martin condiviso a `martin-caj`

I nomi sorgente (`caj.<tabella>`) restano: per i client cambia solo l'host. Backup prima (`bdus backup prod`).

1. Sulla app VM: `git pull`, `bdus setup host` (regola firewall per le porte con cifre nel nome), poi in
   `config.env` aggiungi `INSTANCE_prod_MARTIN_PORTS=192.168.4.39:8100-8139` **senza** togliere `_MARTIN_PORT`.
2. `bdus init prod` (scrive `bdus.martin.yml`; il Martin vecchio non si tocca), poi `bdus app gis prod caj`.
   Verifica: `bdus status prod`, `curl http://192.168.4.39:8100/catalog` (solo `caj.*`, più `caj.bdus_martin_bootstrap`),
   `sudo iptables -S DOCKER-USER | grep 8100`.
3. Proxy: record DNS `vtiles-caj.bdus.lad-sapienza.it`; copia la password
   (`sudo cp /etc/nginx/htpasswd/vtiles.bdus.lad-sapienza.it-caj /etc/nginx/htpasswd/vtiles-caj.bdus.lad-sapienza.it-caj`,
   stessi permessi 640 `www-data`); riga in `sites.conf`
   `vtiles-caj.bdus.lad-sapienza.it  192.168.4.39:8100  proxy  vtiles-caj.bdus.lad-sapienza.it  @profile=martin @martin-apps=caj  …`;
   `proxy apply vtiles-caj.bdus.lad-sapienza.it --dry-run`, poi senza `--dry-run`; verifica come al passo 11.
4. Periodo con entrambi gli host: sposta i client (QGIS/MapLibre) uno alla volta sul nuovo host.
5. Dismissione del vecchio: togli la riga `vtiles.bdus…` da `sites.conf` (e `proxy apply`), poi su app VM
   togli `INSTANCE_prod_MARTIN_PORT` da `config.env`, `docker compose rm -sf martin` in `/srv/bradypus/prod`,
   sposta via `martin-config.yaml`, `sudo systemctl restart bdus-fw`.
6. Rollback: fino al punto 5 basta fermare `martin-caj` (`docker compose stop martin-caj`) e lasciare il vecchio host;
   dopo, rimetti `INSTANCE_prod_MARTIN_PORT` e `martin-config.yaml`, `bdus init prod` (mai `--force`).
