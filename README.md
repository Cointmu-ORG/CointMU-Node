# CointMU-Node

Kit untuk membuat full node chain CointMU (Geth 1.10.26, network/chain ID 1912, genesis
`e878d2..dd36ac`) dengan satu perintah, plus pengelolaan identitas node (nodekey/enode).

## Isi

| Path | Fungsi |
|---|---|
| `bootnodes.example.txt` | Template (nilai palsu) untuk `bootnodes.txt`: daftar enode **publik** semua node + nama dan etherbase (komentar). `bootnodes.txt` adalah sumber `--bootnodes` dan `static-nodes.json`; file ini tidak di-commit. |
| `kit.env.example` | Template untuk `kit.env` (tidak di-commit): rentang IP yang boleh mengakses RPC publik (`CMU_RPC_ALLOW_CIDR`). |
| `genesis.json` | Genesis chain 1912 (sama dengan CointMU-APP `resources/genesis.json`). |
| `scripts/gen-nodekey.sh` | Membuat nodekey baru di folder rahasia, mencetak kunci publik/enode (bukan kuncinya). |
| `scripts/new-node.sh` | Membuat node: preflight, nodekey, `geth init`, start script, static-nodes, PM2. |
| `scripts/sync-peers.sh` | Memperbarui peer node yang sedang jalan **tanpa restart** (`static-nodes.json` + `admin.addPeer`). |
| `scripts/preflight.sh` | Cek host: versi geth, NTP, qemu-guest-agent, disk/LVM, port, pm2. Hanya membaca. |
| `devnet/` | PoS devnet (chain 19129) for UI/app testing only. See [devnet/README.md](devnet/README.md). |
| `mainnet/guard/` | Read-only guard on the four EIP system-contract keyless deployers on 1912 until the PoS migration freeze. See [mainnet/guard/README.md](mainnet/guard/README.md). |
| `templates/` | Template start script, ecosystem PM2, soft-shutdown, drop-in systemd. |

## Konfigurasi host (tidak di-commit)

Nilai yang khusus untuk jaringan Anda (IP node, rentang LAN) tidak disimpan di repo:

```bash
cp bootnodes.example.txt bootnodes.txt   # lalu isi enode node asli
cp kit.env.example kit.env               # lalu isi CMU_RPC_ALLOW_CIDR
```

`kit.env` dibaca oleh `new-node.sh`; nilai yang sudah ada di environment menang. Contoh di bawah
memakai alamat dokumentasi (`192.0.2.0/24`, RFC 5737).

## Aturan rahasia

- Nodekey = kunci privat identitas node. **Jangan** dicetak, di-commit, atau dikirim lewat chat.
- Nodekey baru disimpan di luar repo: `~/.cointmu-secrets/nodekeys/` (direktori 0700, file 0600).
  Lokasi bisa diganti dengan `CMU_SECRETS_DIR`.
- `.gitignore` menolak `nodekey*`, `*.key`, `.env`, `bootnodes.txt`, `kit.env`, dan datadir. Yang boleh dicatat hanya enode publik.
- Etherbase harus **unik per miner**. Dua miner dengan etherbase sama menghasilkan blok kosong
  dengan state root identik, dan geth menolak reorg ("Sidechain ghost-state attack", insiden 2026-11-04).
  `new-node.sh` menolak etherbase yang sudah tercatat untuk node lain di `bootnodes.txt`.

## Membuat nodekey

```bash
scripts/gen-nodekey.sh --name node-c --ip 192.0.2.13
```

Memakai `bootnode -genkey` bila tersedia, selain itu openssl. Kunci publik diverifikasi silang
(openssl dengan bootnode atau ethers). File yang sudah ada tidak ditimpa. `--count N` membuat N kunci.
Salin baris enode yang dicetak ke `bootnodes.txt` dengan komentar `# <nama> ... etherbase=0x..`.

## Membuat node baru (di server, sebagai user layanan tanpa sudo)

Syarat: geth 1.10.26 (`--geth PATH` atau di PATH), Node.js + pm2 untuk user itu.

Node dan miner adalah **proses terpisah**: satu host menjalankan proses node
(melayani P2P dan RPC, tidak menambang) dan, bila host ikut menambang, satu proses miner.

| role | app pm2 | datadir | P2P | HTTP RPC | authrpc | mining |
|---|---|---|---|---|---|---|
| `node` | `cointmu-node` | `node-data` | 30303 | `127.0.0.1:8545`, publik lewat nginx `:8585` | 8551 | ditolak |
| `miner` | `cointmu-miner` | `miner-data` | 30304 | `127.0.0.1:8546` | 8552 | wajib |

```bash
# Lihat dulu dengan --dry-run, lalu jalankan perintah yang sama tanpa --dry-run.
scripts/new-node.sh --role node  --name node-c --ip 192.0.2.13 --nodekey ~/node-c.nodekey
scripts/new-node.sh --role miner --name node-c-miner --ip 192.0.2.13 \
  --mine --etherbase 0x... --threads 1 --nodekey ~/node-c-miner.nodekey
```

Jangan menjalankan dua proses yang menambang dengan etherbase yang sama, termasuk sesaat saat
migrasi (lihat Aturan rahasia).

Opsi lain: `--rpc-port`, `--p2p-port` (default per role), `--dir` (~/cointmu-network),
`--vhosts` (default `localhost,127.0.0.1`). Tanpa `--nodekey`, nodekey dibuat
otomatis saat `geth init`, lalu enode dicetak setelah start.

Pertama kali dijalankan, kit menulis semua file tetapi **belum** men-start geth. Kit lalu mencetak
blok sudo (`pm2 startup` + drop-in soft-shutdown) untuk dijalankan admin. Sesudah itu ulangi perintah
yang sama, dan geth akan di-start. Alasannya: daemon pm2 harus dimiliki `pm2-<user>.service`, supaya
saat reboot geth dihentikan bersih (insiden 2026-10-23: chain kembali ke genesis).

Yang dihasilkan di `--dir`: `start-<role>.sh`, `ecosystem-<role>.config.js` (app `cointmu-<role>`,
kill_timeout 60 s, SIGINT, min_uptime, max_restarts, exp_backoff), `soft-shutdown.sh`,
`pm2-soft-shutdown.conf`, `<role>-data/` (+ `geth/static-nodes.json`, `geth/nodekey`).

RPC publik: nginx `:8585` -> geth `127.0.0.1:8545` (`eth,net,web3`), allow `CMU_RPC_ALLOW_CIDR` dan `127.0.0.1` (`templates/nginx-rpc.conf.tmpl`). Ubah template ini (mis. rate limit), lalu pasang ulang di semua host.

Catatan vhosts: geth hanya memeriksa Host yang berupa **nama**. Host berupa IP selalu lolos
(teruji 2026-11-04). Akses `http://<IP node>:8585` berjalan tanpa `*`, sedangkan nama DNS ditolak (403).

## Menambah node tanpa restart node lain

1. Tambahkan enode baru ke `bootnodes.txt` dan salin kit terbaru ke tiap server.
2. Di tiap node yang sedang jalan:
   ```bash
   scripts/sync-peers.sh --datadir ~/cointmu-network/node-data --self <IP>:30303 --geth <path geth>
   ```
   File `static-nodes.json` diperbarui (berlaku saat start berikutnya), dan `admin.addPeer` langsung
   menyambungkan peer baru lewat IPC. `--bootnodes` di start script ikut diperbarui saat node itu
   di-restart nanti (opsional, karena static-nodes sudah cukup).

## Stop / start

```bash
~/cointmu-network/soft-shutdown.sh                 # stop bersih semua app (miner dulu), cek "Blockchain stopped"
~/cointmu-network/soft-shutdown.sh cointmu-miner   # hanya satu app
pm2 start ~/cointmu-network/ecosystem-node.config.js && pm2 save
```
Jangan `kill -9` geth. Jangan menjalankan perintah pm2 saat `pm2-<user>.service` sedang berhenti.

## Lisensi dan keamanan

MIT, lihat [LICENSE](LICENSE). Laporkan kerentanan secara privat, lihat [SECURITY.md](SECURITY.md).
