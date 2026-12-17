#!/usr/bin/env bash
# RemoteCam (Flutter + CameraX) - fotos a cada 2 min (22h-15h58) e avulsas (17h-21h)
# Cada JPEG e capturado direto pela API HTTP do app instalado no celular
# e salvo na pasta diaria no Raspberry Pi.
#
# Add no crontab -e
# */2 * * * * /usr/local/bin/timelapse-cron.sh cron >> /var/log/remotecam-cron.log 2>&1
set -Eeuo pipefail

# O cron pode fornecer um PATH sem os diretorios administrativos (runuser).
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# ===== CONFIGURACAO =====
# IP exibido no app RemoteCam (a API HTTP nao exige chave).
REMOTECAM_URL="http://10.0.1.23:8080"
BACKUP="/mnt/pendrive/remotecam"
BACKUP_USER="fotos"
BACKUP_HOST="pc"
BACKUP_PASTA="/home/gabriel/fotos/"
ESTADO="/var/lib/remotecam"
# Mesmo usuario que fez adb pair no Pi. Vazio usa o unico dispositivo conectado.
# Para reconectar automaticamente, informe IP:PORTA da depuracao (nao 8080).
REMOTECAM_ADB_SERIAL="${REMOTECAM_ADB_SERIAL-10.0.1.23:46473}"
REMOTECAM_ADB_RECUPERAR="${REMOTECAM_ADB_RECUPERAR:-1}"
REMOTECAM_ADB_COOLDOWN=300
ADB_RECUPERACAO_USADA=0
# =========================

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
erro() { log "ERRO: $*" >&2; return 1; }

limpar_lock() {
    local fd pid inicio
    local -A processos=()

    command -v flock >/dev/null || { erro 'Dependencia ausente: flock'; return 1; }
    mkdir -p "$ESTADO"
    chmod 700 "$ESTADO"
    exec 8>"$ESTADO/cron-start.lock"
    flock -x 8
    exec 9>"$ESTADO/execucao.lock"

    if ! flock -n 9; then
        # Os filhos herdam o descritor 9, mesmo se o script pai ja morreu.
        # Mantem o mesmo arquivo: apaga-lo criaria um segundo lock independente.
        exec 9>&-
        for fd in /proc/[0-9]*/fd/9; do
            [[ "$fd" -ef "$ESTADO/execucao.lock" ]] || continue
            pid="${fd#/proc/}"
            pid="${pid%%/*}"
            [[ "$pid" != "$$" ]] || continue
            inicio="$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)" || continue
            processos[$pid]="$inicio"
        done

        for pid in "${!processos[@]}"; do
            [[ "/proc/$pid/fd/9" -ef "$ESTADO/execucao.lock" &&
               "$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)" == "${processos[$pid]}" ]] || continue
            log "LIMPA_ENCERRANDO pid=$pid"
            kill -TERM "$pid" 2>/dev/null || true
        done

        exec 9>"$ESTADO/execucao.lock"
        if ! flock -w 4 9; then
            for pid in "${!processos[@]}"; do
                [[ "/proc/$pid/fd/9" -ef "$ESTADO/execucao.lock" &&
                   "$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)" == "${processos[$pid]}" ]] || continue
                log "LIMPA_FORCANDO pid=$pid"
                kill -KILL "$pid" 2>/dev/null || true
            done
            flock -w 5 9 || { erro 'Nao foi possivel liberar o lock'; return 1; }
        fi
    fi

    rm -f -- "$ESTADO/cron.pid"
    log 'LOCK_LIMPO: rotina liberada; nenhuma foto removida'
    exec 9>&-
    exec 8>&-
}

interromper_cron_anterior() {
    local pid inicio atual sid cmd

    [[ -r "$ESTADO/cron.pid" ]] || return 1
    read -r pid inicio < "$ESTADO/cron.pid" || return 1

    [[ "$pid" =~ ^[0-9]+$ &&
       "$inicio" =~ ^[0-9]+$ &&
       -r "/proc/$pid/stat" ]] || return 1

    atual="$(awk '{print $22}' "/proc/$pid/stat")"
    sid="$(ps -o sid= -p "$pid" | tr -d '[:space:]')"
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline")"

    # Confere a identidade para nao matar outro processo
    [[ "$atual" == "$inicio" &&
       "$sid" == "$pid" &&
       "$cmd" == *"$(basename "$0")"* &&
       "$cmd" == *" cron"* ]] || return 1

    log "ENCERRANDO_CRON_ANTERIOR pid=$pid"

    # Encerra toda a sessao anterior, inclusive curls filhos
    kill -TERM -- "-$pid" || return 1

    if flock -w 4 9; then
        return 0
    fi

    # Se necessario, forca o encerramento da mesma sessao
    if [[ -r "/proc/$pid/stat" &&
          "$(awk '{print $22}' "/proc/$pid/stat")" == "$inicio" ]]; then
        kill -KILL -- "-$pid" 2>/dev/null || true
    fi

    flock -w 5 9
}

finalizar() {
    local rc=$?
    local pid inicio

    if [[ "${MODO:-}" == cron ]]; then
        log "CRON_FINALIZADO pid=$$ rc=$rc duracao=$((SECONDS - ${CRON_SEGUNDOS_INICIO:-SECONDS}))s"
    fi

    [[ -z "${TMP:-}" ]] || rm -rf -- "$TMP"

    # Remove o registro somente se esta execucao for a proprietaria
    if [[ "${MODO:-}" == cron && -f "$ESTADO/cron.pid" ]]; then
        read -r pid inicio < "$ESTADO/cron.pid" || true

        if [[ "${pid:-}" == "$$" &&
              "${inicio:-}" == "${CRON_START:-}" ]]; then
            rm -f "$ESTADO/cron.pid"
        fi
    fi
}

preparar() {
    local dep
    MODO="${1:-}"

    for dep in curl jq jpeginfo flock stat date sort mktemp ps setsid rsync ssh ping; do
        command -v "$dep" >/dev/null || {
            erro "Dependencia ausente: $dep"
            return 1
        }
    done

    mkdir -p "$ESTADO" "$BACKUP"
    chmod 700 "$ESTADO"

    # Serializa as inicializacoes com o cron e com o comando limpa.
    exec 8>"$ESTADO/cron-start.lock"
    flock -x 8
    exec 9>"$ESTADO/execucao.lock"

    if ! flock -n 9; then
        if [[ "$MODO" != cron ]] ||
           ! interromper_cron_anterior; then

            log "ROTINA_OCUPADA: execucao manual ou cron nao interrompido"
            return 1
        fi
    fi

    if [[ "$MODO" == cron ]]; then
        CRON_START="$(awk '{print $22}' "/proc/$$/stat")"
        CRON_SEGUNDOS_INICIO=$SECONDS

        printf '%s %s\n' "$$" "$CRON_START" \
            > "$ESTADO/cron.pid"
    fi
    flock -u 8
    exec 8>&-

    TMP="$(mktemp -d "$ESTADO/tmp.XXXXXXXX")"

    trap finalizar EXIT
    trap 'log "EXECUCAO_INTERROMPIDA pid=$$ sinal=TERM"; exit 143' TERM
    trap 'log "EXECUCAO_INTERROMPIDA pid=$$ sinal=INT"; exit 130' INT
}

verificar_backup() {
    [[ -d "$BACKUP" && -w "$BACKUP" ]] || {
        erro "Diretorio de backup ausente ou sem permissao de escrita: $BACKUP"
        return 1
    }
}

sincronizar_pc() {
    BACKUP_PC_OK=0
    verificar_backup || return 1

    if ! ping -n -c 1 -W 2 -w 3 "$BACKUP_HOST" >/dev/null 2>&1; then
        log "BACKUP_PC_ADIADO: $BACKUP_HOST sem resposta ao ping; continuando com backup local"
        return 0
    fi

    local -a executar=()
    if [[ "$(id -un)" != "$BACKUP_USER" ]]; then
        [[ "$EUID" == 0 ]] || {
            erro "Execute como root ou $BACKUP_USER para sincronizar com o PC"
            return 1
        }
        executar=(runuser -u "$BACKUP_USER" --)
    fi

    # A barra final copia o conteudo para o HOME remoto, sem apagar no PC.
    # Ignora temporarios ocultos (inclui .part das capturas em andamento).
    if "${executar[@]}" rsync -rav "${@}" --exclude='.*' \
        -e 'ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=3' \
        -- "$BACKUP/" "$BACKUP_HOST:$BACKUP_PASTA"; then
        BACKUP_PC_OK=1
        log 'BACKUP_PC_OK'
    else
        log 'BACKUP_PC_FALHOU: fotos locais preservadas; envio pendente para proxima execucao'
        return 0
    fi
}

remover_fotos_antigas() {
    local ontem pasta data
    verificar_backup || return 1
    ontem="$(date -d yesterday +%F)" || return 1

    for pasta in "$BACKUP"/*; do
        [[ -d "$pasta" && ! -L "$pasta" ]] || continue
        data="${pasta##*/}"
        [[ "$data" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ &&
           "$data" < "$ontem" ]] || continue

        # A retencao depende apenas do nome da pasta diaria.
        rm -rf -- "$pasta" || return 1
        log "FOTOS_ANTIGAS_REMOVIDAS data=$data"
    done
}

consultar_saude() {
    local tentativa http status rc
    local max_time="${1:-7}"

    for tentativa in 1 2 3; do
        rc=0
        http="$(curl --noproxy '*' -sS --connect-timeout 3 --max-time "$max_time" \
            -o "$TMP/health.json" -w '%{http_code}' \
            "$REMOTECAM_URL/health" 2>"$TMP/health-curl.err")" || rc=$?

        if [[ "$http" == 200 ]] &&
            jq -e '.ready == true and .busy != true' "$TMP/health.json" >/dev/null 2>&1; then

            status="$(jq -r '.status' "$TMP/health.json" 2>/dev/null || echo ready)"
            log "REMOTECAM_ONLINE status=$status url=$REMOTECAM_URL"
            return 0
        fi

        log "REMOTECAM_HEALTH_FALHOU http=$http curl_rc=$rc corpo=$(resumo_arquivo "$TMP/health.json") detalhe=$(resumo_arquivo "$TMP/health-curl.err")"
        if [[ "$http" == 200 ]]; then
            log "REMOTECAM_OCUPADA_OU_INICIANDO http=$http tentativa=$tentativa/3"
        else
            log "REMOTECAM_SEM_RESPOSTA http=$http tentativa=$tentativa/3"
        fi

        if (( tentativa < 3 )); then
            sleep 2
        fi
    done

    return 1
}

testar_serial_adb() {
    local serial="$1"
    local -a alvo=()
    [[ -z "$serial" ]] || alvo=(-s "$serial")
    if [[ "$serial" =~ :[0-9]+$ ]]; then
        timeout -k 1 5 adb connect "$serial" >"$TMP/adb-connect.log" 2>&1 || true
        log "ADB_CONEXAO serial=$serial detalhe=$(resumo_arquivo "$TMP/adb-connect.log")"
    fi
    if ! timeout -k 1 5 adb "${alvo[@]}" get-state >"$TMP/adb-state.log" 2>&1 ||
       ! grep -qx device "$TMP/adb-state.log"; then
        return 1
    fi
    ADB_ALVO=("${alvo[@]}")
    if [[ "$serial" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]]; then
        printf '%s\n' "$serial" >"$TMP/adb-serial" || return 1
        chmod 600 "$TMP/adb-serial" || return 1
        mv -f -- "$TMP/adb-serial" "$ESTADO/adb-serial" || return 1
        log "ADB_PORTA_SALVA serial=$serial arquivo=$ESTADO/adb-serial"
    fi
    return 0
}

# Fallback quando multicast/mDNS nao chega ao Pi. Somente o IP configurado;
# portas efemeras usadas pela depuracao sem fio, sem dependencias alem de Python.
descobrir_portas_adb() {
    timeout -k 1 60 python3 - "$1" <<'PY'
import asyncio
import ipaddress
import sys
import time

host = str(ipaddress.IPv4Address(sys.argv[1]))
ports = iter(range(30000, 65536))
deadline = time.monotonic() + 55
counts = {'attempted': 0, 'timeouts': 0, 'open': 0}

async def worker():
    while time.monotonic() < deadline:
        port = next(ports, None)
        if port is None:
            return
        counts['attempted'] += 1
        try:
            _, writer = await asyncio.wait_for(asyncio.open_connection(host, port), 0.8)
        except asyncio.TimeoutError:
            counts['timeouts'] += 1
            continue
        except OSError:
            continue
        writer.close()
        counts['open'] += 1
        print(f'{host}:{port}', flush=True)

async def main():
    await asyncio.gather(*(worker() for _ in range(128)))

asyncio.run(main())
print(f'scan {host}: {counts}', file=sys.stderr)
PY
}

conectar_adb() {
    local ip serial salvo='' nome tipo endereco resto
    local -A tentados=()
    ADB_ALVO=()
    if ! command -v adb >/dev/null || ! command -v timeout >/dev/null; then
        log 'ADB_INDISPONIVEL: instale adb e timeout no Pi'
        return 1
    fi
    # USB/serial vazio preserva a selecao explicita ou o unico aparelho conectado.
    if [[ ! "$REMOTECAM_ADB_SERIAL" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]]; then
        testar_serial_adb "$REMOTECAM_ADB_SERIAL" && return 0
        log "ADB_NAO_CONECTADO detalhe=$(resumo_arquivo "$TMP/adb-state.log")"
        return 1
    fi
    ip="${REMOTECAM_ADB_SERIAL%:*}"
    if [[ -r "$ESTADO/adb-serial" ]]; then
        read -r salvo < "$ESTADO/adb-serial" || salvo=''
    fi
    # Nunca usa um cache de outro IP, nem um serial arbitrario gravado no arquivo.
    for serial in "$salvo" "$REMOTECAM_ADB_SERIAL"; do
        [[ "${serial%:*}" == "$ip" && "${serial##*:}" =~ ^[0-9]{1,5}$ ]] || continue
        (( 10#${serial##*:} >= 1 && 10#${serial##*:} <= 65535 )) || continue
        [[ -z "${tentados[$serial]:-}" ]] || continue
        tentados[$serial]=1
        testar_serial_adb "$serial" && return 0
    done

    # Aproveita conexoes existentes e anuncios novos antes da busca TCP.
    timeout -k 1 5 adb devices >"$TMP/adb-devices.log" 2>&1 || true
    timeout -k 1 5 adb mdns services >"$TMP/adb-mdns.log" 2>&1 || true
    {
        awk '$2 == "device" {print $1}' "$TMP/adb-devices.log"
        while read -r nome tipo endereco resto; do
            if [[ "$tipo" == _adb-tls-connect._tcp* ]]; then
                printf '%s\n' "$endereco"
            fi
        done < "$TMP/adb-mdns.log"
    } >"$TMP/adb-candidatos"
    while read -r serial; do
        [[ "${serial%:*}" == "$ip" && "${serial##*:}" =~ ^[0-9]{1,5}$ ]] || continue
        (( 10#${serial##*:} >= 1 && 10#${serial##*:} <= 65535 )) || continue
        [[ -z "${tentados[$serial]:-}" ]] || continue
        tentados[$serial]=1
        testar_serial_adb "$serial" && return 0
    done < "$TMP/adb-candidatos"

    if command -v python3 >/dev/null; then
        log "ADB_BUSCA_PORTAS ip=$ip faixa=30000-65535 limite=60s"
        descobrir_portas_adb "$ip" >"$TMP/adb-portas" 2>"$TMP/adb-busca.err" || true
        log "ADB_BUSCA_RESULTADO detalhe=$(resumo_arquivo "$TMP/adb-busca.err")"
        while read -r serial; do
            [[ "${serial%:*}" == "$ip" && "${serial##*:}" =~ ^[0-9]{1,5}$ ]] || continue
            (( 10#${serial##*:} >= 1 && 10#${serial##*:} <= 65535 )) || continue
            [[ -z "${tentados[$serial]:-}" ]] || continue
            tentados[$serial]=1
            testar_serial_adb "$serial" && return 0
        done < "$TMP/adb-portas"
    else
        log 'ADB_BUSCA_INDISPONIVEL: instale python3 para procurar portas sem mDNS'
    fi
    log "ADB_NAO_CONECTADO ip=$ip detalhe=$(resumo_arquivo "$TMP/adb-state.log")"
    return 1
}

reiniciar_app_adb() {
    local motivo="$1" agora ultimo=0 rc=0
    local -a alvo=()
    [[ "$REMOTECAM_ADB_RECUPERAR" == 1 ]] || return 1
    if (( ADB_RECUPERACAO_USADA != 0 )); then
        log 'ADB_RECUPERACAO_IGNORADA motivo=limite_de_uma_por_execucao'
        return 1
    fi
    ADB_RECUPERACAO_USADA=1
    if ! command -v adb >/dev/null || ! command -v timeout >/dev/null; then
        log 'ADB_INDISPONIVEL: instale adb e timeout no Pi'
        return 1
    fi
    agora="$(date +%s)"
    if [[ -r "$ESTADO/adb-ultimo-reinicio" ]]; then
        read -r ultimo < "$ESTADO/adb-ultimo-reinicio" || ultimo=0
        [[ "$ultimo" =~ ^[0-9]+$ ]] || ultimo=0
    fi
    if (( agora - ultimo < REMOTECAM_ADB_COOLDOWN )); then
        log "ADB_RECUPERACAO_ADIADA cooldown=${REMOTECAM_ADB_COOLDOWN}s"
        return 1
    fi
    conectar_adb || return 1
    alvo=("${ADB_ALVO[@]}")

    # Preserva evidencia antes de force-stop; substitui apenas a coleta anterior.
    mkdir -p "$ESTADO/diagnosticos-adb" || return 1
    printf '%s motivo=%s\n' "$(date -Iseconds)" "$motivo" >"$ESTADO/diagnosticos-adb/motivo.txt"
    timeout -k 1 5 adb "${alvo[@]}" logcat -d -t 200 -v threadtime \
        -s 'RemoteCam:*' 'AndroidRuntime:*' >"$ESTADO/diagnosticos-adb/logcat.txt" 2>&1 || true
    timeout -k 1 5 adb "${alvo[@]}" exec-out run-as net.elbriga.remotecam \
        tar -cf - files/diagnostics >"$ESTADO/diagnosticos-adb/journal.tar" \
        2>"$ESTADO/diagnosticos-adb/journal-error.txt" || true

    # Grava antes do stop: evita loop mesmo se o start falhar ou o cron for interrompido.
    printf '%s\n' "$agora" >"$ESTADO/adb-ultimo-reinicio" || return 1
    log "ADB_REINICIO_INICIO motivo=$motivo"
    timeout -k 1 5 adb "${alvo[@]}" shell am force-stop net.elbriga.remotecam \
        >"$TMP/adb-stop.log" 2>&1 || rc=$?
    if (( rc != 0 )); then
        log "ADB_STOP_FALHOU rc=$rc detalhe=$(resumo_arquivo "$TMP/adb-stop.log")"
        return 1
    fi
    rc=0
    timeout -k 1 8 adb "${alvo[@]}" shell am start -W -n net.elbriga.remotecam/.MainActivity \
        >"$TMP/adb-start.log" 2>&1 || rc=$?
    log "ADB_START rc=$rc detalhe=$(resumo_arquivo "$TMP/adb-start.log")"
    # am start pode retornar zero mesmo com erro; a API e a confirmacao final.
    if consultar_saude 3; then
        log 'ADB_RECUPERACAO_OK'
        return 0
    fi
    log 'ADB_RECUPERACAO_FALHOU: API nao ficou pronta apos reinicio'
    return 1
}

verificar_conexao() {
    consultar_saude && return 0
    reiniciar_app_adb health_falhou && return 0

    if [[ -x /usr/local/bin/mensagemTelegram.sh ]]; then
        /usr/local/bin/mensagemTelegram.sh \
            "ALERTA: RemoteCam offline em ${HOSTNAME:-raspberrypi}, url=$REMOTECAM_URL apos tentativas HTTP e recuperacao ADB ($(date '+%F %T'))" \
            || true
    fi

    erro "REMOTECAM_OFFLINE url=$REMOTECAM_URL apos tentativas HTTP e recuperacao ADB"
}

jpeg_valido() {
    local arquivo="$1"

    [[ -s "$arquivo" ]] || return 1

    # Verifica se o JPEG pode ser decodificado
    jpeginfo -c "$arquivo" >/dev/null 2>&1 || return 1
    return 0
}

# Limita o tamanho e escapa quebras de linha/dados binarios para o log do cron.
resumo_arquivo() {
    if [[ -f "$1" ]]; then
        head -c 2048 -- "$1" | jq -Rs .
    else
        printf '"arquivo ausente"\n'
    fi
}

salvar_diagnostico_captura() {
    local part="$1" rota arquivo http rc

    for rota in health diagnostics; do
        arquivo="$part.$rota"
        rc=0
        http="$(curl --noproxy '*' -sS --connect-timeout 3 --max-time 10 \
            -o "$arquivo" -w '%{http_code}' \
            "$REMOTECAM_URL/$rota" 2>"$TMP/diagnostico-curl.err")" || rc=$?
        log "CAPTURA_DIAGNOSTICO rota=$rota http=$http curl_rc=$rc arquivo=$arquivo"
        if [[ "$rota" == health ]]; then
            log "CAPTURA_HEALTH corpo=$(resumo_arquivo "$arquivo")"
        fi
        if (( rc != 0 )); then
            log "CAPTURA_DIAGNOSTICO_CURL_ERRO rota=$rota detalhe=$(resumo_arquivo "$TMP/diagnostico-curl.err")"
        fi
    done
}

ciclo_da_foto() {
    local data="${1:0:8}"
    printf '%s-%s-%s\n' \
        "${data:0:4}" "${data:4:2}" "${data:6:2}"
}

luz_auxiliar() {
    local comando="${1:-}"
    [[ "$comando" == "ON" || "$comando" == "OFF" ]] || return 2

    [[ -f /etc/etomada-server.conf ]] || return 0
    source /etc/etomada-server.conf

    [[ -n "${LUZ_AUXILIAR_ID:-}" ]] || return 0

    /usr/local/bin/serverAPI.sh resources/${LUZ_AUXILIAR_ID}/commands \
            POST "{\"command\":\"$comando\"}" &> /dev/null

    log "Luz auxiliar: ${comando}"
}

ventilador() {
    local comando="${1:-}"
    [[ "$comando" == "ON" || "$comando" == "OFF" ]] || return 2

    [[ -f /etc/etomada-server.conf ]] || return 0
    source /etc/etomada-server.conf

    [[ -n "${VENTILADOR_ID:-}" ]] || return 0

    # Invertido!
    local ACAO=ON
    [[ "$comando" == "ON" ]] && ACAO=OFF

    /usr/local/bin/serverAPI.sh resources/${VENTILADOR_ID}/commands \
            POST "{\"command\":\"$ACAO\"}" &> /dev/null

    log "Ventilador: ${comando}"

    [[ "$comando" == "OFF" ]] && {
        log "Esperar 5s parar!"
        sleep 5
    }
}

# Captura um JPEG pela API do app e publica o arquivo somente apos validar.
capturar_foto() {
    local tipo="$1" slot="$2" instante ciclo destino part tentativa http rc bytes ret="NO"

    instante="$(date '+%Y%m%d_%H%M%S')"
    ciclo="$(ciclo_da_foto "$instante")"
    destino="$BACKUP/$ciclo/${instante}_${tipo}_remotecam.jpg"
    mkdir -p "$(dirname "$destino")" || return 1

    if [[ -e "$destino" ]]; then
        log "FOTO_JA_EXISTE destino=$destino"
        return 0
    fi

    ventilador OFF

    [[ "$tipo" == "AVULSA" || "$tipo" == "MANUAL" ]] && {
        luz_auxiliar ON
        sleep 1
    }

    for tentativa in 1 2; do
        part="$BACKUP/$ciclo/.${instante}_${tipo}.jpg.part"
        rm -f -- "$part"
        rc=0

        http="$(curl --noproxy '*' -sS --connect-timeout 5 --max-time 50 \
            -w '%{http_code}' \
            "$REMOTECAM_URL/photo.jpg" -o "$part" \
            2>"$TMP/captura-curl.err")" || rc=$?

        bytes=0
        [[ ! -f "$part" ]] || bytes="$(stat -c %s "$part")"

        log "CAPTURA_RESPOSTA tipo=$tipo slot=$slot tentativa=$tentativa http=$http curl_rc=$rc bytes=$bytes"

        # Mesmo com timeout, aceita o JPEG se estiver integro
        if [[ "$http" == 200 ]] && jpeg_valido "$part"; then
            mv -f -- "$part" "$destino"
            log "FOTO_SALVA tipo=$tipo slot=$slot destino=$destino bytes=$bytes"
            ret=ok
            break
        fi

        if (( rc != 0 )); then
            log "CAPTURA_CURL_ERRO tipo=$tipo slot=$slot tentativa=$tentativa detalhe=$(resumo_arquivo "$TMP/captura-curl.err")"
        fi
        if [[ "$http" != 200 ]]; then
            log "CAPTURA_API_ERRO tipo=$tipo slot=$slot tentativa=$tentativa corpo=$(resumo_arquivo "$part")"
        elif [[ ! -s "$part" ]]; then
            log "CAPTURA_JPEG_INVALIDO tipo=$tipo slot=$slot tentativa=$tentativa motivo=arquivo_ausente_ou_vazio"
        else
            jpeginfo -c "$part" >"$TMP/jpeginfo.log" 2>&1 || true
            log "CAPTURA_JPEG_INVALIDO tipo=$tipo slot=$slot tentativa=$tentativa detalhe=$(resumo_arquivo "$TMP/jpeginfo.log")"
        fi

        if (( tentativa < 2 )); then
            # Preserva a resposta que motivou o reinicio antes de sobrescrever a .part.
            if [[ -f "$part" ]]; then
                cp -- "$part" "$part.antes-adb" || return 1
            fi
            reiniciar_app_adb "captura_http_${http}_curl_${rc}" || true
            sleep 1
        fi
    done

    ventilador ON

    [[ "$tipo" == "AVULSA" || "$tipo" == "MANUAL" ]] && {
        luz_auxiliar OFF
        #sleep 1
    }

    if [[ "$ret" != "ok" ]]; then
        salvar_diagnostico_captura "$part"
        erro "CAPTURA_INVALIDA tipo=$tipo slot=$slot; resposta preservada em $part (se recebida); diagnosticos em $part.health e $part.diagnostics"
        return 1
    fi
    return 0
}

# ===== AGENDAMENTO =====

rotina() {
    local hora minuto tipo slot marcador
    hora="$(date +%H)"
    minuto="$(date +%M)"

    verificar_conexao || return 1

    # Capturas normais: 22h ate 15h58, a cada 2 minutos
    if (( 10#$hora >= 22 || 10#$hora < 16 )); then
        if (( 10#$minuto % 2 == 0 )); then
            tipo=TL
            slot="$(date '+%Y%m%d_%H%M')"

            capturar_foto "$tipo" "$slot" ||
                log "AVISO: falha na captura do slot $slot"
        fi

    # Capturas avulsas: 17h, 18h, 19h, 20h e 21h
    elif (( 10#$hora >= 17 && 10#$hora <= 21 &&
            10#$minuto == 0 )); then

        tipo=AVULSA
        slot="$(date '+%Y%m%d_%H%M')"

        capturar_foto "$tipo" "$slot" ||
            log "AVISO: falha na captura avulsa do slot $slot"
    fi

    # Envia as fotos locais para o PC em toda execucao.
    # A funcao nao falha por PC offline; apenas registra a pendencia.
    sincronizar_pc || return 1

    # Limpeza diaria: primeira execucao entre 00h e 00h59.
    # O app nao armazena fotos no celular; por isso nao ha cartao para limpar.
    if [[ "$hora" == 00 ]]; then
        marcador="$ESTADO/limpeza_$(date +%F).ok"

        if [[ ! -e "$marcador" ]]; then
            # Confirma o backup no PC antes de remover as pastas locais antigas.
            sincronizar_pc --info=progress2 --timeout=120 || return 1

            if [[ "$BACKUP_PC_OK" != 1 ]]; then
                log 'LIMPEZA_DIARIA_ADIADA: backup no PC pendente; pastas locais preservadas'
                return 0
            fi

            remover_fotos_antigas || return 1

            # Marca a limpeza concluida para nao repetir no mesmo dia
            : > "$marcador"

            log "LIMPEZA_DIARIA_OK: fotos antigas removidas; backup no PC confirmado"
        fi
    fi
}

uso() {
    echo "Uso: $0 [cron|status|adb|foto [tipo]|sincronizar|remover-fotos-antigas|limpa]"
}

main() {
    # A recuperacao funciona mesmo sem as dependencias de captura/backup.
    if [[ "${1:-}" == limpa ]]; then
        limpar_lock
        return $?
    fi
    preparar "${1:-}" || return 1

    case "${1:-}" in
        adb)
            conectar_adb
            ;;
        cron)
            rotina
            ;;
        status)
            verificar_conexao
            ;;
        foto)
            verificar_conexao || return 1
            capturar_foto "${2:-MANUAL}" \
                "manual_$(date '+%Y%m%d_%H%M%S')" || return 1
            sincronizar_pc || return 1
            ;;
        sincronizar)
            sincronizar_pc
            ;;
        remover-fotos-antigas)
            log 'REMOCAO: sincronizando com o PC antes de remover as pastas antigas'
            sincronizar_pc --info=progress2 --timeout=120 || return 1
            if [[ "$BACKUP_PC_OK" != 1 ]]; then
                erro 'REMOCAO_CANCELADA: backup no PC pendente; pastas locais preservadas'
                return 1
            fi
            remover_fotos_antigas
            ;;
        *)
            uso
            return 2
            ;;
    esac
}

# Permite carregar as funcoes em testes sem executar a rotina.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    # Cada cron roda em uma sessao isolada, permitindo encerrar
    # o script anterior e todos os seus subprocessos.
    if [[ "${1:-}" == cron &&
          "${REMOTECAM_CRON_WORKER:-0}" != 1 ]]; then
        exec env REMOTECAM_CRON_WORKER=1 setsid -w bash "$0" "$@"
    fi

    main "$@"
fi
