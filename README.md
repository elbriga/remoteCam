# RemoteCam 0.2.1 — Flutter + CameraX + API HTTP com a tela apagada

Aplicativo Android para transformar um celular usado em uma câmera remota controlada por HTTP na rede local. Esta versão mantém **câmera, servidor HTTP e WakeLocks dentro de um Foreground Service Kotlin**, independente do ciclo de vida da tela Flutter.

**Estado:** código-fonte completo para gerar o aplicativo; **não compilado nem testado em aparelho físico neste ambiente**.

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

Ao abrir o RemoteCam, toque em **Iniciar serviço**, conceda permissão de câmera e de notificação se solicitado. Aguarde status `ready`, toque em **Testar foto**. Depois, bloqueie a tela normalmente. O serviço deve continuar ativo, com notificação persistente e conexões à API pela rede local.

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

```bash
adb logcat -s CameraX:* Camera2CameraControl:* AndroidRuntime:* RemoteCam:*
adb shell dumpsys activity services net.elbriga.remotecam
adb shell dumpsys power | grep -A2 'RemoteCam'
```

A implementação acompanha APIs AndroidX CameraX 1.6.2, usando `LifecycleService` para gerenciar os recursos independentemente da UI. Para incluir gravação em microSD, ISO/shutter manuais, startup supervisionado ou streaming, prefira adicionar endpoints separados no futuro.
