# lineage-update-9pro

Script bash per macOS che aggiorna **LineageOS** (e, quando serve, le **MindTheGapps**) su un **OnePlus 9 Pro** (`lemonadep`), dal controllo del telefono fino alla verifica finale.

> ⚠️ **Progetto non ufficiale**, non affiliato a LineageOS né a MindTheGapps. Flashare una ROM comporta sempre dei rischi: fai un backup e usalo a tuo rischio.

## Cosa fa

1. Controlla gli strumenti sul Mac: `adb`, `curl`, `jq`, `shasum`.
2. Legge dal telefono codename, versione LineageOS, versione Android, patch di sicurezza, presenza delle GApps e livello della batteria.
3. Cerca l'ultima build ufficiale sull'API di LineageOS (`download.lineageos.org`).
4. Capisce se l'aggiornamento è **minore** (stessa major) o un **salto di versione major** (es. 23 → 24).
5. Nei salti major, se le GApps sono installate, cerca le **MindTheGapps** per la nuova versione di Android su GitHub.
6. Scarica i file, con ripresa se il download si interrompe, e ne verifica lo **SHA-256**. Non flasha niente che non superi la verifica.
7. Esegue il sideload della ROM e, se servono, delle GApps.
8. A telefono riavviato verifica che la versione installata sia quella attesa e che i Google Play Services siano presenti.

Quando serve un'azione sul telefono (Reboot to recovery, Apply from ADB, conferma della firma delle GApps), lo script mostra un messaggio **📱 SUL TELEFONO** e aspetta che il telefono cambi stato.

## Requisiti

- macOS. Lo script è compatibile con il bash 3.2 di sistema.
- **Android Platform-Tools** (`adb`) nel `PATH`.
- **jq**: incluso in macOS 15 e successivi. Sulle versioni precedenti, scarica il binario da [jqlang/jq](https://github.com/jqlang/jq/releases).
- OnePlus 9 Pro con una **build ufficiale** di LineageOS (`NIGHTLY`), **Debug USB** attivo e Mac autorizzato.
- Lineage Recovery installata.

## Installazione

```bash
git clone https://github.com/redsolo78/lineage-update-9pro.git
cd lineage-update-9pro
chmod +x lineage-update-9pro.sh
```

## Uso

Con il telefono avviato nel sistema e collegato via USB:

```bash
./lineage-update-9pro.sh --dry-run   # controlli, download e verifica, senza flashare
./lineage-update-9pro.sh             # aggiornamento vero e proprio
```

La prima volta conviene sempre partire con `--dry-run`.

### Opzioni

| Opzione | Effetto |
|---|---|
| `--dry-run` | Si ferma dopo download e verifica, non tocca il telefono |
| `--yes` | Non chiede conferme sul Mac (le azioni sul telefono restano) |
| `--force` | Procede anche se sei già all'ultima build o la batteria è sotto il 50% |
| `--gapps` | Flasha le GApps anche in un aggiornamento minore |
| `--no-gapps` | Non flasha le GApps (sconsigliato in un salto major se le hai) |
| `--workdir DIR` | Cartella dei download (default `~/Downloads/lineage-lemonadep`) |
| `-h`, `--help` | Mostra l'aiuto |

## Comportamento con le GApps

| Situazione | Cosa fa lo script |
|---|---|
| Salto major, GApps installate | Scarica e installa le MindTheGapps per la nuova versione di Android |
| Aggiornamento minore, GApps installate | Non le reinstalla: restano quelle attuali |
| GApps mai installate | Non le aggiunge, perché servirebbe un factory reset |

## Sicurezza

Lo script si ferma se:

- il telefono non è un `lemonadep`;
- la build installata non è ufficiale;
- la build disponibile è più vecchia (downgrade);
- uno SHA-256 non corrisponde o manca;
- la batteria è sotto il 50% (a meno di `--force`);
- c'è più di un dispositivo USB collegato.

Non esegue mai factory reset né formattazioni. Durante l'esecuzione tiene sveglio il Mac con `caffeinate`. Salva un log completo nella cartella dei download.

## Limiti noti

- **Firmware**: lo script non verifica la versione del firmware OxygenOS. Prima di un salto major controlla la [pagina del dispositivo sul wiki LineageOS](https://wiki.lineageos.org/devices/lemonadep/).
- **Errore al 47%**: a volte `adb sideload` si ferma al 47% con `failed to read command: Success` anche se l'installazione è riuscita. Lo script lo riconosce e ti chiede di confermare guardando lo schermo del telefono.
- **Schermo nero**: su alcune recovery lo schermo resta nero in modalità sideload. È un bug noto: aspetta.
- **Altri dispositivi**: lo script funziona solo per `lemonadep`.

## Licenza

[MIT](LICENSE)
