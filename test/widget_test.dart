import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remotecam/main.dart';

void main() {
  const channel = MethodChannel('net.elbriga.remotecam/control');
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> calls;
  var denyCamera = false;

  setUp(() {
    calls = [];
    denyCamera = false;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      calls.add(call.method);
      if (call.method == 'info') {
        return {
          'running': false,
          'status': 'stopped',
          'batteryOptimizationIgnored': true
        };
      }
      if (call.method == 'start' && denyCamera) {
        throw PlatformException(
            code: 'CAMERA_DENIED', message: 'Autorize a camera');
      }
      return true;
    });
  });

  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> closeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('inicia automaticamente uma vez ao abrir e exibe controles',
      (tester) async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const RemoteCamApp());
    await tester.pump();
    expect(find.text('RemoteCam 0.2.1 · HTTP'), findsOneWidget);
    expect(
        find.widgetWithText(FilledButton, 'Iniciar serviço'), findsOneWidget);
    expect(calls.where((call) => call == 'start'), hasLength(1));

    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(calls.where((call) => call == 'start'), hasLength(1));
    await closeApp(tester);
  });

  testWidgets('aguarda app ativo para iniciar o servico', (tester) async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpWidget(const RemoteCamApp());
    await tester.pump();
    expect(calls, isNot(contains('start')));

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(calls.where((call) => call == 'start'), hasLength(1));
    await closeApp(tester);
  });

  testWidgets('permissao negada exibe erro e permite nova tentativa manual',
      (tester) async {
    denyCamera = true;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const RemoteCamApp());
    await tester.pump();
    expect(find.textContaining('CAMERA_DENIED'), findsOneWidget);

    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(calls.where((call) => call == 'start'), hasLength(1));

    await tester.tap(find.widgetWithText(FilledButton, 'Iniciar serviço'));
    await tester.pump();
    expect(calls.where((call) => call == 'start'), hasLength(2));
    await closeApp(tester);
  });

  testWidgets('suspende consultas da UI em segundo plano e retoma ao voltar',
      (tester) async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const RemoteCamApp());
    await tester.pump(const Duration(seconds: 1));

    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    final before = calls.where((call) => call == 'info').length;
    await tester.pump(const Duration(seconds: 12));
    expect(calls.where((call) => call == 'info'), hasLength(before));

    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(calls.where((call) => call == 'info').length, greaterThan(before));
    final resumed = calls.where((call) => call == 'info').length;
    await tester.pump(const Duration(seconds: 3));
    expect(calls.where((call) => call == 'info').length, greaterThan(resumed));
    expect(calls.where((call) => call == 'start'), hasLength(1));
    await closeApp(tester);
  });
}
