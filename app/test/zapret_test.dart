import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vpnonline_app/services/local_prefs.dart';
import 'package:vpnonline_app/services/tunnel_service.dart';
import 'package:vpnonline_app/services/zapret.dart';

const _vless = 'vless://11111111-1111-1111-1111-111111111111@srv.example.com:2083'
    '?type=tcp&security=reality&pbk=PUBKEY&sid=aa&sni=www.microsoft.com'
    '&fp=chrome&flow=xtls-rprx-vision#UK';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('автоматический обход: ступени', () {
    test('после двух замеров без ответа — фрагментация, потом zapret, потом вторая стратегия', () {
      final p = DpiAutoPolicy();
      var stage = DpiStage.off;
      expect(p.onLatencyRun(anyAnswered: false, current: stage, zapretAvailable: true), isNull);
      stage = p.onLatencyRun(anyAnswered: false, current: stage, zapretAvailable: true)!;
      expect(stage, DpiStage.fragment);
      p.onLatencyRun(anyAnswered: false, current: stage, zapretAvailable: true);
      stage = p.onLatencyRun(anyAnswered: false, current: stage, zapretAvailable: true)!;
      expect(stage, DpiStage.zapret);
      p.onLatencyRun(anyAnswered: false, current: stage, zapretAvailable: true);
      stage = p.onLatencyRun(anyAnswered: false, current: stage, zapretAvailable: true)!;
      expect(stage, DpiStage.zapretAlt);
      p.onLatencyRun(anyAnswered: false, current: stage, zapretAvailable: true);
      expect(p.onLatencyRun(anyAnswered: false, current: stage, zapretAvailable: true), isNull,
          reason: 'выше последней ступени не поднимаемся');
    });

    test('ответ хоть одной локации сбрасывает счёт', () {
      final p = DpiAutoPolicy();
      p.onLatencyRun(anyAnswered: false, current: 0, zapretAvailable: true);
      p.onLatencyRun(anyAnswered: true, current: 0, zapretAvailable: true);
      expect(p.onLatencyRun(anyAnswered: false, current: 0, zapretAvailable: true), isNull);
    });

    test('без zapret — только фрагментация', () {
      expect(DpiAutoPolicy.next(DpiStage.off, zapretAvailable: false), DpiStage.fragment);
      expect(DpiAutoPolicy.next(DpiStage.fragment, zapretAvailable: false), isNull);
    });
  });

  group('аргументы zapret', () {
    test('winws: перехват только TCP на портах серверов, 443 всегда', () {
      final a = ZapretArgs.winws([2083, 8443, 2083]);
      expect(a.first, '--wf-tcp=443,2083,8443');
      expect(a, contains('--filter-tcp=443,2083,8443'));
      expect(a, contains('--dpi-desync=fake,multidisorder'));
      expect(a.where((x) => x.startsWith('--wf-udp')), isEmpty);
    });

    test('winws: вторая стратегия отличается', () {
      expect(ZapretArgs.winws([443], strategy: 1), contains('--dpi-desync=fake,multisplit'));
    });

    test('tpws: локальный SOCKS только на 127.0.0.1', () {
      final a = ZapretArgs.tpwsSocks(16521);
      expect(a, containsAll(['--socks', '--bind-addr=127.0.0.1', '--port=16521', '--disorder']));
      expect(ZapretArgs.tpwsSocks(16521, strategy: 1), contains('--tlsrec=sniext+1'));
    });

    test('порты: мусор отброшен, не больше 40', () {
      expect(ZapretArgs.ports([0, 70000, 8443]), [443, 8443]);
      expect(ZapretArgs.ports(List.generate(100, (i) => 1000 + i)).length, 40);
    });
  });

  group('конфиг ядра с zapret (Android)', () {
    test('соединение к серверу идёт через SOCKS zapret', () {
      final config = jsonDecode(
              TunnelService.instance.buildConfigFromUri(_vless, zapretSocksPort: 16521))
          as Map<String, dynamic>;
      final outbounds = (config['outbounds'] as List).cast<Map<String, dynamic>>();
      final proxy = outbounds.firstWhere((o) => o['type'] == 'vless');
      expect(proxy['detour'], 'zapret');
      final z = outbounds.firstWhere((o) => o['tag'] == 'zapret');
      expect(z['type'], 'socks');
      expect(z['server'], '127.0.0.1');
      expect(z['server_port'], 16521);
    });

    test('фрагментация быстрая: куски 50-100 байт, пауза 1-3 мс (не секунды на соединение)', () {
      final config = jsonDecode(TunnelService.instance
              .buildConfigFromUri(_vless, dpiBypass: true, tlsFragmentSupported: true))
          as Map<String, dynamic>;
      final proxy = (config['outbounds'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((o) => o['type'] == 'vless');
      expect(proxy['tls_fragment'],
          {'enabled': true, 'size': '50-100', 'sleep': '1-3', 'method': 'tlsHello'});
    });

    test('без zapret конфиг прежний', () {
      final config =
          jsonDecode(TunnelService.instance.buildConfigFromUri(_vless)) as Map<String, dynamic>;
      final outbounds = (config['outbounds'] as List).cast<Map<String, dynamic>>();
      expect(outbounds.any((o) => o['tag'] == 'zapret'), isFalse);
      expect(outbounds.firstWhere((o) => o['type'] == 'vless').containsKey('detour'), isFalse);
    });
  });

  group('ступень для подключения', () {
    // LocalPrefs держит значения в памяти — задаём все четыре настройки явно.
    Future<int> stageWith(
        {bool auto = true, String mode = 'auto', int stage = 0, Duration ago = Duration.zero}) async {
      await TunnelService.instance.disconnect();
      final p = LocalPrefs.instance;
      await p.setBool(PrefKeys.dpiAuto, auto);
      await p.setString(PrefKeys.zapretMode, mode);
      await p.setInt(PrefKeys.dpiAutoStage, stage);
      await p.setInt(PrefKeys.dpiAutoStageAt,
          DateTime.now().subtract(ago).millisecondsSinceEpoch);
      return TunnelService.instance.debugResolveDpiStage();
    }

    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('сработавшая за 12 часов — сразу с неё; старая — забыта', () async {
      expect(await stageWith(stage: DpiStage.zapret), DpiStage.zapret);
      expect(await stageWith(stage: DpiStage.zapret, ago: const Duration(hours: 13)),
          DpiStage.off);
    });

    test('«zapret: всегда» и «выкл»; автообход выключен — без ступени', () async {
      expect(await stageWith(mode: 'always'), DpiStage.zapret);
      expect(await stageWith(mode: 'off', stage: DpiStage.zapretAlt), DpiStage.fragment);
      expect(await stageWith(auto: false, stage: DpiStage.zapret), DpiStage.off);
    });
  });
}
