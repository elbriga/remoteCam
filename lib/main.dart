import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const RemoteCamApp());
}

class RemoteCamApp extends StatelessWidget {
  const RemoteCamApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'RemoteCam',
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark(useMaterial3: true),
        home: const CameraPage(),
      );
}

class CameraPage extends StatefulWidget {
  const CameraPage({super.key});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> with WidgetsBindingObserver {
  static const channel = MethodChannel('net.elbriga.remotecam/control');
  Map<String, dynamic> _info = {};
  String? _error;
  String? _apiResult;
  Uint8List? _preview;
  String _ip = 'verificando...';
  bool _working = false;
  Timer? _poll;
  bool _autoStartPending = true;

  bool get _running => _info['running'] == true;
  bool get _batteryIgnored => _info['batteryOptimizationIgnored'] == true;
  String get _baseUrl => 'http://127.0.0.1:${_info['port'] ?? 8080}';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
    // Aguarda a primeira tela visivel antes de iniciar o FGS de camera.
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoStart());
    _updatePolling();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _updatePolling();
    if (state == AppLifecycleState.resumed) {
      _refresh();
      _autoStart();
    }
  }

  void _updatePolling() {
    _poll?.cancel();
    _poll = null;
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _poll = Timer.periodic(const Duration(seconds: 3), (_) => _refresh());
    }
  }

  void _autoStart() {
    if (!mounted ||
        !_autoStartPending ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    // Uma tentativa por abertura: voltar de uma permissao ou tocar em Parar
    // nao deve disparar outra partida automatica.
    _autoStartPending = false;
    if (!_running) _do('start');
  }

  Future<void> _refresh() async {
    if (!mounted ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    try {
      final info = await channel.invokeMapMethod<String, dynamic>('info');
      final interfaces =
          await NetworkInterface.list(type: InternetAddressType.IPv4);
      final ips = interfaces
          .expand((nic) => nic.addresses)
          .where((addr) => !addr.isLoopback)
          .map((addr) => addr.address)
          .toSet()
          .toList();
      if (!mounted ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      setState(() {
        _info = info ?? {};
        _ip = ips.isEmpty ? '(sem IP IPv4)' : ips.join(' / ');
      });
    } catch (error) {
      if (mounted &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        setState(() => _error = error.toString());
      }
    }
  }

  Future<void> _do(String method) async {
    if (_working) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await channel.invokeMethod(method);
      await Future<void>.delayed(const Duration(milliseconds: 450));
      if (!mounted) return;
      await _refresh();
      if (!mounted) return;
      // Na primeira partida, abre o pedido para tirar o app da otimizacao
      // de bateria; sem isso o Doze pode suspender o servico com a tela apagada.
      if (method == 'start' && !_batteryIgnored) {
        await channel.invokeMethod('requestIgnoreBatteryOptimizations');
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _requestBattery() async {
    if (_working) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await channel.invokeMethod('requestIgnoreBatteryOptimizations');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await _refresh();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<Uint8List> _get(String path) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.getUrl(Uri.parse('$_baseUrl$path'));
      final response =
          await request.close().timeout(const Duration(seconds: 40));
      final data = await response
          .fold<List<int>>(<int>[], (bytes, chunk) => bytes..addAll(chunk));
      if (response.statusCode != 200) {
        throw HttpException(
            'HTTP ${response.statusCode}: ${String.fromCharCodes(data)}');
      }
      return Uint8List.fromList(data);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _testPhoto() async {
    if (_working) return;
    setState(() {
      _working = true;
      _error = null;
      _apiResult = 'Capturando...';
    });
    try {
      final data = await _get('/photo.jpg');
      if (mounted) {
        setState(() {
          _preview = data;
          _apiResult = 'JPEG recebido: ${data.length} bytes';
        });
      }
      await _refresh();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final status = _info['status'] ?? 'desconhecido';
    return Scaffold(
      appBar: AppBar(title: const Text('RemoteCam 0.2.1 · HTTP')),
      body: ListView(
        padding: const EdgeInsets.all(18),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Serviço: $status',
                        style: Theme.of(context).textTheme.titleLarge),
                    const SizedBox(height: 8),
                    Text('Capturas: ${_info['captures'] ?? 0}'),
                    Text('Última foto: ${_info['lastCapture'] ?? '—'}'),
                    if (_info['error'] != null)
                      Text('Erro nativo: ${_info['error']}',
                          style: const TextStyle(color: Colors.orangeAccent)),
                    const SizedBox(height: 12),
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      FilledButton.icon(
                          onPressed:
                              _working || _running ? null : () => _do('start'),
                          icon: const Icon(Icons.play_arrow),
                          label: const Text('Iniciar serviço')),
                      OutlinedButton.icon(
                          onPressed:
                              _working || !_running ? null : () => _do('stop'),
                          icon: const Icon(Icons.stop),
                          label: const Text('Parar')),
                      OutlinedButton.icon(
                          onPressed:
                              _working || status != 'ready' ? null : _testPhoto,
                          icon: const Icon(Icons.camera_alt),
                          label: const Text('Testar foto')),
                    ]),
                    const SizedBox(height: 12),
                    if (_batteryIgnored)
                      const Row(children: [
                        Icon(Icons.battery_full, color: Colors.greenAccent),
                        SizedBox(width: 8),
                        Expanded(
                            child: Text(
                                'Isenção de bateria do Android ativa. O fabricante ainda pode limitar o app em segundo plano.')),
                      ])
                    else ...[
                      const Row(children: [
                        Icon(Icons.battery_alert, color: Colors.orangeAccent),
                        SizedBox(width: 8),
                        Expanded(
                            child: Text(
                                'Otimização de bateria ATIVA — pode suspender o serviço com a tela apagada.',
                                style: TextStyle(color: Colors.orangeAccent))),
                      ]),
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: _working ? null : _requestBattery,
                        icon: const Icon(Icons.battery_charging_full),
                        label: const Text('Desativar otimização de bateria'),
                      ),
                    ],
                  ]),
            ),
          ),
          const SizedBox(height: 14),
          const Text('Rede / API',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          SelectableText(
              'IP do Android: $_ip\nPorta: ${_info['port'] ?? 8080}\nGET /health\nGET /photo.jpg\nGET /settings\nPUT /settings'),
          if (_apiResult != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(_apiResult!),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(_error!,
                  style: const TextStyle(color: Colors.orangeAccent)),
            ),
          if (_preview != null)
            Card(
              clipBehavior: Clip.antiAlias,
              child: Image.memory(_preview!,
                  fit: BoxFit.contain, gaplessPlayback: true),
            ),
          const SizedBox(height: 16),
          const Text(
              'A tela pode apagar depois de iniciar o serviço. '
              'O Android mantém uma notificação de câmera em uso. '
              'Deixe o celular no Wi-Fi e, de preferência, ligado na energia.',
              style: TextStyle(color: Colors.white70)),
          const SizedBox(height: 14),
          const Text(
              'Não encerre à força o aplicativo nas configurações (Force stop). '
              'Se o Android matar o processo por falta de memória, ele recria o serviço sozinho. '
              'Após reiniciar o celular, o serviço volta automaticamente no Android 14 ou anterior; '
              'no Android 15+ é preciso abrir o app uma vez.',
              style: TextStyle(color: Colors.white54)),
        ],
      ),
    );
  }
}
