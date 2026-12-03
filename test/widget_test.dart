import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remotecam/main.dart';

void main() {
  testWidgets('interface exibe controles da camera HTTP', (tester) async {
    await tester.pumpWidget(const RemoteCamApp());
    expect(find.text('RemoteCam 0.2.1 · HTTP'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Iniciar serviço'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
