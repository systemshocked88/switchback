# AmneziaWG на KN-1710 (черновик, проба)

Зачем: Zapret KVN прекращает обычный WireGuard (ключи работают до 28.12.2026), дальше AWG 2.0/3.0.
KeeneticOS 3.8.7 на KN-1710 не умеет AWG 2.0, поэтому AWG работает отдельной программой
`amneziawg-go` (официальная, на `/dev/net/tun`), а настраивает её `awgset` (эта папка).

## Сборка для выпуска (с 0.7.8)

    sh tools/awgbuild/build.sh            собрать для mipsle, mips, arm, arm64 и сверить с lib/awg.sha256
    sh tools/awgbuild/build.sh --sums     то же, но записать новые суммы (новая версия amneziawg-go, awgset или Go)

Нужен Go ровно той версии, что в скрипте (сейчас go1.27.3), и доступ к proxy.golang.org. Версии
amneziawg-go и зависимостей закреплены в tools/awgbuild/go.mod и go.sum. Одинаковый Go и исходники
дают одинаковые байты. Бинарники в git не хранятся. Результат:
`app/installer/awg/switchback-awg-<арх>.tar.gz` (внутри `awg/<арх>/amneziawg-go`, `awgset`).
Программа для Windows встраивает эти архивы (скрипт запускать перед `wails build`) и заливает на роутер
архив под его процессор. Эти же архивы — файлы выпуска для ручной установки. Архив распаковывается рядом
с install.sh, после этого install или update проверяет суммы по lib/awg.sha256 и кладёт программы
в /opt/sbin (755). Деинсталляция убирает туннель и программы.

## Сборка вручную (на ПК, нужен только Go)

Исходники amneziawg-go: https://github.com/amnezia-vpn/amneziawg-go,
проверено на коммите `08fe3d33bbb1` (тег `v3.1.20261116`, 16.11.2026). В нём есть параметры
AWG 2.0: Jc/Jmin/Jmax, S1–S4, H1–H4 диапазонами (`123-456`), I1–I5.

    GOOS=linux GOARCH=mipsle GOMIPS=softfloat CGO_ENABLED=0 go build -trimpath -ldflags "-s -w"

тем же способом в папке исходников amneziawg-go (≈3,6 МБ) и здесь (`awgset`, ≈2,5 МБ).
mipsle — MIPS little-endian (MT7628 в KN-1710), softfloat — без сопроцессора плавающей точки.

## На роутере

    /opt/sbin/amneziawg-go, /opt/sbin/awgset        программы (chmod 755)
    /opt/etc/switchback/awg/awg0.conf              конфиг AWG от Zapret KVN, кладёт пользователь, chmod 600
    sh scripts/awg.sh up IP...                     поднять awg0, через него только эти адреса
    sh scripts/awg.sh status                       рукопожатие, байты, память процесса, нагрузка
    sh scripts/awg.sh down                         убрать всё, что сделал up

Массовая проверка: `sh scripts/awg-check.sh [ПАПКА]` (по умолчанию `/opt/etc/switchback/awg/check`)
берёт по очереди каждый `*.conf`, поднимает его на своём интерфейсе `awgt0` (таблица 231, приоритет 141 —
пробный awg0 не задевается), ждёт рукопожатие до 10 с, меряет задержку (TCP до 1.1.1.1 через туннель) и
скорость (до 3 МБ с speed.cloudflare.com за 6 с), потом всё убирает. Отчёт — только имя файла:
`OK    имя  85 мс  512 КБ/с` или `FAIL  имя  нет рукопожатия`, в конце «Работают N из M».
Около 15–20 с на сервер. Архив из бота — следующий этап.

`up` не трогает таблицу main, правила Keenetic и туннели WireguardN: своя таблица 230,
по правилу `to IP lookup 230` (приоритет 140) на каждый адрес, правило iptables только для
ответов на awg0. Ключи никуда не печатаются: `awgset` выводит только числа.

Почему не `awg` (утилита на C): нужен кросс-компилятор; busybox `nc` не умеет unix-сокеты,
socat не установлен. `awgset` говорит с сокетом `/var/run/amneziawg/awg0.sock` (протокол UAPI,
как у wireguard-go) и сам переводит ключи из base64 в hex.

Тесты: `go test` здесь и `sh tests/run.sh awg`.
