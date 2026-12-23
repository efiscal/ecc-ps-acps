# MANUAL DE INSTALARE A SISTEMULUI ECC S/P v1.2

[English](README.md) · **Română** · [Русский](README.ru.md) · [Українська](README.uk.md)

**Manualul oficial (PDF):** [English](docs/ECC-SP-v1.2-Manual-EN.pdf) · [Română](docs/ECC-SP-v1.2-Manual-RO.pdf) · [Русский](docs/ECC-SP-v1.2-Manual-RU.pdf) · [Українська](docs/ECC-SP-v1.2-Manual-UA.pdf)

> Mesajele scripturilor sunt implicit în **engleză**. Pentru română: `sudo ./bin/lang.sh ro` (secțiunea [7.1](#71-limba-mesajelor)).

---

## Cerințe de Sistem

| Cerinta | Descriere |
| --- | --- |
| Sistem de Operare | RockyLinux min. 9 / RHEL min. 9 / CentOS min. 9 / Ubuntu min. 22.04 sau alt tip/versiune ce suporta versiunea minima Docker |
| Docker Engine | Versiunea minima: **27.5.1** |
| Pachete necesare | `zip`, `git`, `jq` |
| Parametrii Tehnici | CPU (AMD64/ARM64 min. 6 Core-uri / 3000 MHz), RAM 16 GB, Disk Storage: min. 300 GB, Port 8443/TCP & 8443/UDP |
| Experienta | Minima: System Administrator |

---

## Sumele de Control (Checksums) SHA-256

| Arhitectură  | SHA-256                                                            |
| ------------ | ------------------------------------------------------------------ |
| LINUX/AMD64  | `8833dbb9358d8750e61502d19efe1dae2ea45b4a75052441e4dec07db24ae7f0` |
| LINUX/ARM64  | `04c645cccf31f79aeab30bf468faa7016a3850ffd2e79d2b8b2884e88753be1a` |

---

## Pregătirea Sistemului de Operare

OS-ul poate fi lansat prin mai multe modalități:

- Instalând sistemul operațional Linux propriu-zis pe hardware.
- Rulând un **WSL** (Windows Subsystem for Linux) cum ar fi Ubuntu sau RockyLinux în cadrul sistemului Windows (îl puteți instala de pe Microsoft Store).
- Virtualizând sistemul Linux în cadrul unui hypervizor.

---

## Pașii de Instalare și Lansare

### 1. Instalare Docker Engine

Instalați Docker Engine de pe site-ul oficial (versiunea minimă: **27.5.1**):

> [Instalare Docker Engine](https://docs.docker.com/engine/install/)

### 2. Activare AutoStart + Reboot

După instalare, este recomandat să activați AutoStart-ul și să faceți un reboot la OS pentru a fi aplicate regulile Firewall (iptables) corect.

```sh
systemctl enable docker --now
```

### 3. Verificare Docker

După reboot, asigurați-vă că serviciul Docker funcționează corect:

```sh
systemctl status docker
```

### 4. Instalare instrumente necesare

**RockyLinux / RHEL / AlmaLinux / CentOS / Fedora:**

```sh
dnf install git zip jq -y
```

sau

```sh
yum install git zip jq -y
```

**Ubuntu:**

```sh
apt update && apt install git zip jq -y
```

### 5. Clonare proiect

Clonați proiectul de pe GitHub sau îl puteți descărca accesând același link prin Browser:

```sh
git clone --depth 1 -b v1.2 https://github.com/efiscal/ecc-ps-acps.git ecc-sp
```

### 6. Accesare folder

```sh
cd ecc-sp
```

### 7. Comenzi disponibile

Aflându-vă în cadrul folderului clonat, puteți executa următoarele comenzi:

| Acțiune                                        | Comandă                 |
| ---------------------------------------------- | ----------------------- |
| Creare și lansare ECC (background)             | `./bin/start.sh`        |
| Oprire ECC (fără eliminarea resurselor)        | `./bin/stop.sh`         |
| Restartare ECC (fără eliminarea resurselor)    | `./bin/restart.sh`      |
| Distrugere completă a resurselor ECC           | `./bin/destroy.sh`      |
| Distrugere completă ECC + volume cu informații | `./bin/destroy-data.sh` |
| Backup ECC (date + configurație)               | `./bin/backup.sh`       |
| Restaurare ECC dintr-un backup                 | `./bin/restore.sh`      |
| Verificare actualizări (nu schimbă nimic)      | `sudo ./bin/update.sh`  |
| Actualizare ECC (backup, mentenanță, rollback) | `sudo ./bin/update.sh apply` |
| Actualizarea doar a acestui pachet (GitHub)    | `./bin/git-update.sh`   |
| Diagnostic: de ce nu pornește ECC              | `sudo ./bin/diag.sh`    |
| ECC Manager: starea și aceste comenzi într-un meniu | `sudo ./bin/manager.sh` |
| Limba mesajelor (EN, RO, RU, UK)               | `./bin/lang.sh`         |
| Generare checksum SHA-256                      | `./bin/checksum.sh`     |

#### 7.1. Limba mesajelor

Scripturile scriu implicit în **engleză** și mai știu româna (`ro`), rusa (`ru`) și ucraineana (`uk`).

| Acțiune                                                    | Comandă                          |
| ---------------------------------------------------------- | -------------------------------- |
| Limba de acum și de unde vine                              | `./bin/lang.sh`                  |
| Alegerea limbii pentru acest folder (salvată în `.ecc-lang`) | `sudo ./bin/lang.sh ro`        |
| Înapoi la engleză (șterge `.ecc-lang`)                     | `sudo ./bin/lang.sh --reset`     |
| Altă limbă doar pentru o comandă                           | `sudo ./bin/update.sh --lang ru` |

Limba se ia, în ordine: din opțiunea `--lang`, din variabila de mediu `ECC_LANG`, din fișierul `.ecc-lang` din folderul proiectului; altfel engleza. `./bin/git-update.sh` păstrează `.ecc-lang`. Istoricul din `.ecc-update/history.log` rămâne mereu în engleză, ca să îl poată citi suportul.

#### 7.2. Ce vedeți cât timp lucrează o comandă

- Fiecare linie începe cu ora locală a serverului, `[HH:MM:SS]`.
- Un pas care durează arată o linie vie: un indicator care se rotește, ce se face și secundele scurse (`⠼ ... 0:04`). Când pasul se termină, linia devine rezultatul lui, cu timpul în care s-a făcut.
- La `backup`, `restore`, `update.sh apply` și `rollback`, fiecare pas se încheie cu «Pasul a durat …», iar la final un tabel arată durata fiecărui pas și totalul.
- Fără terminal (cron, ieșire redirecționată într-un fișier) nu apare linia vie: fiecare pas se scrie pe o linie simplă, ca log-ul să rămână ușor de citit.

```text
[15:57:11] ==> 6. Backup (ECC intră în mentenanță și se oprește)
[15:57:14]   ✔ Volumele sunt măsurate (2 s).
[15:57:27]   ✔ ECC a intrat în mentenanță (cheia din Redis): cererile noi primesc 503 (3 s).
[15:57:31]   ⠼ Opresc baza de date (CockroachDB își închide fișierele)... 0:04
...
[15:59:47] ==> Durate
           1. Starea de acum, pentru rollback                 13 s
           3. Versiunea ECC                                   3 s
           4. Imaginile noi (ECC rulează în continuare)       13 s
           5. Ce se schimbă                                   0 s
           6. Backup (ECC intră în mentenanță și se oprește)  56 s
           7. Pornesc versiunea nouă (în mentenanță)          1 min 02 s
           8. Ieșirea din mentenanță                          38 s
           Total                                              3 min 06 s
```

#### 7.3. ECC Manager: totul pe un singur ecran

`sudo ./bin/manager.sh` deschide **ECC Manager**, un meniu în terminal: sus starea ECC (versiunea, serviciile, API-ul, mentenanța, ultimul backup, spațiul liber pe disc), în stânga comenzile din tabelul de mai sus, iar în dreapta serviciile, jurnalele lor, backup-urile și istoricul operațiilor.

```sh
sudo ./bin/manager.sh             # meniul
sudo ./bin/manager.sh status      # starea o singură dată, ca text (cod de ieșire 0: toate serviciile rulează)
./bin/manager.sh help             # ajutorul (nu descarcă și nu modifică nimic)
```

- Scriptul descarcă instrumentul `ecc-manager` din registry-ul setat în `.env` (`REGISTRY_DOMAIN`) și îl instalează ca `/usr/local/bin/ecc-manager`; la fiecare pornire ia versiunea cea mai nouă (`--no-pull` îl rulează pe cel instalat).
- Taste: `↑ ↓` alegeți, `Enter` rulează sau deschide, `Tab` trece între meniu și listă, `Esc` înapoi, `r` citește din nou starea, `L` schimbă limba, `?` arată toate tastele, `q` ieșire.
- Singur doar citește. Fiecare comandă rulează scriptul acestui pachet în terminal, cu întrebările lui; la final, `Enter` vă aduce înapoi în meniu. Comenzile care opresc sau modifică ECC cer întâi o confirmare, iar ștergerea datelor cere numele proiectului.
- Vorbește limba scripturilor (7.1).
- Lucrează cu ECC-ul din folderul lui; cu mai multe ECC-uri pe un server, vedeți [Mai multe ECC-uri pe un server](#mai-multe-ecc-uri-pe-un-server).

### 8. Instalare licență

După lansarea sistemului pentru prima dată folosind `./bin/start.sh`, este nevoie de instalat licența care v-a fost emisă de către **Fiscal Partner**. Aveți licența pe disk-ul local, apoi încărcați-o prin Browser:

```text
https://127.0.0.1:8443
```

### 9. Backup și restaurare

Scripturile `./bin/backup.sh` și `./bin/restore.sh` salvează și restaurează volumele Docker cu datele sistemului (`app` și `db`), împreună cu configurația (`docker-compose.yml`, `.env` și folderul `docker/`).

> **Atenție:** ECC este oprit pe durata backup-ului și a restaurării volumelor, pentru ca baza de date să fie salvată într-o stare consistentă, și este repornit automat la final. Înainte de oprire, ECC intră în **mentenanță**: cererile noi primesc răspunsul 503 („reveniți mai târziu”), iar serviciile de fundal (bonurile către SFS, SMS, e-mail) termină ce au în lucru, ca nimic să nu fie întrerupt la jumătate. După pornire, ECC iese din mentenanță doar după ce serviciile lui au trecut verificările. Planificați aceste operațiuni în afara orelor de lucru.

Scripturile folosesc imaginea Docker `alpine`, care este descărcată automat de pe Docker Hub la prima rulare.

#### 9.1. Backup

```sh
./bin/backup.sh
```

Implicit, backup-ul este salvat în folderul `./backups` din proiect. Pentru a-l salva în alt loc (de exemplu, pe un disc extern), folosiți opțiunea `-d` / `--dir` sau variabila `BACKUP_DIR`. Căile relative sunt calculate față de folderul proiectului.

```sh
./bin/backup.sh -d /mnt/backup/ecc
```

sau

```sh
BACKUP_DIR=/mnt/backup/ecc ./bin/backup.sh
```

Ce face scriptul:

1. Verifică dacă există suficient spațiu liber pe disc. Dacă nu există, se oprește **înainte** de a opri ECC.
2. Salvează configurația curentă: `docker-compose.yml`, `.env`, folderul `docker/` și versiunile imaginilor care rulează.
3. Pune ECC în mentenanță și așteaptă ca serviciile de fundal să termine ce au în lucru.
4. Oprește ECC (de obicei 10–20 s: baza de date este oprită curat, își închide fișierele), arhivează volumele `app` și `db` în fișiere `.tar.gz` și verifică integritatea fiecărei arhive.
5. Pornește din nou ECC, încă în mentenanță, îl verifică, apoi îl scoate din mentenanță. Dacă apare o eroare după oprire, încearcă să îl repornească automat.

Fiecare backup este salvat într-un subfolder separat, denumit după data și ora la care a fost făcut (`AAAALLZZ-HHMMSS`):

```text
backups/
└── 20261009-143000/
    ├── app-20261009-143000.tar.gz
    ├── db-20261009-143000.tar.gz
    └── config/
        ├── docker-compose.yml
        ├── .env
        ├── docker/
        ├── containers-20261009-143000.json
        ├── compose-config-20261009-143000.json
        ├── ecc-info.env
        └── images.tsv
```

`ecc-info.env` păstrează versiunea ECC care a făcut backup-ul, iar `images.tsv` imaginea fiecărui serviciu: restaurarea le compară cu versiunea instalată acum.

Backup-urile vechi nu sunt șterse automat. Eliminați manual subfolderele de care nu mai aveți nevoie.

> **Securitate:** backup-ul conține toate datele sistemului și fișierul `.env`. Păstrați-l într-o locație sigură, cu acces restricționat.

#### 9.2. Restaurare

```sh
./bin/restore.sh
```

Fără argumente, scriptul afișează backup-urile disponibile (cel mai recent primul) și vă cere să alegeți unul. Puteți indica direct backup-ul dorit și, opțional, folderul în care se află:

```sh
./bin/restore.sh 20261009-143000
```

```sh
./bin/restore.sh -d /mnt/backup/ecc 20261009-143000
```

Restaurarea este interactivă:

1. Scriptul cere confirmare separat pentru fiecare element: volumul `app`, volumul `db`, `docker-compose.yml`, `.env` și folderul `docker/`. Implicit răspunsul este **NU**; tastați `d` (sau `y`) pentru a restaura elementul respectiv.
2. Arhivele selectate sunt verificate înainte de orice modificare. Dacă o arhivă este coruptă, restaurarea se oprește fără a modifica nimic. Dacă backup-ul a fost făcut de o versiune ECC mai nouă decât cea instalată, scriptul vă avertizează și cere confirmare.
3. Scriptul propune un backup al stării curente înainte de restaurare (implicit **DA**, apăsați `Enter`). Vă recomandăm să îl acceptați: dacă ați ales un backup greșit, puteți reveni la starea anterioară.
4. Pentru volume: ECC intră în mentenanță și este oprit, conținutul volumului este **înlocuit complet** cu cel din backup, apoi ECC este pornit în mentenanță, verificat și scos din mentenanță. ECC rămâne în mentenanță de la backup-ul de siguranță până la final, așa că nu se pierde nicio cerere între ele.
5. Pentru fișierele de configurare: versiunea curentă este păstrată alături, cu sufixul `.bak-<backup>` (de exemplu `.env.bak-20261009-143000`), înainte de a fi suprascrisă.

Toate întrebările sunt puse înainte de prima modificare.

Dacă ați restaurat fișiere de configurare, containerele care rulează folosesc încă vechea configurație. Aplicați configurația restaurată în siguranță (backup, mentenanță, verificări, rollback la eroare) cu:

```sh
sudo ./bin/update.sh apply
```

> Această comandă poate recrea containerele cu versiunile de imagini din configurația restaurată.

Pentru lista completă de opțiuni:

```sh
./bin/backup.sh --help
./bin/restore.sh --help
```

### 10. Diagnostic: de ce nu pornește ECC

Dacă ECC nu pornește (`core-prepare` stă pe «Waiting» sau repornește întruna, iar serviciile rămân «Created»), rulați din folderul proiectului:

```sh
git pull
sudo ./bin/diag.sh
```

Scriptul descarcă instrumentul `ecc-diag` din registry-ul din `.env` (`REGISTRY_DOMAIN`), îl copiază în `/usr/local/bin/ecc-diag` și verifică ECC-ul din acest folder: containerele, `core-prepare`, Redis, baza de date, discul, memoria, ceasul și rețeaua. La final afișează verdictul: de ce stă `core-prepare` și ce trebuie făcut.

> Instrumentul doar citește: nu pornește, nu oprește și nu modifică nimic din ECC.

| Acțiune                                                         | Comandă                        |
| --------------------------------------------------------------- | ------------------------------ |
| Verificare și verdict (câteva secunde)                          | `sudo ./bin/diag.sh`           |
| Urmărirea pornirii, live, până la final (Ctrl+C oprește doar urmărirea) | `sudo ./bin/diag.sh watch`     |
| Raport complet pentru suport, într-un fișier                    | `sudo ./bin/diag.sh report`    |
| Fără descărcare, cu instrumentul deja instalat                  | `sudo ./bin/diag.sh --no-pull` |
| Alt ECC de pe acest server, după nume ([mai multe ECC-uri](#mai-multe-ecc-uri-pe-un-server)) | `sudo ./bin/diag.sh -p NUME` |
| Ajutor (nu descarcă și nu modifică nimic)                       | `./bin/diag.sh help`           |

Tot ce afișează `diag.sh` se salvează și într-un fișier, `/tmp/ecc-diag-<server>-<data-ora>.log`, ca să îl puteți deschide și copia după nevoie (de exemplu `less /tmp/ecc-diag-…log`, cu `sudo` dacă e nevoie). Calea exactă apare la final, împreună cu cât a durat diagnosticul.

Raportul (`ecc-diag-<server>-<data>.txt`, în folderul în care rulați comanda) și fișierul din `/tmp` nu conțin parole; trimiteți-le la support@fiscalpartner.md.

### 11. Actualizarea ECC

Prima dată, dacă folderul nu are încă `bin/update.sh`, aduceți scripturile noi cu:

```sh
git pull
```

Apoi, din folderul proiectului:

```sh
sudo ./bin/update.sh
```

Fără alte argumente, scriptul **doar verifică** și nu schimbă nimic: arată versiunea ECC care rulează și ultima disponibilă în registry, fiecare imagine (`proxy`, `db`, `kv`), dacă pachetul de pe GitHub are ceva nou, starea serviciilor, mentenanța, ultimul backup și spațiul liber. La final spune dacă există o actualizare.

Actualizarea propriu-zisă:

```sh
sudo ./bin/update.sh apply
```

Ce face, în ordine:

1. Salvează starea de acum (configurația și imaginea fiecărui serviciu) în `.ecc-update/updates/<data-ora>/` și păstrează imaginile care rulează, pentru o eventuală revenire.
2. Dacă pachetul de pe GitHub are ceva nou, vi-l arată și îl aduce (`./bin/git-update.sh`), apoi continuă cu versiunea nouă a scripturilor.
3. Alege versiunea ECC (vedeți mai jos, «Linia ECC»): implicit rămâne în linia de acum; la o linie nouă vă întreabă.
4. Descarcă imaginile noi cât timp ECC încă rulează. Dacă nu s-a schimbat nimic, se oprește aici, fără să oprească ECC.
5. Vă arată ce se schimbă (de exemplu `ECC 1.2.59 → 1.2.71`) și vă propune un backup (implicit **DA**).
6. Face backup-ul: ECC intră în mentenanță, serviciile de fundal termină ce au în lucru, ECC este oprit, volumele sunt arhivate și verificate.
7. Pornește versiunea nouă în mentenanță: baza de date, migrarea ei (`core-prepare`), apoi serviciile, și le verifică.
8. Vă întreabă dacă scoate ECC din mentenanță, apoi verifică din nou: API-ul răspunde, inclusiv prin proxy, și niciun serviciu nu repornește.

La final arată cât timp ECC nu a primit cereri, durata fiecărui pas și totalul (secțiunea [7.2](#72-ce-vedeți-cât-timp-lucrează-o-comandă)).

Dacă un pas eșuează după oprirea ECC, scriptul lasă ECC în mentenanță, vă arată ce a eșuat și vă propune revenirea la versiunea de dinainte: imaginile vechi, configurația veche și datele din backup. Cât timp ECC a stat în mentenanță de la backup, nu a primit nicio cerere, deci revenirea nu pierde nimic.

> **Actualizarea de la un pachet mai vechi:** până la această versiune mesajele erau în română; de acum sunt implicit în engleză. Actualizarea începută în română se termină în română și vă amintește la final; ca să rămână româna: `sudo ./bin/lang.sh ro`.

#### Linia ECC: v1.1, v1.2, ...

Versiunea pe care o rulează ECC este eticheta din `.env`, de exemplu `CORE_VERSION=efiscal/md/sp:v1.1`. `v1.1` înseamnă linia 1.1: ECC primește versiunile ei noi (1.1.x). O etichetă ca `v1.1.296` fixează o singură versiune.

- `sudo ./bin/update.sh` arată linia de acum, ultima versiune din ea și dacă există o linie nouă.
- `sudo ./bin/update.sh apply` actualizează implicit **doar în linia de acum** (de exemplu de la 1.1.250 la 1.1.296). Dacă există o linie nouă (de exemplu 1.2), vă întreabă dacă treceți la ea; implicit răspunsul este **NU**. Cu `--yes` linia nu se schimbă niciodată.
- Pentru a trece direct la o linie nouă: `sudo ./bin/update.sh apply --to v1.2`.
- Trecerea la o linie nouă migrează baza de date; înapoi se poate reveni doar din backup. Backup-ul îl face scriptul înainte, iar la o eroare vă propune revenirea, cu linia de dinainte în `.env`.

| Acțiune                                                       | Comandă                                   |
| ------------------------------------------------------------- | ----------------------------------------- |
| Verificare: versiunea de acum și ultima disponibilă           | `sudo ./bin/update.sh`                    |
| Actualizare cu backup, mentenanță, verificări și rollback     | `sudo ./bin/update.sh apply`              |
| Actualizare fără întrebări (răspunsurile implicite)           | `sudo ./bin/update.sh apply --yes`        |
| Trecerea la linia nouă, de exemplu 1.2                        | `sudo ./bin/update.sh apply --to v1.2`    |
| Revenire la starea de dinainte de ultima actualizare          | `sudo ./bin/update.sh rollback`           |
| Punerea ECC în mentenanță / scoaterea din mentenanță          | `sudo ./bin/update.sh maintenance on` / `off` |
| Starea mentenanței                                            | `sudo ./bin/update.sh maintenance status` |
| Ultimele operații (backup, restaurare, actualizare)           | `./bin/update.sh history`                 |
| Ajutor și toate opțiunile                                     | `./bin/update.sh help`                    |

Câteva lucruri bune de știut:

- La `rollback`, datele din backup sunt restaurate doar dacă răspundeți **DA**. După o actualizare reușită, ECC a primit între timp cereri noi, pe care restaurarea le-ar pierde, așa că implicit răspunsul este **NU**.
- Pentru revenire sunt păstrate imaginile ultimelor 3 actualizări. Backup-urile nu sunt șterse niciodată automat.
- `./bin/git-update.sh` actualizează doar acest pachet (scripturile, `docker-compose.yml`, `.env`, `docker/`) și păstrează modificările făcute local. Cheile din `.env` schimbate de dvs. rămân ale dvs.; dacă aceeași cheie sau aceleași linii au fost schimbate și pe GitHub, vă întreabă. `./bin/git-update.sh --check` doar arată ce e nou.
- Fiecare operație se notează în `.ecc-update/history.log` (în engleză).

### 12. Informații suplimentare

Pentru mai multe detalii, citiți **manualul oficial de instalare și exploatare**: [docs/ECC-SP-v1.2-Manual-RO.pdf](docs/ECC-SP-v1.2-Manual-RO.pdf). Ediția cea mai nouă vine odată cu acest pachet, prin `git pull` sau `./bin/git-update.sh`; data ei e pe copertă.

## Rețea și porturi (securitate)

- ECC se accesează pe portul **8443** (HTTPS) al serverului: pe server, la https://127.0.0.1:8443, iar de la casele de marcat (POS) din rețea, la `https://<adresa serverului>:8443`.
- Ca să ajungă casele de marcat la el, `docker-compose.yml` publică proxy-ul **pe toate adresele serverului** (`"8443:443"`), intenționat. ECC nu publică niciun alt port.
- Docker își scrie propriile reguli de firewall pentru un port publicat, așa că `ufw` și `firewalld` de pe server **nu îl închid**. Lăsați portul 8443 accesibil doar din rețeaua caselor de marcat:
  - nu redirecționați niciodată portul 8443 din internet spre acest server (în router);
  - pe un server cu mai multe rețele (o adresă publică, un VPN), publicați portul doar pe adresa lui din rețeaua caselor de marcat, de exemplu `"192.168.1.10:8443:443"` în `docker-compose.yml`, apoi rulați `sudo ./bin/restart.sh`; `./bin/git-update.sh` păstrează această modificare locală la următoarele actualizări;
  - un firewall în fața serverului (routerul) poate permite portul 8443 doar din acea rețea.

## Mai multe ECC-uri pe un server

Fiecare script al acestui pachet lucrează cu ECC-ul din folderul lui. Docker însă deosebește ECC-urile după **nume** (proiectul compose), nu după folder, iar fiecare copie a acestui pachet se numește `ecc-sp`. De aceea două foldere lăsate cum vin sunt **un singur ECC** pentru docker: aceleași containere, aceleași date (volumele `ecc-sp_db` și `ecc-sp_app`) și același port 8443. Pornirea ECC din al doilea folder preia containerele primului, cu configurația celui de-al doilea, pe aceleași date.

Un al doilea ECC pe același server are nevoie de resurse proprii ([Cerințele de sistem](#cerințe-de-sistem), pentru fiecare ECC) și, **înainte de prima pornire**, în folderul lui:

1. **Un nume propriu.** Clonați pachetul în alt folder și adăugați numele în `.env`-ul lui:

   ```sh
   git clone --depth 1 -b v1.2 https://github.com/efiscal/ecc-ps-acps.git ecc-sp-2
   cd ecc-sp-2
   echo 'COMPOSE_PROJECT_NAME=ecc-sp-2' >> .env
   docker compose config --format json | jq -r .name    # trebuie să afișeze: ecc-sp-2
   ```

   Numele poate conține litere mici, cifre, `-` și `_`. Scripturile, ECC Manager și `diag.sh` îl iau de acolo: containerele acestui ECC sunt `ecc-sp-2-…`, volumele lui `ecc-sp-2_db` și `ecc-sp-2_app`, iar backup-urile lui cuprind doar acest ECC. `./bin/git-update.sh` îmbină `.env` cheie cu cheie, așa că rândul rămâne la fiecare actualizare.
2. **Un port propriu.** În `docker-compose.yml`-ul lui, rândul proxy-ului `- "8443:443"` devine, de exemplu, `- "8444:443"`. Casele lui de marcat folosesc atunci `https://<adresa serverului>:8444`, iar sfaturile secțiunii de mai sus se aplică și acestui port. `./bin/git-update.sh` păstrează această modificare; dacă o versiune nouă schimbă același rând, vă întreabă.

Apoi porniți-l cu `./bin/start.sh` și instalați-i licența (secțiunea [8](#8-instalare-licență)) la https://127.0.0.1:8444.

- `sudo ./bin/manager.sh` spune sus, și în confirmarea fiecărei comenzi, când containerele ECC-ului lui au fost pornite din alt folder: cele două foldere sunt atunci un singur ECC pentru docker.
- `sudo ./bin/diag.sh` verifică ECC-ul din folderul lui; `sudo ./bin/diag.sh -p ecc-sp-2` verifică altul, după nume.
- `docker compose ls` arată ECC-urile care rulează pe server, fiecare cu folderul lui.
- Nu redenumiți un ECC care are deja date: sub un nume nou, docker creează volume noi, goale, iar datele rămân în volumele cu numele vechi. ECC-ul care rulează deja își păstrează numele `ecc-sp`; numele nou îl primește cel nou.
