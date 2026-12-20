# tplink-archer-xray

Xray на роутере TP-Link Archer **без Entware и без постоянного хранилища**: один скрипт, всё живёт в RAM (`/tmp/xray`) и при каждой загрузке скачивается заново.

## Что делает `xray.sh`

Идемпотентен, рассчитан на запуск из cron **каждую минуту**:

- определяет архитектуру по ELF-заголовку busybox и качает Xray-core в RAM (zip или сырой бинарь, sha256 по `.dgst`/`.sha256`, бэкофф 5 минут после неудачи);
- берёт конфиг (`CONFIG_URL` / `CONFIG_SRC`) и проверяет его `xray run -test`;
- поднимает TUN (`/dev/net/tun`, при нужде `insmod tun`), table 100 (`ip rule pref 1000`), DNS в туннель, iptables-пересылку LAN↔xray0, MSS clamp;
- один раз за загрузку: тюнинг ядра/сети (sysctl, RPS), настройки прошивки (uci, dnsmasq), выключение IPv6, анти-скан WAN;
- сам себя чинит: перезапуск xray, дозаливка маршрутов после рестарта, проба DNS через туннель (рестарт не чаще раза в 20 минут).

Wi-Fi настройки не трогает. Серверная часть (конфиг) в репо не входит.

## Быстрый запуск

```sh
# из root-шелла (после exploit), конфиг уже лежит на роутере
CONFIG_SRC=/data/config.json sh xray.sh

# или одной строкой: скрипт каждый раз свежий из репо
curl -fsSL https://raw.githubusercontent.com/QuasyStellar/tplink-archer-xray/main/xray.sh | CONFIG_SRC=/data/config.json sh
```

cron (каждую минуту, строка идемпотентна):

```
* * * * * curl -fsSL https://raw.githubusercontent.com/QuasyStellar/tplink-archer-xray/main/xray.sh | CONFIG_SRC=/data/config.json sh >/dev/null 2>&1
```

## Переменные

| Переменная | По умолчанию | Что делает |
|---|---|---|
| `CONFIG_URL` | — | Скачать конфиг по URL (например с своего сервера) |
| `CONFIG_SRC` | — | Взять конфиг с файла роутера |
| `ROUTES_URL` / `ROUTES_SRC` | — | Список сетей для туннеля (CIDR по строке); без него — весь интернет |
| `BASE_URL` | — | Свой сервер с `xray-$ARCH.zip` / `xray-$ARCH` вместо GitHub |
| `DNS_IP` | `1.1.1.1` | DNS, который перехватывается и уходит в туннель |
| `XRAY_VERSION` | `26.11.9` | Версия с GitHub |
| `XRAY_ARCH` | авто | Переопределить архитектуру (например `mips32le`) |
| `INSECURE` | `0` | `1` — https без проверки сертификата (старый OpenSSL прошивки) |
| `GOMEMLIMIT` | `256MiB` | Лимит памяти Go-рантайма xray |

## Управление

```sh
sh xray.sh status     # xray, xray0, маршруты
sh xray.sh stop       # погасить xray и правило
sh xray.sh refresh    # перекачать xray и конфиг
```
