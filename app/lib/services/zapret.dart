import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_log_service.dart';

/// Обход DPI: автоматическая эскалация и zapret (github.com/bol-van/zapret, MIT).
///
/// Ступени, по которым приложение поднимается само, если туннель «подключён», а
/// через него не отвечает ни одна локация (типичная картина, когда провайдер
/// режет рукопожатие с VPN-сервером по сигнатуре):
///   0 — обычное подключение;
///   1 — фрагментация собственного TLS-рукопожатия ядром (tls_fragment);
///   2 — zapret: на Windows — winws (WinDivert, поддельные пакеты и перестановка
///       сегментов), на Android — tpws в режиме SOCKS (нарезка и перестановка
///       сегментов, разбиение TLS-записи; root не нужен);
///   3 — zapret со второй стратегией.
/// Сработавшая ступень запоминается на 12 часов: следующее подключение сразу
/// начинается с неё.
///
/// Против «белых списков» (оператор пропускает только российские адреса) обход
/// DPI не помогает — там нужен российский вход.

/// Ступень обхода.
class DpiStage {
  static const off = 0;
  static const fragment = 1;
  static const zapret = 2;
  static const zapretAlt = 3;

  static String title(int stage) => switch (stage) {
        fragment => 'фрагментация TLS',
        zapret => 'zapret',
        zapretAlt => 'zapret (вторая стратегия)',
        _ => 'без обхода',
      };
}

/// Когда подниматься на следующую ступень. Чистая логика — проверяется тестами.
class DpiAutoPolicy {
  DpiAutoPolicy({this.emptyRunsToEscalate = 2});

  /// Сколько замеров подряд без единого ответа — повод для следующей ступени.
  final int emptyRunsToEscalate;
  int _emptyRuns = 0;

  int get emptyRuns => _emptyRuns;

  void reset() => _emptyRuns = 0;

  /// Следующая ступень после [current] или null — выше некуда.
  static int? next(int current, {required bool zapretAvailable}) {
    if (current < DpiStage.fragment) return DpiStage.fragment;
    if (!zapretAvailable) return null;
    if (current < DpiStage.zapret) return DpiStage.zapret;
    if (current < DpiStage.zapretAlt) return DpiStage.zapretAlt;
    return null;
  }

  /// Итог очередного замера задержек через туннель. Возвращает ступень, на
  /// которую пора переподключиться, или null — менять ничего не нужно.
  int? onLatencyRun({
    required bool anyAnswered,
    required int current,
    required bool zapretAvailable,
  }) {
    if (anyAnswered) {
      _emptyRuns = 0;
      return null;
    }
    _emptyRuns++;
    if (_emptyRuns < emptyRunsToEscalate) return null;
    final to = next(current, zapretAvailable: zapretAvailable);
    if (to != null) _emptyRuns = 0;
    return to;
  }
}

/// Аргументы стратегий zapret. Вынесены отдельно, чтобы проверять тестами без
/// запуска самих программ.
class ZapretArgs {
  /// Порты VPN-серверов в фильтре (443 — всегда).
  static List<int> ports(Iterable<int> serverPorts) {
    final set = <int>{443, ...serverPorts.where((p) => p > 0 && p < 65536)};
    final list = set.toList()..sort();
    return list.take(40).toList();
  }

  /// winws (Windows): перехват WinDivert только TCP на портах серверов, десинхронизация
  /// только первых пакетов TLS — остальной трафик не трогается.
  static List<String> winws(Iterable<int> serverPorts, {int strategy = 0}) {
    final p = ports(serverPorts).join(',');
    final desync = strategy == 0
        ? <String>[
            '--dpi-desync=fake,multidisorder',
            '--dpi-desync-split-pos=1,midsld',
            '--dpi-desync-fooling=badseq',
            '--dpi-desync-repeats=6',
            '--dpi-desync-fake-tls-mod=rnd,dupsid,sni=www.google.com',
          ]
        : <String>[
            '--dpi-desync=fake,multisplit',
            '--dpi-desync-split-pos=1,sniext+1',
            '--dpi-desync-fooling=badseq',
            '--dpi-desync-repeats=8',
            '--dpi-desync-fake-tls-mod=rnd,rndsni,dupsid',
          ];
    return <String>['--wf-tcp=$p', '--filter-tcp=$p', ...desync];
  }

  /// tpws (Android, без root): локальный SOCKS5, через который ядро ходит к
  /// VPN-серверу; первые байты TLS режутся и переставляются на уровне сокета.
  static List<String> tpwsSocks(int port, {int strategy = 0}) {
    final common = <String>[
      '--socks',
      '--bind-addr=127.0.0.1',
      '--port=$port',
    ];
    final tamper = strategy == 0
        ? <String>['--split-pos=1,midsld', '--disorder']
        : <String>['--tlsrec=sniext+1', '--split-pos=1,midsld', '--oob'];
    return <String>[...common, ...tamper];
  }
}

/// Запуск и остановка zapret на текущей платформе.
abstract class ZapretRuntime {
  static ZapretRuntime? _instance;

  static ZapretRuntime get instance => _instance ??= Platform.isWindows
      ? _WindowsZapret()
      : Platform.isAndroid
          ? _AndroidZapret()
          : _NoZapret();

  @visibleForTesting
  static set debugInstance(ZapretRuntime? r) => _instance = r;

  /// Есть ли zapret на этом устройстве (файлы на месте).
  Future<bool> available();

  /// Работает ли сейчас.
  bool get running;

  /// Локальный SOCKS-порт для ядра (Android/tpws). null — zapret работает на
  /// уровне пакетов (Windows/winws) и в конфиг ядра ничего добавлять не нужно.
  int? get socksPort;

  /// Запустить с выбранной стратегией для портов серверов сессии.
  Future<void> start(Iterable<int> serverPorts, {int strategy = 0});

  Future<void> stop();
}

class _NoZapret extends ZapretRuntime {
  @override
  Future<bool> available() async => false;
  @override
  bool get running => false;
  @override
  int? get socksPort => null;
  @override
  Future<void> start(Iterable<int> serverPorts, {int strategy = 0}) async {}
  @override
  Future<void> stop() async {}
}

/// Windows: `zapret\winws.exe` рядом с приложением (кладёт сборка). Приложение
/// и так запускается от администратора (TUN), этого же требует WinDivert.
class _WindowsZapret extends ZapretRuntime {
  Process? _proc;
  String? _key;

  String get _dir {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    return '$exeDir${Platform.pathSeparator}zapret';
  }

  String get _exe => '$_dir${Platform.pathSeparator}winws.exe';

  @override
  Future<bool> available() async =>
      File(_exe).existsSync() &&
      File('$_dir${Platform.pathSeparator}WinDivert.dll').existsSync() &&
      File('$_dir${Platform.pathSeparator}WinDivert64.sys').existsSync();

  @override
  bool get running => _proc != null;

  @override
  int? get socksPort => null;

  @override
  Future<void> start(Iterable<int> serverPorts, {int strategy = 0}) async {
    final args = ZapretArgs.winws(serverPorts, strategy: strategy);
    final key = args.join(' ');
    if (_proc != null && _key == key) return;
    await stop();
    await _killOrphans();
    final proc = await Process.start(_exe, args, workingDirectory: _dir);
    _proc = proc;
    _key = key;
    proc.stdout.drain<void>();
    proc.stderr.drain<void>();
    unawaited(proc.exitCode.then((code) {
      if (identical(_proc, proc)) {
        _proc = null;
        _key = null;
        unawaited(AppLogService.instance.log(
            'zapret (winws) завершился с кодом $code',
            level: AppLogLevel.warning));
      }
    }));
    unawaited(AppLogService.instance.log(
        'zapret (winws) запущен: стратегия ${strategy + 1}, порты ${ZapretArgs.ports(serverPorts).join(',')}'));
  }

  /// winws, оставшийся от прошлого запуска приложения, — только наш (по пути),
  /// чужой zapret пользователя не трогаем.
  Future<void> _killOrphans() async {
    final dir = _dir.replaceAll("'", "''");
    try {
      await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        "Get-Process winws -ErrorAction SilentlyContinue | Where-Object { \$_.Path -like '$dir*' } | Stop-Process -Force",
      ]).timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  bool _orphansChecked = false;

  @override
  Future<void> stop() async {
    final proc = _proc;
    _proc = null;
    _key = null;
    if (proc == null) {
      // Приложение могли закрыть, не дав погасить winws, — один раз за запуск
      // убираем такой осиротевший процесс.
      if (!_orphansChecked) {
        _orphansChecked = true;
        await _killOrphans();
      }
      return;
    }
    proc.kill();
    try {
      await proc.exitCode.timeout(const Duration(seconds: 3));
    } catch (_) {
      await _killOrphans();
    }
  }
}

/// Android: `libtpws.so` из папки нативных библиотек приложения (её Android
/// разрешает запускать). Работает как локальный SOCKS5; сам процесс относится к
/// приложению, а приложение исключено из туннеля — петли нет.
class _AndroidZapret extends ZapretRuntime {
  static const _channel = MethodChannel('vpnonline/native_stats');
  static const _port = 16521;
  Process? _proc;
  String? _key;
  String? _libDir;

  Future<String?> _binary() async {
    try {
      _libDir ??= await _channel.invokeMethod<String>('getNativeLibraryDir');
    } catch (_) {
      return null;
    }
    final dir = _libDir;
    if (dir == null || dir.isEmpty) return null;
    final f = File('$dir/libtpws.so');
    return f.existsSync() ? f.path : null;
  }

  @override
  Future<bool> available() async => await _binary() != null;

  @override
  bool get running => _proc != null;

  @override
  int? get socksPort => _proc == null ? null : _port;

  @override
  Future<void> start(Iterable<int> serverPorts, {int strategy = 0}) async {
    final bin = await _binary();
    if (bin == null) {
      throw StateError('zapret (tpws) не найден в приложении');
    }
    final args = ZapretArgs.tpwsSocks(_port, strategy: strategy);
    final key = args.join(' ');
    if (_proc != null && _key == key) return;
    await stop();
    final proc = await Process.start(bin, args);
    _proc = proc;
    _key = key;
    proc.stdout.drain<void>();
    proc.stderr.drain<void>();
    unawaited(proc.exitCode.then((code) {
      if (identical(_proc, proc)) {
        _proc = null;
        _key = null;
        unawaited(AppLogService.instance.log(
            'zapret (tpws) завершился с кодом $code',
            level: AppLogLevel.warning));
      }
    }));
    // Дать tpws открыть порт до того, как ядро начнёт к нему подключаться.
    for (var i = 0; i < 20; i++) {
      try {
        final s = await Socket.connect('127.0.0.1', _port,
            timeout: const Duration(milliseconds: 200));
        s.destroy();
        break;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    unawaited(AppLogService.instance
        .log('zapret (tpws) запущен: стратегия ${strategy + 1}'));
  }

  @override
  Future<void> stop() async {
    final proc = _proc;
    _proc = null;
    _key = null;
    if (proc == null) return;
    proc.kill();
    try {
      await proc.exitCode.timeout(const Duration(seconds: 3));
    } catch (_) {
      proc.kill(ProcessSignal.sigkill);
    }
  }
}
