# Odoo Docker Backup to Google Drive (`pg_dump` + `rclone` + `cron`)

Toolkit backup otomatis untuk **database PostgreSQL** (`pg_dump -Fc`) dan **filestore Odoo** pada environment **Docker Compose** menuju **Google Drive** menggunakan `rclone`.

Dilengkapi **5 mode backup (`BACKUP_MODE` `A`–`E`)**, jadwal otomatis harian via `cron`, retensi otomatis di lokal maupun Google Drive, *file locking* (`flock`) agar job tidak bertumpuk, validasi dump via `pg_restore --list`, notifikasi Telegram opsional, serta mode **backup instan**.

---

## Fitur Utama & Prasyarat

| Komponen | Keterangan |
| :--- | :--- |
| **Fitur Utama** | - Dump PostgreSQL terkompresi (`pg_dump -Fc --no-owner`) + validasi integritas `pg_restore --list`.<br>- 5 pilihan mode backup (`A`–`E`) yang dapat dipilih dari `backup.env` atau flag `--mode`.<br>- Retensi otomatis lokal & Google Drive (`RETENTION_DAYS`, default `5` hari).<br>- Backup instan kapan saja (`--now`, `--db-only`, `--dry-run`).<br>- Installer `cron` idempoten (`./install-cron.sh`). |
| **Prasyarat Sistem** | - `docker` (container PostgreSQL dan/atau Odoo sedang berjalan).<br>- `rclone` (disarankan v1.60+ / terbaru).<br>- `cron` / `crontab`.<br>- `zip` atau `python3` (untuk Mode `A` `full_zip`).<br>- `tar` GNU (untuk Mode `B` dan `D` `--listed-incremental`).<br>- `restic` (khusus Mode `E` `restic`). |

---

## Langkah 1 — Clone Repo & Siapkan `backup.env`

| Tahapan | Perintah / Penjelasan |
| :--- | :--- |
| **1. Clone repository** | `git clone https://github.com/evosasori/backup_gd_rsync.git && cd backup_gd_rsync` |
| **2. Beri izin eksekusi** | `chmod +x odoo-backup.sh install-cron.sh` |
| **3. Salin template env** | `cp example.env backup.env` *(file `*.env` selain `example.env` otomatis di-ignore oleh `.gitignore` agar kredensial & config server tidak ikut ter-commit).* |

---

## Langkah 2 — Buat OAuth Client ID & Secret di Google Cloud Console

Pada `rclone` versi terbaru, *shared `client_id`* bawaan sudah dipensiunkan sehingga Anda perlu membuat **OAuth Client ID** sendiri (gratis, tidak memerlukan kartu kredit):

| Tahapan | Langkah di Google Cloud Console |
| :--- | :--- |
| **1. Buat Project** | Buka [Google Cloud Console](https://console.cloud.google.com/), pilih atau buat project baru (mis. `odoo-backup-rclone`). |
| **2. Aktifkan Google Drive API** | Masuk **APIs & Services -> Library**, cari **Google Drive API**, lalu klik **Enable**. |
| **3. Setup OAuth Consent Screen** | Masuk **Google Auth Platform / OAuth consent screen**, pilih **External**, isi App name (mis. `Odoo Backup`) dan email kontak Anda, lalu simpan. |
| **4. Tambahkan Test User *(Wajib)*** | Masuk menu **Audience -> Test users -> + Add users**, lalu masukkan **alamat email Google Anda** yang akan dipakai menyimpan backup. *(Jika terlewat, login OAuth akan ditolak dengan error `403 access_denied`).* |
| **5. Buat Desktop App Client** | Masuk **Clients / Credentials -> Create OAuth client**, pilih Application type **Desktop app**, beri nama `rclone`, lalu simpan **Client ID** dan **Client Secret** yang muncul. |
| **6. Publish App *(Wajib)*** | Selama status OAuth masih *Testing*, refresh token Google **otomatis expired tiap 7 hari**. Agar permanen:<br>1. Masuk menu **Branding**, isi *Application home page* & *Privacy policy link* (mis. URL repo GitHub Anda), dan pada **Authorized domains** isi nama domainnya saja tanpa `https://` (mis. `github.com`), lalu klik **Save**.<br>2. Masuk menu **Audience**, klik **Publish app** -> **Confirm** *(100% gratis; jika muncul **Verification Center**, abaikan saja karena untuk pemakaian sendiri/internal)*. |

---

## Langkah 3 — Konfigurasi `rclone`

| Skenario Mesin | Langkah Konfigurasi `rclone config` |
| :--- | :--- |
| **Laptop / Mesin dengan Browser** | Jalankan `rclone config` -> `n` (New remote) -> nama remote (mis. `gdrive`) -> pilih `drive` (Google Drive) -> masukkan `client_id` & `client_secret` -> `scope` pilih `1` -> `service_account_file` tekan `Enter` -> `Edit advanced config?` jawab `n` -> `Use web browser to automatically authenticate?` jawab **`y`** -> login & klik Allow di browser -> `Shared Drive?` jawab `n` -> `Keep remote?` jawab `y` -> `q` untuk keluar. |
| **Server Produksi Headless (Tanpa Browser)** | 1. Di laptop yang punya browser, jalankan `rclone authorize "drive" "<client_id>" "<client_secret>"` lalu login Google dan salin token JSON hasilnya.<br>2. Di server, jalankan `rclone config` seperti di atas, namun saat `Use web browser to automatically authenticate?` jawab **`n`**, lalu paste token JSON dari laptop. |
| **Verifikasi Koneksi** | Jalankan `rclone lsd gdrive:` (ganti `gdrive:` sesuai nama remote Anda) dan pastikan daftar folder Drive tampil tanpa error. *(Jika sebelumnya sudah terlanjur login saat OAuth masih berstatus Testing, jalankan `rclone config reconnect gdrive:` sekali setelah **Publish app** agar token tidak expired setelah 7 hari).* |

---

## Langkah 4 — Konfigurasi `backup.env` & Pilihan `BACKUP_MODE`

Edit `backup.env` (`nano backup.env`) dan sesuaikan `DB_CONTAINER`, `DB_USER`, `DB_NAME`, `FILESTORE_MODE`, `FILESTORE_PATH`, `RCLONE_REMOTE`, `RETENTION_DAYS`, `DRIVE_PERMANENT_DELETE` (`true` = hapus permanen / bypass Trash Google Drive agar kuota langsung lega; `false` = pindah ke Trash 30 hari), dan `CRON_SCHEDULE`.

| `BACKUP_MODE` | Struktur di Google Drive & Karakteristik |
| :--- | :--- |
| **`A` (`full_zip`)** | `full-zip/odoo_<db>_<ts>.zip`: 1 file ZIP berisi `db.dump` + seluruh `filestore/`. Paling simpel diunduh & di-restore. |
| **`B` (`full_folder`)** | `snapshots/<ts>/`: 1 folder per jadwal berisi `db_*.dump` dan `filestore_*.tar.gz` terpisah. |
| **`C` (`sql_latest_filestore`)** | `db/*.dump` (retensi N hari) + `filestore-latest/<db>/` (*append-only* `rclone copy` agar lampiran lama tetap aman saat restore SQL beberapa hari lalu). Wajib `FILESTORE_MODE="host_path"`. |
| **`D` (`sql_inc_archive`)** | `db/*.dump` + `filestore-inc/cycle_<id>/`: arsip `base.tar.gz` di awal siklus (`INC_BASE_CYCLE_DAYS=7`) diikuti arsip `inc.tar.gz` harian yang hanya membungkus file baru/berubah via `tar --listed-incremental`. Wajib `FILESTORE_MODE="host_path"`. |
| **`E` (`restic`)** | `restic-repo/`: incremental, deduplikasi, terenkripsi **AES-256** (aman dari pemindaian konten Drive), dan retensi `--keep-daily` otomatis. Wajib install `restic` & mengisi `RESTIC_PASSWORD`. |

---

## Langkah 5 — Uji Coba, Backup Instan & Pasang Cron

| Kebutuhan | Perintah |
| :--- | :--- |
| **1. Simulasi aman (`--dry-run`)** | `./odoo-backup.sh --dry-run` *(menjalankan `pg_dump` + cek remote tanpa upload/hapus di Google Drive).* |
| **2. Backup instan (sesuai `backup.env`)** | `./odoo-backup.sh --now` |
| **3. Backup instan dengan mode tertentu** | `./odoo-backup.sh --now --mode D` *(override `BACKUP_MODE` dari CLI, bisa `A`/`B`/`C`/`D`/`E`).* |
| **4. Backup instan database saja** | `./odoo-backup.sh --db-only` *(cepat, cocok sebelum upgrade modul/deploy).* |
| **5. Pakai file env tertentu** | `./odoo-backup.sh --now --config /etc/odoo/prod.env` |
| **6. Pasang jadwal cron otomatis** | `./install-cron.sh` *(memasang `CRON_SCHEDULE` dari `backup.env`, default `0 23 * * *` jam 23:00 setiap hari).* |
| **7. Hapus jadwal cron** | `./install-cron.sh --remove` |

---

## Langkah 6 — Cara Restore dari Google Drive

| Mode | Langkah Restore |
| :--- | :--- |
| **Persiapan DB (semua mode)** | Hentikan Odoo (`docker compose stop <service_odoo>`), buat database kosong target (`docker exec -i <db_container> psql -U odoo -d postgres -c "CREATE DATABASE <db_restore> OWNER odoo;"`), lalu restore dump dengan `docker exec -i <db_container> pg_restore -U odoo -d <db_restore> --no-owner --role=odoo < file.dump`. |
| **Mode `A` (`full_zip`)** | `unzip odoo_<db>_<ts>.zip`, jalankan `pg_restore` untuk `.dump`, lalu salin `filestore/<db>` ke folder filestore Odoo dan nyalakan ulang Odoo. |
| **Mode `B` (`full_folder`)** | Download isi `snapshots/<ts>/`, jalankan `pg_restore` untuk `.dump`, dan ekstrak `tar -xzf filestore_*.tar.gz -C /path/to/filestore`. |
| **Mode `C` (`sql_latest_filestore`)** | Download `.dump` tanggal target dari `db/`, jalankan `pg_restore`, lalu `rclone copy <remote>:.../filestore-latest/<db> /path/to/filestore/<db>`. |
| **Mode `D` (`sql_inc_archive`)** | Download `.dump` dari `db/` dan seluruh isi folder `filestore-inc/cycle_<id>/`, lalu ekstrak berurutan mulai dari `base` sampai `inc` terbaru:<br>`tar --listed-incremental=/dev/null -xzf filestore_*_base_*.tar.gz -C /path/to/filestore`<br>`tar --listed-incremental=/dev/null -xzf filestore_*_inc_*.tar.gz -C /path/to/filestore` |
| **Mode `E` (`restic`)** | `RESTIC_REPOSITORY=rclone:<remote>:.../restic-repo restic restore latest --target /tmp/restore`, lalu `pg_restore` file `.dump` dan salin folder filestore dari `/tmp/restore`. |
