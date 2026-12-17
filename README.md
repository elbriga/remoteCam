# RemoteCam 0.2.1 — Flutter + CameraX + API HTTP com a tela apagada

Aplicativo Android para transformar um celular usado em uma câmera remota controlada por HTTP na rede local. Esta versão mantém **câmera, servidor HTTP e WakeLocks dentro de um Foreground Service Kotlin**, independente do ciclo de vida da tela Flutter.

**Estado:** APK release compilado e captura HTTP validada com a tela apagada no Xiaomi M2101K7BNY (MIUI 14 / Android 13). Validação contínua de 24–72 h ainda pendente.

## Identidade do aplicativo

- **Nome:** RemoteCam
- **Projeto Flutter:** `remotecam`
- **Pacote Android / applicationId:** `net.elbriga.remotecam`
- **Canal nativo:** `net.elbriga.remotecam/control`
- **Versão:** `0.2.1+3`

Como o `applicationId` mudou, o Android reconhecerá o RemoteCam como um novo aplicativo.
As configurações anteriores não serão migradas.

## Requisitos

- Flutter estável recente (preferencialmente Flutter 3.41+) e Android SDK com API 36 instalada.
- Android 8.0+ (API 26), câmera traseira com autofocus, Wi-Fi.
- Java 17, SDK Android e ferramentas de desenvolvimento configuradas no `flutter doctor`.
- Raspberry Pi e Android na **mesma LAN**; não exponha a porta 8080 à internet.

## Instalar a partir do pacote

O pacote contém **todo o código específico do app**, inclusive Kotlin, manifesto e dependências Gradle. O script cria os arquivos padrão (Gradle wrapper, recursos/ícones e projeto Flutter) usando a versão de Flutter instalada e acrescenta ao Gradle **somente** `minSdk=26` e as dependências de CameraX/Lifecycle. Isso preserva a configuração de Kotlin/AGP nativa da sua versão do Flutter.

```bash
unzip RemoteCam-v0.2.1.zip
cd RemoteCam-v0.2.1
./criar-projeto.sh
cd ../remotecam
flutter run
flutter test
# para gerar APK de teste instalável:
flutter build apk --debug
# APK: build/app/outputs/flutter-apk/app-debug.apk
```

> Use `flutter build apk --release` apenas para testes locais se quiser. A configuração do pacote assina o release usando a **chave de debug**, não apropriada para distribuição pública.

Ao abrir o RemoteCam, o serviço inicia automaticamente assim que a tela fica ativa. Conceda permissão de câmera e de notificação se solicitado. Se a inicialização falhar ou a permissão for negada, o erro aparece na tela e o botão **Iniciar serviço** permite tentar novamente. O botão **Parar** mantém o serviço parado durante essa abertura, inclusive ao voltar de outro aplicativo. Aguarde status `ready`, toque em **Testar foto**. Depois, bloqueie a tela normalmente. O serviço deve continuar ativo, com notificação persistente e conexões à API pela rede local.

## API (mesmos endpoints da versão anterior)

A API **não exige autenticação** — é para uso em LAN confiável. Basta o IP mostrado no app.

```bash
HOST=http://10.0.0.50:8080  # ajuste para o IP mostrado no celular

curl -fsS "$HOST/health" | jq
curl -fsS "$HOST/settings" | jq
curl -fsS --connect-timeout 3 --max-time 50 \
  "$HOST/photo.jpg" -o foto.jpg

curl -fsS -X PUT -H 'Content-Type: application/json' \
  --data '{"zoom":1.0,"ev":-0.5}' "$HOST/settings" | jq

# Opcional: travar autofocus e autoexposicao. Depende do suporte do aparelho.
curl -fsS -X PUT -H 'Content-Type: application/json' \
  --data '{"focus":"locked","exposure":"locked"}' "$HOST/settings" | jq

# Liberar os ajustes
curl -fsS -X PUT -H 'Content-Type: application/json' \
  --data '{"focus":"auto","exposure":"auto"}' "$HOST/settings" | jq
```

### Endpoints

| Verbo | Caminho | Resultado |
|------|---------|-----------|
| `GET` | `/health` | `status`, `ready`, `busy`, `captures`, última foto, WakeLocks, erros |
| `GET` | `/diagnostics` | diário persistente em JSONL (até aproximadamente 8 MiB) |
| `GET` | `/settings` | valores atuais, faixas/step de zoom e EV, foco, exposição |
| `GET` | `/photo.jpg` | **fotografia nova** em JPEG e cabeçalho `X-Capture-Time` UTC |
| `PUT` | `/settings` | JSON parcial com `zoom`, `ev`, `focus` (`auto`/`locked`), `exposure` (`auto`/`locked`) |

Respostas de erro: `409` câmera ocupada, `422` parâmetro/controle incompatível, `503` câmera não pronta, `504` timeout. As rotas retornam JSON em erros.

**Cuidado com travas:** foco `locked` usa AF no centro sem cancelamento automático. Exposição `locked` usa `Camera2Interop` com `CONTROL_AE_LOCK`; nem todo aparelho ou driver suporta as opções. Não confundir EV com ISO/tempo de obturador manual. Recomendo começar com `auto` e travar somente depois de testar.

A resolução é selecionada automaticamente pelo CameraX no modo de qualidade máxima, **não garante 50 MP**; consulte a dimensão real do JPEG obtido.

## Teste com a tela desligada

1. Mantenha o Android carregando com boa ventilação, inicie o serviço com a tela acesa e confirme `status: ready`.
2. Configure Wi-Fi para não ficar suspenso, e defina o aplicativo como **Sem restrições** na otimização de bateria quando disponível no fabricante.
3. No Raspberry Pi, execute `./scripts/test_api.sh "$HOST"`.
4. Desligue a tela com o botão físico e execute o mesmo teste imediatamente, após 5 minutos e após 1 hora.
5. Verifique fotos reais com `identify foto.jpg` ou `file foto.jpg`. Examine data/hora e consistência da exposição/foco.
6. Experimente retirar e voltar o Wi-Fi; confirme que a API volta a responder. Reinicie o Android e confirme o comportamento: no Android 14 ou anterior o serviço volta sozinho; no Android 15+ é preciso abrir o app uma vez.

### Teste cron no Pi

```bash
mkdir -p /srv/backup/remotecam/$(date +%F)
HOST=http://10.0.0.50:8080
DEST=/srv/backup/remotecam/$(date +%F)/$(date +%Y%m%d_%H%M%S).jpg
curl -fsS --connect-timeout 3 --max-time 50 \
  "$HOST/photo.jpg" -o "$DEST.part" && mv "$DEST.part" "$DEST"
```

Esse é só o comando de captura. Faça a agenda e nomes de arquivos via cron/script do Pi, **não** no Android.

O `scripts/timelapse-cron.sh` registra o corpo dos erros HTTP em
`CAPTURA_API_ERRO`, os erros de transporte em `CAPTURA_CURL_ERRO` e a causa
da rejeição de um JPEG em `CAPTURA_JPEG_INVALIDO`. Esses detalhes são limitados
a 2048 bytes por mensagem e escapados para manter cada registro em uma linha.
Após esgotar as tentativas, preserva a última resposta em `.jpg.part` (se
recebida) e consulta `/health` e `/diagnostics`, salvando as respostas nos
arquivos `.jpg.part.health` e `.jpg.part.diagnostics` ao lado dela. O health
também aparece no log; a coleta é posterior à falha e pode refletir outro estado.

`409` com `{"error":"camera busy"}` indica captura ou alteração de configuração
em andamento. `ready=true` significa câmera inicializada e pode coexistir com
`busy=true`. Se uma captura atingir o timeout e o CameraX não entregar o callback,
o app mantém `busy=true`; procure `capture_start`, `capture_timeout`,
`capture_saved` e `capture_error` no diário para investigar. Nesse caso, pode
ser necessário reiniciar o app; o cron agora tenta essa recuperação pelo ADB.

### Recuperação automática pelo ADB no cron

O cron tenta reiniciar o RemoteCam quando `/health` continua sem resposta,
inválido, sem `ready=true` ou com `busy=true` após três consultas. Também tenta
recuperar após a primeira captura com erro HTTP, falha de transporte ou JPEG
inválido, antes da segunda tentativa. Um JPEG íntegro com HTTP 200 continua
sendo aceito mesmo se o curl terminar com erro. Falhas locais de gravação e
backup não disparam recuperação do app.

A sequência é: verificar ADB, salvar logcat e diário, executar
`am force-stop net.elbriga.remotecam`, executar
`am start -W -n net.elbriga.remotecam/.MainActivity`, consultar `/health` até
três vezes e continuar a captura se a API estiver pronta. Requer o APK que
inicia o serviço automaticamente ao abrir. O início pelo ADB depende de o
Android permitir abrir a Activity e das permissões já concedidas; a confirmação
é a resposta da API, não apenas o retorno do comando ADB.

No Pi, instale `adb` e `timeout` (pacote `coreutils`) e faça o pareamento **com o
mesmo usuário que executa o cron**. Um pareamento feito como outro usuário não
é suficiente. Verifique `adb devices` nesse usuário. Se houver mais de um
aparelho, configure explicitamente o serial correto. Exemplo no crontab:

```cron
# Porta de CONEXÃO mostrada em Depuração sem fio, não 8080 nem a de pareamento.
REMOTECAM_ADB_SERIAL=10.0.1.23:45678
*/2 * * * * /usr/local/bin/timelapse-cron.sh cron >> /var/log/remotecam-cron.log 2>&1
```

O serial também pode ser editado na configuração do script ou passado como
variável de ambiente. Sem serial, o ADB precisa ter exatamente um dispositivo
conectado; o script não escolhe o primeiro entre vários. Com `IPv4:PORTA`,
salva o endereço completo da última conexão autorizada em `$ESTADO/adb-serial`
(por padrão `/var/lib/remotecam/adb-serial`, permissão 600, substituição atômica).
Em cada recuperação tenta, nesta ordem: o endereço salvo, o configurado,
conexões existentes em `adb devices`, anúncios `_adb-tls-connect._tcp` de
`adb mdns services` e busca TCP nas portas 30000–65535 do **mesmo IPv4**.
Ignora cache e anúncios de outros IPs. Cada candidato precisa passar por
`adb get-state` com resultado `device` antes de ser salvo ou usado para reiniciar.

A busca TCP usa `python3` da biblioteca padrão, até 128 conexões simultâneas,
timeout de 0,8 s por porta e limite total de 60 s para a busca; as validações
ADB acrescentam até 10 s por candidato. Em redes lentas, algumas portas podem
não ser encontradas dentro desse limite. Sem Python, as outras estratégias
continuam disponíveis. A descoberta ocorre quando a recuperação precisa de
ADB; uma API saudável não dispara busca de portas. O IP do aparelho ainda
precisa permanecer correto na configuração.

Para descobrir/conectar e atualizar o arquivo **sem reiniciar o aplicativo**:

```bash
./scripts/timelapse-cron.sh adb
cat /var/lib/remotecam/adb-serial
```

Se aparecer `ROTINA_OCUPADA` e a execucao estiver travada, libere com o mesmo
usuario do cron (ou root):

```bash
./scripts/timelapse-cron.sh limpa
./scripts/timelapse-cron.sh foto
```

`limpa` interrompe a execucao manual ou cron que segura o lock, incluindo
filhos que herdaram o lock, e forca o encerramento apos 4 segundos se preciso.
Confirma a liberacao e remove o registro `cron.pid`, sem apagar fotos ou o
arquivo de lock. O agendamento do cron continua ativo.

Se a depuração estiver desligada ou sem autorização, o script registra
`ADB_NAO_CONECTADO`, preserva o cache anterior e não consegue reiniciar o app.
Não faz pareamento automático. Procure também `ADB_BUSCA_PORTAS` e
`ADB_PORTA_SALVA` no log.

Há limite de **um reinício por execução** e intervalo mínimo de **300 segundos**
entre tentativas de reinício, persistido em `$ESTADO/adb-ultimo-reinicio`.
O intervalo também vale se o comando de início falhar. Para desativar a
recuperação, defina `REMOTECAM_ADB_RECUPERAR=0`. O modo `status` também usa
recuperação, assim como `cron` e `foto`.

A última coleta anterior ao reinício fica em `$ESTADO/diagnosticos-adb/`
(logcat, `journal.tar` e motivo). Cada recuperação substitui essa coleta;
a extração do diário requer APK debug e pode falhar sem impedir a recuperação.
A resposta da primeira captura com erro é preservada em `.jpg.part.antes-adb`.
Procure no log `ADB_REINICIO_INICIO`, `ADB_START`, `ADB_RECUPERACAO_OK`,
`ADB_RECUPERACAO_FALHOU` e `ADB_RECUPERACAO_ADIADA`.

Todos os comandos ADB têm timeout. Em falhas prolongadas, a combinação de
consultas HTTP, recuperação, capturas e backup pode exceder dois minutos;
a próxima execução mantém o comportamento existente de interromper o cron
anterior. O cooldown persistido impede um novo reinício imediato nesse caso.

Teste simulado, sem acessar o celular:

```bash
python3 scripts/test-cron-recovery.py
```

## Estrutura

```
lib/main.dart                                      Interface Flutter / controles de serviço
android/app/src/main/AndroidManifest.xml          Permissões / serviço camera
android/app/build.gradle.kts                      Modelo de dependências (script preserva o gerado)
android/app/src/main/kotlin/net/elbriga/remotecam/
  MainActivity.kt                                 Flutter MethodChannel + permissão de câmera
  CameraForegroundService.kt                      CameraX + WakeLocks + controles
  CameraHttpServer.kt                             Servidor HTTP binário sem dependências extras
scripts/test_api.sh                               Teste de status, parâmetros e JPEG
criar-projeto.sh                                  Gera scaffolding Flutter Android
```

## Limitações e segurança

- O serviço **precisa ser iniciado pelo usuário enquanto o app está visível** (restrição do Android 14+ para serviços `camera`). Depois disso ele é resiliente:
  - `START_STICKY`: se o Android matar o processo por falta de memória, o sistema recria o serviço sozinho.
  - Um watchdog interno (a cada 10 s) religa a câmera, o servidor HTTP e os WakeLocks se algum deles falhar.
  - Otimização de bateria: o app pede para ser colocado em "Sem restrições" (evita que o Doze suspenda CPU/Wi-Fi com a tela apagada).
  - Reinício do aparelho: um `BOOT_COMPLETED` receiver religa o serviço no Android 14 ou anterior. A partir do Android 15 (targetSdk 35+) o sistema proíbe iniciar FGS do tipo `camera` no boot, então nesse caso é preciso abrir o app uma vez após cada reboot.
- Tela desligada ≠ garantia de operação ininterrupta. Alguns firmwares encerram serviços mesmo com Foreground Service / WakeLock; também podem existir restrições de Doze, privacidade da câmera, temperatura e Wi-Fi. Refaça testes no modelo comprado.
- Um **Force stop** (encerrar à força nas configurações) mata tudo e só um toque no app religa. Fora isso, se o processo for morto pelo sistema, o serviço volta sozinho.
- Os locks mantêm CPU e rádio Wi-Fi ativos; implicam consumo/temperatura maiores. Não deixe celular com bateria degradada em estufa quente/úmida sem controle térmico.
- Sem TLS e sem autenticação: tráfego HTTP é legível na LAN; NÃO faça port-forward, nem publique via Cloudflare Tunnel sem autenticação e TLS adicionais.
- A API é intencionalmente simples para `curl`. Cada conexão é encerrada após a resposta; HTTP keepalive, chunked requests e TLS não estão implementados.
- Antes de uso prolongado, valide disponibilidade por 24–72h, dimensões JPEG e vazamento de recursos / temperatura.

## Diagnóstico

O serviço grava eventos no logcat (tag `RemoteCam`) e em `files/diagnostics/`
no armazenamento privado do app. São quatro arquivos de aproximadamente 2 MiB,
com rotação, preservados ao reiniciar o serviço/processo e atualizar o APK.
Desinstalar ou limpar os dados apaga o histórico. Horários `time` são UTC;
`elapsedMs` usa o relógio monotônico desde o boot. `session` identifica cada
instância do serviço e `pid` identifica o processo.

A instrumentação inclui:

- início/destruição do serviço, reinício sticky, remoção da tarefa e pressão de memória;
- estado/erros da câmera, início, callback, tamanho e timeout das capturas;
- conexões HTTP aceitas, requisições, término/duração, exceções e fila saturada;
- mudanças do Wi-Fi e endereços de rede;
- heartbeat a cada 30 s em uma thread independente da thread principal, com
  estado da API, locks, idade do watchdog, rede, memória, Doze, economia de
  energia, temperatura da bateria e estado térmico (Android 10+);
- últimos cinco encerramentos de processo reportados pelo Android, registrados
  ao iniciar o serviço (Android 11+). Os códigos `reason` são os de
  [ApplicationExitInfo](https://developer.android.com/reference/android/app/ApplicationExitInfo).
  Esse histórico depende dos registros disponíveis no sistema; não garante uma
  causa precisa em todos os aparelhos.

O `/health` acrescenta `session`, `pid`, `watchdogAgeMs` e `http` (thread/socket
ativos, conexões aceitas/concluídas/rejeitadas, workers ativos, fila e última
conexão aceita). `http.alive` verifica a thread de accept e o socket; não é um
probe HTTP nem garante que os workers consigam responder.

### Quedas na MIUI 14: diagnóstico de 10/12/2026

No Xiaomi M2101K7BNY, firmware `V14.0.11.0.TKLEUXM` (Android 13), o diário
registrou 25 encerramentos distintos com `reason=13` e descrição
`ScreenOffCPUCheckKill`. O `dumpsys activity exit-info` confirmou os registros.
O processo era encerrado pelo controle de CPU da MIUI com a tela apagada,
inclusive com `batteryOptimizationIgnored=true`, CPU/Wi-Fi locks ativos,
rede conectada e câmera pronta. Abrir o aplicativo novamente iniciava outro
processo, sujeito ao mesmo controle. O watchdog dentro do processo não pode
recuperá-lo depois que o sistema o mata.

A análise de `miui-services.jar` desse aparelho mostrou que a política 22
(`ProcessPowerCleaner.killActiveProcess`) consulta os aplicativos bloqueados
em Recentes antes de matar por CPU. Nesse caminho o firmware passa o UID do
processo como identificador de usuário; por isso a proteção foi adicionada
tanto ao usuário 0 quanto à lista global interna `-100`. Isso é diferente
da isenção de Doze. A lista anterior foi preservada e nenhum pacote de sistema
foi removido ou desativado.

Comandos **específicos desse firmware**, executados no Pi (a porta de depuração
pode mudar). Os códigos Binder foram conferidos em `miui-framework.jar` do
próprio aparelho; não os reutilize em outro firmware sem verificar:

```bash
SERIAL=10.0.1.23:46473
adb connect "$SERIAL"
adb -s "$SERIAL" shell service call ProcessManager 3 s16 net.elbriga.remotecam i32 0 i32 1
adb -s "$SERIAL" shell service call ProcessManager 3 s16 net.elbriga.remotecam i32 -100 i32 1
adb -s "$SERIAL" shell settings get system locked_apps
adb -s "$SERIAL" shell dumpsys ProcessManager
# Consulta para o UID 10307 observado nesse aparelho (retornou true / 00000001):
adb -s "$SERIAL" shell service call ProcessManager 9 s16 net.elbriga.remotecam i32 10307
```

Para desfazer apenas essas inclusões, repita as duas chamadas com o último
`i32 0` em vez de `i32 1`. A persistência foi conferida em `locked_apps` e
na seção `LO` de `ProcessManager`; ainda é necessário observar a operação por
24–72 h e verificar novamente após reiniciar/atualizar o Android. Após a mudança,
o APK release atualizado capturou JPEG válido de 2448 × 3264 pela rede com
`mWakefulness=Dozing`, mantendo a mesma sessão do serviço e sem erros.

O cron também estava tentando a porta antiga `46693`, que recusava conexão;
isso impedia a recuperação pelo ADB. O serial foi atualizado para `46473`,
e o script agora preserva o valor de `REMOTECAM_ADB_SERIAL` fornecido pelo
ambiente (antes o sobrescrevia). Sem depuração sem fio ativa e autorizada,
a recuperação pelo Pi continua indisponível.

A interface agora suspende consultas e enumeração de rede quando está em
segundo plano. O heartbeat inclui `processCpuTimeMs` (CPU acumulada do processo)
e `debuggable`; a diferença entre amostras dividida pelo tempo transcorrido
permite medir CPU sem manter `top` rodando. As threads da câmera continuam
ativas entre fotos e também consomem CPU; a pausa da UI não elimina esse custo.

Instale o APK debug sem desinstalar a versão anterior:

```bash
flutter build apk --debug
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

Abra o app para iniciar o serviço automaticamente e deixe o cron rodar. Enquanto a API responde:

```bash
curl -fsS --connect-timeout 3 --max-time 30 \
  http://10.0.1.23:8080/diagnostics -o remotecam.jsonl
```

**Quando ficar offline, antes de reiniciar o app**, conecte por USB e colete:

```bash
./scripts/collect-diagnostics.sh
# Inclui diário via run-as (requer APK debug), logcat e dumpsys de
# serviço, encerramentos, energia, Wi-Fi, conectividade e bateria.
# Para acompanhar ao vivo:
adb logcat -v threadtime -s RemoteCam:* AndroidRuntime:*
```

USB pode acordar o aparelho e alterar seu estado de energia. O diário anterior
à conexão é a principal evidência. O script funciona sem a API e não reinicia
o app. Se precisar abrir/iniciar o serviço depois, faça uma segunda coleta
para incluir `previous_process_exit`. Os dumps completos podem conter dados
de rede e de outros apps; revise antes de compartilhar.

| Evidência | Hipótese a investigar |
|---|---|
| Heartbeat continua, Wi-Fi some ou IP muda, não há novos `http_accept` | rede, DHCP, roteador ou caminho entre Pi e celular |
| Heartbeat continua e `watchdogAgeMs` cresce muito além de 10 s | thread principal atrasada/travada |
| `activeWorkers` e `queued` elevados, aceites sem término, `http_rejected` | workers bloqueados, clientes lentos ou saturação |
| `capture_start` seguido de `capture_timeout`, sem callback | câmera/driver ou executor de captura bloqueado |
| Diário para abruptamente e surge nova sessão/PID | morte de processo ou reboot; consultar exit-info/logcat |
| Grande `heartbeatGapMs` sem nova sessão | suspensão do aparelho ou atraso da thread; correlacionar energia e rede |
| `http_accept_error`, `http_start_error` ou `http_restart` | falha do listener/bind; consultar a exceção |

Ausência de `service_destroy` não prova crash: o Android pode matar o processo
sem chamar `onDestroy`. O diário é gravado a cada evento, sem `fsync`; desligamento
abrupto pode perder registros recentes. A retenção depende do volume de eventos.
No Pi, preserve também stderr e o código de saída do curl: `http=000` sozinho
não distingue timeout, conexão recusada e falha de conexão.

A implementação acompanha APIs AndroidX CameraX 1.6.2, usando `LifecycleService` para gerenciar os recursos independentemente da UI. Para incluir gravação em microSD, ISO/shutter manuais, startup supervisionado ou streaming, prefira adicionar endpoints separados no futuro.
