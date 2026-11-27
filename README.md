# veeam-linux-menu

Script cu meniu pentru **Veeam Agent for Linux (Free)** pe Ubuntu/Debian: instalare, backup complet (bare-metal) si upload optional pe FTP.

## Pornire rapida

```bash
wget -O veeam-menu.sh https://raw.githubusercontent.com/zaiclopz/veeam-linux-menu/main/veeam-menu.sh
sudo bash veeam-menu.sh
```

## Meniu

1. Instaleaza / verifica Veeam (alege automat `veeamsnap` pentru kernel < 5.10 sau `blksnap` pentru >= 5.10)
2. Numele backup-ului (job + folder pe FTP)
3. Destinatia: folder pe alt disc, volum LVM temporar, SMB sau NFS
4. FTP (optional): host, port, user, folder; parola se cere la rulare
5. Porneste backup complet
6. Urca ultimul backup pe FTP (reluare la intrerupere + verificare marimi)
7. Status / sesiuni / log
8. Curatenie: sterge job, repository, demonteaza, sterge LV temporar

## Note

- Veeam nu scrie direct pe FTP: backup-ul se face local (sau pe un LV temporar) si apoi se urca cu `curl`.
- Destinatia nu poate fi pe `/`, `/boot`, `/var` etc.; volumul destinatie e exclus automat din backup.
- Pe SMB/NFS se salveaza tot calculatorul (`--backupallsystem`).
- Parolele nu se salveaza; setarile sunt in `/etc/veeam-menu.conf`.
- Pentru restaurare bare-metal descarca ISO-ul **Veeam Recovery Media** de pe veeam.com.
