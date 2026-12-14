import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MethodChannel, PlatformException, MissingPluginException;
import 'package:flutter_singbox_client/flutter_singbox_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:app_settings/app_settings.dart';
import 'package:installed_apps/installed_apps.dart';
import 'ad_block_rules.dart';
import 'app_log_service.dart';
import 'location_names.dart';
import 'local_prefs.dart';
import 'singbox_runtime.dart';
import 'xray_runtime.dart';
import 'zapret.dart';

class TunnelService {
  TunnelService._()
      : _client = createSingboxRuntime(),
        _xray = XrayRuntime.forPlatform();
  static final TunnelService instance = TunnelService._();

  /// Отдельный экземпляр поверх заданного ядра — только для тестов.
  ///
  /// Почти все баги подключения последних недель были гонками между
  /// подключением, проверкой серверов и фоновыми задачами. Воспроизвести их
  /// на телефоне — дело случая; подменив ядро управляемой заглушкой, их можно
  /// гонять детерминированно, в каждой сборке.
  @visibleForTesting
  TunnelService.withRuntime(this._client, {XrayRuntime? xray})
      : _xray = xray ?? const NoXrayRuntime();

  final SingboxRuntimeClient _client;

  /// Ядро Xray рядом с sing-box — для серверов, которые sing-box не умеет
  /// (см. xray_runtime.dart).
  final XrayRuntime _xray;

  /// Xray нужен поднятой сессии: сторож держит его живым, «Отключить»
  /// гасит вместе с туннелем.
  bool _sessionUsesXray = false;

  /// Xray однажды не поднялся в этом запуске приложения — дальше серверы,
  /// которым он нужен, в сессию не берём: они только занимали бы место.
  bool _xrayBroken = false;

  // Верхняя граница на любой вызов в нативный код плагина.
  //
  // `_client.disconnect()`, `_client.getServiceState()` и остальные — это
  // MethodChannel-вызовы в Kotlin-код flutter_singbox_client (git-зависимость,
  // см. pubspec.yaml). Если нативная сторона не отвечает — застрявший
  // foreground VpnService случается на части прошивок, особенно после того как
  // ОС заморозила процесс в фоне, — await на такой строке не завершается
  // никогда, и весь код после него (сброс `_connecting`, finally, обновление
  // status) просто не выполняется. Отсюда кнопка "Отключить", залипшая в
  // "отключается", и зависание при повторном открытии приложения.
  //
  // Починить зависший нативный сервис отсюда нельзя, но Dart-сторона и
  // интерфейс висеть вместе с ним не должны: через 8 секунд управление
  // вернётся вызывающему коду через TimeoutException. Если сервис отпустит
  // позже сам, serviceStateStream всё равно пришлёт настоящее состояние.
  static const Duration _nativeCallTimeout = Duration(seconds: 8);

  Future<void> _disconnectNative() => _client.disconnect().timeout(_nativeCallTimeout);

  Future<dynamic> _getServiceStateNative() =>
      _client.getServiceState().timeout(_nativeCallTimeout);
  static const _nativeStatsChannel = MethodChannel('vpnonline/native_stats');
  bool _initialized = false;
  // Тумблер «Kill Switch» с экрана «Безопасность». Решает, показывать ли
  // пользователю, что защиты сейчас нет; восстановление туннеля от него
  // больше не зависит — см. _onStatusChanged.
  // Выключен по умолчанию — совпадает с fallback при чтении из LocalPrefs в
  // connect(), пока не переопределится сохранённым значением.
  bool _killSwitchEnabled = false;
  bool get killSwitchEnabled => _killSwitchEnabled;
  // См. PrefKeys.strictKillSwitch: "физически блокировать трафик", а не
  // только "пытаться переподключиться".
  bool _strictKillSwitchEnabled = false;
  // true, пока активна служебная блокирующая сессия (_engageHardKillSwitch):
  // чтобы не поднимать её повторно и чтобы disconnect()/connect() знали, что
  // снимать нужно именно её, а не обычную сессию.
  bool _hardKillSwitchEngaged = false;
  // true, пока идёт одноразовая тестовая сессия realCheckProfile(). Нужен
  // только чтобы disconnect()/connect() не стартовали поверх незавершённой
  // проверки; изоляция публичного status сделана временной отпиской от
  // стримов внутри самого realCheckProfile().
  bool _probeInProgress = false;

  // Сторож против вранья на экране: пока приложение показывает «Подключено»,
  // раз в несколько секунд спрашиваем нативную сторону, жив ли сервис на самом
  // деле. Без этого экран оставался с «ПОДКЛЮЧЕНО», когда VPN выключили не
  // кнопкой в приложении — из шторки или в системных настройках: событие
  // оттуда до нас не всегда доходит, а возврата из фона, на котором состояние
  // сверялось раньше, в этом случае не происходит вовсе.
  Timer? _stateWatchdogTimer;
  static const _stateWatchdogInterval = Duration(seconds: 5);
  // Сколько раз подряд нативная сторона сказала «не подключено». Верим не с
  // первого раза: при холодном старте и сразу после подъёма плагин ещё не
  // всегда привязан к foreground-сервису и честно отвечает «нет», хотя туннель
  // работает. Два ответа подряд врать уже не могут.
  int _watchdogNegativeReads = 0;

  /// Видно ли приложение на экране прямо сейчас. Ставится с экрана
  /// «Подключение», который и так следит за жизненным циклом.
  ///
  /// Нужно, чтобы отличить «пользователь выключил VPN» от «туннель оборвался
  /// сам». Из Dart эти два события приходят одинаковым «отключено»: кнопка в
  /// шторке и переключатель в системных настройках гасят сервис тем же путём,
  /// что и наша кнопка. Но выключает человек, глядя на экран, а обрывы от
  /// смены сети и засыпания случаются, когда приложение свёрнуто. Поэтому
  /// отключение при открытом приложении считаем намеренным и молча его не
  /// отменяем: человек и так видит «ОТКЛЮЧЕНО» и нажмёт кнопку, если хотел
  /// иначе. Цена обратной ошибки выше — приложение само включало VPN, который
  /// только что выключили руками.
  bool _appInForeground = true;
  set appInForeground(bool value) {
    final cameBack = value && !_appInForeground;
    _appInForeground = value;
    if (cameBack) _onAppCameToForeground();
  }

  /// Приложение открыли на живом туннеле. Раньше каждое открытие заново
  /// запускало разгон замера — два прогона по всей сессии подряд, два
  /// десятка рукопожатий, — потому что плагин присылает «подключено» при
  /// каждом возврате. Теперь числа уточняются одним прогоном и только если
  /// они устарели.
  void _onAppCameToForeground() {
    if (!isConnected || _sessionOutboundRemarks.length < 2) return;
    final last = _lastLatencyProbeAt;
    if (last != null &&
        DateTime.now().difference(last) < _latencyProbeInterval) {
      return;
    }
    Timer(const Duration(seconds: 3), () {
      if (_appInForeground) unawaited(_runLatencyProbe(force: true));
    });
  }

  /// Поднимать ли туннель обратно после неожиданного отключения.
  ///
  /// Вынесено отдельной функцией, чтобы правило можно было проверить тестом:
  /// цена ошибки в обе стороны высокая — либо приложение включает VPN, который
  /// только что выключили руками, либо не возвращает туннель, оборвавшийся в
  /// кармане.
  ///
  /// Свёрнутого приложения мало. Кнопка «Отключить» в уведомлении VPN,
  /// переключатель в настройках Android и запуск другого VPN тоже приходят
  /// сюда простым «отключено» — и почти всегда, когда открыто какое-то другое
  /// приложение. Прежнее правило «свёрнуто — значит обрыв» включало VPN
  /// обратно через три секунды после того, как человек выключил его сам, а
  /// при другом VPN ещё и выводило поверх него системный запрос разрешения:
  /// «VPN сам по себе включается». Поэтому обратно поднимаем только то, что
  /// упало у нас: перед «отключено» ядро сообщило об аварии.
  @visibleForTesting
  static bool shouldAutoReconnectAfterDrop(
          {required bool appInForeground, required bool coreCrashed}) =>
      !appInForeground && coreCrashed;

  /// Когда ядро последний раз сообщило об аварии (см. [isCoreCrashFault]).
  DateTime? _lastCoreCrashAt;

  /// Сколько после аварии ядра «отключено» считается её следствием.
  static const _coreCrashWindow = Duration(seconds: 30);

  bool get _coreCrashedRecently {
    final at = _lastCoreCrashAt;
    return at != null && DateTime.now().difference(at) < _coreCrashWindow;
  }

  /// Сообщение ядра об аварии, а не о нормальной остановке: плагин на
  /// Android шлёт «Start failed…»/«Core failed…», на Windows процесс
  /// sing-box.exe завершился сам. Просьба о разрешении на VPN сюда не
  /// относится — без человека её всё равно не выполнить.
  @visibleForTesting
  static bool isCoreCrashFault(String? message) =>
      isCoreStartFault(message) ||
      (message != null && message.contains('неожиданно завершился'));

  void _onCoreFault(dynamic error) {
    final message = error.toString();
    if (isCoreCrashFault(message)) _lastCoreCrashAt = DateTime.now();
    lastError.value = message;
  }
  /// Просьба свернуть «Реальную проверку»: пользователь нажал «Подключить».
  ///
  /// Проверка поднимает собственную временную сессию тем же единственным
  /// нативным клиентом и на время работы снимает подписку на состояние
  /// сервиса. Пока она идёт, боевое подключение не только дерётся с ней за
  /// клиент, но и вообще не видит событий: `_waitForConnected` досиживает всё
  /// окно и отчитывается «ядро не успело поднять туннель», хотя ядру просто не
  /// дали работать. Со стороны это и есть «через раз запускается, надо выйти и
  /// нажать пару раз».
  bool _probeCancelRequested = false;

  /// Кто прямо сейчас имеет право трогать единственный нативный клиент:
  /// 'connect' — боевое подключение, 'probe' — проверка серверов, null —
  /// свободен.
  ///
  /// Раньше взаимная блокировка держалась на двух отдельных флагах, и она была
  /// дырявой с обеих сторон. Подключение тратит секунды на подготовку — читает
  /// подписку, спрашивает ядро о возможностях, собирает конфиг, — и всё это
  /// время `status` ещё «отключено», а `isBusy` ложь: проверка считала клиент
  /// свободным и поднимала поверх свою сессию. Симметрично и наоборот: пока
  /// проверка готовилась, её собственный флаг ещё не был взведён, и
  /// подключение не знало, что надо подождать. Отсюда и «через раз
  /// запускается»: кто успел занять клиент первым, тот и работал, второй
  /// досиживал таймаут.
  ///
  /// Теперь владелец один и взводится первой строкой, до любого await.
  String? _nativeOwner;

  /// Номер текущей сессии туннеля. Растёт на каждом подключении.
  ///
  /// Фоновая проверка связи засыпает на секунды и живёт дольше, чем сессия, в
  /// которой её запустили. Без номера выходило так: пользователь отключился и
  /// тут же подключился заново, а проснувшаяся задача от старой сессии звала
  /// `selectOutbound` уже на новой — и уводила её на чужую локацию из старого
  /// списка. Задача запоминает номер при старте и молча выходит, если он
  /// сменился.
  int _sessionGeneration = 0;

  /// Номер сессии, в которой замер задержки уже хоть раз завершился.
  int _measuredGeneration = -1;

  /// В этой сессии замер уже прошёл. Локация сессии, у которой после него
  /// нет числа, — не ответила, и экран пишет «нет ответа», а не
  /// «измеряю…» до бесконечности.
  bool get sessionMeasured =>
      isConnected && _measuredGeneration == _sessionGeneration;

  bool _userInitiatedDisconnect = false;
  String? _lastConnectionString;
  String? _lastPreferredHostName;
  int _autoReconnectAttempt = 0;
  // Читается из LocalPrefs при каждом connect() — тумблер "Агрессивное
  // переподключение" на экране "Безопасность".
  int _maxAutoReconnectAttempts = 3;

  StreamSubscription? _stateSub;
  StreamSubscription? _statsSub;
  StreamSubscription? _faultSub;
  StreamSubscription? _coreLogSub;
  DateTime? _connectStartedAt;
  int _downloadTotalBytes = 0;
  int _uploadTotalBytes = 0;
  int _displayDownloadBytes = 0;
  int _displayUploadBytes = 0;
  // Отдаёт ли ядро накопленные итоги (`*TotalBytes`). Часть сборок libbox их
  // не заполняет, и тогда — и только тогда — приложение считает объём само.
  bool _coreReportsTotals = false;

  // ── Застой статистики ядра ──────────────────────────────────────────────
  //
  // Модуль ядра иногда перестаёт присылать статистику, хотя туннель работает:
  // «Приём» и «Отдача» замирали на одном числе, а время сессии шло дальше.
  // Чинить это в самом модуле — значит трогать его ветку, поэтому приложение
  // страхуется само: если итоги ядра стоят, а Android видит, что через
  // приложение (ядро живёт в его процессе) идёт трафик, объём досчитывается
  // по системным счётчикам. Показанное число никогда не идёт назад.
  int _lastCoreDownloadTotal = 0;
  int _lastCoreUploadTotal = 0;
  int _totalsOffsetDownload = 0;
  int _totalsOffsetUpload = 0;
  DateTime? _lastCoreTotalsAdvanceAt;
  bool _coreStatsStale = false;
  int _staleAddedDownload = 0;
  int _staleAddedUpload = 0;
  final List<(DateTime, int)> _recentUidRx = <(DateTime, int)>[];

  DateTime? _lastTrafficAt;
  int? _lastNativeRxBytes;
  int? _lastNativeTxBytes;
  DateTime? _lastNativeStatsAt;
  bool _nativeStatsPolling = false;
  // Тикает раз в секунду, пока статус connected, чтобы таймер сессии на
  // экране реально считал время. См. _restartDurationTicker.
  Timer? _durationTicker;
  bool _runtimeStateSynced = false;
  // Пока syncRuntimeState() восстанавливает `_connectStartedAt` из
  // LocalPrefs, _applyServiceState() не должен сам его трогать — ни ставить
  // DateTime.now(), ни обнулять сохранённое значение. Этот флаг выключает обе
  // его ветки на время восстановления: единственный источник истины в этом
  // окне — сама syncRuntimeState().
  bool _restoringConnectStartedAt = false;

  // Зеркало того, что лежит на диске о текущей сессии. Читается один раз в
  // начале _initializeOnce() — до подписки на serviceStateStream, то есть до
  // того, как нативная сторона физически может прислать первое событие.
  //
  // Если читать момент старта только внутри syncRuntimeState(), то при её
  // падении или таймауте пришедшее по стриму "connected" попадает в
  // _applyServiceState() с пустым `_connectStartedAt`, тот подставляет
  // DateTime.now() — счётчик стартует заново на не отключавшемся туннеле, а
  // сохранённое время тут же затирается этим now.
  int _persistedConnectedAtMillis = 0;
  String? _persistedConnectionString;
  String? _persistedPreferredHost;
  String? _persistedServerName;
  // Кэшируется сам Future, а не флаг "уже загружено": флаг, взводимый
  // синхронно до завершения чтения с диска, — та же ошибка, что была в
  // ManualKeyStore (см. local_prefs.dart).
  Future<void>? _persistedSessionLoadFuture;

  // Сохранённая отметка старше этого срока считается мусором, оставшимся
  // от давно завершившейся сессии (процесс мог быть убит до того, как в
  // LocalPrefs успел записаться ноль). Без верхней границы такой мусор
  // однажды показал бы "сессия идёт 43 дня" на только что поднятом туннеле.
  static const Duration _maxRestorableSessionAge = Duration(days: 7);

  // true, пока выполняется connect(). Цикл авто-переподключения Kill Switch
  // (_onStatusChanged) не должен запускать второй connect() поверх идущего:
  // connect() между попытками сам гасит сессию (_settleAfterDisconnect), и
  // каждое гашение приходит сюда обычным "disconnected" — иначе это
  // считалось бы обрывом и планировало ещё одно подключение параллельно
  // перебору серверов.
  bool _connectInProgress = false;

  /// Сколько соседних локаций класть в конфиг сессии сверх выбранной.
  ///
  /// Каждый outbound — это отдельный сервер, чей адрес ядро резолвит на
  /// старте сессии. Когда подписка была на четыре страны, разница была
  /// незаметна; когда бот стал дописывать в неё чужие ноды, их стало за
  /// тридцать — и подъём ядра перестал укладываться в отведённое время.
  /// Пользователь видел «VPN не подключился за 12 сек» по всем трём попыткам
  /// подряд, значок VPN в шторке то появлялся, то исчезал, а подключение
  /// случалось «когда-то потом, если пару раз перезапустить».
  ///
  /// Двенадцати хватает с запасом: внутри сессии перебирается не больше
  /// четырёх соседей, а числа по остальным локациям берутся из «Реальной
  /// проверки», которая меряет всю подписку своей отдельной сессией.
  static const int _maxSessionAlternates = 11;

  /// Успело ли текущее подключение стать рабочей сессией.
  ///
  /// Восстанавливать после обрыва имеет смысл только то, что было поднято. У
  /// сорвавшейся попытки подключения нечего восстанавливать: пользователь
  /// смотрит на сообщение об ошибке, и молчаливый повтор поверх него
  /// поднимает и гасит ядро у него на глазах.
  bool _sessionEstablished = false;

  // true на время смены сервера у поднятого туннеля (switchPreferredHost).
  // Технически это разрыв и новое подключение, но для пользователя — одна
  // непрерывная сессия: он не отключался, трафик просто пошёл через другую
  // страну. Флаг говорит остальному коду не обнулять то, что относится к
  // сессии целиком: счётчик времени, счётчики трафика и данные для
  // восстановления.
  bool _switchInProgress = false;

  // Порядок локаций, в котором они легли в конфиг текущей сессии: индекс в
  // списке равен цифре в теге outbound'а (`out-0`, `out-1`, ...). Пустой
  // список означает сессию с одним outbound'ом — тогда мгновенное
  // переключение недоступно и switchPreferredHost() идёт через разрыв.
  List<_ParsedVless> _sessionOutboundOrder = const <_ParsedVless>[];
  // Те же локации, но только именами и только по порядку: индекс равен цифре
  // в теге outbound'а. Отдельный список нужен потому, что он переживает
  // перезапуск приложения — сохраняется рядом с маршрутом сессии.
  //
  // Без этого выходило так: пользователь закрывал приложение, открывал его на
  // живом туннеле, и замер задержки больше не запускался никогда — список
  // локаций сессии жил только в памяти и оказывался пустым. На экране
  // «Серверы» все карточки навсегда оставались с «измеряю через VLESS…».
  List<String> _sessionOutboundRemarks = const <String>[];
  // Собрана ли текущая сессия с «быстрым пингом» (experimental.unified_delay)
  // и сколько раз подряд ядро после этого не отдало ни одной задержки. Нужно,
  // чтобы режим сам выключился, если на этой сети он не работает, — иначе
  // пользователь остался бы без пинга вообще и без единой подсказки почему.
  bool _sessionFastPing = false;
  int _emptyLatencyRuns = 0;
  // Гасится до перезапуска приложения, если ядро отвергло конфиг с
  // группой-селектором: дальше собираем сессию одним outbound'ом.
  bool _selectorSupported = true;

  // Имя пакета этой сборки — нужно, чтобы исключить само приложение из
  // туннеля (PrefKeys.excludeAppFromTunnel, _resolveSelfPackageName ниже).
  // Спрашивается у системы один раз за запуск и кэшируется.
  static const _fallbackSelfPackage = 'su.vpnonline.vpnonline_app';
  Future<String?>? _selfPackageFuture;

  // ══════════════════════════════════════════════════════════════════
  // Единый замерщик задержки при поднятом туннеле
  // ══════════════════════════════════════════════════════════════════
  //
  // Почему число на экране скакало (189 → 246 → 194 → 5520 → 207 мс у одной
  // локации за несколько минут):
  //
  //  1. Замер запускали два экрана независимо: список серверов по своему
  //     таймеру, главный — своим пробником через локальный прокси. Два
  //     прогона по одной группе outbound'ов мешают друг другу.
  //  2. Пробный запрос идёт по тому же соединению, что и трафик пользователя:
  //     при включённом Mux (а он включён по умолчанию) все потоки outbound'а
  //     лежат в одном TCP-соединении, и пока качается видео, пробник стоит в
  //     очереди за данными. 5520 мс — это глубина очереди, а не сеть.
  //  3. Каждое единичное значение сразу попадало на экран: один выброс — и
  //     авто-балансировка могла дёрнуть туннель на другую страну.
  //
  // Поэтому: один таймер на весь сервис, один прогон за раз, пауза между
  // прогонами, пропуск цикла при заметном трафике и публикация медианы трёх
  // последних замеров. Экраны только читают `latencyByRemark`.

  /// Локации, которые недавно перестали отвечать (см. _markLocationDead):
  /// экран «Серверы» показывает их «не отвечает», а не прошлым пингом.
  /// Раньше там висели зелёные «41 мс» из давней проверки — человек выбирал
  /// мёртвый сервер и оставался без интернета.
  final ValueNotifier<Set<String>> deadLocations =
      ValueNotifier<Set<String>>(const <String>{});

  /// Помечена ли локация с этим именем как не отвечающая. Имена сравниваются
  /// целиком (без учёта регистра и лишних пробелов), а не по вхождению:
  /// иначе мёртвая «Швеция» пометила бы и живую «Швеция · Стокгольм».
  ///
  /// [within] — только если отметка свежее этого: для подписи на экране.
  /// Помнится отметка 12 часов (чтобы не ставить молчавшую локацию первой при
  /// подключении), но называть сервер «не отвечает» спустя столько часов без
  /// новой проверки — неправда: список заливало красным целиком.
  bool isLocationDead(String hostName, {Duration? within}) {
    final needle = _normalizedName(hostName);
    if (needle.isEmpty) return false;
    // Точное имя, иначе — то же имя с названием сервиса через «|». По
    // вхождению — нет: мёртвая «Швеция» не должна метить «Швеция · Стокгольм».
    final key = _deadMarkTimes.containsKey(needle)
        ? needle
        : LocationNames.find(_deadMarkTimes.keys, hostName, (k) => k,
            known: _knownNames, loose: false);
    final at = key == null ? null : _deadMarkTimes[key];
    if (at == null) return false;
    if (within == null) return true;
    return DateTime.now().millisecondsSinceEpoch - at < within.inMilliseconds;
  }

  /// Отметки из [deadLocations] по нормализованному имени: когда поставлена
  /// каждая, мс от эпохи. Экран «Серверы» спрашивает про каждую локацию на
  /// каждой перерисовке и при сортировке, поэтому поиск — по готовому
  /// ключу, а не перебором с регуляркой.
  Map<String, int> _deadMarkTimes = const <String, int>{};

  static String _normalizedName(String name) => LocationNames.normalize(name);

  /// Все имена локаций, которые сейчас известны: подписка и сессия. Нужны
  /// [LocationNames.find]: имя, которое есть дословно, — отдельная локация,
  /// и с похожими её не путаем.
  Set<String> get _knownNames {
    final profiles = _cachedProfiles;
    final session = _sessionOutboundRemarks;
    if (identical(profiles, _knownNamesFor) &&
        identical(session, _knownNamesSession)) {
      return _knownNamesCache;
    }
    _knownNamesFor = profiles;
    _knownNamesSession = session;
    return _knownNamesCache = LocationNames.normalizedSet([
      ...?profiles?.map((p) => p.remark),
      ...session,
    ]);
  }

  List<_ParsedVless>? _knownNamesFor;
  List<String>? _knownNamesSession;
  Set<String> _knownNamesCache = const <String>{};

  Future<void> _publishDeadLocations() async {
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      final marks = await _readDeadLocations();
      final live = <String, int>{
        for (final e in marks.entries)
          if (now - e.value < _deadLocationTtl.inMilliseconds) e.key: e.value,
      };
      _deadMarkTimes = {
        for (final e in live.entries) _normalizedName(e.key): e.value,
      };
      deadLocations.value = live.keys.toSet();
    } catch (_) {}
  }

  /// Задержка до каждой локации подписки, ключ — remark из VLESS-ссылки.
  /// Значение уже сглажено (медиана трёх последних измерений). Локации,
  /// до которых ядро не достучалось в последнем прогоне, здесь отсутствуют.
  final ValueNotifier<Map<String, int>> latencyByRemark =
      ValueNotifier(const <String, int>{});

  Timer? _latencyProbeTimer;
  bool _latencyProbeRunning = false;
  final Map<String, List<int>> _latencySamples = {};
  // Сколько замеров подряд участник сессии не ответил. Один промах — ещё не
  // «не отвечает»: по журналу 30.10 второй замер разгона раз за разом
  // приносил ответы только от трёх-четырёх локаций из двенадцати, хотя
  // полминуты назад отвечали все, — и живые «Германия (3)» и «LTE Обход»
  // получали красную отметку на час, а выбранную «Германию (3)» следующее
  // подключение обходило стороной.
  final Map<String, int> _latencyMisses = {};
  // Каждый прогон — это URLTest ядра по ВСЕМ локациям сессии сразу, то есть
  // столько же VLESS/Reality-рукопожатий, сколько серверов в подписке. Пока их
  // было четыре, это было незаметно. С двумя десятками внешних нод раз в 25
  // секунд телефон получал полсотни рукопожатий на мобильном канале — отсюда
  // «дико лагает» и «через раз подключается».
  //
  // Раз в пять минут, а не в две: замер больше не отвечает за то, чтобы
  // заметить умерший сервер, — это делает проверка живости раз в 30 секунд
  // (_liveCheckTick), и стоит она одного маленького запроса, а не дюжины
  // рукопожатий. Плановому замеру остаётся только число пинга на экране.
  static const Duration _latencyProbeInterval = Duration(minutes: 5);
  /// Сколько последних замеров участвует в выборе минимума. Больше окно —
  /// устойчивее число, но дольше реакция на реальное ухудшение канала.
  static const int _latencySampleWindow = 5;
  /// Сколько прогонов подряд делаем сразу после подключения, чтобы окно
  /// минимума набралось не за десять минут, а за полминуты.
  ///
  /// Число на экране — минимум по окну, и пока в окне один замер, показан
  /// именно он: самый первый, самый холодный и самый высокий. Первый прогон
  /// платит за установку соединения до адреса проверки, дальше оно уже
  /// прогрето, и честный круговой путь оказывается заметно короче. Раньше
  /// второй замер приходил через две минуты, третий — через четыре, и всё
  /// это время пользователь смотрел на завышенное число.
  ///
  /// Два прогона через полминуты, а не три подряд через шесть секунд. Каждый
  /// прогон — рукопожатие с каждой локацией сессии, и три прогона за первые
  /// двадцать секунд — три дюжины рукопожатий ровно тогда, когда человек
  /// только начал пользоваться интернетом: отсюда «после включения моросит и
  /// лагает». Второе, уже прогретое число всё равно приходит в первую минуту.
  static const int _latencyWarmupRuns = 2;
  static const Duration _latencyWarmupSpacing = Duration(seconds: 30);
  // Выше этой скорости (байт/с в любую сторону) прогон пропускается —
  // пробник встанет в очередь за реальными данными и измерит не сеть.
  static const int _latencyProbeBusyBps = 300 * 1024;

  // Отложенное стирание сохранённого момента старта сессии — см.
  // _schedulePersistedStartWipe(). null, когда стирание не запланировано.
  Timer? _persistedStartWipeTimer;

  final ValueNotifier<TunnelStatus?> status = ValueNotifier(null);
  final ValueNotifier<String?> lastError = ValueNotifier(null);
  final ValueNotifier<bool> killSwitchBlocking = ValueNotifier(false);
  // true, когда строгий Kill Switch физически держит интернет
  // заблокированным (после исчерпания попыток переподключения) — в отличие от
  // killSwitchBlocking, который включается уже на первой попытке и означает
  // просто "идёт восстановление".
  final ValueNotifier<bool> hardKillSwitchActive = ValueNotifier(false);
  final ValueNotifier<String?> connectedServerName = ValueNotifier(null);

  /// Ступень автоматического обхода DPI текущей сессии (см. DpiStage) — для
  /// экрана настроек и журнала.
  final ValueNotifier<int> dpiStage = ValueNotifier(DpiStage.off);
  int _dpiStage = DpiStage.off;
  bool _dpiStageSaved = true;
  bool _dpiEscalating = false;
  final DpiAutoPolicy _dpiPolicy = DpiAutoPolicy();
  final ValueNotifier<String?> localProxyAddress = ValueNotifier(null);

  bool get isConnected => status.value?.state == TunnelConnState.connected;
  bool get isBusy =>
      status.value?.state == TunnelConnState.connecting ||
      status.value?.state == TunnelConnState.disconnecting;

  String? _cachedSource;
  List<_ParsedVless>? _cachedProfiles;
  // Локации подписки, которые приложение подключить не может: строки не с
  // vless://, а с каким-то другим протоколом (hysteria2, ss, trojan...).
  // Раньше они просто выбрасывались при разборе, и на экране «Серверы» от
  // подписки из 14 нод оставалось 4. Храним их рядом с профилями, чтобы
  // показать список целиком, как это делает Hiddify, и честно подписать,
  // почему такая локация недоступна.
  List<({String remark, String protocol})> _cachedOthers =
      const <({String remark, String protocol})>[];
  DateTime? _cachedAt;
  static const _cacheTtl = Duration(seconds: 45);

  // Кэшируем сам Future первой инициализации. Два почти одновременных вызова
  // _ensureInitialized() оба видели бы `_initialized == false` и оба дошли до
  // подписки на стримы — реальный сценарий при холодном старте, когда
  // RootShell монтирует все вкладки одним кадром и ConnectScreen идёт в
  // syncRuntimeState(), а ServersScreen параллельно в realCheckProfile().
  // Вторая подписка затирала поля `_stateSub`/`_statsSub`/`_faultSub`, первая
  // продолжала жить: _applyServiceState вызывался дважды на каждое событие, а
  // dispose() отменял только последнюю.
  Future<void>? _initializing;

  Future<void> _ensureInitialized() {
    if (_initialized) return Future<void>.value();
    return _initializing ??= _initializeOnce();
  }

  Future<void> _initializeOnce() async {
    try {
      // Сохранённое состояние сессии читаем ДО подписки на стримы: как
      // только подписка оформлена, нативная сторона может прислать событие
      // в любой момент, а `_applyServiceState()` обязан к этому моменту уже
      // знать сохранённый момент старта (см. `_restorableConnectStart`),
      // иначе он подставит `DateTime.now()` и обнулит счётчик работающей
      // сессии.
      await _loadPersistedSession();
      unawaited(_publishDeadLocations());
      unawaited(_seedLatencyFromSnapshot());
      unawaited(_loadXrayPreferred());
      await _applyCompatDefaults();
      // Таймаут нужен и здесь: `_client.initialize()` — тоже MethodChannel-вызов,
      // и он единственный оставался без ограничения по времени. Если после свайпа
      // приложения из списка задач foreground VpnService подвис, await на этой
      // строке не завершается никогда, а вместе с ним не завершается и вся
      // цепочка выше: syncRuntimeState() -> _bootstrapConnectionState() ->
      // _loadKeyState(). Экран навсегда остаётся в загрузке.
      await _client.initialize().timeout(_nativeCallTimeout);
    } on TimeoutException {
      lastError.value = 'Ядро VPN не ответило за '
          '${_nativeCallTimeout.inSeconds} с — состояние туннеля может быть '
          'неточным. Если VPN не отключается, отключи его из шторки '
          'уведомлений.';
    } catch (_) {
      // Инициализация провалилась не по таймауту, а по существу — старое
      // поведение сохраняем: ошибка уходит вызывающему коду, `_initialized`
      // остаётся false, следующий вызов попробует ещё раз (для этого
      // сбрасываем кэш Future, иначе повторная попытка вечно получала бы
      // ту же самую упавшую Future).
      _initializing = null;
      rethrow;
    }

    try {
      _stateSub = _client.serviceStateStream.listen(_applyServiceState);
      _statsSub = _client.trafficStatsStream.listen(_applyTrafficStats);
      _faultSub = _client.faultStream.listen(_onCoreFault);
      // Предупреждения и ошибки самого ядра — единственное место, где видно
      // настоящую причину "подключено, а трафика нет": отказ сервера в
      // рукопожатии, непонятый транспорт, сорванный резолв. Без этой
      // подписки они оставались только в logcat. Пишем в тот же журнал, что
      // показывает экран "Безопасность", и не трогаем info/debug — иначе
      // полезное тонет в служебном потоке.
      _coreLogSub = _client.coreLogStream.listen(_handleCoreLogs);
    } catch (e) {
      // Плагин мог не отдать стримы, если его initialize() выше отвалился
      // по таймауту. Это не повод рушить весь запуск приложения — состояние
      // всё равно будет перечитано явным getServiceState() в
      // syncRuntimeState(), просто без живых обновлений по подписке.
      lastError.value = 'Не удалось подписаться на события ядра VPN: $e';
    }

    _initialized = true;
  }

  /// Разовый сброс трёх настроек, которые раньше включались по умолчанию и
  /// ломают трафик на серверах Xray (вся линейка x-ui, включая 3x-ui):
  /// мультиплексор, Fake IP и фрагментация TLS. Симптом одинаковый и
  /// обманчивый — туннель поднимается, счётчик времени идёт, а любой сайт
  /// отвечает разрывом соединения.
  ///
  /// Сбрасываем именно сохранённые значения, а не выставляем новые: после
  /// миграции пользователь волен включить любую из трёх обратно, и второй раз
  /// его выбор никто не тронет.
  Future<void> _applyCompatDefaults() async {
    try {
      final prefs = LocalPrefs.instance;
      if (await prefs.getBool(PrefKeys.compatDefaultsApplied)) return;
      await prefs.remove(PrefKeys.muxEnabled);
      await prefs.remove(PrefKeys.fakeIpDns);
      await prefs.remove(PrefKeys.dpiBypass);
      await prefs.setBool(PrefKeys.compatDefaultsApplied, true);
    } catch (_) {
      // Недоступный SharedPreferences не должен мешать запуску: в худшем
      // случае миграция повторится при следующем старте.
    }
  }

  /// Однократное чтение сохранённого состояния сессии с диска. Никогда не
  /// бросает наружу: недоступный или битый SharedPreferences не должен мешать
  /// запуску приложения — в худшем случае не восстановится счётчик.
  Future<void> _loadPersistedSession() {
    return _persistedSessionLoadFuture ??= _loadPersistedSessionOnce();
  }

  Future<void> _loadPersistedSessionOnce() async {
    try {
      _persistedConnectedAtMillis = await LocalPrefs.instance
          .getInt(PrefKeys.tunnelConnectedAtMillis, fallback: 0);
      final raw =
          await LocalPrefs.instance.getString(PrefKeys.tunnelSessionRouteJson);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final savedConnectionString = decoded['connection_string'];
      final savedPreferredHost = decoded['preferred_host'];
      final savedServerName = decoded['server_name'];
      _persistedConnectionString =
          savedConnectionString is String && savedConnectionString.isNotEmpty
              ? savedConnectionString
              : null;
      _persistedPreferredHost =
          savedPreferredHost is String && savedPreferredHost.isNotEmpty
              ? savedPreferredHost
              : null;
      _persistedServerName =
          savedServerName is String && savedServerName.isNotEmpty
              ? savedServerName
              : null;
      final savedRemarks = decoded['outbound_remarks'];
      if (savedRemarks is List) {
        _sessionOutboundRemarks = savedRemarks
            .whereType<String>()
            .where((e) => e.isNotEmpty)
            .toList(growable: false);
      }
    } catch (_) {
      // Значения остаются нулевыми/null — восстановления просто не будет.
    }
  }

  /// Сохранённый момент старта сессии, если ему можно доверять. `null`
  /// означает "нет пригодного значения" — вызывающий код в этом случае
  /// начинает отсчёт заново.
  DateTime? _restorableConnectStart() {
    if (_persistedConnectedAtMillis <= 0) return null;
    final saved =
        DateTime.fromMillisecondsSinceEpoch(_persistedConnectedAtMillis);
    final now = DateTime.now();
    // Время на устройстве перевели назад (или часовой пояс сменился так,
    // что отметка оказалась "в будущем") — считать разницу бессмысленно.
    if (saved.isAfter(now)) return null;
    if (now.difference(saved) > _maxRestorableSessionAge) return null;
    return saved;
  }

  /// Стирание сохранённого времени старта с отложенной паузой.
  ///
  /// Нативная сторона вполне может прислать короткую пару
  /// disconnected -> connected на живом туннеле: при возврате приложения из
  /// фона, пересоздании Activity, переключении Wi-Fi и мобильной сети,
  /// повторной привязке плагина к работающему foreground VpnService.
  /// Немедленное стирание превращало такой миг в потерю истории сессии —
  /// обратно приходило "connected", восстанавливать было нечего, и отсчёт
  /// начинался с нуля при живом туннеле.
  ///
  /// Настоящее отключение паузы не замечает: она короткая, а disconnect()
  /// стирает сохранённое сразу, не дожидаясь её.
  void _schedulePersistedStartWipe() {
    _persistedStartWipeTimer?.cancel();
    _persistedStartWipeTimer = Timer(const Duration(seconds: 5), () {
      _persistedStartWipeTimer = null;
      // За время паузы туннель мог вернуться — тогда стирать нечего.
      if (isConnected) return;
      _persistConnectStart(null);
      _clearPersistedSessionRoute();
    });
  }

  void _cancelPersistedStartWipe() {
    _persistedStartWipeTimer?.cancel();
    _persistedStartWipeTimer = null;
  }

  /// Пишет момент старта сессии и на диск, и в зеркало в памяти — оба
  /// источника обязаны меняться вместе, иначе `_restorableConnectStart()`
  /// вернёт устаревшее значение уже в этом же запуске приложения.
  void _persistConnectStart(DateTime? at) {
    final millis = at?.millisecondsSinceEpoch ?? 0;
    _persistedConnectedAtMillis = millis;
    unawaited(
        LocalPrefs.instance.setInt(PrefKeys.tunnelConnectedAtMillis, millis));
  }

  /// Сохраняет, чем именно поднят текущий туннель: подписка, предпочтённая
  /// локация и имя сервера, к которому реально подключились.
  ///
  /// `_lastConnectionString` — поле в памяти, оно исчезает вместе с
  /// процессом. После закрытия приложения свайпом (при том что foreground
  /// VpnService продолжает работать) на живом туннеле оно было null, и
  /// ломались сразу две вещи: switchPreferredHost() отвечал "Нет активного
  /// туннеля" на кнопку "Сменить сервер", а _onStatusChanged() молча
  /// выходил по проверке `_lastConnectionString == null` — Kill Switch и
  /// авто-переподключение не работали до первого ручного подключения.
  void _persistSessionRoute() {
    _persistedConnectionString = _lastConnectionString;
    _persistedPreferredHost = _lastPreferredHostName;
    _persistedServerName = connectedServerName.value;
    final payload = <String, dynamic>{
      if (_lastConnectionString != null)
        'connection_string': _lastConnectionString!,
      if (_lastPreferredHostName != null)
        'preferred_host': _lastPreferredHostName!,
      if (connectedServerName.value != null)
        'server_name': connectedServerName.value!,
      if (_sessionOutboundRemarks.isNotEmpty)
        'outbound_remarks': _sessionOutboundRemarks,
    };
    unawaited(LocalPrefs.instance
        .setString(PrefKeys.tunnelSessionRouteJson, jsonEncode(payload)));
  }

  /// Туннель поднят, но процесс приложения перезапускался:
  /// `_lastConnectionString`, `_lastPreferredHostName` и connectedServerName
  /// живут только в памяти. Возвращаем их из сохранённого состояния
  /// (_persistSessionRoute), иначе на живом туннеле не работают ни «Сменить
  /// сервер», ни Kill Switch.
  void _restoreSessionRouteIfMissing() {
    if (_lastConnectionString == null && _persistedConnectionString != null) {
      _lastConnectionString = _persistedConnectionString;
      _lastPreferredHostName = _persistedPreferredHost;
    }
    if (connectedServerName.value == null && _persistedServerName != null) {
      connectedServerName.value = _persistedServerName;
    }
  }

  void _clearPersistedSessionRoute() {
    _persistedConnectionString = null;
    _persistedPreferredHost = null;
    _persistedServerName = null;
    unawaited(
        LocalPrefs.instance.setString(PrefKeys.tunnelSessionRouteJson, ''));
  }

  void _applyServiceState(dynamic state) {
    // События служебной блокирующей сессии строгого Kill Switch не должны
    // ни затрагивать публичный status, счётчики времени и трафика обычного
    // туннеля, ни запускать авто-переподключение через _onStatusChanged.
    if (_hardKillSwitchEngaged) return;
    // var, а не final: при смене сервера промежуточное "отключено"
    // подменяется на "подключение" — см. ниже.
    var mapped = _mapServiceState(state);
    final prevDownload = status.value?.download ?? 0;
    final prevUpload = status.value?.upload ?? 0;

    // Пока идёт восстановление (`_restoringConnectStartedAt == true`), обе
    // ветки ниже не трогают `_connectStartedAt`: менять его в этом окне
    // разрешено только syncRuntimeState(). Иначе событие "не подключено",
    // которое плагин часто присылает сразу при подписке на стрим — раньше, чем
    // выполнится явный getServiceState(), — считалось бы концом сессии и
    // стёрло сохранённое время; пришедшее следом настоящее "connected" уже не
    // находило бы его и подставляло DateTime.now().
    //
    // Во время смены сервера промежуточное "отключено" наружу не публикуется —
    // показываем "подключение", иначе экран на несколько секунд мигает
    // "ОТКЛЮЧЕНО", хотя пользователь ничего не отключал. Подменяем только
    // когда не идёт сам connect(): между попытками разных серверов он зовёт
    // _settleAfterDisconnect(), который ждёт именно `disconnected` в этом же
    // status, и подмена заставила бы его висеть до полного таймаута.
    if (_switchInProgress &&
        !_connectInProgress &&
        mapped == TunnelConnState.disconnected) {
      mapped = TunnelConnState.connecting;
    }
    _restartStateWatchdog(mapped == TunnelConnState.connected);
    if (mapped == TunnelConnState.connected) unawaited(_askBatteryExemption());

    if (!_restoringConnectStartedAt) {
      if (mapped == TunnelConnState.connected && _connectStartedAt == null) {
        // Сначала спрашиваем сохранённое значение (оно прочитано с диска ещё до
        // подписки на стрим, см. _loadPersistedSession), и `now` берём, только
        // если пригодного сохранённого действительно нет. Безусловный `now` здесь
        // означал бы, что любое "connected" мимо окна восстановления —
        // syncRuntimeState() подвисла, отвалилась по таймауту или не успела —
        // считается началом новой сессии и затирает настоящее время старта.
        final restored = _restorableConnectStart();
        _connectStartedAt = restored ?? DateTime.now();
        if (restored == null && _runtimeStateSynced) {
          _persistConnectStart(_connectStartedAt);
        }
      }
      // Сессия считается завершённой только по настоящему 'disconnected'. На
      // промежуточных 'connecting'/'disconnecting' отметку стирать нельзя:
      // плагин при повторном подключении Flutter-стороны к работающему сервису
      // вполне присылает сначала 'connecting', и между этими двумя событиями в
      // LocalPrefs успевал записаться ноль.
      if (mapped == TunnelConnState.connected) {
        // Туннель на месте — если стирание было запланировано мигом ранее,
        // отменяем его (см. _schedulePersistedStartWipe).
        _cancelPersistedStartWipe();
        // При открытии приложения на живом туннеле плагин часто сначала
        // говорит «отключено» (syncRuntimeState видит его и ничего не
        // восстанавливает), а «подключено» присылает потоком мигом позже.
        // Маршрут сессии нужно вернуть и здесь, иначе «Сменить сервер»
        // отвечал «Нет активного туннеля, который можно переключить» на
        // экране с «ПОДКЛЮЧЕНО». Своё подключение запишет маршрут само.
        if (!_connectInProgress && !_switchInProgress) {
          _restoreSessionRouteIfMissing();
        }
      }
      // Во время смены сервера отметку старта не трогаем: для пользователя
      // сессия продолжается, счётчик не должен прыгать на ноль.
      if (mapped == TunnelConnState.disconnected && !_switchInProgress) {
        // Отметку в памяти сбрасываем сразу — от неё зависит то, что видит
        // пользователь. Запись на диске переживает короткую паузу, см.
        // _schedulePersistedStartWipe().
        _connectStartedAt = null;
        if (_runtimeStateSynced) {
          _schedulePersistedStartWipe();
        }
      }
    }
    // Соединение для замера задержки (см. докстринг `_delayProbeClient`)
    // прогрето под конкретный сеанс туннеля — вне зависимости от флага
    // восстановления выше, если сеанс на самом деле закончился, прогретый
    // канал больше ни на что не годен и его нужно закрыть. `_closeDelayProbeClient()`
    // безопасно вызывать и когда клиента ещё не существует (ничего не делает).
    if (mapped != TunnelConnState.connected) {
      _closeDelayProbeClient();
    }

    // duration обновляет отдельный Timer.periodic (_restartDurationTicker):
    // serviceStateStream шлёт событие только при смене состояния, а не каждую
    // секунду, поэтому после перехода в connected значение застывало на нуле.
    _restartDurationTicker(mapped == TunnelConnState.connected);

    status.value = TunnelStatus(
      state: mapped,
      duration: mapped == TunnelConnState.connected
          ? DateTime.now()
              .difference(_connectStartedAt ?? DateTime.now())
              .inSeconds
          : 0,
      download: prevDownload,
      upload: prevUpload,
      downloadTotalBytes:
          mapped == TunnelConnState.connected ? _downloadTotalBytes : 0,
      uploadTotalBytes:
          mapped == TunnelConnState.connected ? _uploadTotalBytes : 0,
    );
    _onStatusChanged(mapped);
  }

  /// Итоги ядра пришли: учитываем перезапуск счёта и конец застоя.
  void _trackCoreTotals(int down, int up, DateTime now) {
    // Ядро начало счёт заново — сессию подняли заново при смене сервера или
    // пересборке. Показанное не откатываем: прежние итоги уходят в поправку.
    if (down < _lastCoreDownloadTotal || up < _lastCoreUploadTotal) {
      _totalsOffsetDownload += _lastCoreDownloadTotal;
      _totalsOffsetUpload += _lastCoreUploadTotal;
      _lastCoreDownloadTotal = 0;
      _lastCoreUploadTotal = 0;
    }
    final advanced =
        down > _lastCoreDownloadTotal || up > _lastCoreUploadTotal;
    if (advanced) {
      if (_coreStatsStale) {
        // Ядро снова считает. Что оно насчитало за время застоя, мы уже
        // досчитали по Android, — дважды не прибавляем.
        final jumpDown = down - _lastCoreDownloadTotal;
        final jumpUp = up - _lastCoreUploadTotal;
        _totalsOffsetDownload -= math.min(_staleAddedDownload, jumpDown);
        _totalsOffsetUpload -= math.min(_staleAddedUpload, jumpUp);
        _coreStatsStale = false;
        _staleAddedDownload = 0;
        _staleAddedUpload = 0;
        unawaited(AppLogService.instance
            .log('Статистика ядра снова приходит — счётчики снова от ядра'));
      }
      _lastCoreTotalsAdvanceAt = now;
      _recentUidRx.clear();
    }
    _lastCoreDownloadTotal = down;
    _lastCoreUploadTotal = up;
  }

  /// Байты процесса приложения по данным Android за последний опрос.
  void _noteUidTraffic(int rxDelta, int txDelta, DateTime now) {
    if (!_coreReportsTotals || !isConnected) return;
    if (rxDelta < 0 || txDelta < 0) return; // счётчики Android сбросились
    if (!_coreStatsStale) {
      _recentUidRx
        ..add((now, rxDelta))
        ..removeWhere((e) => now.difference(e.$1) > const Duration(seconds: 10));
      final since = _lastCoreTotalsAdvanceAt;
      if (since == null ||
          now.difference(since) < const Duration(seconds: 10)) {
        return;
      }
      final recentRx = _recentUidRx.fold<int>(0, (sum, e) => sum + e.$2);
      // Замеры задержки и проверки связи дают десятки килобайт за раз —
      // застой засчитываем только на заметном трафике.
      if (recentRx < 256 * 1024) return;
      _coreStatsStale = true;
      _recentUidRx.clear();
      unawaited(AppLogService.instance.log(
          'Статистика ядра не обновляется ${now.difference(since).inSeconds} с, '
          'хотя трафик идёт — считаю объём по данным Android и '
          'переподписываюсь на статистику',
          level: AppLogLevel.warning));
      _resubscribeTrafficStats();
    }
    _totalsOffsetDownload += rxDelta;
    _totalsOffsetUpload += txDelta;
    _staleAddedDownload += rxDelta;
    _staleAddedUpload += txDelta;
    _downloadTotalBytes = _lastCoreDownloadTotal + _totalsOffsetDownload;
    _uploadTotalBytes = _lastCoreUploadTotal + _totalsOffsetUpload;
    _displayDownloadBytes = _downloadTotalBytes;
    _displayUploadBytes = _uploadTotalBytes;
    final current = status.value;
    if (current == null || current.state != TunnelConnState.connected) return;
    status.value = TunnelStatus(
      state: current.state,
      duration: current.duration,
      download: current.download,
      upload: current.upload,
      downloadTotalBytes: _downloadTotalBytes,
      uploadTotalBytes: _uploadTotalBytes,
    );
  }

  @visibleForTesting
  void debugNoteUidTraffic(int rxDelta, int txDelta, DateTime at) =>
      _noteUidTraffic(rxDelta, txDelta, at);

  void _resubscribeTrafficStats() {
    if (_probeInProgress) return;
    final old = _statsSub;
    _statsSub = null;
    unawaited(old?.cancel());
    _statsSub = _client.trafficStatsStream.listen(_applyTrafficStats);
  }

  void _applyTrafficStats(dynamic stats) {
    final current = status.value;
    if (current == null) return;
    final now = DateTime.now();
    final nextDownloadTotal = stats.downlinkTotalBytes as int;
    final nextUploadTotal = stats.uplinkTotalBytes as int;
    if (nextDownloadTotal > 0 || nextUploadTotal > 0) _coreReportsTotals = true;
    final elapsedForTotals = _lastTrafficAt == null
        ? 0.0
        : now.difference(_lastTrafficAt!).inMilliseconds / 1000.0;
    // Пока ядро отдаёт итоги само — берём их как есть.
    //
    // Раньше здесь стояло `next > показанного ? next : показанное + скорость`,
    // и это был храповик в одну сторону. Достаточно одного тика, где итог
    // ядра оказался не больше показанного (а это нормально: ядро обновляет
    // итоги реже, чем присылает мгновенную скорость), — и дальше условие
    // навсегда оставалось ложным. Приложение начинало прибавлять скорость к
    // своему же числу каждый тик и больше никогда не возвращалось к правде.
    // Так «отдача» и вырастала до 86 МБ за пять минут при 8 МБ приёма.
    //
    // Вторая ошибка была в самой прибавке: скорость в байтах в секунду
    // прибавлялась как объём за тик, без учёта того, сколько времени прошло.
    // Тики приходят чаще раза в секунду — число росло кратно.
    final int reportedDownload;
    final int reportedUpload;
    if (_coreReportsTotals) {
      // Только события поднятой сессии: повтор последнего значения после
      // переподписки (плагин его хранит) или хвост временной сессии проверки
      // серверов посчитались бы «перезапуском счёта» и добавились бы к итогу.
      if (current.state == TunnelConnState.connected) {
        _trackCoreTotals(nextDownloadTotal, nextUploadTotal, now);
      }
      reportedDownload = nextDownloadTotal + _totalsOffsetDownload;
      reportedUpload = nextUploadTotal + _totalsOffsetUpload;
    } else {
      reportedDownload = _displayDownloadBytes +
          ((stats.downlinkBps as num).toDouble().clamp(0, 1e12) *
                  elapsedForTotals)
              .round();
      reportedUpload = _displayUploadBytes +
          ((stats.uplinkBps as num).toDouble().clamp(0, 1e12) *
                  elapsedForTotals)
              .round();
    }
    _displayDownloadBytes = reportedDownload;
    _displayUploadBytes = reportedUpload;
    final elapsedSeconds = _lastTrafficAt == null
        ? 0.0
        : now.difference(_lastTrafficAt!).inMilliseconds / 1000.0;
    final derivedDownload = elapsedSeconds > 0
        ? ((reportedDownload - _downloadTotalBytes) / elapsedSeconds)
            .round()
            .clamp(0, 1 << 62)
        : 0;
    final derivedUpload = elapsedSeconds > 0
        ? ((reportedUpload - _uploadTotalBytes) / elapsedSeconds)
            .round()
            .clamp(0, 1 << 62)
        : 0;
    _lastTrafficAt = now;
    _downloadTotalBytes = reportedDownload;
    _uploadTotalBytes = reportedUpload;
    status.value = TunnelStatus(
      state: current.state,
      duration: current.state == TunnelConnState.connected
          ? DateTime.now()
              .difference(_connectStartedAt ?? DateTime.now())
              .inSeconds
          : current.duration,
      // На некоторых версиях libbox мгновенные up/down приходят нулевыми,
      // хотя session total растёт: тогда берём скорость, посчитанную по дельте
      // totals, и только если и она нулевая — оставляем прошлое значение.
      // Без промежуточного шага цифра залипала на последнем ненулевом замере:
      // `current.*` не пересчитывается сам, а UID-счётчики Android не видят
      // трафик других приложений.
      download: stats.downlinkBps > 0
          ? stats.downlinkBps
          : (derivedDownload > 0 ? derivedDownload : current.download),
      upload: stats.uplinkBps > 0
          ? stats.uplinkBps
          : (derivedUpload > 0 ? derivedUpload : current.upload),
      downloadTotalBytes: reportedDownload,
      uploadTotalBytes: reportedUpload,
    );
  }

  /// Перечитывает фактическое состояние нативного foreground-сервиса.
  /// Пока Activity была в фоне или пересоздавалась, событие Dart-стрима
  /// могло потеряться, хотя VPN продолжает работать.
  ///
  /// `_ensureInitialized()` внутри подписывает _applyServiceState на
  /// serviceStateStream, и нативная сторона может прислать своё (не всегда
  /// точное) состояние раньше, чем завершится явный getServiceState() ниже.
  /// Флаг `_restoringConnectStartedAt` не даёт входящим событиям трогать
  /// `_connectStartedAt`, пока этот метод не проставит правильное значение.
  ///
  /// Возвращает true, если состояние нативной стороны действительно удалось
  /// прочитать. ConnectScreen._bootstrapConnectionState() использует это,
  /// чтобы не запускать автоподключение вслепую: при неизвестном состоянии
  /// приложение решило бы, что VPN выключен, и подняло бы вторую сессию
  /// поверх работающей.
  Future<bool> syncRuntimeState() {
    // Тот же приём, что в _ensureInitialized(): вызовов два (initState экрана
    // и возврат приложения из фона), и они могут пересечься. Два одновременных
    // восстановления мешали бы друг другу через общий флаг
    // `_restoringConnectStartedAt` — закончивший первым снял бы защиту у
    // второго посреди работы.
    return _syncingRuntimeState ??= _syncRuntimeStateOnce().whenComplete(() {
      _syncingRuntimeState = null;
    });
  }

  Future<bool>? _syncingRuntimeState;

  Future<bool> _syncRuntimeStateOnce() async {
    _restoringConnectStartedAt = true;
    var synced = false;
    try {
      await _ensureInitialized();
      var actualState = await _getServiceStateNative();
      var actuallyConnected =
          _mapServiceState(actualState) == TunnelConnState.connected;
      // «Подключено» от плагина ещё не значит, что VPN есть: после
      // отключения из шторки в процессе может остаться ядро без своего
      // сервиса, и плагин, подключившись к нему при открытии приложения,
      // сообщает «работает». Экран показывал «Подключено» со свежим
      // таймером, а VPN в системе не было.
      if (actuallyConnected &&
          await _pluginConnectedButNothingThere() == true) {
        // Только что поднятый сервис может ещё не попасть в список —
        // переспрашиваем, прежде чем объявлять сессию мёртвой.
        await Future<void>.delayed(const Duration(milliseconds: 700));
        if (await _pluginConnectedButNothingThere() == true) {
          unawaited(AppLogService.instance.log(
              'Плагин считает VPN включённым, но в Android VPN нет — '
              'показываю «отключено» и гашу остатки сессии',
              level: AppLogLevel.warning));
          try {
            await _disconnectNative();
          } catch (_) {}
          actualState = 'ServiceState.stopped';
          actuallyConnected = false;
        }
      }
      // Сначала восстанавливаем момент подключения и лишь затем публикуем
      // состояние: иначе экран при возврате в приложение кратко покажет
      // 00:00:00 на давно поднятом туннеле.
      if (actuallyConnected) {
        // Читаем не с диска повторно, а из уже загруженного зеркала — и через ту
        // же проверку на вменяемость значения, что и в _applyServiceState().
        final restored = _restorableConnectStart();
        // Если сохранённого значения нет (первый запуск после обновления, чистая
        // установка поверх работающего туннеля, стёртые данные), фиксируем и
        // сохраняем старт прямо здесь: `_runtimeStateSynced` взводится только в
        // finally, то есть позже, и _applyServiceState() записать его на диск ещё
        // не сможет — отсчёт шёл бы в памяти, но не переживал перезапуск.
        _connectStartedAt = restored ?? DateTime.now();
        if (restored == null) _persistConnectStart(_connectStartedAt);
        _restoreSessionRouteIfMissing();
        unawaited(_attachXray());
      } else {
        // Туннель по данным нативной стороны не поднят — сбрасываем отметку
        // времени в памяти.
        //
        // На диске её здесь стирать нельзя. При холодном старте плагин далеко не
        // всегда успевает привязаться к работающему foreground VpnService к моменту
        // getServiceState() и честно отвечает "не подключено", хотя туннель в фоне
        // живёт и трафик по нему идёт. Стерев сохранённое время, мы к моменту
        // настоящего "connected" через долю секунды остались бы ни с чем. То же
        // самое при каждом возврате приложения из фона.
        //
        // Стирать с диска имеет право только подтверждённое 'disconnected' в
        // _applyServiceState() и явный disconnect().
        _connectStartedAt = null;
      }
      _restoringConnectStartedAt = false;
      _applyServiceState(actualState);
      // Состояние туннеля уже прочитано и опубликовано — именно это `synced` и
      // означает для вызывающего кода. Счётчики трафика ниже — только цифры на
      // экране, их неудача не должна блокировать автоподключение.
      synced = true;
      if (actuallyConnected) {
        try {
          _applyTrafficStats(
              await _client.getTrafficStats().timeout(_nativeCallTimeout));
        } catch (_) {
          // Счётчики подтянутся сами при следующем тике trafficStatsStream
          // или нативного поллинга (_pollNativeTraffic).
        }
      }
    } catch (e) {
      lastError.value = 'Не удалось обновить состояние VPN: $e';
    } finally {
      // Флаг взводится в finally, гарантированно один раз при первой попытке
      // синхронизации. Внутри try он оставался бы false навсегда, если бы любой
      // из трёх await бросил исключение (платформенный канал не готов в первые
      // доли секунды после холодного старта — обычная ситуация), а это
      // единственный флаг, разрешающий _applyServiceState() писать
      // tunnelConnectedAtMillis в LocalPrefs: таймер считался бы в памяти верно,
      // но на диск не попадал, и следующий запуск снова начинал с нуля.
      _runtimeStateSynced = true;
      _restoringConnectStartedAt = false;
    }
    return synced;
  }

  @visibleForTesting
  TunnelConnState debugMapServiceState(dynamic state) => _mapServiceState(state);

  static final _ansiEscape = RegExp(r'\x1B\[[0-9;]*m');
  static final _coreLevelWord =
      RegExp(r'^\s*(TRACE|DEBUG|INFO|WARN|WARNING|ERROR|FATAL|PANIC)\b');

  /// Что делать со строкой журнала ядра: в какой уровень журнала приложения
  /// её записать, или null — выбросить.
  ///
  /// Уровень берём из текста самой строки, а не из поля, которое присылает
  /// плагин. Плагин переводит числовой уровень libbox в название по таблице
  /// `0 → trace … 6 → panic`, а у sing-box порядок обратный: `0 — panic,
  /// 1 — fatal, 2 — error, 3 — warn, 4 — info, 5 — debug, 6 — trace`. В итоге
  /// весь шум — трассировка каждого пакета, отладка, служебные сообщения —
  /// приходил с пометкой «panic/fatal/error» и писался в журнал как ошибка, а
  /// настоящие ошибки ядра приходили как «info/debug» и выбрасывались. В
  /// тексте же уровень написан словом, и ошибиться там нечему.
  ///
  /// В журнал идёт только WARN и выше. Всё остальное отбрасывается здесь, без
  /// единого обращения к хранилищу.
  @visibleForTesting
  static AppLogLevel? coreLogSeverity(dynamic pluginLevel, String message) {
    final clean = message.replaceAll(_ansiEscape, '');
    final word = _coreLevelWord.firstMatch(clean)?.group(1);
    String? level;
    if (word != null) {
      level = word == 'WARNING' ? 'WARN' : word;
    } else {
      // В тексте уровня нет — берём поле плагина, развернув его таблицу
      // обратно: имя, которое он присылает, стоит на месте, зеркальном
      // настоящему уровню.
      const pluginOrder = [
        'trace', 'debug', 'info', 'warn', 'error', 'fatal', 'panic'
      ];
      const trueOrder = [
        'PANIC', 'FATAL', 'ERROR', 'WARN', 'INFO', 'DEBUG', 'TRACE'
      ];
      final name = '$pluginLevel'.split('.').last.toLowerCase();
      final index = pluginOrder.indexOf(name);
      if (index >= 0) level = trueOrder[index];
    }
    switch (level) {
      case 'WARN':
        return AppLogLevel.warning;
      case 'ERROR':
      case 'FATAL':
      case 'PANIC':
        return AppLogLevel.error;
      default:
        return null;
    }
  }

  /// Строка журнала ядра без цветовых кодов терминала — в журнале приложения
  /// они выглядели как `[37mDEBUG[0m` и мешали читать.
  @visibleForTesting
  static String cleanCoreLogMessage(String message) =>
      message.replaceAll(_ansiEscape, '').trim();

  /// Пачка строк журнала ядра: отбрасываем шум, остальное пишем одной
  /// записью в хранилище, а не по строке.
  void _handleCoreLogs(dynamic entries) {
    if (entries is! List) return;
    final keep = <({String message, AppLogLevel level})>[];
    for (final entry in entries) {
      final String message;
      final dynamic pluginLevel;
      try {
        message = '${entry.message}';
        pluginLevel = entry.level;
      } catch (_) {
        continue;
      }
      final severity = coreLogSeverity(pluginLevel, message);
      if (severity == null) continue;
      _noteOutboundFailure(message);
      if (isCoreLogNoise(message)) continue;
      keep.add((
        message: 'Ядро: ${cleanCoreLogMessage(message)}',
        level: severity,
      ));
    }
    if (keep.isNotEmpty) unawaited(AppLogService.instance.logBatch(keep));
  }

  @visibleForTesting
  void debugHandleCoreLogs(List<dynamic> entries) => _handleCoreLogs(entries);

  /// Строки ядра, которые в журнал не пишем: они помечены как предупреждения
  /// и ошибки, но ни о какой проблеме не говорят, а их пачки забивали журнал
  /// и диск при каждом подключении.
  ///  * «Failed … to get IP info» — фоновый мониторинг форка ядра узнаёт IP у
  ///    сторонних сервисов, те отвечают 429/403/307; на работу VPN не влияет.
  ///  * «monitoring: outbound … URL test failed» — тот же мониторинг; что
  ///    сервер не отвечает, приложение видит своим замером и пишет само,
  ///    одной строкой и по-русски.
  ///  * «use of closed network connection» — так ядро сообщает о
  ///    соединениях, которые приложение само закрыло, уводя сессию с
  ///    замолчавшего сервера: десятки «ERROR» ровно в момент починки.
  @visibleForTesting
  static bool isCoreLogNoise(String message) =>
      message.contains('to get IP info') ||
      (message.contains('monitoring:') && message.contains('URL test failed')) ||
      message.contains('use of closed network connection');

  TunnelConnState _mapServiceState(dynamic state) {
    final s = state.toString().toLowerCase();
    // Порядок проверок важен: сопоставление идёт по подстрокам, а
    // «disconnected» содержит «connected», «disconnecting» — «connecting».
    // Отрицательные состояния проверяем первыми. Раньше «disconnected»
    // проваливалось в ветку «connected», и на Windows, где ядро шлёт именно
    // эти слова, каждое отключение выглядело как подключение.
    if (s.contains('disconnecting') || s.contains('stopping'))
      return TunnelConnState.disconnecting;
    if (s.contains('disconnected') || s.contains('stopped'))
      return TunnelConnState.disconnected;
    if (s.contains('connecting') || s.contains('starting'))
      return TunnelConnState.connecting;
    if (s.contains('connected') ||
        s.contains('started') ||
        s.contains('running')) return TunnelConnState.connected;
    return TunnelConnState.disconnected;
  }

  /// Держит секундный тик, пока туннель connected, чтобы таймер сессии
  /// считал реальное время, а не ждал редких событий плагина. Безопасно
  /// вызывать многократно — старый таймер всегда гасится перед новым.
  void _restartDurationTicker(bool shouldRun) {
    _durationTicker?.cancel();
    _durationTicker = null;
    _restartLatencyProbe(shouldRun);
    // Туннель погасили не из приложения (кнопка в уведомлении, настройки
    // Android) — Xray без него не нужен. Во время подключения и смены
    // сервера туннель гаснет на секунды по нашей же воле: там Xray
    // перезапускает само подключение.
    if (!shouldRun &&
        _sessionUsesXray &&
        !_connectInProgress &&
        !_switchInProgress &&
        !_probeInProgress) {
      unawaited(_stopXray());
    }
    if (!shouldRun) {
      _lastNativeRxBytes = null;
      _lastNativeTxBytes = null;
      _lastNativeStatsAt = null;
      return;
    }
    if (Platform.isAndroid) unawaited(_pollNativeTraffic());
    var ticksSincePersist = 0;
    _durationTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      final current = status.value;
      if (current == null || current.state != TunnelConnState.connected) return;
      // Раз в минуту переписываем момент старта на диск, пока туннель поднят.
      // Основная запись происходит один раз при подключении, и если она не
      // доехала до диска (процесс убили в ту же секунду, значение позже стёрли),
      // чинить это было бы уже нечем. Значение при этом не меняется — пишется
      // тот же `_connectStartedAt`.
      ticksSincePersist++;
      if (ticksSincePersist >= 60) {
        ticksSincePersist = 0;
        final startedAt = _connectStartedAt;
        if (startedAt != null &&
            startedAt.millisecondsSinceEpoch != _persistedConnectedAtMillis) {
          _persistConnectStart(startedAt);
        }
      }
      // Счётчик времени и опрос байтов нужны только экрану. С выключенным
      // экраном и свёрнутым приложением они будили процессор каждую секунду
      // ради цифр, которых никто не видит; при возврате всё досчитается на
      // ближайшем тике.
      if (!_appInForeground) return;
      status.value = TunnelStatus(
        state: current.state,
        duration: DateTime.now()
            .difference(_connectStartedAt ?? DateTime.now())
            .inSeconds,
        download: current.download,
        upload: current.upload,
        downloadTotalBytes: current.downloadTotalBytes,
        uploadTotalBytes: current.uploadTotalBytes,
      );
      if (Platform.isAndroid) unawaited(_pollNativeTraffic());
    });
  }

  /// Android продолжает учитывать байты VPN на UID приложения даже тогда,
  /// когда Flutter Activity была выгружена, а foreground VpnService остался
  /// работать. Это надёжный fallback для бага плагина, у которого после
  /// восстановления процесса больше не возобновлялся trafficStatsStream.
  Future<void> _pollNativeTraffic() async {
    if (_nativeStatsPolling || !isConnected) return;
    _nativeStatsPolling = true;
    try {
      final raw = await _nativeStatsChannel
          .invokeMapMethod<String, dynamic>('getUidTraffic');
      final rx = (raw?['rxBytes'] as num?)?.toInt();
      final tx = (raw?['txBytes'] as num?)?.toInt();
      if (rx == null || tx == null) return;

      final now = DateTime.now();
      final elapsedSeconds = _lastNativeStatsAt == null
          ? 0.0
          : now.difference(_lastNativeStatsAt!).inMilliseconds / 1000.0;
      // Сначала — досчёт объёма при застое статистики ядра (он обновляет
      // status), потом скорость поверх уже обновлённого.
      if (_lastNativeRxBytes != null && _lastNativeTxBytes != null) {
        _noteUidTraffic(rx - _lastNativeRxBytes!, tx - _lastNativeTxBytes!, now);
      }
      final current = status.value;
      if (current != null &&
          current.state == TunnelConnState.connected &&
          elapsedSeconds > 0 &&
          _lastNativeRxBytes != null &&
          _lastNativeTxBytes != null) {
        final download = ((rx - _lastNativeRxBytes!) / elapsedSeconds)
            .round()
            .clamp(0, 1 << 62);
        final upload = ((tx - _lastNativeTxBytes!) / elapsedSeconds)
            .round()
            .clamp(0, 1 << 62);
        // UID-счётчики Android не включают трафик других приложений при
        // split/full VPN и часто дают одинаковые значения. Не затираем ими
        // уже полученную от sing-box скорость нулями.
        if (download > 0 || upload > 0) {
          status.value = TunnelStatus(
            state: current.state,
            duration: current.duration,
            download: download > 0 ? download : current.download,
            upload: upload > 0 ? upload : current.upload,
            downloadTotalBytes: current.downloadTotalBytes,
            uploadTotalBytes: current.uploadTotalBytes,
          );
        }
      }
      _lastNativeRxBytes = rx;
      _lastNativeTxBytes = tx;
      _lastNativeStatsAt = now;
    } catch (_) {
      // Не-Android платформы и старые сборки нативного слоя продолжают
      // использовать штатный trafficStatsStream выше.
    } finally {
      _nativeStatsPolling = false;
    }
  }

  /// Имя пакета приложения. Спрашиваем у нативной стороны, а не пишем
  /// константой: при появлении applicationIdSuffix для debug- или
  /// flavor-сборок константа станет неверной, а на неверное имя в
  /// addDisallowedApplication Android бросает NameNotFoundException и VPN
  /// просто не поднимется. Константа ниже — запасной вариант на случай
  /// старого APK, собранного до появления "getPackageName" в MainActivity.kt.
  Future<String?> _resolveSelfPackageName() {
    return _selfPackageFuture ??= _resolveSelfPackageNameOnce();
  }

  Future<String?> _resolveSelfPackageNameOnce() async {
    if (!Platform.isAndroid) return null;
    try {
      final name = await _nativeStatsChannel
          .invokeMethod<String>('getPackageName')
          .timeout(_nativeCallTimeout);
      if (name != null && name.isNotEmpty) return name;
    } on MissingPluginException {
      // Старая сборка APK без этого метода канала.
    } on PlatformException {
      // Нативная сторона ответила ошибкой.
    } on TimeoutException {
      // Канал не ответил — не повод задерживать подключение.
    }
    return _fallbackSelfPackage;
  }

  /// Просит Android не усыплять приложение в фоне. Без этого режим Doze и
  /// «умная экономия» Xiaomi/Samsung/Huawei через часы или дни гасят VPN —
  /// главная причина обрывов при долгой работе. Спрашиваем после успешного
  /// подключения, не чаще раза в 3 дня, пока пользователь не разрешит.
  bool _batteryAskInFlight = false;
  Future<void> _askBatteryExemption() async {
    if (!Platform.isAndroid || _batteryAskInFlight || !_appInForeground) return;
    _batteryAskInFlight = true;
    try {
      final ok = await _nativeStatsChannel
          .invokeMethod<bool>('isIgnoringBatteryOptimizations')
          .timeout(const Duration(seconds: 2));
      if (ok != false) return;
      final last = await LocalPrefs.instance.getInt(PrefKeys.batteryAskedAt);
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - last < const Duration(days: 3).inMilliseconds) {
        return;
      }
      await LocalPrefs.instance.setInt(PrefKeys.batteryAskedAt, now);
      // Дать экрану «Подключено» показаться, а не открывать диалог поверх
      // системного запроса VPN.
      await Future<void>.delayed(const Duration(seconds: 2));
      await _nativeStatsChannel.invokeMethod<bool>('requestIgnoreBatteryOptimizations');
    } catch (_) {
      // старая нативная часть или прошивка без диалога — не страшно
    } finally {
      _batteryAskInFlight = false;
    }
  }

  /// Включает сторожа, пока на экране «Подключено», и гасит его в остальное
  /// время.
  void _restartStateWatchdog(bool shouldRun) {
    if (!shouldRun) {
      _stateWatchdogTimer?.cancel();
      _stateWatchdogTimer = null;
      _watchdogNegativeReads = 0;
      _vpnInterfaceSeen = false;
      return;
    }
    if (_stateWatchdogTimer != null) return; // уже сторожим
    _watchdogNegativeReads = 0;
    _vpnInterfaceSeen = false;
    _stateWatchdogTimer =
        Timer.periodic(_stateWatchdogInterval, (_) => unawaited(_checkRealState()));
  }

  /// Проверка VPN-интерфейса в самом Android — независимая от плагина.
  /// null — спросить не удалось (не Android, старая сборка без метода).
  @visibleForTesting
  Future<bool?> Function() vpnInterfaceProbe = _askAndroidVpnActive;

  static Future<bool?> _askAndroidVpnActive() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _nativeStatsChannel
          .invokeMethod<bool>('isVpnActive')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  /// Видели ли мы VPN-интерфейс в этой сессии. Пока не видели ни разу,
  /// его отсутствию не верим: на прошивке, которая прячет от приложения его
  /// же VPN, сторож иначе объявлял бы мёртвой каждую живую сессию.
  bool _vpnInterfaceSeen = false;

  /// Какой сервис ядра жив в Android: 'vpn', 'proxy' или 'none'. null —
  /// спросить не удалось (не Android, старая нативная часть).
  @visibleForTesting
  Future<String?> Function() coreServiceKindProbe = _askCoreServiceKind;

  static Future<String?> _askCoreServiceKind() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _nativeStatsChannel
          .invokeMethod<String>('coreServiceKind')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  /// Показывает ли этот телефон приложению его собственный VPN-интерфейс.
  /// Запоминается насовсем, как только интерфейс увидели хоть раз: только
  /// тогда его отсутствию можно верить и в сессии, где его ещё не видели, —
  /// например, сразу после открытия приложения.
  bool? _deviceShowsVpn;

  void _noteVpnInterfaceUp() {
    _vpnInterfaceSeen = true;
    if (_deviceShowsVpn == true) return;
    _deviceShowsVpn = true;
    unawaited(LocalPrefs.instance.setBool(PrefKeys.vpnInterfaceVisible, true));
  }

  Future<bool> _vpnInterfaceTrusted() async =>
      _deviceShowsVpn ??= await LocalPrefs.instance
          .getBool(PrefKeys.vpnInterfaceVisible, fallback: false);

  /// Плагин говорит «подключено», а в Android этого нет: сервиса ядра нет
  /// вовсе, или VPN-интерфейс пропал. true — точно нет, false — есть или
  /// не понять, null — не спросить.
  Future<bool?> _pluginConnectedButNothingThere() async {
    final proxySession = localProxyAddress.value != null;
    bool? up;
    if (!proxySession) {
      up = await vpnInterfaceProbe();
      if (up == true) {
        _noteVpnInterfaceUp();
        return false;
      }
    }
    final kind = await coreServiceKindProbe();
    if (kind == 'none') return true;
    // В режиме прокси VPN-интерфейса нет по определению.
    if (kind == 'proxy' || proxySession) return false;
    if (up != false) return kind == null && up == null ? null : false;
    if (_vpnInterfaceSeen) return true;
    // В этой сессии интерфейс не видели. Верим его отсутствию, только если
    // сервис точно VPN и телефон свой VPN приложению вообще показывает —
    // иначе на прошивке, которая его прячет, сторож объявлял бы мёртвой
    // каждую живую сессию.
    return kind == 'vpn' && await _vpnInterfaceTrusted();
  }

  @visibleForTesting
  Future<void> debugCheckRealState() => _checkRealState();

  /// Тики сторожа: в свёрнутом приложении он работает раз в шесть тиков
  /// (30 с), а не каждые 5 с — два вызова в систему каждые пять секунд
  /// с выключенным экраном заметны на батарее.
  int _watchdogTicks = 0;

  Future<void> _checkRealState() async {
    _watchdogTicks++;
    if (!_appInForeground && _watchdogTicks % 6 != 0) return;
    // Во время подключения, смены сервера и проверки серверов состояние
    // меняется само по себе и постоянно — сторожу там делать нечего.
    if (_connectInProgress || _switchInProgress || _probeInProgress) return;
    if (_hardKillSwitchEngaged) return;
    if (status.value?.state != TunnelConnState.connected) return;
    unawaited(_keepXrayAlive());
    dynamic actual;
    try {
      actual = await _getServiceStateNative();
    } catch (_) {
      return; // нативная сторона не ответила — это не повод объявлять обрыв
    }
    if (_mapServiceState(actual) == TunnelConnState.connected) {
      // Плагин считает сессию живой, пока к нему подключён клиент команд
      // ядра. Ядро, осиротевшее после неудачной гонки старта и остановки,
      // этому клиенту отвечает исправно — а VPN-интерфейса у него уже нет:
      // на экране «Подключено», в шторке пусто, интернета нет. Поэтому
      // сверяемся ещё и с самим Android.
      if (await _pluginConnectedButNothingThere() == true) {
        _watchdogNegativeReads++;
        if (_watchdogNegativeReads < 2) return;
        _watchdogNegativeReads = 0;
        // Сессия, которую мы видели живой, сломалась у нас — её можно
        // поднимать. А «работает» без всякого VPN с самого открытия
        // приложения — это остатки выключенной сессии: включать обратно
        // нельзя, её выключили.
        final brokeWhileWatched = _vpnInterfaceSeen;
        unawaited(AppLogService.instance.log(
            'Плагин считает VPN включённым, но в Android VPN нет — '
            'гашу остатки сессии и показываю «отключено»',
            level: AppLogLevel.warning));
        try {
          await _disconnectNative();
        } catch (_) {}
        if (brokeWhileWatched) _lastCoreCrashAt = DateTime.now();
        _applyServiceState('ServiceState.stopped');
        return;
      }
      _watchdogNegativeReads = 0;
      return;
    }
    _watchdogNegativeReads++;
    if (_watchdogNegativeReads < 2) return;
    unawaited(AppLogService.instance.log(
        'Сервис VPN не работает, хотя на экране «Подключено» — '
        'приводим экран в соответствие',
        level: AppLogLevel.warning));
    _watchdogNegativeReads = 0;
    _applyServiceState(actual);
  }

  void _onStatusChanged(TunnelConnState state) {
    if (state != TunnelConnState.disconnected) return;
    if (_userInitiatedDisconnect) return;
    // connect() между попытками сам гасит сессию (_settleAfterDisconnect), и
    // каждое гашение приходит сюда обычным "disconnected". Без этой проверки
    // оно считалось бы обрывом: счётчик попыток рос, и через 3 секунды
    // планировался ещё один connect() параллельно тому, который всё ещё
    // перебирал серверы подписки. Две конкурирующие попытки поднять VpnService
    // на одном нативном клиенте дают PlatformException(CONNECT_FAILED) на всех
    // серверах подряд.
    if (_connectInProgress) return;
    if (_lastConnectionString == null) return;
    // «Реальная проверка» поднимает и гасит собственную временную сессию тем
    // же нативным клиентом. Её гашение — не обрыв туннеля, и поднимать в ответ
    // боевое подключение нельзя: оно столкнётся с проверкой на том же клиенте.
    // Раньше сюда не доходило, потому что восстановление работало только при
    // включённом Kill Switch; теперь оно работает всегда, и проверку нужно
    // исключить явно.
    if (_probeInProgress) return;
    // Выключили при открытом приложении или не из приложения (уведомление,
    // настройки Android, другой VPN) — считаем, что этого и хотели.
    final crashed = _coreCrashedRecently;
    if (!shouldAutoReconnectAfterDrop(
        appInForeground: _appInForeground, coreCrashed: crashed)) {
      unawaited(AppLogService.instance.log(_appInForeground
          ? 'Туннель отключён при открытом приложении — считаем это '
              'намеренным и не поднимаем его обратно сами'
          : 'Туннель выключен не из приложения (кнопка в уведомлении, '
              'настройки Android или другой VPN) — обратно не включаю'));
      _sessionEstablished = false;
      killSwitchBlocking.value = false;
      return;
    }
    // Восстанавливаем только то, что было поднято. Сорвавшаяся попытка
    // подключения тоже заканчивается состоянием «отключено», и повтор поверх
    // неё означал бы, что приложение молча поднимает и гасит ядро прямо
    // поверх показанного пользователю сообщения об ошибке — значок VPN в
    // шторке то появляется, то исчезает, а кнопка живёт своей жизнью.
    if (!_sessionEstablished) return;

    // Восстанавливаем туннель всегда, а не только при включённом Kill Switch.
    //
    // Раньше здесь стояло `if (!_killSwitchEnabled) return;`, и это было
    // главной причиной жалоб «через какое-то время перестал работать». Kill
    // Switch отвечает за другое: блокировать ли трафик, пока туннеля нет. У
    // кого он выключен — а выключен он по умолчанию, — обрыв не поднимал
    // вообще ничего. Андроид усыпил сервис, сеть переключилась с Wi-Fi на
    // мобильную, ядро потеряло соединение — и туннель оставался лежать до
    // тех пор, пока пользователь сам не откроет приложение и не нажмёт
    // кнопку. Пользователь при этом ничего не отключал.
    //
    // Единственное, что действительно значит «не восстанавливать», — это
    // явное нажатие «Отключить»: оно взводит _userInitiatedDisconnect выше.
    if (_strictKillSwitchEnabled &&
        _autoReconnectAttempt >= _maxAutoReconnectAttempts) {
      // Строгий Kill Switch: после исчерпания обычных попыток поднимаем
      // блокирующую сессию, чтобы трафик не утёк мимо туннеля. Попытки
      // восстановления при этом продолжаются — см. задержку ниже.
      _engageHardKillSwitch();
    }

    killSwitchBlocking.value = true;
    _autoReconnectAttempt++;
    // Паузу наращиваем, но потолок держим низким: пользователь ждёт не
    // «когда-нибудь», а сейчас. И попытки не кончаются — прежний предел в три
    // штуки означал, что после трёх неудач подряд (например, пока телефон
    // ехал в лифте) приложение сдавалось навсегда.
    Future.delayed(_reconnectBackoff(_autoReconnectAttempt), () async {
      if (_userInitiatedDisconnect) return;
      // За это время подключение могло начаться другим путём (кнопка
      // "Подключить", смена сервера, автоподключение при возврате Wi-Fi).
      if (_connectInProgress) return;
      if (isConnected) return;
      // За паузу пользователь мог открыть приложение и увидеть «отключено» —
      // дальше решает он сам.
      if (_appInForeground) {
        _sessionEstablished = false;
        killSwitchBlocking.value = false;
        return;
      }
      final connectionString = _lastConnectionString;
      if (connectionString == null) return;
      try {
        await connect(connectionString,
            preferredHostName: _lastPreferredHostName, interactive: false);
        killSwitchBlocking.value = false;
        _autoReconnectAttempt = 0;
      } on _NeedsUserException catch (e) {
        // Без человека не подняться (нет разрешения на VPN) — прекращаем
        // попытки, а не крутим их в фоне.
        unawaited(AppLogService.instance.log(
            'Восстановление туннеля остановлено: ${e.message}',
            level: AppLogLevel.warning));
        _sessionEstablished = false;
        killSwitchBlocking.value = false;
      } catch (_) {
        // connect() сам исчерпает попытки и снова придёт сюда через
        // _onStatusChanged при следующем disconnected — здесь ничего не делаем,
        // чтобы не задваивать логику.
      }
    });
  }

  /// Пауза перед очередной попыткой восстановить туннель.
  ///
  /// Первые попытки идут быстро — обрыв чаще всего мгновенный и сам собой
  /// проходит (смена сети, короткий сон устройства). Дальше пауза растёт,
  /// чтобы не молотить впустую при настоящем отсутствии интернета, но выше
  /// минуты не поднимается: туннель должен вернуться, как только вернётся
  /// сеть, а не через четверть часа.
  @visibleForTesting
  static Duration reconnectBackoffFor(int attempt) => _reconnectBackoff(attempt);

  static Duration _reconnectBackoff(int attempt) {
    const steps = <int>[3, 5, 10, 20, 30, 60];
    final index = attempt - 1;
    if (index < 0) return const Duration(seconds: 3);
    if (index >= steps.length) return const Duration(seconds: 60);
    return Duration(seconds: steps[index]);
  }

  /// Строгий Kill Switch: поднимает служебную VPN-сессию с конфигом без
  /// рабочего внешнего outbound'а (route.final = 'block'). Пакеты, которые
  /// иначе улетели бы напрямую в обход упавшего туннеля, отбрасываются на
  /// уровне TUN-интерфейса. Это не настройка ОС, а заглушка вместо реального
  /// туннеля, держащая системный маршрут на себе.
  ///
  /// Снимается, как только пользователь нажмёт "Отключить" или начнётся
  /// новое обычное подключение.
  Future<void> _engageHardKillSwitch() async {
    if (_hardKillSwitchEngaged) return;
    if (_userInitiatedDisconnect) return;
    // Флаг взводится до await, а не после успешного connect():
    // serviceStateStream может прислать промежуточные события самой
    // блокирующей сессии ещё во время выполнения await, а guard в
    // _ensureInitialized проверяет именно его, чтобы состояние служебной сессии
    // не просочилось в публичный status.
    _hardKillSwitchEngaged = true;
    try {
      final blockConfig = _buildBlockAllConfig();
      await _client.checkConfig(blockConfig);
      await _awaitCoreFullyStopped();
      await _client.connect(SessionOptions(
        config: blockConfig,
        networkMode: NetworkMode.vpn,
        notification: const NotificationConfig(
          title: 'VPNOnline — трафик заблокирован',
          showTrafficStats: false,
          showStopButton: true,
          stopButtonLabel: 'Отключить',
        ),
      ));
      hardKillSwitchActive.value = true;
    } catch (e) {
      // Если даже блокирующую сессию поднять не удалось (например, нет самого
      // VPN-разрешения) — откатываем флаг и оставляем lastError.
      // killSwitchBlocking всё ещё сигнализирует, что защиты сейчас нет.
      _hardKillSwitchEngaged = false;
      lastError.value = 'Не удалось включить строгую блокировку трафика: $e';
    }
  }

  /// Снимает служебную блокирующую сессию (см. _engageHardKillSwitch), если
  /// она сейчас активна. Безопасно вызывать всегда — если сессии нет, ничего
  /// не делает.
  Future<void> _disengageHardKillSwitch() async {
    if (!_hardKillSwitchEngaged) return;
    try {
      await _disconnectNative();
    } catch (_) {}
    // `_hardKillSwitchEngaged` намеренно остаётся true ещё немного после
    // disconnect(): пока он true, guard в листенере игнорирует 'disconnected'
    // от этой блокирующей сессии. Без паузы событие прошло бы как обычный
    // обрыв и запустило цикл авто-переподключения поверх того подключения,
    // которое вызвавший код и так начинает следующим шагом.
    await Future.delayed(const Duration(milliseconds: 250));
    _hardKillSwitchEngaged = false;
    hardKillSwitchActive.value = false;
    _autoReconnectAttempt = 0;
  }

  /// Минимальный конфиг sing-box без внешнего outbound'а: TUN-инбаунд, весь
  /// трафик которого отбрасывается правилом `reject`.
  ///
  /// Блокировка описана через `action`-правила, а не через outbound'ы `block`
  /// и `dns` — те объявлены устаревшими в sing-box 1.11 и удаляются в 1.13,
  /// то есть на более новом ядре строгий Kill Switch просто перестал бы
  /// подниматься. Оба варианта проверены на собранных ядрах: этот принимают
  /// и 1.12, и форк на 1.13, причём без предупреждений.
  String _buildBlockAllConfig() {
    final config = <String, dynamic>{
      'log': {'level': 'warn'},
      'dns': {
        'servers': [
          {'type': 'local', 'tag': 'local-dns'},
        ],
        'final': 'local-dns',
      },
      'inbounds': [
        {
          'type': 'tun',
          'tag': 'tun-in',
          'interface_name': 'vpnonline-killswitch',
          'mtu': 1500,
          'strict_route': true,
          'stack': 'mixed',
          'auto_route': true,
          'endpoint_independent_nat': true,
          // hijack-dns на Android требует явный IPv4-адрес интерфейса — без
          // него ядро откажется стартовать ("need one more IPv4 address for
          // DNS hijacking"), как и в основном конфиге.
          'address': ['172.19.0.1/28'],
        },
      ],
      // Валидный конфиг обязан содержать хотя бы один outbound: direct нужен
      // как цель `route.final`, но до него ничего не доходит — правило ниже
      // отбрасывает весь трафик TUN-интерфейса.
      'outbounds': [
        {'type': 'direct', 'tag': 'direct'},
      ],
      'route': {
        'auto_detect_interface': true,
        'final': 'direct',
        'rules': [
          {'protocol': 'dns', 'action': 'hijack-dns'},
          {'inbound': ['tun-in'], 'action': 'reject'},
        ],
      },
    };
    return jsonEncode(config);
  }

  Future<List<String>> listProfileNames(String connectionString) async {
    try {
      final profiles = await _loadProfiles(connectionString);
      return profiles.map((p) => p.remark).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Реальные адреса серверов из подписки: host_name (совпадает с remark в
  /// VLESS-ссылке, см. _matchProfile) -> (host, port, security, sni) — то,
  /// куда пойдёт трафик при подключении к этой локации.
  ///
  /// Нужен для автобалансировки на ServersScreen. Замер до `connect_host`,
  /// который бэкенд вычисляет из домена `subscription_url`, там не годится:
  /// этот домен может быть общим сервисом подписки на все локации сразу, и
  /// тогда все они показывают одинаковый пинг.
  ///
  /// `security` и `sni` отдаются потому, что одного TCP-рукопожатия мало:
  /// открытый порт не означает работающий VLESS-сервис — панель 3x-ui может
  /// быть выключена или инбаунд удалён, а SYN/ACK всё равно придёт. Имея
  /// security и sni, ServersScreen делает поверх TCP настоящее
  /// TLS-рукопожатие для профилей с `security=tls`; для `security=reality`
  /// проверить с клиента нельзя в принципе (см. servers_screen.dart).
  Future<
          Map<String,
              ({String host, int port, String security, String? sni, String transport})>>
      listProfileEndpoints(String connectionString) async {
    try {
      final profiles = await _loadProfiles(connectionString);
      final result = <String,
          ({
            String host,
            int port,
            String security,
            String? sni,
            String transport
          })>{};
      for (final p in profiles) {
        if (p.remark.isEmpty) continue;
        result[p.remark] = (
          host: p.host,
          port: p.port,
          security: p.security,
          sni: p.sni,
          transport: p.transportType ?? 'tcp',
        );
      }
      return result;
    } catch (_) {
      return const {};
    }
  }

  /// Все локации подписки — и те, к которым приложение умеет подключаться, и
  /// те, к которым нет.
  ///
  /// Экрану «Серверы» этого списка раньше не хватало: он строился только по
  /// `GET /hosts`, то есть по локациям собственных панелей 3x-ui. Когда в
  /// подписку стали дописываться внешние ноды, в других клиентах их стало
  /// видно полтора десятка, а здесь по-прежнему четыре. Теперь экран
  /// показывает подписку целиком, как Hiddify.
  ///
  /// `supported: false` означает, что строка подписки написана на протоколе,
  /// который приложение не собирает в конфиг (hysteria2, ss, trojan...).
  /// Такая локация видна, но подключиться к ней нельзя — и на карточке это
  /// написано прямо, а не скрыто.
  Future<List<SubscriptionLocation>> listSubscriptionLocations(
      String connectionString) async {
    try {
      final profiles = await _loadProfiles(connectionString);
      final result = <SubscriptionLocation>[];
      for (final p in profiles) {
        if (p.remark.isEmpty) continue;
        // Шифрование VLESS умеет только Xray: без него такой узел честно
        // помечен неподдерживаемым, а не «не отвечает».
        final encryptedWithoutXray =
            p.requiresVlessEncryption && !await _isProfileSupported(p);
        result.add(SubscriptionLocation(
          remark: p.remark,
          protocol: encryptedWithoutXray ? vlessEncryptionLabel : p.protocol,
          supported: !encryptedWithoutXray,
          host: p.host,
          port: p.port,
          security: p.security,
          sni: p.sni,
          transport: p.transportType ?? 'tcp',
        ));
      }
      for (final other in _cachedOthers) {
        if (other.remark.isEmpty) continue;
        result.add(SubscriptionLocation(
          remark: other.remark,
          protocol: other.protocol,
          supported: false,
        ));
      }
      return result;
    } catch (_) {
      return const <SubscriptionLocation>[];
    }
  }

  void _restartLatencyProbe(bool shouldRun, {bool newSession = false}) {
    // Замер уже идёт для этой сессии — повторное «подключено» (возврат в
    // приложение, переподписка плагина) его не перезапускает.
    if (shouldRun && !newSession && _latencyProbeTimer != null) return;
    _latencyProbeTimer?.cancel();
    _latencyProbeTimer = null;
    _restartLiveCheck(shouldRun && _sessionOutboundRemarks.length > 1);
    if (!shouldRun || newSession) _latencyMisses.clear();
    if (!shouldRun) {
      // Историю окна сбрасываем: следующая сессия — другие соединения, и
      // мешать замеры разных сессий в одном минимуме нельзя.
      _latencySamples.clear();
      // А сами числа оставляем. Они получены настоящим замером и остаются
      // осмысленными: за минуту сеть не меняется. Раньше их стирали, и после
      // каждого переподключения экран «Серверы» показывал «измеряю через
      // VLESS…» на каждой карточке, пока не отработает первый прогон.
      return;
    }
    if (_sessionOutboundRemarks.isEmpty) return; // старый конфиг без группы
    // Первый прогон с задержкой: сразу после подключения ядро само проверяет
    // участников группы, поднимает соединения и отдаёт трафик приложениям,
    // которые всё это время ждали сети. Свой замер в эту же секунду добавлял
    // к десяткам рукопожатий ещё столько же — подключение заметно тормозило.
    // Даём туннелю встать и отдать первые байты.
    _latencyProbeTimer = Timer(const Duration(seconds: 8), () {
      unawaited(_runLatencyWarmup());
    });
  }

  /// Короткая серия прогонов сразу после подключения, потом обычный цикл.
  ///
  /// Серия конечная и бывает один раз за сессию — это не возврат к замеру раз
  /// в двадцать пять секунд, из-за которого приложение когда-то «дико лагало»
  /// на мобильном канале.
  Future<void> _runLatencyWarmup() async {
    // Разгон тоже переживает свою сессию: между прогонами он спит секундами.
    // Сам замер безобиден, но следом за ним идёт самовосстановление, а оно
    // умеет переключать outbound — на чужой сессии это увело бы пользователя
    // на локацию из прошлого списка.
    final generation = _sessionGeneration;
    for (var run = 0; run < _latencyWarmupRuns; run++) {
      if (!isConnected || _sessionGeneration != generation) return;
      // force: разгон имеет смысл только пока он идёт подряд. Пропустить его
      // из-за трафика значит остаться с единственным холодным замером до
      // конца сессии.
      await _runLatencyProbe(force: true);
      if (run + 1 < _latencyWarmupRuns) {
        await Future<void>.delayed(_latencyWarmupSpacing);
      }
    }
    if (!isConnected || _sessionGeneration != generation) return;
    _latencyProbeTimer?.cancel();
    _latencyProbeTimer =
        Timer.periodic(_latencyProbeInterval, (_) => unawaited(_runLatencyProbe()));
  }

  /// Немедленный замер задержки по всем локациям поднятого туннеля.
  ///
  /// Нужен экрану «Серверы»: кнопка «Проверить» при включённом VPN больше не
  /// отказывается работать, а просит ядро прогнать URLTest прямо сейчас —
  /// туннель при этом не рвётся. Ограничение «не мерить под нагрузкой» здесь
  /// снято: пользователь нажал кнопку и ждёт ответа, а не фонового цикла.
  ///
  /// Возвращает то, что получилось: имя локации из подписки -> задержка в мс.
  Future<Map<String, int>> refreshLatencyNow() async {
    if (!isConnected) return const <String, int>{};
    // Один прогон. Раньше их было два подряд — ради прогретых соединений во
    // втором, — но тогда прогон обрывался почти сразу (см.
    // _collectGroupDelays). Теперь он честно ждёт ответов до 20 секунд, и два
    // подряд держали весь список на «проверяю…» до сорока. Числа приходят на
    // экран по ходу прогона, а минимум по окну замеров набирается за циклы.
    await _runLatencyProbe(force: true);
    return latencyByRemark.value;
  }

  // Сколько циклов подряд замер пропущен из-за трафика. Если пользователь
  // смотрит видео, «следующий раз» не наступает никогда, и число на экране
  // застывает навсегда. После двух пропусков меряем несмотря на нагрузку.
  int _latencyProbeSkips = 0;
  DateTime? _lastLatencyProbeAt;

  @visibleForTesting
  Future<void> debugRunLatencyProbe() => _runLatencyProbe(force: true);

  Future<void> _runLatencyProbe({bool force = false}) async {
    if (_latencyProbeRunning || !isConnected) return;
    // Свёрнутое приложение плановый замер не делает: дюжина рукопожатий раз
    // в пять минут в кармане — это сеть и батарея ради чисел, которых никто
    // не видит. Мёртвый сервер в фоне ловит проверка живости по трафику.
    if (!force && !_appInForeground) return;
    final current = status.value;
    final busy = current != null &&
        (current.download > _latencyProbeBusyBps ||
            current.upload > _latencyProbeBusyBps);
    if (!force && busy && _latencyProbeSkips < 2) {
      _latencyProbeSkips++;
      return; // идёт трафик — измерим в следующий раз, а не в очередь
    }
    _latencyProbeSkips = 0;
    _latencyProbeRunning = true;
    _lastLatencyProbeAt = DateTime.now();
    // Замер живёт до двадцати секунд — дольше, чем сессия, если человек за
    // это время выбрал локацию не из неё: туннель пересобирается с другим
    // порядком outbound'ов. Журнал 11.11: старый замер дособирал ответы уже
    // нового ядра под именами прежнего списка, записывал их как замер новой
    // сессии — и все её локации без числа экран подписывал «не отвечает».
    // Остальные места, где меряется сессия, сверяют её номер; здесь проверки
    // не было.
    final generation = _sessionGeneration;
    bool stillOurs() => _sessionGeneration == generation && isConnected;
    try {
      // Один прогон за цикл. Раньше их было два подряд — ради устойчивости
      // числа на скачущей мобильной сети. С двумя десятками локаций в подписке
      // это удваивало и без того тяжёлую пачку рукопожатий, а устойчивость
      // даёт окно замеров ниже: минимум по нескольким циклам работает так же,
      // просто набирается не за один цикл, а за несколько.
      // Окно короче, чем у проверки серверов: живые участники сессии
      // отвечают за секунды, а мёртвые не ответят и за сорок. Пока замер
      // идёт, проверка живости его ждёт.
      final raw = await measureLatenciesThroughTunnel(
          timeout: const Duration(seconds: 20),
          // Число — на экран сразу, как ядро его отдало: прогон длится до 20
          // секунд, и ждать его конца, глядя на «проверяю…», незачем.
          onResult: (remark, delay) {
            if (!stillOurs()) return;
            final samples = _latencySamples[remark];
            final best = samples == null || samples.isEmpty
                ? delay
                : samples.fold(delay, (a, b) => a < b ? a : b);
            latencyByRemark.value = {...latencyByRemark.value, remark: best};
          });
      // Сессия за время замера сменилась или кончилась: числа относятся к
      // прежнему списку локаций, к новой их прикладывать нельзя.
      if (!stillOurs()) return;
      // Автоматический обход DPI: туннель поднят, а не отвечает никто — после
      // двух таких замеров подряд переподключаемся на следующей ступени. С
      // «быстрым пингом» пустой замер бывает и на живом туннеле (см. ниже) —
      // такие не считаем, пока сессия не перейдёт на обычный замер.
      if (raw.isNotEmpty || !_sessionFastPing) _onDpiLatencyRun(raw.isNotEmpty);

      // Промахи считаем, только если ответил хоть кто-то: иначе это сеть
      // телефона, а не серверы.
      if (raw.isNotEmpty) {
        for (final remark in _sessionOutboundRemarks) {
          if (remark.isEmpty) continue;
          if (raw.containsKey(remark)) {
            _latencyMisses.remove(remark);
          } else {
            _latencyMisses[remark] = (_latencyMisses[remark] ?? 0) + 1;
          }
        }
      }
      // Не ответил один раз подряд — оставляем его прошлое число: на
      // карточке не мигает «нет ответа», и в мёртвые он не записан.
      bool missedOnce(String remark) =>
          !raw.containsKey(remark) && _latencyMisses[remark] == 1;

      final smoothed = <String, int>{};
      for (final entry in raw.entries) {
        final samples = _latencySamples.putIfAbsent(entry.key, () => <int>[]);
        samples.add(entry.value);
        if (samples.length > _latencySampleWindow) samples.removeAt(0);
        // Минимум, а не медиана. Так же считает Hiddify: он гоняет несколько
        // проверок по разным адресам и оставляет наименьшее
        // (common/monitoring: `if t < his.Delay { his.Delay = t }` и
        // getMinGroupOutboundHistory). Медиана вбирает в себя случайные
        // задержки радиоканала — отсюда и брались числа вдвое больше, чем в
        // других клиентах на тех же серверах. Минимум — это чистый круговой
        // путь, то есть то, что пользователь и называет пингом.
        smoothed[entry.key] = samples.reduce((a, b) => a < b ? a : b);
      }
      // Локация выпала из прогона — забываем её историю, иначе после
      // возвращения она унаследует устаревшие значения. Кроме выпавших один
      // раз: у них прошлое число остаётся до следующего замера.
      _latencySamples.removeWhere(
          (remark, _) => !raw.containsKey(remark) && !missedOnce(remark));
      for (final entry in _latencySamples.entries) {
        if (!missedOnce(entry.key) || entry.value.isEmpty) continue;
        smoothed[entry.key] = entry.value.reduce((a, b) => a < b ? a : b);
      }

      // Запасной вариант: если ядро не отдало задержку ни по одной локации
      // (группы нет — старая сессия, ядро не поддержало urltest), меряем
      // текущий сервер сами. Число будет завышено — свой замер включает
      // рукопожатие, — но лучше так, чем пустой экран.
      final currentName = connectedServerName.value;
      // Запоминаем до запасного замера: он дописывает в smoothed своё число, и
      // после него «ядро молчит» уже не отличить от «ядро ответило».
      final coreSilent = smoothed.isEmpty;
      if (coreSilent && currentName != null && currentName.isNotEmpty) {
        final warm = await connectedDelayMs();
        if (warm != null && warm > 0) smoothed[currentName] = warm;
      }
      // Ядро не отдало ни одной задержки, хотя туннель поднят. Если сессия
      // собрана с «быстрым пингом», виноват скорее всего он: на адресе
      // проверки, который закрывает соединение после первого ответа, второму
      // запросу идти некуда, и ядро помечает outbound недоступным. Выключаем
      // режим сами — следующее подключение соберётся без него и пинг вернётся.
      if (coreSilent) {
        _emptyLatencyRuns++;
        // Порог три, а не два. Прогоны теперь идут не раз в две минуты, а
        // серией сразу после подключения, и первый из них ядро вполне может
        // встретить с ещё не поднятыми соединениями. С прежним порогом такой
        // разгон сам себе выключал быстрый пинг — то есть ровно тот режим,
        // ради низкого числа и включённый. Три пустых прогона подряд всё
        // равно ловятся за полминуты вместо прежних шести минут.
        if (_sessionFastPing && _emptyLatencyRuns >= 3) {
          // Только на эту сессию: настройку в prefs не трогаем, чтобы
          // «быстрый пинг» оставался включённым по умолчанию и следующее
          // подключение снова его пробовало. Раньше здесь писался
          // fastPing=false навсегда, и пинг у человека больше не включался.
          _sessionFastPing = false;
          _emptyLatencyRuns = 0;
          unawaited(AppLogService.instance.log(
              'Быстрый пинг в этой сессии посчитан обычным способом: ядро '
              'трижды подряд не отдало задержек. Следующее подключение снова '
              'попробует быстрый пинг.'));
        }
      } else {
        _emptyLatencyRuns = 0;
      }
      latencyByRemark.value = smoothed;
      _latencyAt = DateTime.now();
      _measuredGeneration = _sessionGeneration;
      unawaited(_saveLatencySnapshot(smoothed));
      unawaited(_clearDeadMarks(raw.keys));
      // Не ответившие на замер участники сессии — кандидаты в мёртвые: в
      // следующую сессию они идут в конец и не занимают места живых. Только
      // после двух промахов подряд и только если ответил хоть кто-то.
      if (raw.isNotEmpty) {
        _noteSessionAnswered();
        unawaited(_markLocationsDead(_sessionOutboundRemarks.where(
            (r) => !raw.containsKey(r) && (_latencyMisses[r] ?? 0) >= 2)));
      }
      // Результат замера в журнал: если ядро не достучалось ни до одной
      // локации, это первое, что стоит увидеть при разборе.
      unawaited(AppLogService.instance.log(smoothed.isEmpty
          ? 'Задержка через туннель: ни одна из '
              '${_sessionOutboundRemarks.length} локаций сессии не ответила'
          : 'Задержка через туннель: '
              '${smoothed.entries.map((e) => '${e.key} — ${e.value} мс').join('; ')}'));
      await _recoverIfActiveOutboundIsDead(raw);
      // Переходить — только на тех, кто ответил именно сейчас.
      await _preferFasterIfAuto({
        for (final e in smoothed.entries)
          if (raw.containsKey(e.key)) e.key: e.value,
      });
    } finally {
      _latencyProbeRunning = false;
    }
  }

  // Сколько прогонов подряд активная локация молчала. Одного мало: замер
  // может не сойтись и на живом сервере, если в этот момент шёл тяжёлый
  // трафик. Два подряд — это уже минуты без связи.
  int _activeOutboundSilentRuns = 0;

  /// Имя локации из списка сессии, соответствующее показанному имени.
  /// Сопоставление по вхождению — той же логикой, что _matchProfile: панель
  /// 3x-ui дописывает в remark название сервиса.
  String? _matchRemark(List<String> remarks, String name) =>
      LocationNames.find(remarks, name, (r) => r, known: _knownNames);

  // ── Проверка живости туннеля ───────────────────────────────────────────
  //
  // Замер задержки идёт раз в две минуты, а самовосстановление ждёт двух
  // молчаливых замеров подряд. Если сервер умирал посреди работы, интернета
  // не было до четырёх минут — это и есть «слетает интернет сам по себе».
  // Проверка живости смотрит чаще, но почти ничего не стоит: пока данные
  // приходят, туннель заведомо жив и она молчит; пока телефон лежит без
  // трафика в фоне, радио ради неё не будится.

  static const _liveCheckInterval = Duration(seconds: 30);

  /// Сколько байт должно прийти за интервал, чтобы считать туннель живым без
  /// всякой проверки. Наш собственный запрос проверки — сотни байт.
  static const _liveCheckAliveRxBytes = 32 * 1024;

  Timer? _liveCheckTimer;
  int _liveCheckRxMark = 0;
  int _liveCheckTxMark = 0;
  bool _liveCheckRunning = false;
  IOClient? _liveClient;

  /// Сколько байт ответа за интервал в свёрнутом приложении достаточно, чтобы
  /// считать туннель живым. Мессенджеры в кармане держат связь короткими
  /// пакетами: раньше любой такой обмен меньше 32 КБ запускал проверочный
  /// запрос каждые 30 секунд, и радиомодуль телефона не засыпал вовсе.
  /// Ответ пришёл — значит, туннель его и доставил.
  static const _liveCheckBackgroundAliveRxBytes = 1024;

  /// Не чаще одной проверки за это время в свёрнутом приложении.
  static const _liveCheckBackgroundGap = Duration(minutes: 3);

  @visibleForTesting
  static LiveCheckAction liveCheckDecision({
    required int rxDelta,
    required int txDelta,
    required bool foreground,
    Duration? sinceLastProbe,
  }) {
    if (rxDelta >= _liveCheckAliveRxBytes) return LiveCheckAction.alive;
    if (foreground) return LiveCheckAction.probe;
    if (rxDelta <= 0 && txDelta <= 0) return LiveCheckAction.skip;
    if (rxDelta >= _liveCheckBackgroundAliveRxBytes) {
      return LiveCheckAction.alive;
    }
    if (sinceLastProbe != null && sinceLastProbe < _liveCheckBackgroundGap) {
      return LiveCheckAction.skip;
    }
    return LiveCheckAction.probe;
  }

  DateTime? _liveCheckLastProbeAt;

  @visibleForTesting
  Future<void> debugLiveCheckTick() => _liveCheckTick();

  void _restartLiveCheck(bool shouldRun) {
    _liveCheckTimer?.cancel();
    _liveCheckTimer = null;
    _closeLiveClient();
    if (!shouldRun) return;
    _liveCheckRxMark = _downloadTotalBytes;
    _liveCheckTxMark = _uploadTotalBytes;
    _liveCheckTimer = Timer.periodic(
        _liveCheckInterval, (_) => unawaited(_liveCheckTick()));
  }

  void _closeLiveClient() {
    _liveClient?.close();
    _liveClient = null;
  }

  /// Один маленький запрос через туннель. Соединение держим между проверками
  /// (keep-alive), чтобы не платить каждые полминуты рукопожатием с сервером.
  Future<bool> _liveProbe({required bool fresh}) async {
    if (fresh) _closeLiveClient();
    final client = _liveClient ??= IOClient(HttpClient()
      ..idleTimeout = const Duration(seconds: 90)
      ..findProxy = (_) => 'PROXY 127.0.0.1:$_proxyPort;');
    try {
      final response = await client
          .head(Uri.parse(_probeUrls.first))
          .timeout(const Duration(seconds: 4));
      return response.statusCode > 0;
    } catch (_) {
      _closeLiveClient();
      return false;
    }
  }

  /// [force] — проверка по сигналу ядра (соединения через активную локацию
  /// падают одно за другим): без оглядки на счётчики трафика. Неудачные
  /// соединения трафика не дают вовсе, и по счётчикам такой обрыв в кармане
  /// выглядел как «телефон лежит без дела» — его замечали через минуты.
  Future<void> _liveCheckTick({bool force = false}) async {
    if (_liveCheckRunning || !isConnected) return;
    if (_connectInProgress || _switchInProgress || _probeInProgress || isBusy) {
      return;
    }
    if (_sessionOutboundRemarks.length < 2) return; // переключаться некуда
    final rxDelta = _downloadTotalBytes - _liveCheckRxMark;
    final txDelta = _uploadTotalBytes - _liveCheckTxMark;
    _liveCheckRxMark = _downloadTotalBytes;
    _liveCheckTxMark = _uploadTotalBytes;
    if (!force) {
      final lastProbe = _liveCheckLastProbeAt;
      final action = liveCheckDecision(
          rxDelta: rxDelta,
          txDelta: txDelta,
          foreground: _appInForeground,
          sinceLastProbe:
              lastProbe == null ? null : DateTime.now().difference(lastProbe));
      if (action != LiveCheckAction.probe) return;
    }
    _liveCheckLastProbeAt = DateTime.now();

    final generation = _sessionGeneration;
    bool stillOurs() => _sessionGeneration == generation && isConnected;
    _liveCheckRunning = true;
    try {
      // По сигналу ядра соединения через локацию уже падают одно за другим:
      // старое keep-alive соединение не проверяем и паузу не выжидаем —
      // каждая лишняя секунда здесь человек сидит без интернета.
      if (await _liveProbe(fresh: force)) return;
      // Старое соединение могло просто истечь — повторяем по свежему.
      if (!stillOurs()) return;
      if (!force) {
        if (await _liveProbe(fresh: true)) return;
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!stillOurs()) return;
      }
      if (await _liveProbe(fresh: true)) return;
      // Идёт плановый замер — дожидаемся его, а не бросаем проверку: связь
      // уже пропала, и следующий тик через полминуты — это полминуты без
      // интернета. Раньше замер в сессии обрывался почти сразу (см.
      // _collectGroupDelays), и столкнуться с ним было нельзя.
      final waitUntil = DateTime.now().add(const Duration(seconds: 25));
      while (_latencyProbeRunning &&
          stillOurs() &&
          DateTime.now().isBefore(waitUntil)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (!stillOurs() || _latencyProbeRunning) return;

      unawaited(AppLogService.instance.log(
          'Связь через "${connectedServerName.value}" пропала — ищу живую '
          'локацию, не дожидаясь планового замера',
          level: AppLogLevel.warning));
      _latencyProbeRunning = true;
      Map<String, int> measured;
      try {
        // Окно короче планового: ядро проверяет дюжину локаций двумя
        // пачками по пять секунд, а человек в это время сидит без интернета.
        measured = await measureLatenciesThroughTunnel(
            timeout: const Duration(seconds: 12));
      } finally {
        _latencyProbeRunning = false;
      }
      if (!stillOurs()) return;
      if (measured.isNotEmpty) {
        _noteSessionAnswered();
        latencyByRemark.value = {...latencyByRemark.value, ...measured};
        _latencyAt = DateTime.now();
      }
      if (measured.isEmpty) {
        await _handleWholeSessionSilent();
        return;
      }
      await _recoverIfActiveOutboundIsDead(measured, immediate: true);
    } finally {
      _liveCheckRunning = false;
    }
  }

  // ── Сигнал ядра: соединения через активную локацию падают ───────────────

  static final _outboundFailure = RegExp(
      r'open connection to \S+ using outbound/\w+\[(out-(\d+)|proxy)\]');

  /// Номер outbound'а сессии, через который не открылось соединение
  /// приложения (строка журнала ядра), или null. -1 — ядро назвало саму
  /// группу (`outbound/selector[proxy]`, так пишет штатный sing-box на
  /// Windows): значит, активную локацию.
  @visibleForTesting
  static int? failedOutboundIndex(String message) {
    final match = _outboundFailure.firstMatch(message);
    if (match == null) return null;
    final index = match.group(2);
    return index == null ? -1 : int.tryParse(index);
  }

  final List<DateTime> _activeFailures = <DateTime>[];
  DateTime? _lastFailureCheckAt;

  /// Три неудачных соединения через активную локацию за 20 секунд — повод
  /// проверить связь сейчас, а не на очередном тике. Ничего не стоит, пока
  /// всё работает: такие строки ядро пишет, только когда соединения падают.
  void _noteOutboundFailure(String message) {
    final index = failedOutboundIndex(message);
    if (index == null || !isConnected) return;
    final active = _activeOutboundIndex();
    if (index >= 0 && active != null && index != active) return;
    final now = DateTime.now();
    _activeFailures
      ..add(now)
      ..removeWhere((t) => now.difference(t) > const Duration(seconds: 20));
    if (_activeFailures.length < 3) return;
    final last = _lastFailureCheckAt;
    if (last != null && now.difference(last) < const Duration(seconds: 45)) {
      return;
    }
    _lastFailureCheckAt = now;
    _activeFailures.clear();
    unawaited(_liveCheckTick(force: true));
  }

  int? _activeOutboundIndex() {
    final name = connectedServerName.value;
    if (name == null) return null;
    final remark = _matchRemark(_sessionOutboundRemarks, name);
    if (remark == null) return null;
    final index = _sessionOutboundRemarks.indexOf(remark);
    return index < 0 ? null : index;
  }

  // ── Вся сессия молчит ───────────────────────────────────────────────────

  /// Идут ли собственные запросы приложения мимо туннеля в этой сессии
  /// (приложение исключено из VPN или режим «только прокси»). Только тогда
  /// можно спросить у сети напрямую, есть ли у телефона интернет.
  bool _sessionAppBypassesTunnel = false;

  /// Есть ли у телефона интернет мимо туннеля. null — спросить не получится.
  @visibleForTesting
  late Future<bool?> Function() directInternetProbe = _askDirectInternet;

  Future<bool?> _askDirectInternet() async {
    if (!_sessionAppBypassesTunnel) return null;
    // Сайты из «белых списков» мобильных операторов — они открываются и
    // тогда, когда всё остальное отрезано.
    const urls = [
      'http://ya.ru/',
      'http://www.gosuslugi.ru/',
      'http://connectivitycheck.gstatic.com/generate_204',
    ];
    final completer = Completer<bool>();
    var pending = urls.length;
    for (final url in urls) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4)
        ..findProxy = (_) => 'DIRECT';
      unawaited(client
          .headUrl(Uri.parse(url))
          .then((request) => request.close())
          .timeout(const Duration(seconds: 5))
          .then((_) {
            if (!completer.isCompleted) completer.complete(true);
          })
          .catchError((_) {})
          .whenComplete(() {
            client.close(force: true);
            pending--;
            if (pending == 0 && !completer.isCompleted) {
              completer.complete(false);
            }
          }));
    }
    return completer.future;
  }

  DateTime? _lastSessionRotationAt;

  /// Сколько раз подряд сессию пересобирали, а в ней так никто и не ответил.
  /// Сбрасывается первым же ответом любой локации.
  int _sessionRotationStreak = 0;

  /// Пауза перед следующей пересборкой — нарастает с каждой безуспешной.
  ///
  /// Раньше пауза была одна — десять минут. Журнал 07.11: первая пересборка
  /// собрала новую дюжину, но первой в ней снова оказался мост, до которого
  /// с этого Wi-Fi не открывался даже TCP, — и следующие десять минут
  /// приложение на каждую проверку отвечало «пересобирал недавно — жду», а
  /// человек сидел без интернета. Теперь вторая попытка — через 20 секунд,
  /// дальше минута, три и десять: подписку из тридцати локаций приложение
  /// перебирает за пару минут, а на настоящем обрыве не крутит
  /// переподключения без конца.
  static const _sessionRotationBackoff = [
    Duration(seconds: 20),
    Duration(minutes: 1),
    Duration(minutes: 3),
    Duration(minutes: 10),
  ];

  Duration get _sessionRotationGap => _sessionRotationBackoff[
      (_sessionRotationStreak - 1).clamp(0, _sessionRotationBackoff.length - 1)];

  /// Хоть одна локация сессии ответила — пересборки снова разрешены сразу.
  void _noteSessionAnswered() {
    _sessionRotationStreak = 0;
  }

  /// Сдвигает отметку последней пересборки в прошлое — только для тестов:
  /// ждать настоящие минуты стенд не может.
  @visibleForTesting
  void debugAgeSessionRotation(Duration by) {
    final last = _lastSessionRotationAt;
    if (last != null) _lastSessionRotationAt = last.subtract(by);
  }

  @visibleForTesting
  int get debugSessionRotationStreak => _sessionRotationStreak;

  /// Ни одна локация сессии не ответила на замер.
  ///
  /// Если у телефона нет сети вовсе — ждём её, менять нечего. Но бывает,
  /// что интернет есть, а все серверы сессии отрезаны: мобильный оператор
  /// включает «белые списки», и проходят только обходные локации (в
  /// подписке они идут как «LTE Обход | Глушилки»). В сессию же идут не
  /// больше двенадцати самых быстрых, и обходных среди них может не быть —
  /// раньше приложение так и оставалось без связи. Теперь оно пересобирает
  /// сессию из остальных локаций подписки: молчащие уходят в конец.
  Future<void> _handleWholeSessionSilent() async {
    final remarks = _sessionOutboundRemarks;
    final direct = await directInternetProbe();
    if (direct != true) {
      unawaited(AppLogService.instance.log(
          'Ни одна из ${remarks.length} локаций сессии не ответила'
          '${direct == false ? ', и напрямую интернет тоже не открывается — '
              'у телефона нет сети, жду её' : ''}',
          level: AppLogLevel.warning));
      return;
    }
    final now = DateTime.now();
    final last = _lastSessionRotationAt;
    if (last != null && _sessionRotationStreak > 0) {
      final wait = _sessionRotationGap - now.difference(last);
      if (wait > Duration.zero) {
        unawaited(AppLogService.instance.log(
            'Интернет у телефона есть, а локации сессии молчат; сессию '
            'пересобирал ${now.difference(last).inSeconds} с назад — '
            'следующая попытка через ${wait.inSeconds + 1} с',
            level: AppLogLevel.warning));
        return;
      }
    }
    final connectionString = _lastConnectionString;
    if (connectionString == null || !isConnected) return;
    if (_connectInProgress || _switchInProgress || _probeInProgress) return;
    // Перед тем как рвать сессию — ещё один замер. Чаще всего «молчат все»
    // потому, что на десяток секунд пропадала сама сеть (лифт, смена
    // вышки, переход с Wi-Fi), а к прямой проверке она уже вернулась.
    // Раньше в этот момент вся дюжина локаций помечалась «не отвечает»,
    // туннель переподключался — со стороны это и было «то работает, то нет»,
    // а список серверов краснел целиком.
    final generation = _sessionGeneration;
    if (_latencyProbeRunning) return;
    _latencyProbeRunning = true;
    Map<String, int> again;
    try {
      again = await measureLatenciesThroughTunnel(
          timeout: const Duration(seconds: 12));
    } finally {
      _latencyProbeRunning = false;
    }
    if (_sessionGeneration != generation || !isConnected) return;
    if (again.isNotEmpty) {
      _noteSessionAnswered();
      latencyByRemark.value = {...latencyByRemark.value, ...again};
      _latencyAt = DateTime.now();
      await _recoverIfActiveOutboundIsDead(again, immediate: true);
      return;
    }
    if (_connectInProgress || _switchInProgress || _probeInProgress) return;
    _lastSessionRotationAt = DateTime.now();
    _sessionRotationStreak++;
    unawaited(AppLogService.instance.log(
        'Интернет у телефона есть, а ни одна из ${remarks.length} локаций '
        'сессии не отвечает — похоже, оператор их режет. Пересобираю сессию '
        'из других локаций подписки',
        level: AppLogLevel.warning));
    await _markLocationsDead(remarks);
    final preferred = _lastPreferredHostName;
    // Вся сессия замолчала при живом интернете — это почерк «белого списка»
    // оператора: обычные серверы режут, а обходные («Авто БС», «LTE Обход»)
    // ещё проходят. Пересобираем сессию, поставив обходные локации впереди.
    _preferBypassNext = true;
    _switchInProgress = true;
    try {
      await disconnect();
      await connect(connectionString,
          preferredHostName: preferred, interactive: _appInForeground);
    } catch (e) {
      unawaited(AppLogService.instance.log(
          'Пересобрать сессию не удалось: $e',
          level: AppLogLevel.error));
    } finally {
      _switchInProgress = false;
    }
  }

  /// Самовосстановление: если активная локация перестала отвечать, а соседние
  /// по группе отвечают, переключаем селектор на живую.
  ///
  /// Ровно тот случай, который выглядит как «поработал и перестал»: туннель
  /// поднят, значок горит, а трафик не идёт. Раньше из этого состояния можно
  /// было выйти только руками — переподключением или сменой сервера.
  ///
  /// Переключение идёт внутри поднятой сессии, командой ядру: TUN не
  /// опускается, уведомление не моргает, уже открытые соединения доживают на
  /// прежнем сервере.
  Future<void> _recoverIfActiveOutboundIsDead(Map<String, int> measured,
      {bool immediate = false}) async {
    // По именам, а не по разобранным профилям: этот список переживает
    // перезапуск приложения, и восстановление работает и на сессии, которую
    // подняли до запуска.
    final order = _sessionOutboundRemarks;
    if (order.length < 2 || !isConnected) return;
    if (_switchInProgress || _connectInProgress || isBusy) return;

    final activeName = connectedServerName.value;
    if (activeName == null || activeName.isEmpty) return;
    final active = _matchRemark(order, activeName);
    if (active == null) return;

    // Активная локация ответила — всё в порядке.
    if (measured[active] != null) {
      _activeOutboundSilentRuns = 0;
      return;
    }
    // Не отвечает вообще никто — дело не в сервере, а в сети телефона.
    // Переключаться некуда и незачем.
    if (measured.isEmpty) {
      _activeOutboundSilentRuns = 0;
      return;
    }

    _activeOutboundSilentRuns++;
    // Два молчаливых замера подряд — по расписанию это четыре минуты без
    // интернета. Проверка живости (_liveCheckTick) к этому моменту уже трижды
    // убедилась, что связи нет, поэтому ей второй замер не нужен.
    if (_activeOutboundSilentRuns < 2 && !immediate) return;
    _activeOutboundSilentRuns = 0;

    // Среди ответивших — зарубежная в приоритете (см. pickPreferredLive):
    // активная умерла, выбираем живую, и зарубежный выход полезнее
    // российского. Если зарубежных нет — самая быстрая из оставшихся.
    final bestRemark = pickPreferredLive(measured);
    final bestDelay = bestRemark == null ? null : measured[bestRemark];
    if (bestRemark == null) return;
    final index = order.indexOf(bestRemark);
    if (index < 0) return;

    try {
      await _client.selectOutbound('proxy', 'out-$index').timeout(_nativeCallTimeout);
      connectedServerName.value = bestRemark;
      _lastPreferredHostName = bestRemark;
      _persistSessionRoute();
      unawaited(_markLocationDead(active));
      // Соединение проверки живости осталось на прежнем сервере (уже
      // открытые соединения ядро не переводит) — следующую проверку начинаем
      // со свежего.
      _closeLiveClient();
      // И не только наше: все открытые соединения висели бы на мёртвом
      // сервере до своих таймаутов — минуту после переключения браузер и
      // мессенджеры «моросили». Закрытые, они тут же переоткрываются уже
      // через живой.
      try {
        await _client.closeAllConnections().timeout(_nativeCallTimeout);
      } catch (_) {}
      unawaited(AppLogService.instance.log(
          'Локация "$active" перестала отвечать — сам переключился на '
          '"$bestRemark" ($bestDelay мс) без разрыва туннеля',
          level: AppLogLevel.warning));
    } catch (_) {
      // Ядро не приняло команду — ничего не делаем: обычное переподключение
      // остаётся за пользователем.
    }
  }

  /// Задержка до адреса сервера без поднятого туннеля: TCP-рукопожатие, а для
  /// профилей с обычным TLS — ещё и TLS поверх него. Настоящее сетевое время
  /// до той машины, куда пойдёт трафик, без всяких пересчётов.
  ///
  /// null — не достучались. Для `security=reality` проверка ограничена TCP:
  /// Reality с клиента не проверить, узел отвечает сертификатом
  /// сайта-приманки в любом состоянии инбаунда.
  static Future<int?> measureEndpointPingMs(
    String host,
    int port, {
    String security = 'none',
    String? sni,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    Socket? socket;
    try {
      final sw = Stopwatch()..start();
      socket = await Socket.connect(host, port, timeout: timeout);
      sw.stop();
      if (security != 'tls') {
        return sw.elapsedMilliseconds;
      }
      final tlsSw = Stopwatch()..start();
      final secure = await SecureSocket.secure(
        socket,
        host: (sni != null && sni.isNotEmpty) ? sni : host,
      ).timeout(timeout);
      tlsSw.stop();
      secure.destroy();
      socket = null;
      return sw.elapsedMilliseconds + tlsSw.elapsedMilliseconds;
    } catch (_) {
      return null;
    } finally {
      socket?.destroy();
    }
  }

  /// Задержка до локации по её имени с экрана (host_name из /hosts).
  /// Ключи `latencyByRemark` — remark'и подписки ("VPNonLine | 🇩🇪 Германия —
  /// Франкфурт"), имена на экране идут без префикса сервиса; сопоставляем по
  /// вхождению, как и _matchProfile. Один метод на оба экрана, чтобы они не
  /// разошлись в логике сопоставления.
  int? latencyForHostName(String? hostName) {
    if (hostName == null || hostName.isEmpty) return null;
    return LocationNames.find(
            latencyByRemark.value.entries, hostName, (e) => e.key,
            known: _knownNames)
        ?.value;
  }

  /// Когда началась текущая сессия (для таймера в уведомлении). null — не
  /// подключено или время неизвестно.
  DateTime? get connectedSince => isConnected ? _connectStartedAt : null;

  /// Входит ли локация (host_name с экрана) в поднятую сессию. Пока VPN
  /// включён, ядро меряет только своих участников — остальные локации
  /// подписки (в сессию идёт не больше двенадцати) проверяются при
  /// выключенном VPN.
  bool isInSession(String? hostName) {
    if (hostName == null || hostName.isEmpty || !isConnected) return false;
    final remarks = _sessionOutboundRemarks;
    if (remarks.isEmpty) {
      final connected = connectedServerName.value;
      return connected != null && _matchRemark([connected], hostName) != null;
    }
    return _matchRemark(remarks, hostName) != null;
  }

  /// Замер задержки при поднятом туннеле — самый верный из трёх способов,
  /// что есть в приложении.
  ///
  /// Чем он отличается от остальных:
  ///  * TCP-стук (servers_screen::_measureLivePing) бьётся в порт напрямую.
  ///    До Reality-узла он всегда успешен — тот отвечает сертификатом
  ///    сайта-приманки даже со сломанным инбаундом;
  ///  * realCheckProfile поднимает и гасит тестовую сессию своим же ядром —
  ///    верно, но требует выключенного VPN, потому что ядро одно;
  ///  * здесь мы просим уже работающее ядро прогнать проверку по всем
  ///    outbound'ам группы `proxy` — той самой, что кладётся в конфиг ради
  ///    бесшовного переключения. Рукопожатие настоящее, туннель не
  ///    прерывается.
  ///
  /// Возвращает имя локации -> задержка в мс. Локации, до которых ядро не
  /// достучалось, в результат не попадают — так вызывающий отличит
  /// "не работает" от "ещё не измерено".
  ///
  /// Пустой результат означает, что замер невозможен: туннель не поднят,
  /// сессия собрана без группы или платформа не Android.
  Future<Map<String, int>> measureLatenciesThroughTunnel({
    Duration? timeout,
    void Function(String remark, int delayMs)? onResult,
  }) async {
    final remarks = _sessionOutboundRemarks;
    if (remarks.isEmpty || !isConnected) return const <String, int>{};
    return _collectGroupDelays(remarks,
        timeout: timeout, onResult: onResult, sessionBound: true);
  }

  /// Сам сбор задержек по группе `latency`: просит ядро прогнать URLTest и
  /// слушает, что оно отдаёт по каждому участнику.
  ///
  /// Вынесено отдельно от [measureLatenciesThroughTunnel], потому что тем же
  /// кодом меряется и временная сессия «Реальной проверки», где боевого
  /// туннеля нет и `_sessionOutboundOrder` ещё не заполнен — порядок
  /// outbound'ов там передаётся снаружи.
  Future<Map<String, int>> _collectGroupDelays(
    List<String> order, {
    // Каждое число — сразу, как ядро его отдало: экран заполняется по ходу
    // проверки, а не ждёт её конца.
    void Function(String remark, int delayMs)? onResult,
    // Окно сбора рассчитано на всю подписку целиком. Ядро проверяет
    // участников группы пачками по десять, на каждую даёт до пяти секунд.
    // На четырнадцати нодах вторая пачка просто не успевала отчитаться за
    // прежние двенадцать секунд, и локации из неё объявлялись неработающими,
    // хотя ядро их даже не дотестировало.
    Duration? timeout,
    // Сбор идёт по боевой сессии: [order] — её список локаций. Сессия
    // сменилась или кончилась — теги `out-N` у ядра означают уже другие
    // серверы, и слушать его дальше под прежними именами нельзя.
    bool sessionBound = false,
  }) async {
    if (order.isEmpty) return const <String, int>{};
    final generation = _sessionGeneration;
    bool sessionGone() => sessionBound && _sessionGeneration != generation;
    // Окно считаем от числа узлов, а не берём фиксированным. Ядро проверяет
    // участников пачками по десять и на каждую даёт до пяти секунд; на трёх
    // десятках нод, которые сейчас приходят в подписке, прежние 25 секунд
    // обрывали проверку на последней пачке — и целая её треть объявлялась
    // неработающей, хотя ядро до неё просто не дошло.
    final expected = order.toSet();
    final batches = (order.length + 9) ~/ 10;
    // Мёртвый участник держит место в пачке до 15 секунд (таймаут проверки
    // в ядре), а не 5, как считалось раньше. На сорока локациях с двумя
    // десятками молчащих окно в 44 секунды кончалось раньше, чем ядро
    // доходило до последних пачек, и живые серверы из них объявлялись «не
    // отвечает». Окно заканчивается и раньше — как только отчитались все.
    final window = timeout ??
        Duration(seconds: (15 * batches + 10).clamp(30, 150));

    final completer = Completer<Map<String, int>>();
    StreamSubscription<dynamic>? sub;
    Timer? deadline;
    Timer? cancelWatch;
    final startedAt = DateTime.now();
    final previousEnd = _lastGroupCollectEnd;
    final collected = <String, int>{};
    // Кто уже отчитался — включая тех, кто отчитался отказом (0xFFFF). Без
    // них сбор ждал ответа и от мёртвых участников, которые не ответят
    // никогда, и каждый замер с мёртвым сервером в сессии досиживал окно
    // целиком.
    final reported = <String>{};
    // Отказы, записанные ещё до начала замера. Чаще всего это вердикт
    // фонового мониторинга ядра (см. _monitoringOptions), а не нашей
    // проверки, и он бывает неверен. Если только из-за них «отчитались
    // все», сбор не закрываем сразу: даём свежей проверке несколько секунд
    // вернуть живым серверам их числа. Раньше замер заканчивался в ту же
    // секунду с ответами от четырёх локаций из двенадцати.
    final startSecond = DateTime.fromMillisecondsSinceEpoch(
        startedAt.millisecondsSinceEpoch ~/ 1000 * 1000);
    final oldFailures = <String>{};
    Timer? grace;

    void finish() {
      if (completer.isCompleted) return;
      completer.complete(Map<String, int>.from(collected));
    }

    try {
      sub = _client.outboundGroupStream.listen((groups) {
        if (groups is! List || sessionGone()) return;
        for (final group in groups) {
          // Нас интересует только наша группа, а не любые другие, которые
          // ядро может отдавать.
          if (_groupTagOf(group) != _latencyGroupTag) continue;
          final items = _groupItemsOf(group);
          for (final item in items) {
            final tag = _groupTagOf(item);
            final delay = _itemDelayOf(item);
            // Ноль у sing-box означает "не измерено", а 65535 (0xFFFF) —
            // "проверка не прошла": именно это число libbox отдаёт за
            // недоступный outbound. Показанное как есть, оно превращалось на
            // экране в "65535 мс · медленно" у полностью мёртвого сервера.
            if (tag == null || delay == null || delay <= 0) continue;
            // Снимок группы несёт и прошлые результаты: пока новый замер
            // идёт, у участника стоит число с предыдущего. Упавшая минуту
            // назад активная локация так и «отвечала» своими старыми 86 мс,
            // самовосстановление считало её живой и не переключалось —
            // человек сидел без интернета, пока не переподключался сам.
            if (isStaleGroupResult(item, startedAt, previousEnd: previousEnd)) {
              continue;
            }
            final index = _indexOfOutboundTag(tag);
            if (index == null || index >= order.length) continue;
            if (delay >= _urlTestFailedDelayMs) {
              final failed = order[index];
              if (failed.isNotEmpty) {
                reported.add(failed);
                final time = groupResultTime(item);
                if (time != null && time.isBefore(startSecond)) {
                  oldFailures.add(failed);
                } else {
                  oldFailures.remove(failed);
                }
              }
              continue;
            }
            // Ключ — remark из VLESS-ссылки ("VPNonLine | 🇩🇪 Германия — Франкфурт").
            // Он не совпадает с host_name из /hosts ("🇩🇪 Германия — Франкфурт"):
            // панель 3x-ui дописывает в remark название сервиса. Сопоставление имён —
            // забота вызывающего, здесь отдаём как есть.
            final remark = order[index];
            if (remark.isEmpty) continue;
            if (!expected.contains(remark)) continue;
            // Это честный URLTest ядра: время полного запроса к
            // http://cp.cloudflare.com/ через VLESS — ровно то же число, что
            // показывает Hiddify.
            collected[remark] = delay;
            reported.add(remark);
            onResult?.call(remark, delay);
          }
          // Все, кого ждали, отчитались — досиживать окно незачем.
          if (reported.containsAll(expected)) {
            final rest =
                _oldFailureGrace - DateTime.now().difference(startedAt);
            if (rest <= Duration.zero ||
                oldFailures.every(collected.containsKey)) {
              finish();
            } else {
              grace ??= Timer(rest, finish);
            }
          }
        }
      }, onError: (_) => finish());

      deadline = Timer(window, finish);
      // Пользователь нажал «Подключить» — досиживать окно незачем: сбор идёт
      // до сорока секунд, а подключение ждёт освобождения ядра двенадцать.
      // Без этой проверки проверка успевала не уложиться, и подключение
      // стартовало поверх неё.
      //
      // Только для проверки серверов, а не для замера внутри сессии. Просьбу
      // уступить подключение выставляет каждое подключение, и если проверки
      // не было, она так и оставалась выставленной. Замер в сессии видел её
      // и обрывался через 0,2 секунды, успевая собрать лишь уже готовые
      // числа: в журнале 30.10 — один активный сервер на замер, а все
      // остальные живые серверы сессии каждый раз записывались в «не
      // отвечает».
      final cancellable = _nativeOwner == 'probe';
      cancelWatch = Timer.periodic(const Duration(milliseconds: 200), (t) {
        // Сессия кончилась — досиживать окно незачем: пока замер числится
        // идущим, новая сессия свой первый замер не начнёт.
        if ((cancellable && _probeCancelRequested) || sessionGone()) {
          t.cancel();
          finish();
        }
      });
      await _client.urlTest(_latencyGroupTag).timeout(_nativeCallTimeout);
      return await completer.future;
    } catch (e) {
      lastError.value = 'Не удалось измерить задержку через туннель: $e';
      return Map<String, int>.from(collected);
    } finally {
      deadline?.cancel();
      cancelWatch?.cancel();
      grace?.cancel();
      await sub?.cancel();
      _lastGroupCollectEnd = DateTime.now();
    }
  }

  /// Сколько замер ждёт свежих ответов, если «отчитались» все, но часть —
  /// отказом, записанным до его начала (см. _collectGroupDelays).
  static const _oldFailureGrace = Duration(seconds: 6);

  /// Задержка одного участника группы `latency` по версии самого ядра.
  /// Используется «Реальной проверкой», где сессия поднята временно и
  /// [measureLatenciesThroughTunnel] неприменим: там ещё нет ни
  /// `_sessionOutboundOrder`, ни статуса «подключено».
  Future<int?> _measureGroupDelayMs(
      {Duration timeout = const Duration(seconds: 10)}) async {
    final completer = Completer<int?>();
    StreamSubscription<dynamic>? sub;
    Timer? deadline;
    void finish(int? value) {
      if (!completer.isCompleted) completer.complete(value);
    }

    try {
      sub = _client.outboundGroupStream.listen((groups) {
        if (groups is! List) return;
        for (final group in groups) {
          if (_groupTagOf(group) != _latencyGroupTag) continue;
          for (final item in _groupItemsOf(group)) {
            final delay = _itemDelayOf(item);
            if (delay == null || delay <= 0) continue;
            if (delay >= _urlTestFailedDelayMs) continue;
            finish(delay);
            return;
          }
        }
      }, onError: (_) => finish(null));
      deadline = Timer(timeout, () => finish(null));
      await _client.urlTest(_latencyGroupTag).timeout(_nativeCallTimeout);
      return await completer.future;
    } catch (_) {
      return null;
    } finally {
      deadline?.cancel();
      await sub?.cancel();
    }
  }

  /// Разбор ответа плагина сделан через dynamic: поток отдаёт
  /// `List<OutboundGroup>` из пакета, но через платформенную абстракцию
  /// (singbox_runtime.dart) он приходит как dynamic, и завязываться здесь на
  /// конкретный класс пакета нельзя — иначе Windows-реализация перестанет
  /// компилироваться.
  String? _groupTagOf(dynamic value) {
    try {
      final tag = value.tag;
      return tag is String && tag.isNotEmpty ? tag : null;
    } catch (_) {
      return null;
    }
  }

  List<dynamic> _groupItemsOf(dynamic value) {
    try {
      final items = value.items;
      return items is List ? items : const <dynamic>[];
    } catch (_) {
      return const <dynamic>[];
    }
  }

  int? _itemDelayOf(dynamic value) {
    try {
      final delay = value.urlTestDelayMs;
      return delay is int ? delay : null;
    } catch (_) {
      return null;
    }
  }

  /// Когда ядро получило результат участника группы. null — не сообщило
  /// (Windows присылает только свежие числа, время там не нужно).
  ///
  /// libbox отдаёт Unix-время в секундах, а плагин разбирает его как
  /// миллисекунды, и выходит январь 1970-го. Поэтому берём сырое число и
  /// единицы определяем по величине: секунды до 5000 года меньше 10^11,
  /// миллисекунды после 1973-го — больше.
  @visibleForTesting
  static DateTime? groupResultTime(dynamic item) {
    try {
      final time = item.urlTestTime;
      if (time is! DateTime) return null;
      final raw = time.millisecondsSinceEpoch;
      if (raw <= 0) return null;
      return DateTime.fromMillisecondsSinceEpoch(
          raw < 100000000000 ? raw * 1000 : raw);
    } catch (_) {
      return null;
    }
  }

  /// Результат остался от прошлого замера, а не получен в том, что начат в
  /// [startedAt].
  ///
  /// Запас — 15 секунд, а не точное «после начала». Сразу после подъёма ядро
  /// само проверяет всю группу, и пока эта проверка идёт (мёртвый участник
  /// держит её до 15 секунд), наш запрос замера ядро пропускает: результаты
  /// приходят от неё, и часть — чуть раньше нашего начала. Отбросить их
  /// значило бы объявить молчащей всю живую сессию. Старые числа, из-за
  /// которых упавшая локация считалась живой, — это минуты, а не секунды.
  ///
  /// [previousEnd] — когда закончился прошлый сбор по этой группе. Всё, что
  /// ядро отдало до него, прошлый сбор уже видел, и свежим оно не считается
  /// при любом запасе. Без этого второй проход «Реальной проверки» сразу
  /// принимал числа первого и заканчивался, ничего не перемерив («второй
  /// проход уточнил 0 и оживил 0 из 34»), — а он и даёт прогретые числа.
  @visibleForTesting
  static bool isStaleGroupResult(dynamic item, DateTime startedAt,
      {DateTime? previousEnd}) {
    final time = groupResultTime(item);
    if (time == null) return false;
    var threshold = startedAt.subtract(_groupResultTolerance);
    if (previousEnd != null) {
      // libbox отдаёт время с точностью до секунды: свежее — со следующей.
      final afterPrevious = DateTime.fromMillisecondsSinceEpoch(
          (previousEnd.millisecondsSinceEpoch ~/ 1000 + 1) * 1000);
      if (afterPrevious.isAfter(threshold)) threshold = afterPrevious;
    }
    return time.isBefore(threshold);
  }

  static const _groupResultTolerance = Duration(seconds: 15);

  /// Строка ядра о провалившейся проверке участника группы (уровень debug):
  /// «outbound out-3 unavailable: dial tcp …: i/o timeout».
  static final _urlTestUnavailable =
      RegExp(r'outbound (out-\d+|proxy) unavailable: (.+)$');

  /// Тот же конфиг с другим уровнем журнала ядра.
  static String _withLogLevel(String config, String level) {
    try {
      final map = jsonDecode(config) as Map<String, dynamic>;
      map['log'] = {...?(map['log'] as Map<String, dynamic>?), 'level': level};
      return jsonEncode(map);
    } catch (_) {
      return config;
    }
  }

  /// Причина отказа для журнала: без хвоста адресов, не длиннее строки.
  @visibleForTesting
  static String shortReason(String reason) => _shortReason(reason);

  static String _shortReason(String reason) {
    final clean = reason.replaceAll(RegExp(r'\s+'), ' ').trim();
    return clean.length <= 140 ? clean : '${clean.substring(0, 137)}...';
  }

  /// Когда закончился последний сбор задержек по группе — см.
  /// [isStaleGroupResult]. После нового подъёма ядра сбрасывать не нужно:
  /// все результаты свежего ядра и так позже.
  DateTime? _lastGroupCollectEnd;

  /// 'out-3' -> 3. Когда локация в подписке одна, группы-селектора нет и
  /// единственный outbound называется 'proxy' — это нулевой участник.
  int? _indexOfOutboundTag(String tag) {
    if (tag == 'proxy') return 0;
    if (!tag.startsWith('out-')) return null;
    return int.tryParse(tag.substring(4));
  }

  /// После переключения локации внутри работающего ядра по выбору человека.
  ///
  /// Уже открытые соединения ядро на новую локацию не переводит
  /// (`interrupt_exist_connections: false`). Если прежняя локация молчала,
  /// мессенджеры так и висели на ней с «Соединение…», пока их соединения не
  /// отвалятся по таймауту, — на видео Telegram не подключался, хотя сервер
  /// уже сменили. Закрываем их: приложения тут же переоткроют соединения
  /// уже через выбранную локацию.
  ///
  /// Выбранная локация недавно молчала — проверяем связь сразу, не дожидаясь
  /// очередного тика: если она всё ещё мертва, сессия уйдёт на живую за
  /// секунды, а не через полминуты.
  Future<void> _afterManualInstantSwitch(String hostName) async {
    _closeLiveClient();
    try {
      await _client.closeAllConnections().timeout(_nativeCallTimeout);
    } catch (_) {}
    if (isLocationDead(hostName)) {
      Timer(const Duration(seconds: 2), () {
        if (isConnected) unawaited(_liveCheckTick(force: true));
      });
    }
  }

  /// Смена страны у уже поднятого туннеля.
  ///
  /// Если сессия собрана с группой-селектором, переключение идёт внутри
  /// работающего ядра и туннель не прерывается. Иначе это разрыв и новое
  /// подключение: две сессии ядра одновременно flutter_singbox_client не
  /// держит. Но всё, что пользователь видел как "меня отключили", убрано:
  ///
  ///  * счётчик времени сессии не прыгает на 00:00:00;
  ///  * счётчики принято/отдано не обнуляются;
  ///  * вместо "ОТКЛЮЧЕНО" с кнопкой "Подключить" показывается
  ///    "подключение" (см. _applyServiceState);
  ///  * строка подписки и предпочтение не стираются в disconnect(), так что
  ///    Kill Switch всё это время остаётся с данными для переподключения.
  ///
  /// При неудаче нового сервера возвращаемся на ту страну, где всё работало,
  /// и только потом сообщаем об ошибке: иначе пользователь оставался бы без
  /// VPN — старая сессия погашена, новая не поднялась.
  Future<String> switchPreferredHost(String hostName) async {
    // Процесс приложения перезапускался на живом туннеле: разобранных
    // профилей сессии в памяти уже нет, но имена её локаций сохранены
    // (_persistSessionRoute) — по ним мгновенное переключение тоже работает.
    if (_sessionOutboundOrder.isEmpty &&
        _sessionOutboundRemarks.length > 1 &&
        isConnected) {
      final remark = _matchRemark(_sessionOutboundRemarks, hostName);
      final index =
          remark == null ? -1 : _sessionOutboundRemarks.indexOf(remark);
      if (index >= 0) {
        try {
          await _client
              .selectOutbound('proxy', 'out-$index')
              .timeout(_nativeCallTimeout);
          _restoreSessionRouteIfMissing();
          _lastPreferredHostName = hostName;
          connectedServerName.value = hostName;
          _persistSessionRoute();
          await _afterManualInstantSwitch(hostName);
          return hostName;
        } catch (_) {
          // Ядро не ответило — ниже обычный путь с переподключением.
          lastError.value = null;
        }
      }
    }
    _restoreSessionRouteIfMissing();
    final connectionString = _lastConnectionString;
    if (connectionString == null || connectionString.isEmpty) {
      throw TunnelException(
          'Нет активного туннеля, который можно переключить.');
    }
    // Если текущая сессия поднята с группой-селектором и нужная локация лежит
    // в ней отдельным outbound'ом, просто просим ядро переключить активный
    // outbound внутри группы. TUN остаётся поднятым, сервис не
    // перезапускается, уведомление не моргает, уже открытые соединения
    // доживают на прежнем сервере (`interrupt_exist_connections: false`).
    final order = _sessionOutboundOrder;
    if (order.isNotEmpty && isConnected) {
      final target = _matchProfile(order, hostName);
      if (target != null) {
        final index = order.indexWhere((e) => identical(e, target));
        if (index >= 0) {
          try {
            await _client
                .selectOutbound('proxy', 'out-$index')
                .timeout(_nativeCallTimeout);
            _lastPreferredHostName = hostName;
            connectedServerName.value = hostName;
            _persistSessionRoute();
            await _afterManualInstantSwitch(hostName);
            return hostName;
          } catch (e) {
            // Мгновенное переключение не удалось (ядро не ответило, группы в этой
            // сессии нет) — не считаем это отказом всей операции, уходим ниже на
            // обычный путь с разрывом.
            lastError.value = null;
          }
        }
      }
    }

    final previousHostName = _lastPreferredHostName;
    _switchInProgress = true;
    try {
      await disconnect();
      return await connect(connectionString, preferredHostName: hostName);
    } catch (_) {
      // Новая страна не поднялась — возвращаем ту, на которой пользователь
      // только что сидел, чтобы он не остался в открытой сети. Сразу после
      // гашения Android не всегда успевает отпустить VpnService — даём ему
      // секунду.
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        await connect(connectionString, preferredHostName: previousHostName);
      } catch (_) {
        // Не поднялась и прежняя — последняя попытка: любая живая локация
        // подписки. Раньше здесь рассчитывали на авто-переподключение, но
        // оно теперь поднимает туннель только после аварии ядра в фоне, и
        // человек оставался с «ОТКЛЮЧЕНО» после обычной смены сервера.
        try {
          await connect(connectionString);
        } catch (_) {
          // Не поднялось ничего: сеть могла отвалиться целиком. Сообщаем
          // исходную ошибку вызывающему. Флаг «пользователь сам отключился»
          // выставил наш же disconnect() в начале переключения, а connect()
          // снимает его только при успехе. Пользователь ничего не отключал —
          // снимаем сами, чтобы Kill Switch видел честную картину.
          _userInitiatedDisconnect = false;
        }
      }
      rethrow;
    } finally {
      _switchInProgress = false;
    }
  }

  // Транспорты, которые умеет ядро sing-box внутри flutter_singbox_client.
  // XHTTP (в старых панелях splithttp) сюда не входит: это транспорт
  // Xray-core, sing-box его не реализует, и конфиг с таким блоком ядро
  // отвергает на checkConfig целиком — вместе со всеми остальными локациями
  // подписки, попавшими в тот же конфиг.
  static const _supportedTransports = <String>{
    'tcp',
    'ws',
    'grpc',
    'http',
    'httpupgrade',
    'quic',
  };

  /// Приводит написание транспорта к одному виду:
  ///  - `splithttp` — прежнее имя XHTTP, встречается в старых панелях;
  ///  - `raw` — как называет голый TCP новый Xray, в sing-box это `tcp`;
  ///  - `h2` — прежнее имя HTTP/2-транспорта, в sing-box это `http`.
  static String _normalizeTransportType(String raw) {
    final type = raw.trim().toLowerCase();
    switch (type) {
      case '':
      case 'raw':
      case 'none':
        return 'tcp';
      case 'splithttp':
        return 'xhttp';
      case 'h2':
        return 'http';
      default:
        return type;
    }
  }

  /// ALPN для TLS-блока. Транспорт диктует его жёстче, чем ссылка: ws и
  /// httpupgrade работают поверх HTTP/1.1, gRPC — поверх HTTP/2, QUIC — поверх
  /// HTTP/3. Панели этот параметр в ссылке часто не проставляют вовсе или
  /// проставляют неверно, и сервер отвечает отказом на ALPN, которого не ждёт.
  /// Порядок и состав повторяют ray2sing (hiddify): для HTTP-подобных
  /// транспортов отдаём обе версии, чтобы сервер выбрал сам.
  static List<String>? _alpnForTransport(String? transportType, String? alpn) {
    switch (transportType) {
      case 'ws':
      case 'httpupgrade':
      case 'grpc':
        // Здесь ALPN обязателен и не зависит от ссылки: ровно те же значения
        // подставляет Hiddify (ray2sing/common.go — транспорт сам прописывает
        // alpn, а getTLSOptions разворачивает ws/httpupgrade/grpc в эту пару).
        return const ['h2', 'http/1.1'];
      case 'quic':
        return const ['h3'];
      case 'http':
        // А вот для http-транспорта Hiddify ALPN не навязывает. Мы навязывали,
        // и на сервере, который согласовывал h2, обычная HTTP-маскировка
        // ломалась. Берём только то, что явно указано в ссылке.
        break;
    }
    if (alpn == null || alpn.trim().isEmpty) return null;
    final parts = alpn
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return parts.isEmpty ? null : parts;
  }

  /// Разбирает адрес DNS-сервера в поля sing-box. Принимает и голый IP
  /// (`1.1.1.1` — обычный UDP), и адрес со схемой (`https://dns.google/dns-query`,
  /// `tls://1.1.1.1`). Так же это делает Hiddify (hiddify-core: getDnsAddress).
  static Map<String, dynamic> _dnsServerOptions(String address) {
    final raw = address.trim();
    if (!raw.contains('://')) {
      return {'type': 'udp', 'server': raw};
    }
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) {
      return {'type': 'udp', 'server': raw};
    }
    final scheme = uri.scheme.toLowerCase();
    const known = {'udp', 'tcp', 'tls', 'https', 'quic', 'h3'};
    return {
      'type': known.contains(scheme) ? scheme : 'udp',
      'server': uri.host,
      if (uri.hasPort) 'server_port': uri.port,
      if ((scheme == 'https' || scheme == 'h3') && uri.path.isNotEmpty)
        'path': uri.path,
    };
  }

  /// Отделяет параметр `ed` (ранние данные, 0-RTT) от пути ws/httpupgrade.
  /// Xray передаёт его внутри пути, sing-box ждёт отдельным полем.
  static _WsPath _splitEarlyData(String? rawPath) {
    var path = (rawPath == null || rawPath.isEmpty) ? '/' : rawPath;
    if (!path.startsWith('/')) path = '/$path';
    final q = path.indexOf('?');
    if (q < 0) return _WsPath(path, 0);
    final query = Uri.splitQueryString(path.substring(q + 1));
    final ed = int.tryParse(query['ed'] ?? '') ?? 0;
    if (ed <= 0) return _WsPath(path, 0);
    final rest = Map<String, String>.from(query)..remove('ed');
    final base = path.substring(0, q);
    final tail = rest.isEmpty
        ? ''
        : '?${rest.entries.map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}').join('&')}';
    return _WsPath('$base$tail', ed);
  }

  static bool _isTransportSupported(_ParsedVless p) {
    final type = (p.transportType ?? 'tcp').trim().toLowerCase();
    return type.isEmpty || _supportedTransports.contains(type);
  }

  // Что ядро умеет сверх базового списка, спрашиваем у него самого: отдаём на
  // checkConfig минимальный конфиг с нужным транспортом — ядро разбирает
  // схему, ничего не запуская. Так одна и та же сборка приложения работает и
  // со штатным ядром (XHTTP отсеивается, как и раньше), и с ядром на форке
  // hiddify-sing-box (XHTTP используется), без флагов сборки и версий в коде.
  final Map<String, bool> _transportSupport = {};
  /// Проверки, которые сейчас идут. Профили теперь проверяются одновременно, и
  /// без этого три локации на одном незнакомом транспорте запустили бы три
  /// одинаковых разбора пробного конфига вместо одного.
  final Map<String, Future<bool>> _transportSupportInFlight = {};
  bool? _probeConfigUsable;

  /// Умеет ли установленное ядро транспорт [type]. Результат кэшируется на
  /// время жизни процесса: ядро внутри одной сессии не меняется.
  Future<bool> _coreSupportsTransport(String type) {
    final normalized = _normalizeTransportType(type);
    if (_supportedTransports.contains(normalized)) return Future.value(true);
    final cached = _transportSupport[normalized];
    if (cached != null) return Future.value(cached);
    final running = _transportSupportInFlight[normalized];
    if (running != null) return running;
    final probe = _probeTransportSupport(normalized);
    _transportSupportInFlight[normalized] = probe;
    return probe.whenComplete(() {
      _transportSupportInFlight.remove(normalized);
    });
  }

  Future<bool> _probeTransportSupport(String normalized) async {
    try {
      await _ensureInitialized();
      // Контрольный прогон: убеждаемся, что сама форма пробного конфига ядру
      // нравится. Иначе отказ по постороннему поводу (не та схема, не тот
      // набор обязательных полей) мы приняли бы за "транспорт не поддержан".
      _probeConfigUsable ??= await _checkProbeConfig('ws');
      if (_probeConfigUsable != true) {
        _transportSupport[normalized] = false;
        return false;
      }
      final supported = await _checkProbeConfig(normalized);
      _transportSupport[normalized] = supported;
      return supported;
    } catch (_) {
      // Ядро не ответило — не выдаём желаемое за действительное: считаем, что
      // транспорта нет, и профиль просто не попадёт в конфиг.
      _transportSupport[normalized] = false;
      return false;
    }
  }

  /// Умеет ли ядро фрагментировать собственное TLS-рукопожатие к серверу
  /// (`tls_fragment` на диалере outbound'а). Это есть в форке
  /// hiddify-sing-box и нет в апстриме, поэтому спрашиваем у ядра так же, как
  /// про транспорты, — пробным конфигом.
  bool? _tlsFragmentSupport;

  Future<bool> _coreSupportsTlsFragment() async {
    final cached = _tlsFragmentSupport;
    if (cached != null) return cached;
    try {
      await _ensureInitialized();
      final supported = await _checkConfigQuietly(jsonEncode({
        'log': {'level': 'error'},
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'probe',
            'server': '127.0.0.1',
            'server_port': 443,
            'uuid': '00000000-0000-0000-0000-000000000000',
            'tls_fragment': _tlsFragmentOptions,
          }
        ],
      }));
      _tlsFragmentSupport = supported;
      return supported;
    } catch (_) {
      _tlsFragmentSupport = false;
      return false;
    }
  }

  /// Умеет ли ядро «единую задержку» (`experimental.unified_delay`).
  ///
  /// Это главное, чем ping Hiddify отличается от нашего на тех же серверах.
  /// Обычный URLTest в sing-box меряет всё сразу: дозвон до сервера,
  /// VLESS/Reality-рукопожатие и только потом HTTP-запрос — три-четыре
  /// круговых пути, отсюда и 200-400 мс. С unified_delay ядро после первого
  /// запроса делает по уже установленному соединению второй и возвращает
  /// время именно второго (см. common/urltest: `if IsUnifiedDelayFromContext`)
  /// — то есть один чистый круговой путь, те самые 40-80 мс.
  ///
  /// Опция есть в форке hiddify-sing-box и отсутствует в апстриме, поэтому
  /// спрашиваем ядро пробным конфигом — как про транспорты и tls_fragment.
  bool? _unifiedDelaySupport;

  /// Принимает ли ядро настройки своего фонового мониторинга
  /// (`experimental.monitoring`, форк hiddify-sing-box). null — ещё не
  /// спрашивали.
  bool? _monitoringOptionsSupport;

  /// Настройки фонового мониторинга ядра. Форк сам, без спроса, раз в пять
  /// минут проверяет каждую локацию сессии через www.gstatic.com и для каждой
  /// ответившей узнаёт IP у сторонних сервисов — отсюда в журнале пачки
  /// «URL test failed» и «Failed to get IP info … 429» при каждом
  /// подключении. Приложению эти результаты не нужны: задержку оно меряет
  /// своей группой `latency`. Выключить мониторинг нельзя, но можно сделать
  /// его редким и лёгким: раз в час, тем же адресом, что и наш замер, и не
  /// больше трёх проверок разом — чтобы в первые секунды после подключения
  /// дюжина рукопожатий не толкалась с трафиком пользователя.
  ///
  /// Таймаут проверки — те же 15 секунд, что у группы `latency`. Свой отказ
  /// мониторинг пишет в общую с группой историю как 65535, а по умолчанию
  /// ждёт ответа всего 5 секунд. Сразу после подключения, когда все
  /// приложения разом идут в сеть, живой, но медленный сервер в них не
  /// укладывался — и приложение, читая историю, красило его «не отвечает»
  /// (журнал 30.10: «Германия (3)» и «LTE Обход» отвечали за 0,2–1,5 с).
  static const Map<String, dynamic> _monitoringOptions = {
    'interval': '1h',
    'urls': [_latencyTestUrl],
    'workers': 3,
    'url_test_timeout': '15s',
  };

  Future<bool> _coreSupportsMonitoringOptions() async {
    final cached = _monitoringOptionsSupport;
    if (cached != null) return cached;
    try {
      await _ensureInitialized();
      final supported = await _checkConfigQuietly(jsonEncode({
        'log': {'level': 'error'},
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'}
        ],
        'experimental': {'monitoring': _monitoringOptions},
      }));
      _monitoringOptionsSupport = supported;
      return supported;
    } catch (_) {
      _monitoringOptionsSupport = false;
      return false;
    }
  }

  /// Включён ли «быстрый пинг» и умеет ли его установленное ядро. Оба
  /// условия сразу: настройка сама по себе ничего не значит на ядре без
  /// поддержки опции — конфиг с неизвестным полем такое ядро отвергает целиком.
  Future<bool> _fastPingEnabled() async {
    final enabled =
        await LocalPrefs.instance.getBool(PrefKeys.fastPing, fallback: true);
    if (!enabled) return false;
    return _coreSupportsUnifiedDelay();
  }

  /// Умеет ли ядро DNS-сервер типа `multi` — тот, что опрашивает несколько
  /// резолверов и отдаёт первый удачный ответ.
  ///
  /// Ради него всё и затевается: адрес самого VLESS-сервера, заданный
  /// доменом, приложение резолвило единственным способом — UDP-запросом к
  /// 1.1.1.1. На мобильных сетях, где UDP на 53-й порт к чужому резолверу
  /// закрыт, домен не разворачивался вовсе: туннель поднимался, а трафик не
  /// шёл — «подключено, 0 МБ». Проверено на настоящем ядре: с единственным
  /// недоступным резолвером соединение падает с `lookup ...: connection
  /// refused`, а с `multi` из того же резолвера и системного — проходит.
  ///
  /// Hiddify резолвит адрес сервера ровно так же: его
  /// `route.default_domain_resolver` указывает на составной резолвер
  /// (hiddify-core/v2/config/builder.go, DNSMultiDirectTag).
  ///
  /// Тип `multi` есть только в форке hiddify-sing-box, поэтому спрашиваем
  /// ядро пробным конфигом.
  bool? _multiDnsSupport;

  Future<bool> _coreSupportsMultiDns() async {
    final cached = _multiDnsSupport;
    if (cached != null) return cached;
    try {
      await _ensureInitialized();
      final supported = await _checkConfigQuietly(jsonEncode({
        'log': {'level': 'error'},
        'dns': {
          'servers': [
            {'tag': 'probe-direct', 'type': 'udp', 'server': '1.1.1.1'},
            {'tag': 'probe-local', 'type': 'local'},
            {
              'tag': 'probe-multi',
              'type': 'multi',
              'servers': ['probe-direct', 'probe-local'],
              'parallel': true,
            },
          ],
          'final': 'probe-multi',
        },
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'}
        ],
      }));
      _multiDnsSupport = supported;
      return supported;
    } catch (_) {
      _multiDnsSupport = false;
      return false;
    }
  }

  Future<bool> _coreSupportsUnifiedDelay() async {
    final cached = _unifiedDelaySupport;
    if (cached != null) return cached;
    try {
      await _ensureInitialized();
      final supported = await _checkConfigQuietly(jsonEncode({
        'log': {'level': 'error'},
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'}
        ],
        'experimental': {
          'unified_delay': {'enabled': true},
        },
      }));
      _unifiedDelaySupport = supported;
      return supported;
    } catch (_) {
      _unifiedDelaySupport = false;
      return false;
    }
  }

  /// Параметры фрагментации: ClientHello режется на TLS-записи по 50-100
  /// байт с паузой 1-3 мс между ними. Именно ClientHello видит DPI, когда
  /// решает, пропускать ли соединение.
  ///
  /// Журнал 14.12: раньше стояло 10-100 байт и 50-200 мс. `sleep` в ядре — пауза
  /// после КАЖДОГО куска, а ClientHello у Chrome с постквантовым ключом весит
  /// ~1,8 КБ: ~30 кусков, и каждое новое соединение открывалось ~3,9 с
  /// (замер на живом Reality: без фрагментации 9 мс, со старыми параметрами
  /// 3906 мс, с нынешними 52 мс). Автоматический обход включает фрагментацию
  /// сам, поэтому медленные параметры были бы заметны всем.
  static const Map<String, dynamic> _tlsFragmentOptions = {
    'enabled': true,
    'size': '50-100',
    'sleep': '1-3',
    'method': 'tlsHello',
  };

  Future<bool> _checkConfigQuietly(String config) async {
    try {
      await _client.checkConfig(config).timeout(_nativeCallTimeout);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _checkProbeConfig(String type) async {
    try {
      await _client
          .checkConfig(_buildTransportProbeConfig(type))
          .timeout(_nativeCallTimeout);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Минимальный конфиг ровно с одним vless-outbound'ом нужного транспорта:
  /// ни tun-инбаунда, ни DNS, ни маршрутов — чтобы отказ мог означать только
  /// одно, неизвестный транспорт.
  String _buildTransportProbeConfig(String type) {
    return jsonEncode({
      'log': {'level': 'error'},
      'outbounds': [
        {
          'type': 'vless',
          'tag': 'probe',
          'server': '127.0.0.1',
          'server_port': 443,
          'uuid': '00000000-0000-0000-0000-000000000000',
          'transport': {
            'type': type,
            'path': '/',
            // XHTTP требует mode даже на проверке конфига: без него ядро с
            // поддержкой транспорта ответит "xhttp: mode is not set", и мы
            // ошибочно решили бы, что транспорта нет.
            if (type == 'xhttp') 'mode': 'auto',
          },
        },
        {'type': 'direct', 'tag': 'direct'},
      ],
      'route': {'final': 'probe'},
    });
  }

  /// Пройдёт ли профиль в конфиг: базовый список транспортов плюс то, что
  /// ядро подтвердило само (см. [_coreSupportsTransport]).
  Future<bool> _isProfileSupported(_ParsedVless p) async {
    if (await _singboxSupports(p)) return true;
    return _canUseXray(p);
  }

  /// Подключит ли этот сервер сам sing-box.
  Future<bool> _singboxSupports(_ParsedVless p) async {
    if (p.requiresVlessEncryption) return false;
    if (_isTransportSupported(p)) return true;
    final type = (p.transportType ?? '').trim();
    if (type.isEmpty) return true;
    return _coreSupportsTransport(type);
  }

  /// Сервер пойдёт через Xray: sing-box его не умеет — или умеет, но не
  /// достучался, а Xray достучался (см. [_discoverViaXray]).
  Future<bool> _needsXray(_ParsedVless p) async {
    if (!await _canUseXray(p)) return false;
    if (!await _singboxSupports(p)) return true;
    return _xrayPreferred.contains(LocationNames.normalize(p.remark));
  }

  /// Нормализованные имена серверов, которые работают только через Xray.
  Set<String> _xrayPreferred = <String>{};

  /// Не ответили и через Xray — когда. Полчаса такие через Xray не
  /// перепроверяем: мёртвый для обоих ядер сервер иначе добавлял бы к каждой
  /// проверке лишние секунды.
  final Map<String, DateTime> _xrayFailedAt = {};

  Future<void> _loadXrayPreferred() async {
    try {
      final raw = await LocalPrefs.instance.getString(PrefKeys.xrayPreferredJson);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      _xrayPreferred = {
        for (final name in decoded)
          if (name is String && name.isNotEmpty) name,
      };
    } catch (_) {}
  }

  Future<void> _markXrayPreferred(Iterable<String> remarks) async {
    final added = {
      for (final r in remarks)
        if (LocationNames.normalize(r).isNotEmpty) LocationNames.normalize(r),
    };
    if (added.isEmpty) return;
    _xrayPreferred = {..._xrayPreferred, ...added};
    try {
      await LocalPrefs.instance.setString(
          PrefKeys.xrayPreferredJson, jsonEncode(_xrayPreferred.toList()));
    } catch (_) {}
  }

  Future<bool> _canUseXray(_ParsedVless p) async =>
      !_xrayBroken && _xraySupports(p) && await _xray.available();

  /// Что из ссылок умеет собрать [_xrayOutbound].
  static bool _xraySupports(_ParsedVless p) {
    const protocols = {'vless', 'trojan', 'vmess'};
    const transports = {'tcp', 'ws', 'grpc', 'xhttp', 'httpupgrade'};
    const securities = {'none', 'tls', 'reality'};
    return protocols.contains(p.protocol) &&
        transports.contains(p.transportType ?? 'tcp') &&
        securities.contains(p.security);
  }

  _ParsedVless? _matchProfile(List<_ParsedVless> profiles, String? hostName) {
    if (hostName == null || hostName.isEmpty) return null;
    // Нестрогое сравнение здесь опаснее всего: по «Германия №1» подключалась
    // «Германия №1 · gRPC», если та стояла в подписке раньше.
    return LocationNames.find(profiles, hostName, (p) => p.remark,
        known: _knownNames);
  }

  /// Публичная обёртка над `_connectInternal`: не даёт двум подключениям
  /// выполняться одновременно. ConnectScreen блокирует свою кнопку флагом
  /// `_connecting`, но цикл авто-переподключения Kill Switch
  /// (`_onStatusChanged`) и автобалансировка (`switchPreferredHost`) зовут
  /// connect() мимо любого UI-флага.
  ///
  /// [interactive] false — подключение без человека у экрана
  /// (восстановление после аварии в фоне): никаких системных окон
  /// (разрешения на уведомления и на VPN) и никакого перезапуска приложения.
  Future<String> connect(String connectionString,
      {String? preferredHostName, bool interactive = true}) async {
    if (_connectInProgress) {
      throw TunnelException(
          'Подключение уже выполняется — дождись его завершения.');
    }
    // Заявку взводим синхронно, до первого await. Пока идёт ожидание ниже,
    // клиент формально ничей — и без этой строки проверка успевала войти
    // ровно в это окно, забрать владение и заодно стереть просьбу свернуться.
    _connectInProgress = true;
    try {
      // Нажатие пользователя важнее фоновой проверки: просим её свернуться и
      // ждём, пока она отпустит нативный клиент. Без этого подключение
      // стартует поверх её временной сессии и проваливается по таймауту.
      // Ждём, пока проверка отпустит ядро. Если не дождались — забираем
      // владение силой: нажатие пользователя важнее. Проверка увидит, что
      // владельцем больше не числится, и в своём finally не станет гасить
      // сессию, которую подняли уже мы.
      await _yieldProbeToConnect();
      _nativeOwner = 'connect';
      // Подписки могли остаться снятыми проверкой, которая ещё не дошла до
      // своего finally. Без них подключение не увидит события «поднялось».
      _ensureStateSubscriptions();
      return await _connectInternal(connectionString,
          preferredHostName: preferredHostName, interactive: interactive);
    } finally {
      _connectInProgress = false;
      if (_nativeOwner == 'connect') _nativeOwner = null;
    }
  }

  /// Просит «Реальную проверку» свернуться и ждёт, пока она освободит ядро.
  ///
  /// Ждём ограниченно: проверка сама доходит до ближайшей точки выхода за
  /// секунды, а держать кнопку дольше нельзя — человек нажал и смотрит на
  /// экран. Если она почему-то не уложилась, идём подключаться всё равно:
  /// хуже уже не будет, а ложное «подключение уже выполняется» — будет.
  /// Возвращает подписки на события ядра, если их сейчас нет.
  ///
  /// «Реальная проверка» снимает их на время своей работы, чтобы её временная
  /// сессия не просочилась в публичный статус. Если подключение забрало ядро,
  /// не дождавшись её, подписок не будет вовсе — и ожидание подъёма туннеля
  /// не увидит ни одного события, сколько бы ни ждало. Это и был самый
  /// коварный вид «через раз запускается»: ядро поднималось, а приложение об
  /// этом не узнавало.
  void _ensureStateSubscriptions() {
    _stateSub ??= _client.serviceStateStream.listen(_applyServiceState);
    _statsSub ??= _client.trafficStatsStream.listen(_applyTrafficStats);
    _faultSub ??= _client.faultStream.listen(_onCoreFault);
    // Журнал ядра проверка серверов снимает вместе с остальными подписками,
    // а возвращался он только при запуске приложения: после первой же
    // проверки предупреждения и ошибки ядра переставали попадать в журнал.
    _coreLogSub ??= _client.coreLogStream.listen(_handleCoreLogs);
  }

  Future<void> _yieldProbeToConnect() async {
    // Просьбу выставляем всегда, даже если проверка ещё только готовится и
    // владельцем не числится: она сверится с этим флагом перед тем, как
    // поднимать свою сессию, и не станет её поднимать вовсе.
    _probeCancelRequested = true;
    if (_nativeOwner == null) return;
    unawaited(AppLogService.instance.log(
        'Нажато «Подключить» во время проверки серверов — сворачиваю проверку'));
    final deadline = DateTime.now().add(const Duration(seconds: 12));
    while (_nativeOwner != null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
  }

  Future<String> _connectInternal(String connectionString,
      {String? preferredHostName, bool interactive = true}) async {
    final connectStarted = DateTime.now();
    lastError.value = null;
    _corePortStuck = false;
    await _ensureInitialized();
    // На Android 13+ одного объявления POST_NOTIFICATIONS в манифесте
    // недостаточно: пока пользователь не подтвердит runtime-разрешение,
    // foreground VPN продолжает работать, но его карточка скрыта в шторке.
    // Запрашиваем его до старта VpnService, чтобы первое подключение уже
    // показало постоянное уведомление с кнопкой отключения.
    if (Platform.isAndroid && interactive) {
      try {
        final notificationsAllowed = await _nativeStatsChannel
                .invokeMethod<bool>('requestNotificationPermission') ??
            false;
        if (!notificationsAllowed) {
          lastError.value =
              'Разрешите уведомления, чтобы видеть статус VPN в шторке.';
        }
      } on PlatformException {
        // Не прерываем VPN на старых сборках/устройствах: разрешение влияет
        // только на видимость уведомления, а не на безопасность туннеля.
      } on MissingPluginException {
        // MissingPluginException не наследуется от PlatformException, поэтому
        // ловится отдельно. Он прилетает, когда нативная сторона канала
        // 'vpnonline/native_stats' не знает метод requestNotificationPermission —
        // обычно на APK, собранном до его появления в MainActivity.kt. Рвать из-за
        // этого VPN нельзя: разрешение влияет только на видимость уведомления.
      }
    }
    // Обычное подключение может получить событие connected раньше, чем
    // ConnectScreen вызовет syncRuntimeState(), поэтому с этого момента
    // разрешаем сохранить время старта сессии.
    _runtimeStateSynced = true;
    // Явное начало новой сессии: обнуляем и отметку в памяти, и сохранённую на
    // диске, иначе восстановление в _applyServiceState() подставит сюда время
    // старта предыдущей сессии. При смене сервера у работающего туннеля
    // ничего этого не делаем: для пользователя сессия не прерывалась, и
    // обнулять её часы и накопленный трафик значило бы показать разрыв там,
    // где его нет.
    if (!_switchInProgress) {
      _connectStartedAt = null;
      _cancelPersistedStartWipe();
      _persistConnectStart(null);
      _downloadTotalBytes = 0;
      _uploadTotalBytes = 0;
      _displayDownloadBytes = 0;
      _displayUploadBytes = 0;
      _coreReportsTotals = false;
      _lastCoreDownloadTotal = 0;
      _lastCoreUploadTotal = 0;
      _totalsOffsetDownload = 0;
      _totalsOffsetUpload = 0;
      _lastCoreTotalsAdvanceAt = null;
      _coreStatsStale = false;
      _staleAddedDownload = 0;
      _staleAddedUpload = 0;
      _recentUidRx.clear();
    }
    _lastTrafficAt = null;
    _lastNativeRxBytes = null;
    _lastNativeTxBytes = null;
    _lastNativeStatsAt = null;

    // Fallback'и совпадают со стартовыми значениями полей на экранах
    // "Безопасность" и "Настройки", чтобы поведение туннеля не расходилось с
    // тем, что видит пользователь.
    final dnsProtection = await LocalPrefs.instance
        .getBool(PrefKeys.dnsProtection, fallback: true);
    final blockAds =
        await LocalPrefs.instance.getBool(PrefKeys.blockAds, fallback: true);
    final dpiBypassPref =
        await LocalPrefs.instance.getBool(PrefKeys.dpiBypass, fallback: false);
    // Автоматический обход: ступень, на которую приложение поднялось само
    // (или которая сработала в последние 12 часов), включает фрагментацию и
    // zapret без участия человека.
    final dpiStageNow = await _resolveDpiStage();
    final dpiBypass = dpiBypassPref || dpiStageNow >= DpiStage.fragment;
    final proxyOnly = await LocalPrefs.instance
        .getBool(PrefKeys.proxyOnlyMode, fallback: false);
    final dnsProvider =
        await LocalPrefs.instance.getString(PrefKeys.dnsServerProvider) ??
            'cloudflare';
    final customDns =
        await LocalPrefs.instance.getString(PrefKeys.customDnsServer);
    _killSwitchEnabled = await LocalPrefs.instance
        .getBool(PrefKeys.killSwitch, fallback: false);
    // Строгий Kill Switch читается заранее, чтобы _onStatusChanged знал, нужно
    // ли поднимать блокирующую сессию, когда обычное переподключение исчерпает
    // попытки.
    _strictKillSwitchEnabled = await LocalPrefs.instance
        .getBool(PrefKeys.strictKillSwitch, fallback: false);
    // Fallback 3 — столько же, сколько даёт выключенное "Агрессивное
    // переподключение" на экране "Безопасность".
    _maxAutoReconnectAttempts = await LocalPrefs.instance
        .getInt(PrefKeys.reconnectAttempts, fallback: 3);
    final bypassedMap =
        await LocalPrefs.instance.getBoolMap(PrefKeys.splitTunnelBypass);
    final splitTunnelMode =
        await LocalPrefs.instance.getString(PrefKeys.splitTunnelMode) ??
            'exclude';
    final selectedPackages =
        bypassedMap.entries.where((e) => e.value).map((e) => e.key).toList();
    final bypassLan =
        await LocalPrefs.instance.getBool(PrefKeys.bypassLan, fallback: false);
    final ruDirect =
        await LocalPrefs.instance.getBool(PrefKeys.ruDirect, fallback: true);
    // Российские приложения (банки, маркетплейсы, Госуслуги, операторы, VK, Яндекс) — мимо VPN целиком.
    // Российские сервисы по методичке Минцифры (апрель 2026) проверяют, включён ли VPN на телефоне, и
    // сверяют IP со списками: приложение, пущенное через зарубежный сервер, видит VPN и «светит» адрес
    // сервера — такие серверы блокируют быстрее. Исключённое приложение ходит в сеть напрямую и VPN не видит.
    // Только при «Российские сайты напрямую» и в режиме исключений (Android).
    if (ruDirect && splitTunnelMode != 'include' && Platform.isAndroid && !proxyOnly) {
      for (final p in await _installedRuApps()) {
        if (!selectedPackages.contains(p)) selectedPackages.add(p);
      }
    }
    final muxEnabled = await LocalPrefs.instance
        .getBool(PrefKeys.muxEnabled, fallback: false);
    final muxProtocol =
        await LocalPrefs.instance.getString(PrefKeys.muxProtocol) ?? 'h2mux';
    final fakeIpDns =
        await LocalPrefs.instance.getBool(PrefKeys.fakeIpDns, fallback: false);
    final ipv6Enabled = await LocalPrefs.instance
        .getBool(PrefKeys.ipv6Enabled, fallback: false);
    // Спрашиваем у ядра один раз за запуск: умеет ли оно рвать собственное
    // рукопожатие. На штатном ядре — нет, и «Обход DPI» остаётся прежним
    // правилом маршрутизации.
    // «Быстрый пинг» (experimental.unified_delay) — включён по умолчанию, как
    // в Hiddify: без него число на экране вдвое больше, чем у Hiddify на тех
    // же серверах. Подробности — в PrefKeys.fastPing.
    final fastPing =
        await LocalPrefs.instance.getBool(PrefKeys.fastPing, fallback: true);
    // Три вопроса к ядру задаём разом, а не по очереди. Ответы независимы, а
    // каждый — это отдельный разбор пробного конфига нативной стороной; в
    // очереди они складывались в заметную паузу перед самым подключением, и
    // ждал её пользователь, глядя на спиннер. Кэш внутри каждой проверки
    // остался прежним: за запуск приложения ядро спрашивают один раз.
    final probeStarted = DateTime.now();
    final probes = await Future.wait<bool>([
      // Умеет ли ядро рвать собственное рукопожатие. На штатном — нет, и
      // «Обход DPI» остаётся прежним правилом маршрутизации.
      dpiBypass ? _coreSupportsTlsFragment() : Future<bool>.value(false),
      fastPing ? _coreSupportsUnifiedDelay() : Future<bool>.value(false),
      // Составной резолвер для адреса сервера спрашиваем всегда: он ничего не
      // меняет там, где 1.1.1.1 и так доступен, и спасает там, где нет.
      _coreSupportsMultiDns(),
      _coreSupportsMonitoringOptions(),
    ]);
    final tlsFragmentSupported = probes[0];
    final unifiedDelaySupported = probes[1];
    final multiDnsSupported = probes[2];
    final monitoringOptionsSupported = probes[3];
    _sessionFastPing = unifiedDelaySupported;
    final probeMs = DateTime.now().difference(probeStarted).inMilliseconds;
    // См. PrefKeys.excludeAppFromTunnel. При fallback false список исключений
    // ниже остаётся пустым и конфиг собирается ровно такой же, как без этой
    // настройки.
    final excludeAppFromTunnel = await LocalPrefs.instance
        .getBool(PrefKeys.excludeAppFromTunnel, fallback: true);
    // Имя пакета нужно только в VPN-режиме и только в режиме исключений: при
    // splitTunnelMode == 'include' через туннель идут лишь явно выбранные
    // приложения, и нашего среди них нет.
    String? selfPackage =
        (!proxyOnly && excludeAppFromTunnel && splitTunnelMode != 'include')
            ? await _resolveSelfPackageName()
            : null;
    // Set, а не List: если пользователь сам отметил наше приложение на экране
    // исключений, дубликат в exclude_package не нужен.
    List<String> excludedPackagesFor(String? self) => <String>{
          if (splitTunnelMode != 'include') ...selectedPackages,
          if (self != null) self,
        }.toList();
    var excludedPackages = excludedPackagesFor(selfPackage);
    _sessionAppBypassesTunnel = proxyOnly || selfPackage != null;

    // Время по этапам подготовки — в журнал вместе с итогом. Одно общее
    // число («9796 мс») не говорит, чего ждали: разрешений, снятия
    // блокировки Kill Switch или подписки.
    final stages = <String>[];
    var stageStarted = connectStarted;
    void stage(String name) {
      final now = DateTime.now();
      final ms = now.difference(stageStarted).inMilliseconds;
      if (ms >= 50) stages.add('$name $ms мс');
      stageStarted = now;
    }

    stage('уведомления, настройки и опрос ядра');

    // Служебную блокирующую сессию Kill Switch нужно снять перед обычным
    // подключением — иначе новая сессия конкурирует с ней за системный TUN.
    await _disengageHardKillSwitch();
    stage('снятие блокировки Kill Switch');

    // Системное разрешение на VPN обязано быть запрошено до connect() в
    // VPN-режиме (`if (!await client.requestVPNPermission()) return;` по README
    // пакета). Без этого Android получает несогласованный с пользователем
    // VpnService.prepare() и падает нативно, минуя Dart try/catch целиком — со
    // стороны это выглядит как вылет приложения без единого сообщения. В
    // proxy-only режиме системного интерфейса нет и диалог не нужен.
    if (!proxyOnly && !interactive) {
      // Из фона системный диалог разрешения открывать нельзя: он вылезает
      // поверх того, чем человек сейчас занят. Спрашиваем молча; на Android
      // без ответа — не рискуем. На Windows диалога нет вовсе.
      final allowed = await vpnPermissionProbe();
      if (allowed == false ||
          (allowed == null &&
              (Platform.isAndroid || !await _client.requestVPNPermission()))) {
        throw _NeedsUserException(
            'нет разрешения на VPN — его забрало другое VPN-приложение или '
            'настройки Android');
      }
    } else if (!proxyOnly) {
      final granted = await _client.requestVPNPermission();
      if (!granted) {
        throw TunnelException(
          'Нужно разрешение на VPN-подключение — без него Android не даст поднять туннель. '
          'Нажми "Подключить" ещё раз и разреши в системном диалоге.',
        );
      }
      // Системный диалог VPN-разрешения открывается отдельной Activity поверх
      // нашей, и requestVPNPermission() возвращает true в момент
      // onActivityResult — до того, как наша Activity вернулась в RESUMED и
      // система зафиксировала разрешение у себя. Запуск VpnService сразу в этот
      // момент иногда падает с CONNECT_FAILED. Короткая пауза даёт Activity
      // долистать жизненный цикл.
      await Future.delayed(const Duration(milliseconds: 350));
    }
    stage('разрешение VPN');

    final profiles = await _loadProfiles(connectionString);
    stage('подписка');
    final ordered = await _orderProfilesForConnect(profiles, preferredHostName);

    // Локация с транспортом, которого ядро не знает, портит не только себя:
    // конфиг проверяется целиком, поэтому одна такая запись в подписке
    // отправила бы в отказ и группу-селектор со всеми остальными серверами
    // (см. _isTransportSupported). Отсеиваем её до сборки конфига.
    // Профили проверяем разом, а не по очереди: внутри всё сводится к вопросу
    // «умеет ли ядро такой транспорт», ответ на каждый транспорт кэшируется, и
    // последовательный обход тридцати локаций был просто тридцатью ожиданиями
    // подряд ради горстки разных ответов.
    final supportFlags =
        await Future.wait(ordered.map(_isProfileSupported));
    stage('проверка транспортов');
    final usable = <_ParsedVless>[];
    for (var i = 0; i < ordered.length; i++) {
      if (supportFlags[i]) usable.add(ordered[i]);
    }
    final skippedCount = ordered.length - usable.length;
    // Состав подписки — в журнал. Без этого при разборе «не работает» неясно
    // главное: какие транспорты раздаёт панель, что из этого ядро умеет и к
    // чему приложение в итоге подключается.
    unawaited(AppLogService.instance.log(
        'Подписка: ${ordered.length} локаций '
        '[${ordered.map((p) => '${p.remark.isEmpty ? p.host : p.remark}:'
            '${p.transportType ?? 'tcp'}/${p.security}').join(', ')}]'
        '${skippedCount > 0 ? '; пропущено ядром: $skippedCount' : ''}'));
    final encryptedSkipped = <String>[
      for (var i = 0; i < ordered.length; i++)
        if (!supportFlags[i] && ordered[i].requiresVlessEncryption)
          ordered[i].remark.isEmpty ? ordered[i].host : ordered[i].remark,
    ];
    if (encryptedSkipped.isNotEmpty) {
      unawaited(AppLogService.instance.log(
          'Подписка: ${encryptedSkipped.length} локаций требуют шифрования VLESS '
          '(encryption=mlkem…), а Xray в этой сборке нет — в сессию они не '
          'идут: ${encryptedSkipped.join(', ')}',
          level: AppLogLevel.warning));
    }
    // Xray открывает соединения к серверам сам, из процесса приложения. Если
    // приложение не исключено из VPN, они пошли бы обратно в туннель — в
    // sing-box, а оттуда снова в Xray, по кругу. Поэтому, когда в подписке
    // есть серверы для Xray, приложение исключается из туннеля всегда.
    if (!proxyOnly && splitTunnelMode != 'include' && selfPackage == null) {
      var xrayInUse = false;
      for (final p in usable) {
        if (await _needsXray(p)) {
          xrayInUse = true;
          break;
        }
      }
      if (xrayInUse) {
        selfPackage = await _resolveSelfPackageName();
        excludedPackages = excludedPackagesFor(selfPackage);
        _sessionAppBypassesTunnel = selfPackage != null;
      }
    }
    // zapret (ступень 2+ автоматического обхода или «zapret: всегда»). На
    // Android это локальный SOCKS (tpws): его соединения к серверам не должны
    // попадать обратно в туннель — поэтому приложение исключается из VPN, как и
    // с Xray. Не удалось исключить — zapret в этой сессии не используем.
    var zapretSocksPort = await _prepareZapret(usable, dpiStageNow);
    if (zapretSocksPort != null && !proxyOnly && splitTunnelMode != 'include') {
      selfPackage ??= await _resolveSelfPackageName();
      if (selfPackage == null) {
        await ZapretRuntime.instance.stop();
        zapretSocksPort = null;
      } else {
        excludedPackages = excludedPackagesFor(selfPackage);
        _sessionAppBypassesTunnel = true;
      }
    }
    // Сколько заняла подготовка до первой попытки поднять ядро. Без этих
    // чисел «долго подключается» невозможно разобрать со стороны
    // пользователя: непонятно, ждём мы подписку, ответы ядра о его
    // возможностях или сам подъём туннеля.
    unawaited(AppLogService.instance.log(
        'Подготовка подключения: ${DateTime.now().difference(connectStarted).inMilliseconds} мс '
        '(из них опрос возможностей ядра $probeMs мс'
        '${stages.isEmpty ? '' : '; ${stages.join(', ')}'}), '
        'в сессию пойдёт не больше ${_maxSessionAlternates + 1} локаций'));
    if (usable.isEmpty) {
      throw TunnelException(
        'В подписке нет серверов с транспортом, который поддерживает ядро: '
        'все ${ordered.length} используют XHTTP или другой неизвестный ядру '
        'транспорт. Чтобы такие ключи заработали, нужно ядро с их поддержкой '
        '(см. app/XHTTP_CORE.md) или инбаунд на панели с ws/httpupgrade.',
      );
    }

    // Большой список рекламных доменов лежит файлом: ядро читает его с диска.
    // Не вышло положить файл или ядро его однажды отвергло — остаётся
    // короткий встроенный список, подключение от этого не зависит.
    final adBlockRuleSetPath = (blockAds && !_adBlockRuleSetRejected)
        ? await AdBlockRules.ensureFile()
        : null;

    Object? lastFailure;
    // Сколько локаций подряд пробовать, если подключение к ним не проходит
    // проверку связи. Каждая попытка — это полный цикл «поднять ядро, дождаться
    // готовности, проверить связь, погасить», секунды работы. Пока в подписке
    // было четыре сервера, перебор всех был незаметен; с двумя десятками
    // внешних нод подключение растягивалось на минуты, и со стороны это и есть
    // «через раз подключается, долго висит». Дальше третьей попытки смысла
    // мало: если три разных сервера подряд не отвечают, дело не в сервере.
    const maxConnectAttempts = 3;

    var attempt = 0;
    for (final profile in usable) {
      if (attempt >= maxConnectAttempts) break;
      attempt++;
      try {
        // Остальные локации подписки идут в тот же конфиг отдельными outbound'ами
        // под группой-селектором — это и позволяет менять страну без разрыва (см.
        // построение `outbounds` в _buildSingBoxConfig и switchPreferredHost).
        // Порядок здесь и порядок тегов out-N обязаны совпадать.
        // Одноимённые локации в одну сессию не берём. В подписках, собранных
        // из нескольких источников, «Италия» или «Мобильный интернет»
        // встречаются по два раза — это разные серверы, а замеры, отметки о
        // замолчавших и выбор пользователя приложение ведёт по имени. С двумя
        // «Италиями» в сессии самовосстановление «уходило на живую Италию» и
        // попадало на мёртвую с тем же именем. Теперь вторая получает при
        // разборе подписки имя «Италия (2)» (uniqueRemarks) и идёт в сессию
        // своим сервером; проверка здесь — страховка.
        final sessionNames = <String>{profile.remark};
        var alternates = (_selectorSupported && !proxyOnly)
            ? usable
                .where((e) =>
                    !identical(e, profile) &&
                    (e.remark.isEmpty || sessionNames.add(e.remark)))
                .take(_maxSessionAlternates)
                .toList()
            : const <_ParsedVless>[];
        // Серверы, которые sing-box не умеет, обслуживает Xray: поднимаем его
        // под эту сессию. Не поднялся — такие серверы из сессии убираем, а
        // если такой сам выбранный — переходим к следующему.
        final xrayPrep = await _prepareXray([profile, ...alternates]);
        if (xrayPrep.failed) {
          if (!await _singboxSupports(profile)) {
            lastFailure = 'Xray не запустился — сервер "${profile.remark}" '
                'без него не подключить';
            continue;
          }
          final kept = <_ParsedVless>[];
          for (final e in alternates) {
            if (await _singboxSupports(e)) kept.add(e);
          }
          alternates = kept;
        }
        final xrayPlan = xrayPrep.plan;
        String build(List<_ParsedVless> alts, String? adPath) =>
            _buildSingBoxConfig(
              profile,
              dnsProtection: dnsProtection,
              blockAds: blockAds,
              dpiBypass: dpiBypass,
              selectedPackages: selectedPackages,
              splitTunnelMode: splitTunnelMode,
              extraExcludedPackages: selfPackage != null
                  ? <String>[selfPackage]
                  : const <String>[],
              proxyOnly: proxyOnly,
              dnsProvider: dnsProvider,
              customDns: customDns,
              bypassLan: bypassLan,
              ruDirect: ruDirect,
              muxEnabled: muxEnabled,
              muxProtocol: muxProtocol,
              fakeIpDns: fakeIpDns,
              ipv6Enabled: ipv6Enabled,
              tlsFragmentSupported: tlsFragmentSupported,
              unifiedDelaySupported: unifiedDelaySupported,
              multiDnsSupported: multiDnsSupported,
              monitoringOptionsSupported: monitoringOptionsSupported,
              alternates: alts,
              adBlockRuleSetPath: adPath,
              xray: xrayPlan,
              zapretSocksPort: zapretSocksPort,
            );
        var adPath = adBlockRuleSetPath;
        var config = build(alternates, adPath);
        // Если сборка ядра не переваривает группу-селектор, конфиг отвергается
        // здесь, до попытки поднять туннель: пересобираем его с одним outbound'ом
        // и больше селектор в этом запуске не предлагаем.
        var sessionOrder = <_ParsedVless>[profile, ...alternates];
        try {
          await _client.checkConfig(config);
        } catch (e) {
          var accepted = false;
          if (adPath != null) {
            // Большой список рекламы — самая новая часть конфига. Если ядро
            // его не приняло, подключаемся с коротким встроенным списком, а
            // не отказываем в подключении целиком.
            _adBlockRuleSetRejected = true;
            adPath = null;
            unawaited(AppLogService.instance.log(
                'Ядро не приняло список блокировки рекламы, работает '
                'короткий встроенный: $e',
                level: AppLogLevel.warning));
            config = build(alternates, null);
            try {
              await _client.checkConfig(config);
              accepted = true;
            } catch (_) {}
          }
          if (!accepted) {
            if (alternates.isEmpty) rethrow;
            _selectorSupported = false;
            sessionOrder = const <_ParsedVless>[];
            config = build(const <_ParsedVless>[], adPath);
            await _client.checkConfig(config);
          }
        }

        // Конфиг, который реально уходит в ядро, пишем в журнал приложения с
        // замазанными секретами. Это единственный способ понять со стороны
        // пользователя, чем собранный нами конфиг отличается от рабочего в
        // другом клиенте: логи ядра говорят, что соединение не встало, но не
        // говорят, с какими параметрами его пытались поднять.
        unawaited(AppLogService.instance.log('Конфиг ядра: ${_maskSecrets(config)}'));

        Future<void> startSession() async {
          // Перезапуск приложения — только при человеке у экрана: из фона
          // он выбрасывал бы приложение поверх того, чем человек занят.
          if (!await _awaitCoreFullyStopped() &&
              interactive &&
              _appInForeground &&
              await _restartIfCoreStuck()) {
            throw _VpnServiceStartException(
                'Перезапускаю приложение, чтобы убрать зависшее ядро VPN — '
                'подключение продолжится само.');
          }
          // Ошибка прошлой попытки не должна прервать ожидание этой.
          lastError.value = null;
          return _client.connect(SessionOptions(
              config: config,
              networkMode: proxyOnly ? NetworkMode.proxy : NetworkMode.vpn,
              // На Android split-tunnel задаётся не только в JSON sing-box, но и на
              // VpnService.Builder до establish(): именно нативный allow/disallow-список
              // решает, попадёт ли UID в VPN-сеть. Без perAppProxy VpnService захватывал
              // все UID, включая отмеченные на экране исключений.
              //
              // В режиме исключений передаётся `excludedPackages` — выбранное
              // пользователем плюс, если включена настройка, пакет самого приложения. В
              // режиме 'include' — ровно то, что выбрал пользователь. Когда обоих
              // списков нет, передаётся null.
              perAppProxy: !proxyOnly &&
                      (splitTunnelMode == 'include'
                          ? selectedPackages.isNotEmpty
                          : excludedPackages.isNotEmpty)
                  ? PerAppProxyOptions(
                      mode: splitTunnelMode == 'include'
                          ? PerAppProxyMode.include
                          : PerAppProxyMode.exclude,
                      packages: splitTunnelMode == 'include'
                          ? selectedPackages
                          : excludedPackages,
                    )
                  : null,
              notification: NotificationConfig(
                title: 'VPN подключён',
                channelName: 'VPNOnline — подключение',
                // Скорость в уведомлении плагин обновляет каждую секунду —
                // это перерисовка шторки раз в секунду всё время, пока VPN
                // включён, в том числе с выключенным экраном. Скорость и
                // объём трафика видны в приложении.
                showTrafficStats: false,
                showStopButton: true,
                stopButtonLabel: 'Отключить',
              ),
            ));
        }

        try {
          await startSession();
        } on PlatformException catch (e) {
          // CONNECT_FAILED нативный слой отдаёт, когда Android ещё не успел
          // освободить или поднять VpnService — типичная гонка между остановкой
          // предыдущей сессии (или самим диалогом разрешения) и стартом новой, а не
          // проблема конкретного ключа. Считая это "сервер не подошёл", цикл
          // воспроизводил ту же гонку на каждом из серверов подряд, и выглядело это
          // как "не работает вообще ничего" при полностью рабочих ключах. Поэтому
          // именно для этого кода ждём освобождения сервиса и пробуем тот же профиль
          // ещё раз, прежде чем переходить к следующему.
          if (e.code != 'CONNECT_FAILED') rethrow;
          await _settleAfterDisconnect();
          try {
            await startSession();
          } on PlatformException catch (retry) {
            if (retry.code != 'CONNECT_FAILED') rethrow;
            // Второй отказ подряд — дело не в сервере, а в том, что Android не
            // даёт поднять VpnService вообще. Перебирать из-за этого всю
            // подписку бессмысленно: каждая локация упрётся в то же самое, а
            // пользователь увидит «не удалось подключиться ни к одному
            // серверу» и решит, что виноваты серверы.
            throw _VpnServiceStartException(Platform.isAndroid
                ? _vpnServiceStartFailureHint(retry)
                : _desktopStartFailureHint(retry));
          }
        }

        // Окно подъёма считаем от размера сессии: ядро на старте резолвит
        // адрес каждого outbound'а, и на мобильной сети это не мгновенно.
        // Фиксированных двенадцати секунд хватало на четыре локации и не
        // хватало на дюжину — подключение срывалось по таймауту там, где надо
        // было просто подождать ещё пару секунд.
        final startupWindow = Duration(
            seconds: (12 + sessionOrder.length).clamp(12, 25));
        final startupStarted = DateTime.now();
        var reallyConnected = await _waitForConnected(startupWindow);
        // Порт ещё держит прошлое ядро — сервер тут ни при чём. Ждём, пока
        // порт освободится, и поднимаем ту же локацию заново, а не идём к
        // следующей и не показываем ошибку.
        if (!reallyConnected && isPortBusyFault(lastError.value)) {
          unawaited(AppLogService.instance.log(
              'Ядро не стартовало: служебный порт занят прошлой сессией — '
              'жду и запускаю ещё раз',
              level: AppLogLevel.warning));
          await _settleAfterDisconnect();
          try {
            await startSession();
            reallyConnected = await _waitForConnected(startupWindow);
          } on PlatformException catch (e) {
            if (e.code != 'CONNECT_FAILED') rethrow;
          }
        }
        unawaited(AppLogService.instance.log(
            'Подъём ядра с ${sessionOrder.isEmpty ? 1 : sessionOrder.length} '
            'локациями: ${DateTime.now().difference(startupStarted).inMilliseconds} мс, '
            '${reallyConnected ? 'поднялось' : 'не уложилось в ${startupWindow.inSeconds} с'}'));
        if (!reallyConnected) {
          await _settleAfterDisconnect();
          lastFailure =
              'VPN не подключился за ${startupWindow.inSeconds} сек '
              '(ядро sing-box не успело поднять туннель)';
          continue;
        }

        // Переход serviceStateStream в connected означает только, что поднялся
        // нативный VpnService и Android принял туннель. Пакеты при этом могут не
        // доходить до VLESS-сервера: провайдер режет конкретный сервер, узел лёг,
        // ядро подвисло на резолве в IPv6. Android показывает "подключено", а
        // трафик остаётся на нуле.
        //
        // Поэтому после подъёма интерфейса делаем короткий HTTP HEAD-запрос
        // через локальный инбаунд ядра — он обязан пройти тем же VLESS-каналом
        // (см. _verifyInternetReachable).
        //
        // Не прошёл — идём к следующему серверу в списке. Кроме последнего:
        // если не подтвердилась ни одна локация, причина может быть и не в
        // сервере (оба проверочных адреса заблокированы на его стороне,
        // например). Оставлять пользователя без связи из-за собственной
        // проверки нельзя — принимаем последнюю поднявшуюся сессию и честно
        // пишем в журнал, что связь не подтверждена.
        // Сессия поднята и все локации подписки лежат в ней отдельными
        // outbound'ами под группой-селектором. Значит проверять связь можно не
        // задерживая пользователя: если первая локация молчит, ядро
        // переключится на соседнюю внутри той же сессии, не разрывая туннель.
        // Отдаём управление сразу — кнопка отпускается, приложение говорит
        // «Подключено», а подбор рабочей локации идёт в фоне. Раньше здесь
        // ждали до восьми секунд на проверку и ещё столько же на каждого
        // соседа, и всё это время экран висел со спиннером.
        if (sessionOrder.length > 1) {
          // Подстраховка к `cache_id`: ядро обязано стоять ровно на той
          // локации, название которой мы сейчас покажем.
          try {
            await _client
                .selectOutbound('proxy', 'out-0')
                .timeout(_nativeCallTimeout);
          } catch (_) {}
        }
        if (sessionOrder.length > 1 && !proxyOnly) {
          final connectedName = profile.remark.isNotEmpty
              ? profile.remark
              : (preferredHostName ?? 'VPNOnline');
          _commitConnectedSession(
            connectedName: connectedName,
            proxyOnly: proxyOnly,
            sessionOrder: sessionOrder,
            connectionString: connectionString,
            preferredHostName: preferredHostName,
          );
          unawaited(_verifyAndHealInBackground(
            sessionOrder: sessionOrder,
            proxyOnly: proxyOnly,
            preferredHostName: preferredHostName,
          ));
          return connectedName;
        }

        // Группы-селектора нет (старое ядро или проверочная proxy-сессия) —
        // переключиться внутри сессии не выйдет, и единственный способ уйти с
        // мёртвой локации это поднять ядро заново. Здесь по-прежнему проверяем
        // связь до возврата: показать «Подключено» и оставить человека без
        // интернета без возможности молча починиться — хуже, чем подождать.
        var internetReachable =
            await _verifyInternetReachable(proxyOnly: proxyOnly);

        var activeProfile = profile;
        if (!internetReachable && sessionOrder.length > 1) {
          // Не больше трёх соседей: если четыре сервера подряд молчат, дело
          // не в серверах, и перебирать всю подписку — только терять время.
          final limit =
              sessionOrder.length < 4 ? sessionOrder.length : 4;
          for (var next = 1; next < limit; next++) {
            if (!isConnected) break;
            final candidate = sessionOrder[next];
            try {
              await _client
                  .selectOutbound('proxy', 'out-$next')
                  .timeout(_nativeCallTimeout);
            } catch (_) {
              break; // селектор не отвечает — уходим на обычный путь ниже
            }
            unawaited(AppLogService.instance.log(
                'Локация "${activeProfile.remark}" не ответила — переключаюсь '
                'внутри поднятой сессии на "${candidate.remark}"'));
            if (await _verifyInternetReachable(
                proxyOnly: proxyOnly, timeout: _switchProbeTimeout)) {
              internetReachable = true;
              activeProfile = candidate;
              break;
            }
            activeProfile = candidate;
          }
        }

        final isLastCandidate = identical(profile, usable.last);
        if (!internetReachable && !isLastCandidate) {
          await _settleAfterDisconnect();
          lastFailure =
              'Туннель поднялся, но интернет через него не идёт (сервер "${profile.remark}" не отвечает) — пробуем следующий';
          unawaited(AppLogService.instance.log(
              'Локация "${profile.remark}": туннель поднят, но проверка связи не прошла',
              level: AppLogLevel.warning));
          continue;
        }
        if (!internetReachable) {
          lastError.value =
              'Туннель поднят, но проверка связи через него не прошла — '
              'если сайты не открываются, смени локацию.';
          unawaited(AppLogService.instance.log(
              'Ни одна локация не подтвердила связь; оставлена последняя — "${profile.remark}"',
              level: AppLogLevel.error));
        }

        // Имя берём у той локации, на которой сессия реально осталась: при
        // переключении внутри группы это уже не тот профиль, с которого
        // начинали.
        final connectedName = activeProfile.remark.isNotEmpty
            ? activeProfile.remark
            : (preferredHostName ?? 'VPNOnline');
        _sessionUsesXray = xrayPlan != null;
        _commitConnectedSession(
          connectedName: connectedName,
          proxyOnly: proxyOnly,
          sessionOrder: sessionOrder,
          connectionString: connectionString,
          preferredHostName: preferredHostName,
        );
        return connectedName;
      } on _VpnServiceStartException catch (e) {
        // Отказ Android поднять VpnService — не про сервер. Перебирать
        // остальные локации бессмысленно: каждая упрётся в то же самое.
        await _settleAfterDisconnect();
        await _stopXray();
        throw TunnelException(_corePortStuck ? _corePortStuckMessage : e.message);
      } catch (e) {
        lastFailure = e;
        await _settleAfterDisconnect();
        continue;
      }
    }
    // Флаг сессии здесь намеренно не сбрасываем. Если туннель раньше стоял и
    // оборвался сам, пользователь его не отключал — значит попытки должны
    // продолжаться, даже когда одна из них не удалась (сети нет, телефон в
    // метро). А если сессии и не было, флаг и так false: первая же неудачная
    // попытка вручную не превратится в бесконечный фоновый цикл.
    await _stopXray();
    if (_corePortStuck && isPortBusyFault(lastError.value)) {
      throw TunnelException(_corePortStuckMessage);
    }
    throw TunnelException(
      'Не удалось подключиться ни к одному серверу (${usable.length} исп.'
      '${skippedCount > 0 ? ', ещё $skippedCount пропущено — ядро не поддерживает их транспорт' : ''}'
      '): $lastFailure',
    );
  }

  /// Сохраняет последние известные задержки по именам локаций.
  ///
  /// Снимок переживает перезапуск приложения и нужен ровно для одного: выбрать
  /// самую быструю локацию при подключении, когда в этом запуске ещё ничего не
  /// измерено. Пустые снимки игнорируем — они затёрли бы осмысленные числа.
  Future<void> _saveLatencySnapshot(Map<String, int> byRemark) async {
    if (byRemark.isEmpty) return;
    try {
      await LocalPrefs.instance
          .setString(PrefKeys.cachedLatencyJson, jsonEncode(byRemark));
      await LocalPrefs.instance.setString(PrefKeys.cachedLatencyAt,
          '${DateTime.now().millisecondsSinceEpoch}');
    } catch (_) {
      // Не смогли сохранить — подключение от этого не зависит.
    }
  }

  /// Сколько сохранённые числа пинга считаются свежими — столько же, сколько
  /// результаты «Реальной проверки» на экране «Серверы».
  static const _latencySnapshotMaxAge = Duration(hours: 1);

  /// Когда получены числа в [latencyByRemark]. null — ещё ни разу.
  DateTime? _latencyAt;

  /// Числа в [latencyByRemark] свежее часа — их можно показывать и без
  /// поднятого туннеля.
  bool get latencyFresh {
    final at = _latencyAt;
    return at != null && DateTime.now().difference(at) < _latencySnapshotMaxAge;
  }

  /// При запуске приложения — последние сохранённые числа пинга, если они
  /// свежее часа. Раньше после каждого закрытия приложения экран «Серверы»
  /// начинал с «измеряю…» на всех карточках и ждал нового замера —
  /// до полуминуты, хотя числа минутной давности лежали на диске.
  Future<void> _seedLatencyFromSnapshot() async {
    try {
      final at = int.tryParse(
          await LocalPrefs.instance.getString(PrefKeys.cachedLatencyAt) ?? '');
      if (at == null) return;
      final savedAt = DateTime.fromMillisecondsSinceEpoch(at);
      if (DateTime.now().difference(savedAt) >= _latencySnapshotMaxAge) return;
      final snapshot = await _loadLatencySnapshot();
      // Замер в этом запуске уже успел — его числа новее.
      if (snapshot.isEmpty || latencyByRemark.value.isNotEmpty) return;
      _latencyAt = savedAt;
      latencyByRemark.value = snapshot;
    } catch (_) {}
  }

  Future<Map<String, int>> _loadLatencySnapshot() async {
    try {
      final raw = await LocalPrefs.instance.getString(PrefKeys.cachedLatencyJson);
      if (raw == null || raw.isEmpty) return const <String, int>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const <String, int>{};
      return <String, int>{
        for (final entry in decoded.entries)
          if (entry.value is num && (entry.value as num) > 0)
            '${entry.key}': (entry.value as num).toInt(),
      };
    } catch (_) {
      return const <String, int>{};
    }
  }

  /// Сколько помнить, что локация замолчала. Сервер, который лёг, обычно
  /// лежит часами; если он поднимется раньше, отметку снимет первый же замер,
  /// где он ответит.
  static const _deadLocationTtl = Duration(hours: 12);

  Future<Map<String, int>> _readDeadLocations() async {
    try {
      final raw = await LocalPrefs.instance.getString(PrefKeys.deadLocationsJson);
      if (raw == null || raw.isEmpty) return <String, int>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, int>{};
      return <String, int>{
        for (final e in decoded.entries)
          if (e.value is num) '${e.key}': (e.value as num).toInt(),
      };
    } catch (_) {
      return <String, int>{};
    }
  }

  Future<Set<String>> _loadDeadLocations() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final marks = await _readDeadLocations();
    return {
      for (final e in marks.entries)
        if (now - e.value < _deadLocationTtl.inMilliseconds) e.key,
    };
  }

  Future<void> _markLocationsDead(Iterable<String> remarks) async {
    final list = remarks.where((r) => r.isNotEmpty).toList();
    if (list.isEmpty) return;
    try {
      final marks = await _readDeadLocations();
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final r in list) {
        marks[r] = now;
      }
      await LocalPrefs.instance
          .setString(PrefKeys.deadLocationsJson, jsonEncode(marks));
    } catch (_) {}
    await _publishDeadLocations();
  }

  /// Пользователь страну не выбирал — держим сессию на самой быстрой живой.
  ///
  /// Самовосстановление уводит только с молчащей локации; медленная, но
  /// отвечающая оставалась навсегда: по журналу — «Турция, 1460 мс» при
  /// живой «Швеции» на 87 мс, и мессенджеры висели на «Соединение…».
  /// Переходим, когда текущая вдвое медленнее лучшей и разница больше
  /// 200 мс — чтобы не прыгать туда-сюда из-за случайного всплеска. Числа —
  /// сглаженные (минимум по окну замеров). Открытые соединения не рвём:
  /// они доживают на прежней, новые идут через быструю.
  ///
  /// Выбрал страну сам — её не трогаем, какой бы медленной она ни была. Но
  /// если сейчас работает не она, а замена (выбранная не отвечала при
  /// подключении или замолчала потом), замену выбирало приложение. Тогда:
  /// выбранная снова ответила — возвращаемся на неё, как и обещали человеку;
  /// всё ещё молчит — с медленной замены уходим на быструю по общему
  /// правилу. По журналу 30.10: вместо молчащей «Англии» работала
  /// «Франция · Париж» с 5164 мс, и переход был заперт ручным выбором.
  Future<void> _preferFasterIfAuto(Map<String, int> smoothed) async {
    final order = _sessionOutboundRemarks;
    if (order.length < 2 || !isConnected || smoothed.isEmpty) return;
    if (_switchInProgress || _connectInProgress || isBusy) return;
    final activeName = connectedServerName.value;
    if (activeName == null) return;
    final active = _matchRemark(order, activeName);
    if (active == null) return;
    if (await LocalPrefs.instance
        .getBool(PrefKeys.serverChosenManually, fallback: false)) {
      final chosenName =
          await LocalPrefs.instance.getString(PrefKeys.selectedServerId);
      if (chosenName == null || chosenName.trim().isEmpty) return;
      final chosen = _matchRemark(order, chosenName);
      if (chosen == active) return; // работает выбранная
      if (chosen != null && smoothed[chosen] != null) {
        await _selectInSession(
            chosen,
            'Выбранная локация "$chosen" снова отвечает '
            '(${smoothed[chosen]} мс) — вернулся на неё с "$active"');
        return;
      }
    }
    final current = smoothed[active];
    if (current == null) return; // молчит — это дело самовосстановления
    if (smoothed.length < 2) return;
    final bestKey = pickPreferredLive(smoothed);
    if (bestKey == null || bestKey == active) return;
    final bestMs = smoothed[bestKey]!;
    // С работающей российской уходим на любую ответившую зарубежную (её выход
    // обходит блокировки), если та не слишком медленная. С зарубежной на
    // другую прыгаем только ради заметно меньшего пинга — чтобы не дёргать
    // соединения зря (из-за частых переключений рвались чаты в Telegram).
    final preferForeign = isRussianLocation(active) &&
        !isRussianLocation(bestKey) &&
        bestMs <= _foreignPreferenceMaxMs;
    if (!preferForeign && !shouldPreferFaster(current: current, best: bestMs)) {
      return;
    }
    await _selectInSession(
        bestKey,
        preferForeign
            ? 'Перешёл на зарубежную "$bestKey" ($bestMs мс) с российской '
                '"$active" — зарубежный выход в приоритете'
            : 'Локация "$active" медленная ($current мс) — перешёл на '
                '"$bestKey" ($bestMs мс) без разрыва туннеля');
  }

  /// Переключает селектор сессии на [remark], не опуская туннель.
  Future<void> _selectInSession(String remark, String logMessage) async {
    final index = _sessionOutboundRemarks.indexOf(remark);
    if (index < 0) return;
    try {
      await _client
          .selectOutbound('proxy', 'out-$index')
          .timeout(_nativeCallTimeout);
      connectedServerName.value = remark;
      _lastPreferredHostName = remark;
      _persistSessionRoute();
      _closeLiveClient();
      unawaited(AppLogService.instance.log(logMessage));
    } catch (_) {}
  }

  /// Стоит ли уходить с отвечающей локации на более быструю.
  @visibleForTesting
  static bool shouldPreferFaster({required int current, required int best}) =>
      current >= best * 2 && current - best >= 200;

  /// Российский сервер (по флагу или названию). Такой выход не обходит
  /// блокировки зарубежных сайтов — он в приоритете последним.
  @visibleForTesting
  static bool isRussianLocation(String remark) {
    final n = remark.toLowerCase();
    return remark.contains('🇷🇺') ||
        n.contains('россия') ||
        n.contains('мобильный интернет');
  }

  /// Куда переключаться среди ответивших локаций: зарубежная в приоритете.
  /// Самая быстрая зарубежная; если зарубежных среди ответивших нет — самая
  /// быстрая из всех (российская лучше, чем совсем без интернета).
  @visibleForTesting
  static String? pickPreferredLive(Map<String, int> responded) {
    String? bestForeign;
    int? bestForeignMs;
    String? bestAny;
    int? bestAnyMs;
    responded.forEach((remark, ms) {
      if (remark.isEmpty || ms <= 0) return;
      if (bestAnyMs == null || ms < bestAnyMs!) {
        bestAnyMs = ms;
        bestAny = remark;
      }
      if (!isRussianLocation(remark) &&
          (bestForeignMs == null || ms < bestForeignMs!)) {
        bestForeignMs = ms;
        bestForeign = remark;
      }
    });
    return bestForeign ?? bestAny;
  }

  /// Насколько медленной может быть зарубежная локация, чтобы ради неё уйти
  /// с работающей российской. Выше — остаёмся на российской.
  static const int _foreignPreferenceMaxMs = 800;

  Future<void> _markLocationDead(String remark) async {
    if (remark.isEmpty) return;
    try {
      final marks = await _readDeadLocations();
      marks[remark] = DateTime.now().millisecondsSinceEpoch;
      await LocalPrefs.instance
          .setString(PrefKeys.deadLocationsJson, jsonEncode(marks));
    } catch (_) {}
    await _publishDeadLocations();
  }

  /// Локации, которые ответили на замер, — живы: отметку снимаем.
  Future<void> _clearDeadMarks(Iterable<String> alive) async {
    try {
      final marks = await _readDeadLocations();
      if (marks.isEmpty) return;
      final before = marks.length;
      for (final remark in alive) {
        marks.remove(remark);
      }
      if (marks.length == before) return;
      await LocalPrefs.instance
          .setString(PrefKeys.deadLocationsJson, jsonEncode(marks));
    } catch (_) {}
    await _publishDeadLocations();
  }

  @visibleForTesting
  Future<void> debugMarkLocationDead(String remark) => _markLocationDead(remark);

  @visibleForTesting
  Future<void> debugClearDeadMarks(Iterable<String> alive) =>
      _clearDeadMarks(alive);

  /// Открывается ли TCP до адреса сервера прямо сейчас, из текущей сети.
  ///
  /// Подменяется в тестах. Запросы самого приложения идут мимо туннеля
  /// (приложение исключено из VPN), а при подключении туннель ещё не поднят.
  @visibleForTesting
  late Future<bool> Function(String host, int port) endpointReachableProbe =
      _tcpReachable;

  static const _reachProbeTimeout = Duration(milliseconds: 1500);

  /// Локация ходит только по UDP (Hysteria 2 — это QUIC). TCP-стук в её порт
  /// ничего не говорит: порт слушает UDP, и TCP туда либо молчит, либо
  /// попадает в соседний сервис. Журнал 11.11: «Чехия · Hysteria 2» попала в
  /// «не открываются из этой сети» при открытых TCP-адресах того же сервера.
  static bool _isUdpOnly(_ParsedVless p) => p.protocol == 'hysteria2';

  /// Адрес локации для проверки доступности. У UDP-локации свой ключ: порт
  /// 443/udp и 443/tcp одного сервера — разные двери.
  static String _endpointKey(_ParsedVless p) =>
      '${_isUdpOnly(p) ? 'udp:' : ''}${p.host}:${p.port}';

  /// Локация, которая создана, чтобы пробивать «белые списки» оператора:
  /// «Авто БС …», «LTE Обход», «Глушилки». Их ставим первыми, когда обычные
  /// серверы оператор отрезал (вся сессия замолчала при живом интернете).
  static final RegExp _bypassWord = RegExp(r'обход|глушил|бел[ыо]|lte',
      caseSensitive: false);
  static final RegExp _bypassBS = RegExp(r'(^|[^а-яё])бс([^а-яё]|$)');
  static bool isBypassLocation(String remark) {
    final low = remark.toLowerCase();
    return _bypassWord.hasMatch(low) || _bypassBS.hasMatch(low);
  }

  /// Насколько медленнее своего чистого сервера допускаем вести по умолчанию,
  /// лишь бы не на общий «Авто БС …» узел. Общие узлы делят тысячи людей —
  /// с них Google/Gemini и банки ловят «подозрительный трафик» и капчу, да и
  /// рвутся такие узлы чаще. 45 мс на глаз неотличимы, репутация адреса важнее.
  static const int _cleanExitMarginMs = 45;

  /// Следующая сборка сессии должна начаться с обходных локаций (включается
  /// при пересборке молчащей сессии — когда оператор режет обычные серверы).
  bool _preferBypassNext = false;

  @visibleForTesting
  set debugPreferBypassNext(bool v) => _preferBypassNext = v;

  static Future<bool> _tcpReachable(String host, int port) async {
    Socket? socket;
    try {
      socket = await Socket.connect(host, port, timeout: _reachProbeTimeout);
      return true;
    } catch (_) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  /// Прямая проверка адресов локаций перед подключением.
  ///
  /// Журнал 07.11: замер, по которому выбиралась «самая быстрая», был снят
  /// в другой сети (мобильный интернет), а телефон уже сидел на Wi-Fi, с
  /// которого до моста 212.15.49.92:9443 не открывался даже TCP. Приложение
  /// всё равно ставило его первым — и все соединения по 15 секунд висели на
  /// «context deadline exceeded». Теперь перед сборкой сессии все адреса
  /// подписки разом получают TCP-стук (полторы секунды на всё): кто не
  /// открылся — уходит в конец, первой идёт доступная.
  ///
  /// Возвращает адреса «host:port», до которых TCP НЕ открылся. Пусто —
  /// либо открылись все, либо не открылся никто (нет сети, Always-on VPN
  /// без исключения приложения) — тогда проверка ничего не говорит, и
  /// порядок не трогаем.
  ///
  /// [mustKnow] — адреса, порядок которых решает начало сессии: как только
  /// по ним всё ясно, дольше не ждём (обычно ответ за десятки миллисекунд,
  /// а полторы секунды уходят только на действительно закрытые адреса).
  Future<Set<String>> _unreachableEndpoints(
      List<_ParsedVless> profiles, List<_ParsedVless> mustKnow) async {
    String key(_ParsedVless p) => _endpointKey(p);
    // Стучимся только в TCP-адреса. Локацию поверх UDP судим по остальным
    // адресам её сервера (см. _isUdpOnly).
    final tcpKeysByHost = <String, Set<String>>{};
    for (final p in profiles) {
      if (_isUdpOnly(p)) continue;
      tcpKeysByHost.putIfAbsent(p.host, () => <String>{}).add(key(p));
    }
    final keys = <String>{
      for (final hostKeys in tcpKeysByHost.values) ...hostKeys,
    };
    if (keys.length < 2) return const {};
    final result = <String, bool>{};
    final done = Completer<void>();
    final need = <String>{
      for (final p in mustKnow)
        if (_isUdpOnly(p)) ...?tcpKeysByHost[p.host] else key(p),
    };
    void check() {
      if (done.isCompleted) return;
      if (result.length == keys.length) {
        done.complete();
        return;
      }
      // Начало сессии уже определилось: все нужные ответили, и среди них
      // есть хоть одна доступная.
      if (need.isNotEmpty &&
          need.every(result.containsKey) &&
          need.any((k) => result[k] == true)) {
        done.complete();
      }
    }

    for (final k in keys) {
      final i = k.lastIndexOf(':');
      final host = k.substring(0, i);
      final port = int.tryParse(k.substring(i + 1)) ?? 443;
      unawaited(endpointReachableProbe(host, port)
          .timeout(_reachProbeTimeout + const Duration(milliseconds: 300),
              onTimeout: () => false)
          .catchError((_) => false)
          .then((ok) {
        result[k] = ok;
        check();
      }));
    }
    await done.future.timeout(
        _reachProbeTimeout + const Duration(milliseconds: 400),
        onTimeout: () {});
    // Не ответившие за отведённое время — для этой сети всё равно что
    // закрытые: соединение через них дольше полутора секунд и не откроется.
    final closed = {
      for (final k in keys)
        if (result[k] == false) k,
    };
    final open = keys.where((k) => result[k] == true).length;
    if (open == 0) return const {};
    final pendingAsClosed = need.where((k) => !result.containsKey(k));
    closed.addAll(pendingAsClosed);
    // Локация поверх UDP закрыта, только если у её сервера не открылся ни
    // один TCP-адрес — тогда из этой сети не виден сам сервер. TCP-адресов
    // у сервера нет вовсе — судить не по чему, порядок не трогаем.
    closed.addAll([
      for (final p in profiles)
        if (_isUdpOnly(p) &&
            (tcpKeysByHost[p.host]?.every(closed.contains) ?? false))
          key(p),
    ]);
    if (closed.isNotEmpty) {
      final names = [
        for (final p in profiles)
          if (closed.contains(key(p))) p.remark,
      ];
      unawaited(AppLogService.instance.log(
          'С этой сети не открываются адреса ${names.length} из '
          '${profiles.length} локаций — ставлю их в конец: '
          '${names.take(8).join(', ')}${names.length > 8 ? ' …' : ''}',
          level: AppLogLevel.warning));
    }
    return closed;
  }

  /// Порядок перебора локаций при подключении.
  ///
  /// Выбрал страну сам — идём в неё, замеры тут никого не интересуют. Не
  /// выбирал — первой идёт самая быстрая из последнего замера. Порядок, в
  /// котором локации лежат в подписке, не значит ничего: упереться первой же
  /// кнопкой в мёртвый или далёкий узел было обычным делом.
  Future<List<_ParsedVless>> _orderProfilesForConnect(
    List<_ParsedVless> profiles,
    String? preferredHostName,
  ) async {
    final chosenManually = await LocalPrefs.instance
        .getBool(PrefKeys.serverChosenManually, fallback: false);
    // Одноразовый приоритет обходных локаций (ставится при пересборке молчащей
    // сессии — когда оператор режет обычные серверы «белыми списками»).
    final preferBypass = _preferBypassNext;
    _preferBypassNext = false;
    // Локации, с которых приложение недавно само уходило, потому что они
    // замолчали. Начинать с такой — значит снова дать пользователю
    // пятнадцать секунд «подключено, а интернета нет», пока самовосстановление
    // не уведёт сессию на живую. Именно так и выглядело каждое подключение
    // при выбранной вручную мёртвой локации.
    final dead = await _loadDeadLocations();
    bool isDead(_ParsedVless p) => dead.contains(p.remark);
    List<_ParsedVless> deadLast(List<_ParsedVless> list) => [
          ...list.where((p) => !isDead(p)),
          ...list.where(isDead),
        ];

    // Выбранная вручную, но замолчавшая локация идёт второй: подключение
    // начинается с живой, а выбранная остаётся в сессии — её проверяет каждый
    // замер, и как только она ответит, отметка снимется и следующее
    // подключение снова пойдёт в неё. В конце списка она в сессию из дюжины
    // локаций не попала бы и не проверялась бы вовсе.
    _ParsedVless? revisit;
    List<_ParsedVless> withRevisit(List<_ParsedVless> list) {
      final keep = revisit;
      if (keep == null || list.length < 2) return list;
      final rest = list.where((p) => !identical(p, keep)).toList();
      return [rest.first, keep, ...rest.skip(1)];
    }

    final latency = await _loadLatencySnapshot();
    int rank(_ParsedVless p) {
      final own = latency[p.remark];
      if (own != null) return own;
      // Имена в подписке и в замере могут отличаться названием сервиса —
      // сопоставляем по тем же правилам, что latencyForHostName.
      final found = LocationNames.find(latency.entries, p.remark, (e) => e.key,
          known: _knownNames);
      return found?.value ?? 1 << 20; // не измерена — после измеренных
    }

    // Один порядок для всех случаев: живые по последнему замеру — от самой
    // быстрой, потом не измеренные в порядке подписки, замолчавшие — в самом
    // конце. Сортировка устойчивая (по индексу при равенстве): без замеров
    // порядок подписки не перемешивается.
    //
    // Раньше при выбранной вручную стране остальные места в сессии брались
    // просто по порядку подписки — а там первыми шли мёртвые серверы и семь
    // «Мобильных интернетов» с несовпадающими ключами. Выбранная оказывалась
    // медленной — и переключаться было некуда: живые Швеция и Италия в
    // дюжину сессии не попадали.
    List<_ParsedVless> sortBy(bool Function(_ParsedVless) closed) {
      // Ступени: живые и доступные → замолчавшие, но доступные (отметка
      // живёт час, а сеть могла смениться) → закрытые из этой сети.
      int tier(_ParsedVless p) => (closed(p) ? 2 : 0) + (isDead(p) ? 1 : 0);
      final indexed = [
        for (var i = 0; i < profiles.length; i++) (p: profiles[i], i: i),
      ]..sort((a, b) {
          final ta = tier(a.p);
          final tb = tier(b.p);
          if (ta != tb) return ta - tb;
          // Молчащую сессию пересобираем с обходных локаций впереди: оператор
          // режет обычные серверы «белым списком», а «Авто БС / LTE Обход»
          // ходят там, где обычный VLESS уже не проходит.
          if (preferBypass) {
            final ba = isBypassLocation(a.p.remark) ? 0 : 1;
            final bb = isBypassLocation(b.p.remark) ? 0 : 1;
            if (ba != bb) return ba - bb;
          }
          final byRank = rank(a.p).compareTo(rank(b.p));
          if (byRank != 0) return byRank;
          return a.i.compareTo(b.i);
        });
      return [for (final e in indexed) e.p];
    }

    // Авто-режим без ручного выбора ведём по умолчанию на свой чистый сервер,
    // а не на общий «Авто БС …» узел: даже когда общий чуть быстрее, именно
    // с него Google/Gemini и банки показывают «подозрительный трафик» и капчу
    // (их адреса делят тысячи людей). Обходные узлы остаются в сессии и
    // подхватятся, когда оператор отрежет обычные серверы (preferBypass).
    List<_ParsedVless> preferCleanHead(List<_ParsedVless> list) {
      if (preferBypass || list.length < 2) return list;
      final lead = list.first;
      if (!isBypassLocation(lead.remark)) return list;
      final cleanIdx = list.indexWhere(
          (p) => !isBypassLocation(p.remark) && !isDead(p));
      if (cleanIdx <= 0) return list;
      final clean = list[cleanIdx];
      if (rank(clean) - rank(lead) > _cleanExitMarginMs) return list;
      unawaited(AppLogService.instance.log(
          'Веду на свой сервер "${clean.remark}" (${rank(clean)} мс) вместо '
          'общего "${lead.remark}" (${rank(lead)} мс): с общих узлов Google и '
          'банки ловят «подозрительный трафик»'));
      return [clean, ...list.where((p) => !identical(p, clean))];
    }

    final preferred = _matchProfile(profiles, preferredHostName);
    // Сначала порядок без проверки — по нему видно, какие адреса решают
    // начало сессии; ждать стоит только их.
    final draft = sortBy((_) => false);
    final head = <_ParsedVless>[
      if (preferred != null) preferred,
      ...draft.take(_maxSessionAlternates + 1),
    ];
    final closedKeys = await _unreachableEndpoints(profiles, head);
    bool isClosed(_ParsedVless p) => closedKeys.contains(_endpointKey(p));
    final sorted = closedKeys.isEmpty ? draft : sortBy(isClosed);

    if (chosenManually && preferred != null) {
      if (!isDead(preferred) && !isClosed(preferred)) {
        return [preferred, ...sorted.where((p) => !identical(p, preferred))];
      }
      revisit = preferred;
      unawaited(AppLogService.instance.log(
          isClosed(preferred)
              ? 'Выбранная локация "${preferred.remark}" не открывается из '
                  'этой сети — подключаюсь к доступной, а выбранная остаётся '
                  'в сессии второй: ответит — переключусь на неё.'
              : 'Выбранная локация "${preferred.remark}" недавно перестала '
                  'отвечать — подключаюсь к живой. Как только она снова '
                  'ответит, подключение опять пойдёт в неё.',
          level: AppLogLevel.warning));
      return withRevisit(sorted);
    }

    if (latency.isEmpty) {
      // Замеров ещё нет — врать про «самую быструю» нечем: начинаем с
      // последней локации, на которой были (если она не замолчала и
      // открывается из этой сети).
      if (preferred != null && !isDead(preferred) && !isClosed(preferred)) {
        return [preferred, ...sorted.where((p) => !identical(p, preferred))];
      }
      return sorted;
    }
    final auto = preferCleanHead(sorted);
    unawaited(AppLogService.instance.log(
        'Локация не выбрана вручную — подключаемся к самой быстрой по '
        'последнему замеру: "${auto.first.remark}" (${rank(auto.first)} мс)'));
    return auto;
  }

  /// Порядок локаций, в котором подключение будет их перебирать — только для
  /// тестов: сам перебор требует живого ядра, а порядок проверяется отдельно.
  @visibleForTesting
  Future<List<String>> debugOrderProfilesForConnect(
      String connectionString, String? preferredHostName) async {
    final profiles = _parseSubscriptionBody(connectionString);
    final ordered =
        await _orderProfilesForConnect(profiles, preferredHostName);
    return ordered.map((p) => p.remark).toList(growable: false);
  }

  /// Фиксирует поднятую сессию как рабочее подключение: имя локации, порядок
  /// outbound'ов, запуск замерщика задержки и сохранение маршрута на диск.
  ///
  /// Вынесено отдельно, потому что вызывается из двух мест: сразу после
  /// подъёма интерфейса (когда проверка связи уходит в фон) и после успешной
  /// проверки (когда группы-селектора нет и проверять приходится синхронно).
  void _commitConnectedSession({
    required String connectedName,
    required bool proxyOnly,
    required List<_ParsedVless> sessionOrder,
    required String connectionString,
    required String? preferredHostName,
  }) {
    connectedServerName.value = connectedName;
    localProxyAddress.value =
        proxyOnly ? '127.0.0.1:$_proxyPort (SOCKS5 и HTTP)' : null;

    _sessionOutboundOrder = sessionOrder;
    _sessionOutboundRemarks =
        sessionOrder.map((e) => e.remark).toList(growable: false);
    // Порядок outbound'ов известен только здесь: тикер, запущенный событием
    // "connected" чуть раньше, не мог знать, есть ли группа.
    _restartLatencyProbe(true, newSession: true);
    _lastConnectionString = connectionString;
    _lastPreferredHostName = preferredHostName;
    _persistSessionRoute();
    _userInitiatedDisconnect = false;
    killSwitchBlocking.value = false;
    _autoReconnectAttempt = 0;
    _sessionEstablished = true;
    // Сбои ядра на пути к этой сессии (занятый порт на первой попытке и т.п.)
    // к её будущему обрыву отношения не имеют.
    _lastCoreCrashAt = null;
    _sessionGeneration++;
  }

  /// Проверяет связь уже после того, как приложение сказало «Подключено», и
  /// молча уводит туннель с молчащей локации на соседнюю.
  ///
  /// Туннель при этом не рвётся: все локации подписки лежат в той же сессии
  /// отдельными outbound'ами, и переключение — это один вызов к ядру, доли
  /// секунды. Пользователь видит только, как меняется название страны.
  Future<void> _verifyAndHealInBackground({
    required List<_ParsedVless> sessionOrder,
    required bool proxyOnly,
    required String? preferredHostName,
  }) async {
    // Задача переживает собственную сессию: она спит секундами, а пользователь
    // за это время успевает отключиться и подключиться заново. Запоминаем, в
    // какой сессии запустились, и на каждом шаге сверяемся — иначе проснувшаяся
    // задача уводила бы уже новую сессию на локацию из старого списка.
    final generation = _sessionGeneration;
    bool stillOurs() =>
        _sessionGeneration == generation &&
        isConnected &&
        !_userInitiatedDisconnect;

    if (!stillOurs()) return;

    // Даём туннелю встать. Событие «интерфейс поднят» приходит раньше, чем
    // ядро дотянуло маршруты и резолвер: запрос в эту же секунду не проходит
    // даже через совершенно живой сервер. Именно на этом проверка и обожглась —
    // она объявляла хорошую локацию молчащей и уводила сессию на соседнюю, а
    // там могла оказаться мёртвая. Со стороны это выглядело так: «Подключено»,
    // интернета нет, помогает только выключить и включить заново.
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!stillOurs()) return;

    // Одна проба, а не две: вторая раньше страховала от ложной тревоги на
    // ещё не прогретом туннеле, но теперь за пробой идёт не слепое
    // переключение, а замер — и если исходная локация на нём ответит, она и
    // останется. Лишняя проба только добавляла пять секунд без интернета
    // перед переходом на живой сервер.
    if (await _verifyInternetReachable(
        proxyOnly: proxyOnly, timeout: const Duration(seconds: 4))) {
      return;
    }

    // Исходная локация молчит. Раньше здесь по очереди переключались на
    // трёх соседей вслепую — не зная, живы ли они, — и на каждом ждали ответа.
    // Человек в это время сидел на мёртвых серверах, а со стороны это и было
    // «переключается на сервера, которые не работают». Теперь сначала один
    // замер всех локаций сессии, потом сразу на самую быструю из ответивших.
    if (!stillOurs() || _latencyProbeRunning) return;
    unawaited(AppLogService.instance.log(
        'Связь через "${connectedServerName.value}" не подтвердилась — '
        'меряю локации сессии и перехожу на живую',
        level: AppLogLevel.warning));
    _latencyProbeRunning = true;
    Map<String, int> measured;
    try {
      measured = await measureLatenciesThroughTunnel(
          timeout: const Duration(seconds: 12));
    } finally {
      _latencyProbeRunning = false;
    }
    if (!stillOurs()) return;
    if (measured.isNotEmpty) {
      _noteSessionAnswered();
      latencyByRemark.value = {...latencyByRemark.value, ...measured};
      _latencyAt = DateTime.now();
    }
    if (measured.isEmpty) {
      await _handleWholeSessionSilent();
      return;
    }
    await _recoverIfActiveOutboundIsDead(measured, immediate: true);
  }

  /// Настоящая проверка одной локации подписки: поднимает временную сессию
  /// sing-box в proxy-режиме (не запрашивает VPN-разрешение, не трогает
  /// системный TUN) с конфигом именно этой локации, делает через неё
  /// реальный HTTP-запрос и сразу гасит сессию. Единственный способ
  /// достоверно отличить рабочий VLESS/Reality-сервер от узла с выключенным
  /// инбаундом: обычный TCP/TLS-пинг этого показать не может (см.
  /// `_measureLivePing` в servers_screen.dart).
  ///
  /// Использует тот же единственный нативный клиент, что и боевое
  /// подключение, поэтому никогда не запускается, пока туннель поднят или
  /// поднимается (проверка isConnected/isBusy ниже — последний рубеж, сам
  /// вызывающий код в servers_screen.dart тоже это контролирует).
  ///
  /// На время тестовой сессии временно отписываемся от serviceStateStream,
  /// trafficStatsStream и faultStream и подписываемся заново уже после её
  /// гашения: иначе служебные события проверки долетели бы до публичных
  /// status/lastError, и пользователь на секунду увидел бы, что VPN сам
  /// подключился или отключился.
  Future<RealCheckResult> realCheckProfile(
      String connectionString, String hostName) async {
    // Тот же единственный владелец нативного клиента, что и у подключения, —
    // см. [_nativeOwner]. Берём его до первого await.
    if (isConnected || isBusy || _nativeOwner != null || _connectInProgress) {
      return const RealCheckResult(
          ok: false,
          error: 'Сейчас активен другой туннель или уже идёт проверка.');
    }
    _nativeOwner = 'probe';
    _probeCancelRequested = false;
    try {
      return await _realCheckProfileOwned(connectionString, hostName);
    } finally {
      await _stopXray(owner: 'probe');
      if (_nativeOwner == 'probe') _nativeOwner = null;
      _probeCancelRequested = false;
    }
  }

  Future<RealCheckResult> _realCheckProfileOwned(
      String connectionString, String hostName) async {
    await _ensureInitialized();

    _ParsedVless? profile;
    try {
      final profiles = await _loadProfiles(connectionString);
      profile = _matchProfile(profiles, hostName);
    } catch (e) {
      return RealCheckResult(ok: false, error: 'Подписка не распознана: $e');
    }
    if (profile == null) {
      return const RealCheckResult(
          ok: false, error: 'Локация не найдена в подписке.');
    }
    // Транспорт, которого ядро не знает, отсекаем здесь: иначе проверка
    // упиралась бы в отказ ядра на этапе разбора конфига и сообщала
    // «конфигурация отклонена» вместо внятной причины.
    if (!await _isProfileSupported(profile)) {
      return RealCheckResult(
        ok: false,
        error: 'Транспорт ${profile.transportType ?? "?"} не поддерживается '
            'установленным ядром',
      );
    }

    // proxyOnly обязательно true: только он добавляет в конфиг локальный
    // inbound на 127.0.0.1:$_proxyPort, без которого
    // _verifyInternetReachable(proxyOnly: true) стучался бы в порт, который
    // никто не слушает, и проверка проваливалась бы даже для рабочего сервера.
    //
    // Mux здесь выключен намеренно. Он окупается, когда через одно
    // VLESS/Reality-соединение идёт много запросов подряд; здесь же ровно один
    // HEAD-запрос на только что поднятой и сразу гасимой сессии — Mux добавит
    // лишнее рукопожатие и целый RTT, ничего не дав взамен. На боевое
    // подключение это не влияет: там значение берётся из LocalPrefs.
    final xrayPrep = await _prepareXray([profile], owner: 'probe');
    if (xrayPrep.failed) {
      return const RealCheckResult(ok: false, error: 'Xray не запустился');
    }
    final config = _buildSingBoxConfig(
      profile,
      dnsProtection: false,
      blockAds: false,
      dpiBypass: false,
      selectedPackages: const [],
      proxyOnly: true,
      muxEnabled: false,
      // Число из этой проверки попадает на карточку локации рядом с числом,
      // полученным через живой туннель. Считаться они обязаны одинаково,
      // иначе один и тот же сервер показывал бы 60 мс при включённом VPN и
      // 300 мс при выключенном.
      unifiedDelaySupported: await _fastPingEnabled(),
      // Без этого форк ядра на время проверки запускает свой мониторинг по
      // умолчанию: те же локации через www.gstatic.com и запросы их IP к
      // сторонним сервисам — параллельно с нашим замером. На девяноста
      // локациях это вдвое-втрое растягивало проверку и завышало числа.
      monitoringOptionsSupported: await _coreSupportsMonitoringOptions(),
      multiDnsSupported: await _coreSupportsMultiDns(),
      xray: xrayPrep.plan,
    );

    if (_probeCancelRequested) {
      return const RealCheckResult(
          ok: false, error: 'Проверка отменена — пользователь подключается');
    }
    _probeInProgress = true;
    await _stateSub?.cancel();
    await _statsSub?.cancel();
    await _faultSub?.cancel();
    await _coreLogSub?.cancel();
    _stateSub = null;
    _statsSub = null;
    _faultSub = null;
    _coreLogSub = null;

    // Секундомер стартует только после того, как сессия реально поднята, прямо
    // перед единственным запросом-пробником. Запущенный раньше, он включал бы
    // в замер холодный старт ядра для этой временной сессии — валидацию
    // конфига, VLESS/Reality-рукопожатие, ожидание serviceStateStream: стабильно
    // сотни миллисекунд, а под нагрузкой и больше секунды сверх настоящей
    // сетевой задержки.
    try {
      try {
        await _client.checkConfig(config);
      } catch (e) {
        return RealCheckResult(
            ok: false, error: 'Конфигурация отклонена ядром: $e');
      }

      bool upped = false;
      final upCompleter = Completer<void>();
      final probeSub = _client.serviceStateStream.listen((state) {
        if (!upCompleter.isCompleted &&
            _mapServiceState(state) == TunnelConnState.connected) {
          upCompleter.complete();
        }
      });

      try {
        await _awaitCoreFullyStopped();
        await _client.connect(SessionOptions(
          config: config,
          networkMode: NetworkMode.proxy,
          notification: const NotificationConfig(
            title: 'Проверка сервера VPNOnline',
            showTrafficStats: false,
            showStopButton: false,
          ),
        ));
      } catch (e) {
        await probeSub.cancel();
        return RealCheckResult(
            ok: false, error: 'Ядро sing-box не запустилось: $e');
      }

      try {
        await upCompleter.future.timeout(const Duration(seconds: 8));
        upped = true;
      } on TimeoutException {
        upped = false;
      } finally {
        await probeSub.cancel();
      }

      if (!upped) {
        return const RealCheckResult(
            ok: false, error: 'Таймаут запуска ядра sing-box');
      }

      // Сначала выясняем, проходит ли трафик вообще: адреса перебираются, и
      // первый из них может стоить целого таймаута. Это не замер задержки —
      // время здесь не учитывается.
      final probe = await _reachableProbeUrl(proxyOnly: true);
      if (probe == null) {
        return const RealCheckResult(
            ok: false, error: 'VLESS-сервис не отвечает на запрос');
      }
      // Задержку спрашиваем у ядра: оно не включает в неё дозвон до сервера,
      // поэтому число сопоставимо с тем, что показывают другие клиенты. Свой
      // замер оставлен запасным — он честный, но завышенный на рукопожатие.
      final first = await _measureGroupDelayMs();
      final second = await _measureGroupDelayMs();
      int? best;
      for (final value in [first, second]) {
        if (value == null) continue;
        if (best == null || value < best) best = value;
      }
      final latency = best ?? await _measureWarmDelayMs(probe);
      return RealCheckResult(ok: true, latencyMs: latency);
    } finally {
      // Гасим собственную сессию только если ядро всё ещё наше. Если
      // подключение забрало владение, не дождавшись нас, то сессия сейчас уже
      // его — и disconnect здесь оборвал бы пользователю туннель сразу после
      // того, как он поднялся.
      if (_nativeOwner == 'probe') {
        try {
          await _disconnectNative();
        } catch (_) {}
        // Та же пауза, что и в _settleAfterDisconnect() ниже — даём
        // нативному сервису реально освободиться, прежде чем следующая
        // проверка или обычное подключение попробуют стартовать заново.
        await Future.delayed(const Duration(milliseconds: 350));
      }
      // Восстанавливаем обычные подписки на события основного клиента —
      // ровно как делает _ensureInitialized() при первом запуске.
      // Через ??=: подключение могло восстановить их раньше нас, забрав
      // владение. Переприсвоение поверх живой подписки оставило бы вторую
      // висеть и удваивало каждое событие ядра.
      _ensureStateSubscriptions();
      _probeInProgress = false;
      _probeCancelRequested = false;
    }
  }

  /// Проверка сразу всех локаций подписки за один подъём ядра.
  ///
  /// Так это делает Hiddify и так это обязано работать здесь: одна временная
  /// сессия, в которой все серверы подписки лежат отдельными outbound'ами
  /// внутри группы `latency`, и один URLTest по всей группе. Ядро опрашивает
  /// участников параллельно и отдаёт по каждому честное время запроса через
  /// его собственный VLESS-канал.
  ///
  /// Чем это лучше прежнего обхода по одной локации ([realCheckProfile]):
  ///  * число — это задержка канала, а не время «поднять сессию, сходить
  ///    HTTP-запросом, погасить сессию». Именно оно и превращалось на экране в
  ///    «работает · 5006 мс» у полностью живого сервера;
  ///  * весь список проверяется за секунды, а не за «несколько секунд на
  ///    локацию», и ядро поднимается один раз, а не N;
  ///  * пока идёт проверка, нет промежутков между сессиями, в которые
  ///    следующая локация получала отказ «сейчас активен другой туннель».
  ///
  /// Ключи результата — remark'и из подписки. Сопоставление их с именами
  /// локаций на экране — забота вызывающего.
  ///
  /// [onResult] получает каждое число по ходу проверки (лучшее из уже
  /// измеренных для этой локации) — экран показывает его сразу.
  ///
  /// [recheckAll] — проверку попросил человек кнопкой: перепроверяются все
  /// серверы, в том числе те, что недавно не ответили и через Xray.
  Future<Map<String, RealCheckResult>> realCheckAllProfiles(
      String connectionString,
      {void Function(String remark, int delayMs)? onResult,
      bool recheckAll = false}) async {
    // Владельца берём первой строкой, до любого await: подготовка занимает
    // секунды, и всё это время клиент обязан считаться занятым.
    if (isConnected || isBusy || _nativeOwner != null || _connectInProgress) {
      return const <String, RealCheckResult>{};
    }
    _nativeOwner = 'probe';
    _probeCancelRequested = false;
    try {
      final results = await _realCheckAllProfilesOwned(connectionString,
          onResult: onResult, recheckAll: recheckAll);
      // Ответившие на проверку живы — снимаем с них отметку «не отвечает».
      // Раньше её снимал только замер внутри сессии, и локация, которую
      // проверка только что подтвердила, так и висела в списке красной.
      unawaited(_clearDeadMarks([
        for (final e in results.entries)
          if (e.value.ok) e.key,
      ]));
      return results;
    } finally {
      if (_nativeOwner == 'probe') _nativeOwner = null;
      _probeCancelRequested = false;
    }
  }

  Future<Map<String, RealCheckResult>> _realCheckAllProfilesOwned(
      String connectionString,
      {void Function(String remark, int delayMs)? onResult,
      bool recheckAll = false}) async {
    // Лучшее число по каждой локации за оба прохода — его и отдаём экрану.
    final shown = <String, int>{};
    void report(String remark, int delay) {
      final previous = shown[remark];
      if (previous != null && previous <= delay) return;
      shown[remark] = delay;
      onResult?.call(remark, delay);
    }

    await _ensureInitialized();

    List<_ParsedVless> profiles;
    try {
      profiles = await _loadProfiles(connectionString);
    } catch (e) {
      return const <String, RealCheckResult>{};
    }

    // Локация с транспортом, которого ядро не знает, отправила бы в отказ весь
    // конфиг целиком — отсеиваем её до сборки, но в результат кладём внятную
    // причину, а не «нет ответа».
    var usable = <_ParsedVless>[];
    final results = <String, RealCheckResult>{};
    for (final profile in profiles) {
      if (await _isProfileSupported(profile)) {
        usable.add(profile);
      } else if (profile.remark.isNotEmpty) {
        results[profile.remark] = RealCheckResult(
          ok: false,
          error: profile.requiresVlessEncryption
              ? 'Шифрование VLESS умеет только Xray, а его в этой сборке нет'
              : 'Транспорт ${profile.transportType ?? "?"} не поддерживается '
                  'установленным ядром',
        );
      }
    }
    if (usable.isEmpty) return results;

    // Серверы, которые sing-box не умеет, проверяются через Xray — так же,
    // как потом пойдёт к ним трафик.
    final xrayPrep = await _prepareXray(usable, owner: 'probe');
    if (xrayPrep.failed) {
      final kept = <_ParsedVless>[];
      for (final profile in usable) {
        if (await _singboxSupports(profile)) {
          kept.add(profile);
        } else if (profile.remark.isNotEmpty) {
          results[profile.remark] =
              const RealCheckResult(ok: false, error: 'Xray не запустился');
        }
      }
      usable = kept;
      if (usable.isEmpty) return results;
    }

    // Уровень debug — только ради одной строки ядра: «outbound out-3
    // unavailable: <причина>». Без неё в журнале было лишь «не ответил», и
    // понять, почему у нас молчит сервер, который в Happ работает, было
    // нечем. В журнал приложения debug-строки не попадают (coreLogSeverity),
    // причины разбираются отдельной подпиской ниже.
    final config = _withLogLevel(_buildSingBoxConfig(
      usable.first,
      dnsProtection: false,
      blockAds: false,
      dpiBypass: false,
      selectedPackages: const [],
      proxyOnly: true,
      muxEnabled: false,
      unifiedDelaySupported: await _fastPingEnabled(),
      // Без этого форк ядра на время проверки запускает свой мониторинг по
      // умолчанию: те же локации через www.gstatic.com и запросы их IP к
      // сторонним сервисам — параллельно с нашим замером. На девяноста
      // локациях это вдвое-втрое растягивало проверку и завышало числа.
      monitoringOptionsSupported: await _coreSupportsMonitoringOptions(),
      multiDnsSupported: await _coreSupportsMultiDns(),
      alternates: usable.skip(1).toList(),
      xray: xrayPrep.plan,
    ), 'debug');

    // Последняя проверка перед тем, как поднимать собственную сессию:
    // подготовка выше занимает секунды (чтение подписки, опрос ядра), и за это
    // время пользователь вполне мог нажать «Подключить». Поднять сессию сейчас
    // значило бы заставить его подключение досиживать таймаут — ровно то, от
    // чего мы и уходим.
    if (_probeCancelRequested) {
      await _stopXray(owner: 'probe');
      return results;
    }

    _probeInProgress = true;
    // Причина отказа по каждому участнику — первая, что назвало ядро.
    final reasons = <int, String>{};
    StreamSubscription<dynamic>? reasonSub;
    await _stateSub?.cancel();
    await _statsSub?.cancel();
    await _faultSub?.cancel();
    await _coreLogSub?.cancel();
    _stateSub = null;
    _statsSub = null;
    _faultSub = null;
    _coreLogSub = null;

    try {
      reasonSub = _client.coreLogStream.listen((entries) {
        if (entries is! List) return;
        for (final entry in entries) {
          final String message;
          try {
            message = '${entry.message}';
          } catch (_) {
            continue;
          }
          final match =
              _urlTestUnavailable.firstMatch(cleanCoreLogMessage(message));
          if (match == null) continue;
          final index = _indexOfOutboundTag(match.group(1)!);
          if (index != null) {
            reasons.putIfAbsent(index, () => match.group(2)!.trim());
          }
        }
      }, onError: (_) {});
      try {
        await _client.checkConfig(config);
      } catch (e) {
        for (final profile in usable) {
          if (profile.remark.isEmpty) continue;
          results[profile.remark] =
              RealCheckResult(ok: false, error: 'Конфигурация отклонена ядром: $e');
        }
        return results;
      }

      final upCompleter = Completer<void>();
      final probeSub = _client.serviceStateStream.listen((state) {
        if (!upCompleter.isCompleted &&
            _mapServiceState(state) == TunnelConnState.connected) {
          upCompleter.complete();
        }
      });
      var upped = false;
      try {
        await _awaitCoreFullyStopped();
        await _client.connect(SessionOptions(
          config: config,
          networkMode: NetworkMode.proxy,
          notification: const NotificationConfig(
            title: 'Проверка серверов VPNOnline',
            showTrafficStats: false,
            showStopButton: false,
          ),
        ));
        await upCompleter.future.timeout(const Duration(seconds: 10));
        upped = true;
      } catch (_) {
        upped = false;
      } finally {
        await probeSub.cancel();
      }

      if (!upped) {
        for (final profile in usable) {
          if (profile.remark.isEmpty) continue;
          results[profile.remark] = const RealCheckResult(
              ok: false, error: 'Ядро sing-box не запустилось');
        }
        return results;
      }

      // Один прогон, но с полным окном. Раньше их было два подряд ради
      // минимума, и проверка всей подписки растягивалась на минуту — «долго
      // прям грузятся». Точность здесь важнее сотой доли: главное, что
      // показывает эта проверка, — работает локация или нет, а число по
      // текущей сессии всё равно уточняет живой замер через туннель.
      final order = usable.map((e) => e.remark).toList(growable: false);
      if (_probeCancelRequested) return results;
      final best = await _collectGroupDelays(order, onResult: report);
      // Пользователь нажал «Подключить» — второй проход не начинаем, отдаём
      // что успели измерить и освобождаем ядро.
      if (_probeCancelRequested) {
        for (final profile in usable) {
          if (profile.remark.isEmpty) continue;
          final delay = best[profile.remark];
          if (delay != null) {
            results[profile.remark] = RealCheckResult(ok: true, latencyMs: delay);
          }
        }
        return results;
      }

      // Второй проход по всем локациям, и берём из двух меньшее. Он делает
      // сразу две вещи.
      //
      // Первая — число становится честно ниже. Первый проход платит за
      // установку соединения до адреса проверки; второй идёт по прогретым и
      // показывает чистый круговой путь. Живой туннель давно так и считает
      // (минимум по окну замеров), а эта проверка оставалась с единственным
      // холодным замером — отсюда и разница с тем, что видно на экране после
      // подключения.
      //
      // Вторая — локация перестаёт умирать от одного промаха. Ядро проверяет
      // участников пачками, и узел, чья пачка не уложилась в окно, молчит
      // ровно так же, как настоящий труп.
      final second = await _collectGroupDelays(order, onResult: report);
      var lowered = 0;
      var revived = 0;
      for (final entry in second.entries) {
        final previous = best[entry.key];
        if (previous == null) {
          revived++;
        } else if (entry.value >= previous) {
          continue;
        } else {
          lowered++;
        }
        best[entry.key] = entry.value;
      }
      unawaited(AppLogService.instance.log(
          'Проверка всех локаций: второй проход уточнил $lowered '
          'и оживил $revived из ${order.length}'));

      // Не ответившие через sing-box — ещё раз через Xray (если он есть):
      // ответившие дальше подключаются через него.
      final viaXray = await _discoverViaXray([
        for (final p in usable)
          if (best[p.remark] == null &&
              !(xrayPrep.plan?.ports.containsKey(p) ?? false))
            p,
      ], recheckAll: recheckAll, onResult: report);
      for (final entry in viaXray.entries) {
        best[entry.key.remark] = entry.value;
      }

      for (var i = 0; i < usable.length; i++) {
        final profile = usable[i];
        if (profile.remark.isEmpty) continue;
        final delay = best[profile.remark];
        final reason = reasons[i];
        results[profile.remark] = delay != null
            ? RealCheckResult(ok: true, latencyMs: delay)
            : RealCheckResult(
                ok: false,
                error: reason == null
                    ? 'не ответил на две проверки подряд'
                    : 'не ответил: ${_shortReason(reason)}');
      }
      unawaited(_saveLatencySnapshot({
        for (final entry in results.entries)
          if (entry.value.ok && (entry.value.latencyMs ?? 0) > 0)
            entry.key: entry.value.latencyMs!,
      }));
      unawaited(AppLogService.instance.log(
          'Проверка всех локаций: '
          '${results.entries.map((e) => '${e.key} — '
              '${e.value.ok ? '${e.value.latencyMs} мс' : e.value.error}').join('; ')}'));
      return results;
    } finally {
      await reasonSub?.cancel();
      // Гасим собственную сессию только если ядро всё ещё наше: подключение
      // могло забрать владение, не дождавшись нас, и тогда сессия сейчас его.
      // Без этой проверки проверка обрывала пользователю туннель сразу после
      // того, как он поднялся, — и приходилось нажимать «Подключить» второй
      // раз.
      if (_nativeOwner == 'probe') {
        try {
          await _disconnectNative();
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 350));
      }
      // Xray проверки гасим, только если его не забрало подключение.
      await _stopXray(owner: 'probe');
      // Через ??=: подключение могло восстановить их раньше нас, забрав
      // владение. Переприсвоение поверх живой подписки оставило бы вторую
      // висеть и удваивало каждое событие ядра.
      _ensureStateSubscriptions();
      _probeInProgress = false;
      _probeCancelRequested = false;
    }
  }

  /// Понятное объяснение отказа Android поднять VpnService.
  ///
  /// Нативное сообщение («Service failed to start») пользователю не говорит
  /// ничего, а причина почти всегда одна из трёх бытовых. Чаще всего это
  /// другой включённый VPN: Android отдаёт туннель только одному приложению.
  static String _vpnServiceStartFailureHint(Object error) {
    return 'Android не дал поднять VPN. Обычно причина одна из трёх:\n'
        '• включён другой VPN (Hiddify, v2rayNG и т. п.) — Android отдаёт '
        'туннель только одному приложению, выключите второй;\n'
        '• приложению не выдано разрешение на VPN — откройте его и разрешите;\n'
        '• система усыпила приложение — откройте его и нажмите «Подключить» '
        'ещё раз.\n'
        'Серверы здесь ни при чём: до них дело не дошло.';
  }

  /// То же для компьютера. Там ядро — отдельная программа sing-box.exe, и
  /// подсказки про Android (разрешение на VPN, «система усыпила») к нему не
  /// относятся. Клиент на Windows видел именно их, а настоящий ответ ядра,
  /// который лежит в сообщении отказа, терялся.
  @visibleForTesting
  static String desktopStartFailureHint(PlatformException error) =>
      _desktopStartFailureHint(error);

  static String _desktopStartFailureHint(PlatformException error) {
    final reason = (error.message ?? '').trim();
    // Адаптер не поднялся и за минуту — дело в самой Windows, а не в
    // настройках: так бывает с зависшими адаптерами прошлых VPN и с
    // драйверами вроде WinDivert (zapret), которые остаются после выключения.
    final slowAdapter = reason.contains('take too much time');
    return 'VPN не запустился на компьютере.\n'
        '${reason.isEmpty ? '' : 'Ответ ядра: $reason\n'}'
        '${slowAdapter ? 'Windows не даёт поднять сетевой адаптер VPN — даже '
            'в упрощённом режиме. Обычно мешают zapret и другие VPN: '
            'проверьте, что их служба не запускается сама вместе с Windows '
            '(Win+R → services.msc → zapret, winws, WinDivert — тип запуска '
            '«Вручную»), перезагрузите компьютер и подключитесь снова. Пока '
            'это не решено, работает «Режим прокси» в настройках: без '
            'адаптера, но браузер и Telegram нужно направить на '
            '127.0.0.1:2080.\n' : ''}'
        'Обычно причина одна из трёх:\n'
        '• включён другой VPN (Hiddify, v2rayN, Happ и т. п.) — закройте его '
        'полностью (значок у часов → «Выход»): два VPN на одном компьютере '
        'мешают друг другу и могут оставить его без интернета;\n'
        '• приложение запущено не от имени администратора;\n'
        '• антивирус блокирует sing-box.exe или wintun.dll — добавьте папку '
        'приложения в исключения.\n'
        'Серверы здесь ни при чём: до них дело не дошло.';
  }

  /// Останавливает текущую сессию и ждёт, пока сервис реально перейдёт в
  /// disconnected (не дольше 1.5 сек), прежде чем возвращать управление.
  /// Остановка VpnService на Android асинхронна: если следующая попытка
  /// подключения стартует раньше, чем ОС освободила предыдущую сессию,
  /// нативный старт падает с PlatformException(CONNECT_FAILED) даже при
  /// полностью рабочем конфиге. Небольшая пауза после подтверждённого
  /// disconnected — запас на то, что событие плагина не всегда означает
  /// полное освобождение системных ресурсов (TUN, foreground-уведомление).
  Future<void> _settleAfterDisconnect() async {
    try {
      await _disconnectNative();
    } catch (_) {}
    if (status.value?.state != TunnelConnState.disconnected) {
      final completer = Completer<void>();
      VoidCallback? listener;
      final timer = Timer(const Duration(milliseconds: 1500), () {
        if (!completer.isCompleted) completer.complete();
      });
      listener = () {
        if (status.value?.state == TunnelConnState.disconnected &&
            !completer.isCompleted) {
          completer.complete();
        }
      };
      status.addListener(listener);
      try {
        await completer.future;
      } finally {
        timer.cancel();
        status.removeListener(listener);
      }
    }
    await Future.delayed(const Duration(milliseconds: 350));
  }

  static const _proxyPort = 2080;

  /// Порт, на котором ядро на Android поднимает свой служебный сервер команд
  /// (значение по умолчанию в плагине, SingboxEngine.serverPort).
  static const _commandServerPort = 10086;

  /// Перед любым стартом ядра прошлая сессия должна умереть целиком.
  ///
  /// Плагин останавливает сервис в фоне: шлёт «остановлено», закрывает
  /// сервер команд и только потом гасит сам сервис Android. Если новый старт
  /// приходит в эту щель, сервис перезаписывает ссылку на старое ядро новым и
  /// останавливает уже новое — а старое остаётся жить без VPN-интерфейса,
  /// держит служебный порт и отвечает «работаю». Отсюда сразу две беды:
  /// «address already in use» на каждом следующем подключении и «Подключено»
  /// на экране без значка VPN в шторке.
  ///
  /// Поэтому ждём по порядку: плагин сказал «остановлено» → порт свободен →
  /// короткая пауза, чтобы Android добил сам сервис.
  Future<bool> _awaitCoreFullyStopped() async {
    final started = DateTime.now();
    var waited = false;
    var asked = false;
    while (true) {
      dynamic raw;
      try {
        raw = await _getServiceStateNative();
      } catch (_) {
        break; // нативная сторона не ответила — дальше решит проверка порта
      }
      if (_mapServiceState(raw) == TunnelConnState.disconnected) break;
      if (DateTime.now().difference(started) >= const Duration(seconds: 5)) {
        break;
      }
      // Мы ничего не запускали, а плагин говорит «работает» — это хвост
      // прошлой сессии. Просим его остановиться (один раз) и ждём.
      if (!asked) {
        asked = true;
        try {
          await _disconnectNative();
        } catch (_) {}
      }
      waited = true;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    // Плагин сказал «остановлено» — но сам сервис Android может быть ещё жив
    // (плагин сообщает раньше, чем сервис уничтожен). Старт в эту щель и
    // теряет старое ядро. Ждём, пока сервиса не станет.
    final serviceStarted = DateTime.now();
    while (await coreServiceAliveProbe() == true) {
      waited = true;
      if (DateTime.now().difference(serviceStarted) >=
          const Duration(seconds: 5)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    final portStarted = DateTime.now();
    final portFree = await waitCommandPortFree();
    if (DateTime.now().difference(portStarted) >
        const Duration(milliseconds: 150)) {
      waited = true;
    }
    if (waited) {
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }
    if (!portFree) _corePortStuck = true;
    return portFree;
  }

  /// Есть ли у приложения разрешение на VPN — без системного диалога.
  /// null — спросить не удалось.
  @visibleForTesting
  Future<bool?> Function() vpnPermissionProbe = _askVpnPermission;

  static Future<bool?> _askVpnPermission() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _nativeStatsChannel
          .invokeMethod<bool>('hasVpnPermission')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  /// Жив ли сервис ядра плагина в Android. null — спросить не удалось.
  @visibleForTesting
  Future<bool?> Function() coreServiceAliveProbe = _askCoreServiceAlive;

  static Future<bool?> _askCoreServiceAlive() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _nativeStatsChannel
          .invokeMethod<bool>('isCoreServiceAlive')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  /// Перезапускает приложение, если в его процессе застряло ядро прошлой
  /// сессии: порт занят, а сервиса, которому он мог бы принадлежать, нет.
  /// Остановить такое ядро изнутри нечем — оно умирает только вместе с
  /// процессом. После перезапуска подключение продолжится само
  /// (PrefKeys.connectAfterRestartAt). Не чаще раза в десять минут — чтобы
  /// никакая неожиданность не превратилась в бесконечный цикл перезапусков.
  Future<bool> _restartIfCoreStuck() async {
    if (!Platform.isAndroid) return false;
    if (await coreServiceAliveProbe() != false) return false;
    final prefs = LocalPrefs.instance;
    final last = await prefs.getInt(PrefKeys.coreRestartAt, fallback: 0);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - last < const Duration(minutes: 10).inMilliseconds) return false;
    await prefs.setInt(PrefKeys.coreRestartAt, now);
    await prefs.setInt(PrefKeys.connectAfterRestartAt, now);
    unawaited(AppLogService.instance.log(
        'Ядро прошлой сессии зависло в процессе приложения и держит служебный '
        'порт — перезапускаю приложение, подключение продолжится само',
        level: AppLogLevel.warning));
    try {
      await _nativeStatsChannel.invokeMethod<void>('restartApp');
      // Сообщение «закройте приложение сами» больше не нужно — закрываем мы.
      _corePortStuck = false;
      return true;
    } catch (_) {
      await prefs.setInt(PrefKeys.connectAfterRestartAt, 0);
      return false;
    }
  }

  /// Прошлое ядро так и не отпустило служебный порт — его не остановить
  /// ничем, кроме перезапуска приложения. Нужен, чтобы сказать об этом
  /// пользователю прямо, а не «не удалось подключиться».
  bool _corePortStuck = false;

  static const _corePortStuckMessage =
      'Ядро VPN от прошлой сессии зависло и не даёт запустить новое. '
      'Закройте приложение из списка недавних (смахните его) и откройте снова — '
      'после этого подключение заработает.';

  /// Ждёт, пока ядро прошлой сессии отпустит служебный порт.
  ///
  /// Плагин гасит старое ядро не сразу: событие «остановлено» приходит
  /// раньше, чем закрывается его сервер команд. Новое ядро, запущенное в эту
  /// щель, падает на старте с «listen tcp 127.0.0.1:10086: bind: address
  /// already in use», плагин отдаёт CONNECT_FAILED — и подключение
  /// срывалось, хотя сервер и ключ в полном порядке. Именно так выглядело
  /// «нажал подключить — ошибка, нажал ещё раз — заработало».
  ///
  /// Проверка прямая: пробуем занять порт сами и тут же отпускаем. Занять
  /// удалось — старое ядро ушло.
  @visibleForTesting
  static Future<bool> waitCommandPortFree({
    int port = _commandServerPort,
    Duration timeout = const Duration(seconds: 8),
    bool force = false,
  }) async {
    if (!force && !Platform.isAndroid) return true;
    final started = DateTime.now();
    var waited = false;
    while (true) {
      try {
        final socket =
            await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
        await socket.close();
        if (waited) {
          unawaited(AppLogService.instance.log(
              'Ядро прошлой сессии отпустило служебный порт через '
              '${DateTime.now().difference(started).inMilliseconds} мс — '
              'запускаю новое'));
        }
        return true;
      } on SocketException {
        waited = true;
        if (DateTime.now().difference(started) >= timeout) {
          unawaited(AppLogService.instance.log(
              'Ядро прошлой сессии не отпустило служебный порт за '
              '${timeout.inSeconds} с',
              level: AppLogLevel.warning));
          return false;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
  }

  /// Группа, по которой ядро меряет задержку. В маршрутизации не участвует.
  static const _latencyGroupTag = 'latency';

  /// Группа-outbound «свои серверы» — через неё уводим Google/Gemini/нейросети,
  /// потому что у наших серверов есть WARP (чистый выход, без капчи), а у чужих
  /// нод — нет. См. построение в _buildSingBoxConfig.
  static const _cleanAiTag = 'clean-ai';

  /// Домены, которым нужен чистый выход (на наш WARP-сервер): Google целиком
  /// (вход в аккаунт accounts.google.com и капча google.com/sorry тоже тут),
  /// нейросети и Discord — все они режут IP дата-центров. Список согласован
  /// с WARP-маршрутом на самих серверах (node_setup.sh).
  static const _cleanExitDomains = [
    'google.com', 'gstatic.com', 'googleapis.com', 'googleusercontent.com',
    'ggpht.com', 'withgoogle.com',
    'claude.ai', 'claude.com', 'anthropic.com',
    'openai.com', 'chatgpt.com', 'oaistatic.com', 'oaiusercontent.com',
    'perplexity.ai', 'x.ai', 'grok.com', 'copilot.microsoft.com',
    'discord.com', 'discordapp.com', 'discord.gg',
  ];

  /// Адрес проверки — тот же, что в настройках Hiddify. Обычный HTTP: лишнее
  /// TLS-рукопожатие поверх туннеля добавило бы к замеру целый круговой путь.
  static const _latencyTestUrl = 'http://cp.cloudflare.com/';

  /// Значение задержки, которым libbox помечает провалившуюся проверку
  /// outbound'а (0xFFFF). Всё, что не меньше, — не замер, а отказ.
  static const int _urlTestFailedDelayMs = 65535;

  /// Прячет в тексте конфига то, что даёт доступ к серверу: uuid ключа,
  /// публичный ключ и short id Reality. Всё остальное — адреса, порты,
  /// транспорт, флаги TLS — остаётся, иначе журнал бесполезен для разбора.
  // ── Xray ────────────────────────────────────────────────────────────────

  /// Xray сейчас запущен приложением.
  bool _xrayStarted = false;

  /// Для чего он запущен: `session` — боевое подключение, `probe` —
  /// «Реальная проверка». Проверка гасит только свой Xray: подключение,
  /// нажатое посреди неё, поднимает свой.
  String _xrayOwner = 'session';

  /// Поднимает Xray для серверов [session], которые sing-box не умеет.
  /// `plan` null — Xray не нужен (и погашен, если работал); `failed` — он
  /// нужен, но не поднялся: такие серверы вызывающий убирает из сессии.
  Future<({_XrayPlan? plan, bool failed})> _prepareXray(
      List<_ParsedVless> session,
      {String owner = 'session'}) async {
    final needed = <_ParsedVless>[];
    for (final p in session) {
      if (await _needsXray(p)) needed.add(p);
    }
    if (needed.isEmpty) {
      await _stopXray(owner: owner);
      return (plan: null, failed: false);
    }
    return _startXray(needed, owner: owner);
  }

  /// Запускает Xray ровно для [needed]: на каждый — свой SOCKS-вход.
  Future<({_XrayPlan? plan, bool failed})> _startXray(
      List<_ParsedVless> needed,
      {required String owner}) async {
    _xrayOwner = owner;
    final ports = Map<_ParsedVless, int>.identity();
    for (final p in needed) {
      ports[p] = await _freeLoopbackPort();
    }
    final random = math.Random.secure();
    String secret() =>
        List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'))
            .join();
    final plan = _XrayPlan(ports, secret(), secret());
    var ok = await _xray.start(_buildXrayConfig(needed, ports, plan.user, plan.pass));
    if (ok) ok = await _waitLoopbackPort(ports[needed.first]!);
    final output = await _xray.readLog();
    final names = needed.map((p) => p.remark.isEmpty ? p.host : p.remark).join(', ');
    if (!ok) {
      _xrayBroken = true;
      _xrayStarted = false;
      await _xray.stop();
      unawaited(AppLogService.instance.log(
          'Xray не запустился — серверы, которым он нужен, в этот раз '
          'пропущены: $names. Xray: ${_tailLines(output, 6)}',
          level: AppLogLevel.error));
      return (plan: null, failed: true);
    }
    _xrayStarted = true;
    _logXrayOutput(output);
    unawaited(AppLogService.instance.log(owner == 'probe'
        ? 'Проверяю через Xray: ${needed.length} — $names'
        : 'Через Xray: ${needed.length} — $names'));
    return (plan: plan, failed: false);
  }

  /// Серверы, которые через sing-box не ответили, — ещё раз, через Xray.
  ///
  /// Ядра разные, и бывает, что сервер принимает только одно из них: в Happ
  /// (ядро Xray) он работает, у нас через sing-box — нет, и по журналу не
  /// угадать почему. Вместо догадок — проверка: ответил через Xray —
  /// запоминаем, и дальше подключаем его через Xray. Возвращает задержку
  /// ответивших.
  Future<Map<_ParsedVless, int>> _discoverViaXray(
      List<_ParsedVless> failed,
      {bool recheckAll = false,
      void Function(String remark, int delayMs)? onResult}) async {
    final now = DateTime.now();
    _xrayFailedAt.removeWhere(
        (_, at) => now.difference(at) > const Duration(minutes: 30));
    // Пропуск недавно не ответивших — только для автоматической проверки.
    // По кнопке «Проверить» перепроверяется всё: человек хочет видеть
    // свежий ответ по каждому серверу, а не вчерашний отказ.
    final candidates = <_ParsedVless>[
      for (final p in failed)
        if (p.remark.isNotEmpty &&
            _xraySupports(p) &&
            (recheckAll ||
                !_xrayFailedAt.containsKey(LocationNames.normalize(p.remark))))
          p,
    ];
    if (candidates.isEmpty || _xrayBroken || _probeCancelRequested) {
      return const {};
    }
    if (!await _xray.available()) return const {};
    final started = await _startXray(candidates, owner: 'probe');
    final plan = started.plan;
    if (plan == null) return const {};
    final found = Map<_ParsedVless, int>.identity();
    final queue = [...candidates];
    Future<void> worker() async {
      while (queue.isNotEmpty && !_probeCancelRequested) {
        final p = queue.removeLast();
        final delay =
            await socksHttpDelay(plan.ports[p]!, plan.user, plan.pass);
        if (delay != null) {
          found[p] = delay;
          onResult?.call(p.remark, delay);
        }
      }
    }

    await Future.wait([for (var i = 0; i < 6; i++) worker()]);
    for (final p in candidates) {
      if (!found.containsKey(p)) {
        _xrayFailedAt[LocationNames.normalize(p.remark)] = DateTime.now();
      }
    }
    _logXrayOutput(await _xray.readLog());
    if (found.isNotEmpty) {
      await _markXrayPreferred(found.keys.map((p) => p.remark));
    }
    unawaited(AppLogService.instance.log(
        'Через Xray ответили ${found.length} из ${candidates.length} серверов, '
        'не ответивших через sing-box'
        '${found.isEmpty ? '' : ': ${found.entries.map((e) => '${e.key.remark} — ${e.value} мс').join('; ')} — дальше они подключаются через Xray'}',
        level: found.isEmpty ? AppLogLevel.info : AppLogLevel.warning));
    return found;
  }

  /// Задержка до адреса проверки через SOCKS-вход Xray: по одному
  /// соединению два HEAD-запроса подряд, в ответ — время второго (первый
  /// платит за рукопожатие с сервером, как и «быстрый пинг» у sing-box).
  /// null — сервер не ответил.
  @visibleForTesting
  static Future<int?> socksHttpDelay(int port, String user, String pass,
      {Duration timeout = const Duration(seconds: 8)}) async {
    Socket? socket;
    _SocketReader? reader;
    try {
      socket = await Socket.connect(InternetAddress.loopbackIPv4, port,
          timeout: timeout);
      // Ошибка записи (вход оборвал соединение) приходит не исключением из
      // add(), а в `done` — без обработчика она улетела бы мимо try/catch.
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      reader = _SocketReader(socket);
      Future<List<int>> read(int n) => reader!.read(n).timeout(timeout);
      socket.add([5, 1, 2]); // SOCKS5, один способ входа — логин/пароль
      final method = await read(2);
      if (method[0] != 5 || method[1] != 2) return null;
      final u = utf8.encode(user);
      final p = utf8.encode(pass);
      socket.add([1, u.length, ...u, p.length, ...p]);
      if ((await read(2))[1] != 0) return null;
      final uri = Uri.parse(_latencyTestUrl);
      final host = utf8.encode(uri.host);
      final port80 = uri.hasPort ? uri.port : 80;
      socket.add(
          [5, 1, 0, 3, host.length, ...host, port80 >> 8, port80 & 0xff]);
      final reply = await read(4);
      if (reply[1] != 0) return null;
      final addressLength = switch (reply[3]) {
        1 => 4,
        4 => 16,
        _ => (await read(1))[0],
      };
      await read(addressLength + 2);
      final request = utf8.encode('HEAD ${uri.path.isEmpty ? '/' : uri.path} '
          'HTTP/1.1\r\nHost: ${uri.host}\r\nUser-Agent: VPNonLine\r\n'
          'Connection: keep-alive\r\n\r\n');
      int? last;
      for (var i = 0; i < 2; i++) {
        final watch = Stopwatch()..start();
        socket.add(request);
        if (!await reader.readHttpHead().timeout(timeout)) break;
        last = watch.elapsedMilliseconds;
      }
      return last;
    } catch (_) {
      return null;
    } finally {
      reader?.cancel();
      socket?.destroy();
    }
  }

  /// Приложение открыли поверх работающей сессии. Если та шла через Xray,
  /// нативная сторона помнит его конфиг: процесс жив — продолжаем его
  /// сторожить, упал — поднимаем снова.
  Future<void> _attachXray() async {
    if (_sessionUsesXray) return;
    final state = await _xray.ensureRunning();
    if (state == 'running' || state == 'restarted') {
      _xrayStarted = true;
      _sessionUsesXray = true;
    }
  }

  /// Гасит Xray. [owner] — гасить, только если он запущен для этого.
  Future<void> _stopXray({String? owner}) async {
    if (owner != null && owner != _xrayOwner) return;
    _sessionUsesXray = false;
    if (!_xrayStarted) return;
    _xrayStarted = false;
    await _xray.stop();
  }

  /// Сторож: Xray нужен сессии, а процесса нет — поднимаем с тем же конфигом.
  /// Заодно переносим в журнал приложения его предупреждения и ошибки.
  Future<void> _keepXrayAlive() async {
    if (!_sessionUsesXray) return;
    final state = await _xray.ensureRunning();
    if (state == 'restarted') {
      unawaited(AppLogService.instance.log(
          'Xray остановился — поднял его снова', level: AppLogLevel.warning));
    } else if (state == 'failed') {
      unawaited(AppLogService.instance.log(
          'Xray остановился и не поднимается — серверы через него не работают',
          level: AppLogLevel.error));
    }
    _logXrayOutput(await _xray.readLog());
  }

  /// В журнал приложения — только предупреждения и ошибки Xray, не больше
  /// двадцати строк за раз.
  void _logXrayOutput(String output) {
    if (output.isEmpty) return;
    // Одно и то же предупреждение Xray пишет на каждый сервер: на подписке
    // с полутора десятками gRPC-серверов журнал заполняли восемнадцать
    // одинаковых строк «gRPC transport is deprecated». Пишем одну и число.
    final counts = <String, int>{};
    for (final raw in output.split('\n')) {
      final l = raw.trim().replaceFirst(_xrayLogTime, '');
      if (!(l.contains('[Warning]') ||
          l.contains('[Error]') ||
          l.toLowerCase().contains('failed'))) {
        continue;
      }
      counts[l] = (counts[l] ?? 0) + 1;
    }
    final lines = counts.entries
        .take(20)
        .map((e) => (
              message: e.value > 1 ? 'Xray: ${e.key} (×${e.value})' : 'Xray: ${e.key}',
              level: AppLogLevel.warning,
            ))
        .toList();
    if (lines.isNotEmpty) unawaited(AppLogService.instance.logBatch(lines));
  }

  static final _xrayLogTime =
      RegExp(r'^\d{4}/\d\d/\d\d \d\d:\d\d:\d\d(\.\d+)?\s*');

  static String _tailLines(String text, int count) {
    final lines = text
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    return lines.skip(math.max(0, lines.length - count)).join(' | ');
  }

  static Future<int> _freeLoopbackPort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  /// Ждёт, пока Xray начнёт слушать порт: sing-box не должен ходить в него
  /// раньше.
  static Future<bool> _waitLoopbackPort(int port,
      {Duration timeout = const Duration(seconds: 3)}) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      try {
        final socket = await Socket.connect(InternetAddress.loopbackIPv4, port,
            timeout: const Duration(milliseconds: 300));
        socket.destroy();
        return true;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
    return false;
  }

  /// Outbound Xray для сервера из ссылки — ровно то, что собрал бы из той же
  /// ссылки сам Xray (Happ): поля один в один из параметров ссылки.
  static Map<String, dynamic> _xrayOutbound(_ParsedVless p, String tag) {
    final transport = p.transportType ?? 'tcp';
    final host = p.transportHost?.trim() ?? '';
    final path = p.transportPath ?? '';
    final stream = <String, dynamic>{
      'network': transport,
      'security': p.security,
    };
    switch (transport) {
      case 'ws':
        stream['wsSettings'] = {
          'path': path.isEmpty ? '/' : path,
          if (host.isNotEmpty) 'host': host,
        };
      case 'grpc':
        stream['grpcSettings'] = {
          'serviceName': path,
          if ((p.xhttpMode ?? '').toLowerCase() == 'multi') 'multiMode': true,
          if ((p.grpcAuthority ?? '').isNotEmpty) 'authority': p.grpcAuthority,
        };
      case 'xhttp':
        stream['xhttpSettings'] = {
          'path': path.isEmpty ? '/' : path,
          if (host.isNotEmpty) 'host': host,
          'mode': (p.xhttpMode ?? '').isEmpty ? 'auto' : p.xhttpMode,
          if (p.xhttpExtra != null) 'extra': p.xhttpExtra,
        };
      case 'httpupgrade':
        stream['httpupgradeSettings'] = {
          'path': path.isEmpty ? '/' : path,
          if (host.isNotEmpty) 'host': host,
        };
    }
    if (p.security == 'reality') {
      stream['realitySettings'] = {
        'serverName': p.sni ?? '',
        'fingerprint': (p.fp ?? '').isEmpty ? 'chrome' : p.fp,
        'publicKey': p.pbk ?? '',
        'shortId': p.sid ?? '',
        if ((p.spx ?? '').isNotEmpty) 'spiderX': p.spx,
        if ((p.pqv ?? '').isNotEmpty) 'mldsa65Verify': p.pqv,
      };
    } else if (p.security == 'tls') {
      stream['tlsSettings'] = {
        'serverName': p.sni ?? p.host,
        if ((p.fp ?? '').isNotEmpty) 'fingerprint': p.fp,
        if ((p.alpn ?? '').isNotEmpty)
          'alpn': p.alpn!.split(',').map((e) => e.trim()).toList(),
        if (p.allowInsecure) 'allowInsecure': true,
      };
    }

    final Map<String, dynamic> settings;
    switch (p.protocol) {
      case 'trojan':
        settings = {
          'servers': [
            {'address': p.host, 'port': p.port, 'password': p.password ?? ''},
          ],
        };
      case 'vmess':
        settings = {
          'vnext': [
            {
              'address': p.host,
              'port': p.port,
              'users': [
                {'id': p.uuid, 'security': p.vmessSecurity ?? 'auto'},
              ],
            },
          ],
        };
      default:
        settings = {
          'vnext': [
            {
              'address': p.host,
              'port': p.port,
              'users': [
                {
                  'id': p.uuid,
                  'encryption': (p.vlessEncryption ?? '').trim().isEmpty
                      ? 'none'
                      : p.vlessEncryption!.trim(),
                  if ((p.flow ?? '').isNotEmpty) 'flow': p.flow,
                },
              ],
            },
          ],
        };
    }
    return {
      'tag': tag,
      'protocol': p.protocol,
      'settings': settings,
      'streamSettings': stream,
    };
  }

  /// Конфиг Xray: на каждый сервер — свой SOCKS-вход на 127.0.0.1 с паролем
  /// (чтобы этим входом не пользовались другие приложения телефона) и
  /// правило «этот вход — в этот сервер».
  static String _buildXrayConfig(List<_ParsedVless> profiles,
      Map<_ParsedVless, int> ports, String user, String pass) {
    final inbounds = <Map<String, dynamic>>[];
    final outbounds = <Map<String, dynamic>>[];
    final rules = <Map<String, dynamic>>[];
    for (var i = 0; i < profiles.length; i++) {
      final port = ports[profiles[i]];
      if (port == null) continue;
      inbounds.add({
        'tag': 'in-$i',
        'listen': '127.0.0.1',
        'port': port,
        'protocol': 'socks',
        'settings': {
          'auth': 'password',
          'accounts': [
            {'user': user, 'pass': pass},
          ],
          'udp': true,
          'ip': '127.0.0.1',
        },
      });
      outbounds.add(_xrayOutbound(profiles[i], 'out-$i'));
      rules.add({
        'type': 'field',
        'inboundTag': ['in-$i'],
        'outboundTag': 'out-$i',
      });
    }
    outbounds.add({'tag': 'block', 'protocol': 'blackhole'});
    return jsonEncode({
      'log': {'loglevel': 'warning'},
      'inbounds': inbounds,
      'outbounds': outbounds,
      'routing': {'rules': rules},
    });
  }

  @visibleForTesting
  static String debugBuildXrayConfig(List<String> links) {
    final profiles = [
      for (final link in links) _ParsedVless.tryParseAny(link)!,
    ];
    final ports = Map<_ParsedVless, int>.identity();
    for (var i = 0; i < profiles.length; i++) {
      ports[profiles[i]] = 30000 + i;
    }
    return _buildXrayConfig(profiles, ports, 'u', 'p');
  }

  static String _maskSecrets(String config) {
    var masked = config;
    for (final field in [
      'uuid',
      'public_key',
      'short_id',
      'password',
      'username',
    ]) {
      masked = masked.replaceAllMapped(
        RegExp('"$field"\\s*:\\s*"([^"]*)"'),
        (m) {
          final value = m.group(1) ?? '';
          final tail = value.length > 4 ? value.substring(value.length - 4) : '';
          return '"$field":"…$tail"';
        },
      );
    }
    return masked;
  }

  /// Блок `transport` для XHTTP.
  ///
  /// Схема повторяет hiddify-sing-box (`option.V2RayXHTTPOptions`), а он, в
  /// свою очередь, повторяет Xray: поля идут в camelCase (`xPaddingBytes`,
  /// `scMaxEachPostBytes`, `downloadSettings`), а не в snake_case, как в
  /// остальном конфиге sing-box. Значения из параметра `extra` ссылки
  /// переносятся как есть — ядро само отбросит то, чего не знает; host и path
  /// берутся из ссылки, только если в extra их нет.
  static Map<String, dynamic> _buildXhttpTransport(_ParsedVless p) {
    final transport = <String, dynamic>{'type': 'xhttp'};
    final extra = p.xhttpExtra;
    if (extra != null) {
      for (final entry in extra.entries) {
        if (entry.key == 'downloadSettings' || entry.value == null) continue;
        transport[entry.key] = entry.value;
      }
    }

    // Режимов у XHTTP четыре: auto, packet-up, stream-up, stream-one. Поле
    // обязательное — без него ядро отвергает конфиг ("xhttp: mode is not
    // set"), поэтому при отсутствии в ссылке ставим auto, как это делает
    // Hiddify (ray2sing: getOneOfN(decoded, "auto", "mode")).
    final mode = (p.xhttpMode ?? (extra?['mode'] as String?) ?? '').trim();
    transport['mode'] = mode.isNotEmpty ? mode : 'auto';

    final host = (transport['host'] as String?)?.trim() ?? '';
    if (host.isEmpty) {
      if (p.transportHost != null && p.transportHost!.isNotEmpty) {
        transport['host'] = p.transportHost;
      } else {
        transport.remove('host');
      }
    }

    final path = (transport['path'] as String?)?.trim() ?? '';
    if (path.isEmpty) {
      transport['path'] =
          (p.transportPath == null || p.transportPath!.isEmpty) ? '/' : p.transportPath;
    }

    final download = extra?['downloadSettings'];
    if (download is Map<String, dynamic>) {
      final converted = _buildXhttpDownload(download, transport);
      if (converted != null) transport['downloadSettings'] = converted;
    }
    return transport;
  }

  /// `downloadSettings` в XHTTP описывает отдельный канал для скачивания:
  /// свой адрес, порт и TLS. Xray хранит его в собственном формате
  /// (`address`/`port`/`security`/`tlsSettings`/`realitySettings`), а ядру
  /// нужны `server`/`server_port` и блок `tls` как у обычного outbound'а —
  /// переводим одно в другое, остальные поля XHTTP переносим как есть.
  static Map<String, dynamic>? _buildXhttpDownload(
      Map<String, dynamic> download, Map<String, dynamic> upload) {
    const converted = {
      'address',
      'port',
      'security',
      'tlsSettings',
      'realitySettings',
      'network',
      'downloadSettings',
    };
    final result = <String, dynamic>{};
    for (final entry in download.entries) {
      if (converted.contains(entry.key) || entry.value == null) continue;
      result[entry.key] = entry.value;
    }
    if (((result['path'] as String?) ?? '').trim().isEmpty) {
      final uploadPath = upload['path'];
      if (uploadPath is String && uploadPath.isNotEmpty) result['path'] = uploadPath;
    }

    final server = (download['address'] as String?)?.trim();
    if (server != null && server.isNotEmpty) result['server'] = server;
    final port = (download['port'] as num?)?.toInt();
    if (port != null && port > 0) result['server_port'] = port;

    final security = (download['security'] as String?)?.toLowerCase();
    final reality = download['realitySettings'];
    final tlsSettings = download['tlsSettings'];
    if (security == 'reality' && reality is Map<String, dynamic>) {
      final publicKey = reality['publicKey'] ?? reality['public_key'];
      // reality без публичного ключа ядро не примет — тот же случай, что и в
      // _ParsedVless.tryParse: лучше отдать канал без TLS-блока, чем конфиг,
      // который не пройдёт проверку.
      if (publicKey is String && publicKey.isNotEmpty) {
        final shortId = reality['shortId'] ?? reality['short_id'];
        final serverName = reality['serverName'] ?? reality['server_name'];
        final fingerprint = reality['fingerprint'];
        result['tls'] = <String, dynamic>{
          'enabled': true,
          if (serverName is String && serverName.isNotEmpty)
            'server_name': serverName,
          'utls': {
            'enabled': true,
            'fingerprint':
                (fingerprint is String && fingerprint.isNotEmpty) ? fingerprint : 'chrome',
          },
          'reality': {
            'enabled': true,
            'public_key': publicKey,
            if (shortId is String && shortId.isNotEmpty) 'short_id': shortId,
          },
        };
      }
    } else if (security == 'tls' && tlsSettings is Map<String, dynamic>) {
      final serverName = tlsSettings['serverName'] ?? tlsSettings['server_name'];
      final alpn = tlsSettings['alpn'];
      final fingerprint = tlsSettings['fingerprint'];
      result['tls'] = <String, dynamic>{
        'enabled': true,
        if (serverName is String && serverName.isNotEmpty) 'server_name': serverName,
        if (alpn is List && alpn.isNotEmpty) 'alpn': alpn,
        if (tlsSettings['allowInsecure'] == true) 'insecure': true,
        if (fingerprint is String && fingerprint.isNotEmpty)
          'utls': {'enabled': true, 'fingerprint': fingerprint},
      };
    }
    return result.isEmpty ? null : result;
  }

  String _buildSingBoxConfig(
    _ParsedVless p, {
    required bool dnsProtection,
    required bool blockAds,
    required bool dpiBypass,
    required List<String> selectedPackages,
    bool proxyOnly = false,
    String dnsProvider = 'cloudflare',
    String? customDns,
    // 'exclude' — selectedPackages идут в обход VPN (старое поведение).
    // 'include' — ТОЛЬКО selectedPackages идут через VPN.
    String splitTunnelMode = 'exclude',
    // Пакеты, исключаемые из туннеля дополнительно к выбранным пользователем
    // на экране split-tunnel. Сегодня это ровно одно значение — пакет самого
    // приложения (PrefKeys.excludeAppFromTunnel).
    List<String> extraExcludedPackages = const <String>[],
    bool bypassLan = false,
    // Российские сайты — напрямую, мимо туннеля (см. PrefKeys.ruDirect).
    bool ruDirect = false,
    bool muxEnabled = false,
    String muxProtocol = 'h2mux',
    bool fakeIpDns = false,
    bool ipv6Enabled = false,
    // Умеет ли ядро фрагментировать собственное рукопожатие (см.
    // _coreSupportsTlsFragment). От этого зависит, чем включается «Обход DPI».
    bool tlsFragmentSupported = false,
    // Умеет ли ядро «единую задержку» (см. _coreSupportsUnifiedDelay). От
    // этого зависит, какое число показывается пользователю как пинг.
    bool unifiedDelaySupported = false,
    // Умеет ли ядро составной DNS-резолвер (см. _coreSupportsMultiDns). От
    // этого зависит, чем разрешается доменное имя самого VLESS-сервера.
    bool multiDnsSupported = false,
    // Остальные локации подписки. Пустой список означает один outbound и
    // никакой группы — см. построение `outbounds` ниже.
    List<_ParsedVless> alternates = const <_ParsedVless>[],
    // Путь к большому списку рекламных доменов на диске (AdBlockRules). null —
    // только короткий встроенный список [_adBlockDomains].
    String? adBlockRuleSetPath,
    // Принимает ли ядро `experimental.monitoring` (см. _monitoringOptions).
    bool monitoringOptionsSupported = false,
    // Серверы, которые идут через Xray, и их SOCKS-порты (см. _XrayPlan).
    _XrayPlan? xray,
    // Локальный SOCKS zapret (tpws, Android): соединения к VLESS/VMess/Trojan-
    // серверам идут через него — он режет и переставляет первые байты TLS.
    int? zapretSocksPort,
  }) {
    final adBlockRuleSet = blockAds && adBlockRuleSetPath != null;
    // Сборка одного proxy-outbound вынесена в функцию, чтобы тот же код собрал
    // несколько — по одному на каждую локацию подписки. С единственным
    // outbound'ом смена страны требовала нового конфига и перезапуска ядра, то
    // есть разрыва туннеля.
    Map<String, dynamic> buildProxyOutbound(_ParsedVless p, String outboundTag) {
      // Сервер, который sing-box не умеет, обслуживает Xray: sing-box ходит
      // к нему через локальный SOCKS-вход Xray.
      final xrayPort = xray?.ports[p];
      if (xrayPort != null) {
        return <String, dynamic>{
          'type': 'socks',
          'tag': outboundTag,
          'server': '127.0.0.1',
          'server_port': xrayPort,
          'version': '5',
          'username': xray!.user,
          'password': xray.pass,
        };
      }
      // Shadowsocks и hysteria2 стоят особняком: у них нет ни транспорта
      // (ws/grpc/xhttp), ни привычного блока tls — всё описывается своими
      // полями. Собираем их отдельно и сразу возвращаем.
      if (p.protocol == 'shadowsocks') {
        return <String, dynamic>{
          'type': 'shadowsocks',
          'tag': outboundTag,
          'server': p.host,
          'server_port': p.port,
          'method': p.method ?? 'aes-256-gcm',
          'password': p.password ?? '',
        };
      }
      if (p.protocol == 'hysteria2') {
        return <String, dynamic>{
          'type': 'hysteria2',
          'tag': outboundTag,
          'server': p.host,
          'server_port': p.port,
          'password': p.password ?? '',
          if (p.obfsType != null)
            'obfs': {
              'type': p.obfsType,
              if (p.obfsPassword != null) 'password': p.obfsPassword,
            },
          'tls': {
            'enabled': true,
            'server_name': p.sni ?? p.host,
            if (p.allowInsecure) 'insecure': true,
          },
        };
      }

      final outbound = <String, dynamic>{
        'type': p.protocol,
        'tag': outboundTag,
        'server': p.host,
        'server_port': p.port,
        // vless и vmess опознают пользователя по uuid, trojan — по паролю.
        if (p.protocol == 'trojan')
          'password': p.password ?? ''
        else
          'uuid': p.uuid,
        if (p.protocol == 'vmess') ...{
          'security': p.vmessSecurity ?? 'auto',
          if (p.alterId > 0) 'alter_id': p.alterId,
        },
        if (p.flow != null && p.flow!.isNotEmpty) 'flow': p.flow,
        // Как упаковывать UDP внутри VLESS. Панели линейки x-ui поднимают
        // Xray, а он принимает только XUDP; в «родном» формате sing-box такие
        // пакеты сервер молча отбрасывает, и при живом TCP не работают ни
        // QUIC, ни звонки в мессенджерах, ни DNS по UDP через туннель.
        // Hiddify подставляет xudp всегда, когда в ссылке нет packetEncoding
        // (ray2sing/vless.go).
        if (p.protocol != 'trojan')
          'packet_encoding': p.packetEncoding ?? 'xudp',
        // «Обход DPI» в том виде, в каком он вообще что-то значит: рвётся на
        // куски наше собственное TLS-рукопожатие к VLESS-серверу — то самое,
        // по которому DPI решает, пропускать соединение или нет. Правило
        // маршрутизации с tls_fragment, которое стояло здесь раньше, рвало
        // рукопожатия уже внутри туннеля: для обхода блокировки бесполезно,
        // потому что снаружи видно только внешнее соединение.
        if (dpiBypass && tlsFragmentSupported)
          'tls_fragment': _tlsFragmentOptions,
        if (zapretSocksPort != null) 'detour': 'zapret',
        // Mux (PrefKeys.muxEnabled) по умолчанию выключен — как и в Hiddify.
        // Мультиплексор sing-box (smux/yamux/h2mux) понимает только сервер на
        // sing-box; Xray за ним не следует, и обёрнутое соединение рвётся
        // сразу после рукопожатия. Включать стоит, только если точно известно,
        // что на той стороне sing-box.
        //
        // С flow: xtls-rprx-vision несовместим в любом случае: такие потоки
        // сами управляют TCP-соединением на уровне TLS.
        if (muxEnabled && (p.flow == null || p.flow!.isEmpty))
          'multiplex': {
            'enabled': true,
            'protocol': muxProtocol,
            'max_streams': 8,
            'padding': true,
          },
      };

      if (p.security == 'reality' || p.security == 'tls') {
        // uTLS подставляем только там, где он действительно нужен: отпечаток
        // задан в ссылке или это Reality (без маскировки под браузер Reality
        // не работает вовсе). Навязывать «хром» обычному TLS не нужно — часть
        // серверов на нестандартный ClientHello отвечает отказом. Так же
        // поступает Hiddify (ray2sing: fp по умолчанию только для reality).
        final fingerprint = (p.fp != null && p.fp!.isNotEmpty)
            ? p.fp
            : (p.security == 'reality' ? 'chrome' : null);
        final alpn = _alpnForTransport(p.transportType, p.alpn);
        outbound['tls'] = {
          'enabled': true,
          'server_name': p.sni ?? p.host,
          if (p.allowInsecure) 'insecure': true,
          if (alpn != null) 'alpn': alpn,
          if (fingerprint != null)
            'utls': {'enabled': true, 'fingerprint': fingerprint},
          if (p.security == 'reality')
            'reality': {
              'enabled': true,
              'public_key': p.pbk,
              if (p.sid != null && p.sid!.isNotEmpty) 'short_id': p.sid,
            },
        };
      }

      // Маскировка/транспорт (ws, grpc, http) — обязателен для ключей, где
      // сервер ожидает не голый TCP, а конкретный транспортный "конверт".
      // Без этого блока такие ключи (например, экспортированные с
      // http-заголовками из другого клиента) не подключаются: сервер отвергает handshake.
      final transportType = p.transportType ?? 'tcp';
      if (transportType == 'ws') {
        // `ed` в query пути — размер раннего пакета (0-RTT). Xray кладёт его
        // прямо в path (`/ws?ed=2048`), sing-box ждёт отдельных полей
        // max_early_data и early_data_header_name. Оставленный в пути
        // параметр сервер не понимает, и соединение обрывается на апгрейде.
        final ws = _splitEarlyData(p.transportPath);
        outbound['transport'] = {
          'type': 'ws',
          'path': ws.path,
          if (p.transportHost != null && p.transportHost!.isNotEmpty)
            'headers': {'Host': p.transportHost},
          if (ws.maxEarlyData > 0) ...{
            'max_early_data': ws.maxEarlyData,
            'early_data_header_name': 'Sec-WebSocket-Protocol',
          },
        };
      } else if (transportType == 'grpc') {
        outbound['transport'] = {
          'type': 'grpc',
          'service_name': (p.transportPath == null || p.transportPath!.isEmpty)
              ? ''
              : p.transportPath,
          // Те же таймауты, что подставляет Hiddify: без них соединение
          // держится до разрыва на стороне сервера и не переоткрывается.
          'idle_timeout': '15s',
          'ping_timeout': '15s',
          'permit_without_stream': false,
        };
      } else if (transportType == 'http') {
        outbound['transport'] = {
          'type': 'http',
          if (p.transportHost != null && p.transportHost!.isNotEmpty)
            'host': [p.transportHost],
          'path': (p.transportPath == null || p.transportPath!.isEmpty)
              ? '/'
              : p.transportPath,
          // Без TLS транспорт http — это обычная HTTP-маскировка, и запрос
          // должен быть GET. Поверх TLS это уже HTTP/2, там метод не задаётся.
          if (p.security != 'tls' && p.security != 'reality') 'method': 'GET',
        };
      } else if (transportType == 'httpupgrade') {
        // HTTPUpgrade — ближайший к XHTTP транспорт, который это ядро реально
        // умеет. Без этой ветки ключ с `type=httpupgrade` проваливался в "tcp"
        // ниже: блок transport не добавлялся, и сервер отвергал handshake без
        // внятной причины.
        outbound['transport'] = {
          'type': 'httpupgrade',
          if (p.transportHost != null && p.transportHost!.isNotEmpty)
            'headers': {'Host': p.transportHost},
          'path': _splitEarlyData(p.transportPath).path,
        };
      } else if (transportType == 'xhttp') {
        // XHTTP (в старых панелях — splithttp). Апстримный sing-box этого
        // транспорта не знает, его понимает только форк, на котором работает
        // Hiddify (hiddify-sing-box). Профиль доходит сюда, только если ядро
        // подтвердило поддержку — см. _coreSupportsTransport().
        outbound['transport'] = _buildXhttpTransport(p);
      }
      // transportType == 'tcp' (или неизвестный) — без блока "transport",
      // как и раньше: sing-box по умолчанию использует голый TCP.
      return outbound;
    }

    // DNS-блок повторяет схему Hiddify (hiddify-core/v2/config/dns.go):
    // три резолвера с разными задачами.
    //
    //  * dns-remote — всё, что уходит в туннель. Обычный UDP, а не DoT/DoH:
    //    запрос и так идёт внутри VLESS, второй слой TLS ничего не скрывает,
    //    зато добавляет рукопожатие, которое на части сетей не проходит —
    //    снаружи это выглядит как «подключено, а интернета нет».
    //  * dns-direct — прямые соединения и, главное, адрес самого
    //    VLESS-сервера, когда он задан доменом (route.default_domain_resolver
    //    ниже). Через туннель его резолвить нельзя: туннель ещё не поднят.
    //  * dns-local — системный резолвер устройства, им разрешается адрес
    //    самого dns-direct, если тот задан доменом.
    const dnsProviders = {
      'cloudflare': '1.1.1.1',
      'google': '8.8.8.8',
      'adguard': '94.140.14.14',
      'quad9': '9.9.9.9',
    };
    // Провайдер 'custom' — адрес с экрана "Настройки"
    // (PrefKeys.customDnsServer). Если custom выбран, но адрес не указан,
    // откатываемся на Cloudflare, чтобы не отправлять sing-box пустой server.
    final hasCustomDns = dnsProvider == 'custom' &&
        customDns != null &&
        customDns.trim().isNotEmpty;
    final remoteDnsAddress = hasCustomDns
        ? customDns.trim()
        : (dnsProviders[dnsProvider] ?? '1.1.1.1');

    // Нейросети — через Fake IP, как в Happ (там destOverride: fakedns).
    // Тогда ядро отдаёт серверу VPN не IP-адрес, а сам домен (claude.ai,
    // chatgpt.com…), и сервер гарантированно ведёт его через чистый выход
    // (WARP) — даже если приложение шифрует имя сайта (ECH) или резолвит
    // адрес мимо нас. С обычным DNS сервер видел только IP и имя из
    // рукопожатия, и приложения ИИ писали «нет интернета» / «недоступно в
    // вашей стране», а в Happ на том же сервере всё работало.
    final aiFakeIp = !proxyOnly;
    final dnsServers = <Map<String, dynamic>>[
      {
        ..._dnsServerOptions(remoteDnsAddress),
        'tag': 'dns-remote',
        'detour': 'proxy',
        'domain_resolver': 'dns-direct',
      },
      {
        ..._dnsServerOptions('1.1.1.1'),
        'tag': 'dns-direct',
        'domain_resolver': 'dns-local',
      },
      {'type': 'local', 'tag': 'dns-local'},
      // Составной резолвер: спрашивает 1.1.1.1 и системный резолвер
      // одновременно и берёт первый ответ. Используется в двух ролях —
      // как резолвер адреса самого VLESS-сервера и как прямой DNS для всего
      // остального, когда «Защита от DNS-протечек» выключена.
      //
      // Без него домен сервера разворачивался единственным способом — UDP к
      // 1.1.1.1. На мобильных сетях, где такой запрос не проходит, домен не
      // резолвился вовсе: туннель поднимался, счётчики стояли на нуле, и со
      // стороны это выглядело как «сервер не работает» — при том, что в
      // Hiddify тот же ключ работал. Hiddify резолвит адрес сервера ровно так
      // же, составным резолвером (hiddify-core: DNSMultiDirectTag).
      if (multiDnsSupported)
        {
          'type': 'multi',
          'tag': 'dns-direct-multi',
          'servers': ['dns-direct', 'dns-local'],
          'parallel': true,
        },
      // Fake IP (PrefKeys.fakeIpDns): домены резолвятся в адреса из служебных
      // диапазонов мгновенно, без запроса наружу, а настоящий домен ядро
      // подставляет обратно по своей таблице. Таблица обязана переживать
      // перезапуск ядра — см. experimental.cache_file ниже.
      if (fakeIpDns || aiFakeIp)
        {
          'type': 'fakeip',
          'tag': 'dns-fake',
          'inet4_range': '198.18.0.0/15',
          'inet6_range': 'fc00::/18',
        },
    ];
    // Сервер, куда уходят «обычные» DNS-запросы (тот же, что 'final' ниже).
    final dnsFinalServer = dnsProtection
        ? 'dns-remote'
        : (multiDnsSupported ? 'dns-direct-multi' : 'dns-direct');
    final dnsRules = <Map<String, dynamic>>[
      // Нейросети и их служебные сервисы — никогда не под блокировкой рекламы.
      // Большой список (HaGeZi) режет statsigapi.net, sentry.io,
      // metrics.anthropic.com, cdn.segment.io: без них приложения Claude и
      // ChatGPT при старте пишут «нет подключения к интернету», а в Happ
      // (без блокировки рекламы) всё открывается. Только A/AAAA: записи
      // HTTPS (ключи ECH) по-прежнему пустые — см. правило ниже.
      {
        'domain_suffix': _adAllowDomains,
        'query_type': ['A', 'AAAA'],
        'action': 'route',
        'server': (fakeIpDns || aiFakeIp) ? 'dns-fake' : dnsFinalServer,
      },
      // Рекламный домен не резолвится вовсе: приложение сразу получает «нет
      // такого домена» и не ждёт соединения, которое всё равно будет
      // отклонено. Стоит первым — раньше Fake IP, иначе рекламный домен успел
      // бы получить служебный адрес.
      if (blockAds)
        {
          'domain_suffix': _adBlockDomains,
          'action': 'predefined',
          'rcode': 'NXDOMAIN',
        },
      if (adBlockRuleSet)
        {
          'rule_set': [_adBlockRuleSetTag],
          'action': 'predefined',
          'rcode': 'NXDOMAIN',
        },
      // Российские домены резолвит DNS провайдера — он даёт ближайшие
      // российские адреса, по которым соединение и пойдёт мимо туннеля.
      // HTTPS/SVCB-записи (типы 65/64) отвечаем пустыми: из них браузер берёт
      // ключ ECH и прячет настоящий домен сайта. Тогда сервер VPN видит не
      // claude.ai / chatgpt.com, а «cloudflare-ech.com», и не пускает нейросети
      // через «чистый» выход (WARP) — сайт отвечает «недоступно в вашей
      // стране». В Happ (ядро Xray) таких записей нет — поэтому там работало.
      {
        'query_type': ['HTTPS', 'SVCB'],
        'action': 'predefined',
        'rcode': 'NOERROR',
      },
      if (ruDirect && !proxyOnly && !fakeIpDns)
        {
          'domain_suffix': _ruDirectDomains,
          'action': 'route',
          'server': 'dns-local',
        },
      if (fakeIpDns)
        {
          'query_type': ['A', 'AAAA'],
          'action': 'route',
          'server': 'dns-fake',
        },
    ];

    final routeRules = <Map<String, dynamic>>[
      // Порядок правил взят у Hiddify: сначала сниффинг, потом перехват DNS,
      // и только потом всё остальное. В TUN-режиме на вход попадают голые
      // IP-пакеты без домена, и единственный источник поля "domain" для
      // правил ниже — сниффинг SNI из TLS ClientHello.
      {'action': 'sniff'},
      {'protocol': 'dns', 'action': 'hijack-dns'},
      // QUIC (HTTP/3, UDP 443) отклоняем — браузер и приложения сразу
      // переходят на обычный HTTPS по TCP, как в Happ (ядро Xray делает так же
      // с VLESS Vision). По TCP сервер надёжно видит домен и пускает Gemini,
      // ChatGPT и Claude через «чистый» выход; QUIC через Vision-серверы не
      // проходит, и Google-сервисы подвисали в ожидании.
      {'network': 'udp', 'port': 443, 'action': 'reject'},
      // geoip:'private' здесь использовать нельзя: база GeoIP объявлена
      // устаревшей в sing-box 1.8.0 и удалена в 1.12.0 — отсюда ошибка
      // "geoip database is deprecated" и разрыв соединения на всех серверах.
      // Замена — булево ip_is_private: никакой базы не требует и матчит
      // приватные диапазоны прямо в бинарнике.
      //
      // Под условием bypassLan: выключив "Обход локальной сети", пользователь
      // заворачивает в туннель и LAN-трафик — например, чтобы достучаться до
      // ресурсов в сети самого VPN-сервера.
      if (bypassLan)
        {'ip_is_private': true, 'action': 'route', 'outbound': 'direct'},
      // Российские сайты — напрямую, мимо туннеля. Домен ядро знает из DNS
      // или сниффинга SNI. Российские рекламные домены (mc.yandex.ru и т. п.)
      // всё равно отклоняются: на уровне DNS — раньше этого правила.
      // DNS-правила выше ловят не всё: приложение может спросить адрес через
      // DoH/DoT мимо нашего DNS или ходить по IP, а часть Android-телефонов
      // с «Частным DNS» вообще не шлёт обычных DNS-запросов. Домен таких
      // соединений ядро узнаёт сниффингом (SNI) и отклоняет здесь.
      // Нейросети и их служебные сервисы — мимо блокировки рекламы (см. DNS выше).
      if (blockAds)
        {'domain_suffix': _adAllowDomains, 'action': 'route', 'outbound': 'proxy'},
      if (blockAds) {'domain_suffix': _adBlockDomains, 'action': 'reject'},
      if (adBlockRuleSet)
        {'rule_set': [_adBlockRuleSetTag], 'action': 'reject'},
      // Российские сайты напрямую — ПОСЛЕ блокировки рекламы. Раньше правило
      // стояло выше, и при «Частном DNS» / DoH в браузере (наш DNS не
      // спрашивают) реклама с .ru-доменов (adfox, adriver, an.yandex.ru —
      // видеореклама в плеерах фильмов) уходила напрямую, мимо блокировки.
      // Сайт и API самого сервиса — всегда через туннель: «.su напрямую» уводило их мимо VPN, а в части
      // российских сетей IP сервера бота заблокирован (журнал 28.11: «сервер не отвечает», подписка — тайм-аут).
      if (ruDirect && !proxyOnly)
        {'domain_suffix': _ownSiteDomains, 'action': 'route', 'outbound': 'proxy'},
      if (ruDirect && !proxyOnly)
        {'domain_suffix': _ruDirectDomains, 'action': 'route', 'outbound': 'direct'},
      // Запасной вариант для ядра без фрагментации на outbound'е: правило
      // маршрутизации с булевым tls_fragment. Оно рвёт рукопожатия внутри
      // туннеля, а не наше собственное, и от блокировки по ClientHello не
      // спасает — но и вреда не делает, а на части сетей помогает сайтам,
      // которые режет уже сам провайдер за пределами туннеля.
      if (dpiBypass && !tlsFragmentSupported)
        {
          'network': 'tcp',
          'action': 'route',
          'outbound': 'proxy',
          'tls_fragment': true,
        },
    ];

    // Когда переданы альтернативные локации, в конфиг кладётся по outbound'у
    // на каждую (`out-0`, `out-1`, ...) плюс группа-`selector` с тегом `proxy`.
    // Тег остаётся тем же, на который уже ссылаются route.final, правило
    // tls_fragment и detour у DNS, так что остальной конфиг не меняется.
    //
    // Ядро умеет переключать активный outbound внутри такой группы на лету, не
    // останавливая себя и не трогая TUN (см. switchPreferredHost).
    // `interrupt_exist_connections: false` оставляет существующие соединения на
    // прежнем сервере: скачивание или видео, запущенные до смены, не
    // обрываются.
    //
    // Пустой `alternates` даёт прежний конфиг — один outbound с тегом `proxy`,
    // без группы.
    // Группа-селектор нужна и в proxy-режиме. Раньше здесь стояло
    // `!proxyOnly && ...`: проверка всех локаций
    // (realCheckAllProfiles) поднимает именно proxy-сессию, и без селектора в
    // конфиг попадал бы один-единственный outbound — измерялась бы только
    // первая локация подписки, а все остальные показывались бы как
    // «не отвечает». Маршрутизации это не меняет: `route.final` по-прежнему
    // `proxy`, только теперь `proxy` — селектор со значением по умолчанию
    // out-0, то есть тот же сервер, что и был.
    final useSelector = alternates.isNotEmpty;
    final outbounds = <Map<String, dynamic>>[];
    // Теги наших серверов (vpnonline_own=1) — у них WARP. На них уводим
    // Google/Gemini/нейросети, даже если выбрана чужая нода (см. ниже).
    final ownTags = <String>[];
    if (!useSelector) {
      outbounds.add(buildProxyOutbound(p, 'proxy'));
      if (p.isOwn) ownTags.add('proxy');
    } else {
      final memberTags = <String>['out-0'];
      outbounds.add(buildProxyOutbound(p, 'out-0'));
      if (p.isOwn) ownTags.add('out-0');
      for (var i = 0; i < alternates.length; i++) {
        final tag = 'out-${i + 1}';
        memberTags.add(tag);
        outbounds.add(buildProxyOutbound(alternates[i], tag));
        if (alternates[i].isOwn) ownTags.add(tag);
      }
      outbounds.add(<String, dynamic>{
        'type': 'selector',
        'tag': 'proxy',
        'outbounds': memberTags,
        'default': 'out-0',
        'interrupt_exist_connections': false,
      });
    }
    // Google/Gemini/нейросети/Discord уводим на наш сервер (у него WARP —
    // чистый выход), даже когда пользователь выбрал чужую ноду с грязным IP:
    // так пропадает капча «подозрительный трафик». Если своих серверов в
    // сессии нет — ничего не добавляем, трафик идёт как обычно. Когда свой
    // сервер один и это сам proxy — отдельная группа не нужна.
    // Если выбран НАШ сервер — у него свой WARP, и нейросети идут через него же.
    // Раньше их всё равно уводили в группу «лучший из своих»: до первого замера
    // группа брала первый сервер списка, а он мог быть недоступен из сети
    // клиента (у части операторов) — Claude, ChatGPT и Gemini писали «нет
    // интернета», хотя остальное работало. Группа нужна только при чужой ноде.
    final needCleanAi = ownTags.isNotEmpty && !p.isOwn;
    if (needCleanAi) {
      outbounds.add(<String, dynamic>{
        'type': 'urltest',
        'tag': _cleanAiTag,
        'outbounds': ownTags,
        'url': _latencyTestUrl,
        'interval': '1h',
        'tolerance': 50,
        'idle_timeout': '3h',
      });
      final rule = <String, dynamic>{
        'domain_suffix': _cleanExitDomains,
        'action': 'route',
        'outbound': _cleanAiTag,
      };
      // Перед широким правилом tls_fragment (оно гонит весь TCP в proxy) и перед
      // правилом «нейросети мимо блокировки рекламы» (оно ведёт в proxy),
      // иначе Google ушёл бы в выбранную локацию раньше, чем на наш сервер.
      final allowAt = routeRules.indexWhere((r) => identical(r['domain_suffix'], _adAllowDomains));
      final at = allowAt >= 0 ? allowAt : routeRules.indexWhere((r) => r['tls_fragment'] == true);
      if (at >= 0) {
        routeRules.insert(at, rule);
      } else {
        routeRules.add(rule);
      }
    }
    // Группа `urltest` существует только ради честного замера задержки — в
    // маршрутизации она не участвует, трафик по-прежнему идёт через `proxy`.
    //
    // Нужна она по двум причинам. Первая: команда urlTest для группы, которая
    // не является urltest-группой, всегда проверяет ядровый адрес по
    // умолчанию — `https://www.gstatic.com/generate_204`, недоступный из
    // России. Отсюда и брались 65535 мс, то есть код отказа. У urltest-группы
    // адрес свой, и мы ставим тот же, что Hiddify.
    //
    // Вторая: ядро при своём замере перезапускает секундомер после дозвона до
    // сервера (см. common/urltest — `if NeedHandshakeForWrite(instance)`), то
    // есть не включает в число TLS/Reality-рукопожатие. Свой замер через
    // локальный HTTP-инбаунд так не умеет: sing-box открывает новое
    // соединение на каждый запрос, и в число попадает полное рукопожатие —
    // отсюда 388 мс там, где на самом деле 75.
    {
      outbounds.add(<String, dynamic>{
        'type': 'urltest',
        'tag': _latencyGroupTag,
        'outbounds':
            useSelector ? ['out-0', for (var i = 0; i < alternates.length; i++) 'out-${i + 1}'] : ['proxy'],
        'url': _latencyTestUrl,
        // Своим расписанием группа почти не пользуется: замер запускает само
        // приложение (urlTest с force=true игнорирует этот интервал). Здесь он
        // нужен только чтобы ядро не устраивало собственную проверку всех
        // локаций сразу — на подписке из двух десятков нод это два десятка
        // рукопожатий в самый неподходящий момент, сразу после подключения.
        // История проверок переживает перезапуск (experimental.cache_file),
        // поэтому с большим интервалом ядро на старте её просто берёт из кэша.
        'interval': '1h',
        'tolerance': 50,
        // Обязано быть НЕ МЕНЬШЕ interval: иначе ядро отказывается стартовать
        // с «interval must be less or equal than idle_timeout», и приложение
        // сообщает «Ядро sing-box не запустилось» по каждой локации. Проверка
        // конфига (`check`) этого не ловит — ограничение проверяется при
        // запуске группы, а не при разборе схемы.
        'idle_timeout': '3h',
      });
    }
    if (zapretSocksPort != null) {
      outbounds.add(<String, dynamic>{
        'type': 'socks',
        'tag': 'zapret',
        'server': '127.0.0.1',
        'server_port': zapretSocksPort,
        'version': '5',
      });
    }
    outbounds.add({'type': 'direct', 'tag': 'direct'});

    final inbounds = <Map<String, dynamic>>[];
    if (proxyOnly) {
      inbounds.add({
        'type': 'mixed',
        'tag': 'mixed-in',
        'listen': '127.0.0.1',
        'listen_port': _proxyPort,
      });
    } else {
      // Локальный 'mixed'-инбаунд поднимается и в VPN-режиме, не только при
      // proxyOnly. Без него connectedDelayMs() вынужден мерить задержку сырым
      // Socket.connect() до IP сервера, а Android обязан исключать трафик самого
      // приложения из своего TUN (см. _verifyInternetReachable) — такой сокет
      // физически не проходит через туннель и меряет обычный прямой пинг
      // телефона, отсюда неправдоподобные "2 мс" при поднятом VPN.
      //
      // Это второй, независимый от TUN инбаунд: sing-box спокойно держит
      // несколько сразу. Трафик на 127.0.0.1:$_proxyPort идёт прямо в процесс
      // sing-box в обход TUN, но наружу выходит тем же VLESS-соединением
      // ('outbound': 'proxy'), что и боевой.
      inbounds.add({
        'type': 'mixed',
        'tag': 'mixed-in',
        'listen': '127.0.0.1',
        'listen_port': _proxyPort,
      });
      inbounds.add({
        'type': 'tun',
        'tag': 'tun-in',
        'interface_name': 'vpnonline-tun',
        // 9000, как в Hiddify и по умолчанию в sing-box. TCP внутри TUN
        // терминируется самим ядром, наружу данные уходят отдельным
        // соединением, поэтому большой MTU не приводит к фрагментации, зато
        // снимает лишние проходы по стеку.
        'mtu': 9000,
        // strict_route обязателен на Android: без него не работает 'hijack-dns'
        // ниже (в документации sing-box — "prevents IP address leaks and makes DNS
        // hijacking work on Android").
        'strict_route': true,
        // Стек 'system' на Android заметно капризнее к устройству и прошивке, чем
        // 'mixed': на части устройств (в первую очередь с двумя SIM или несколькими
        // активными интерфейсами) он не поднимает маршруты и при этом не бросает
        // ошибку — трафик молча не идёт, а интерфейс выглядит рабочим. 'mixed'
        // (TCP через системный стек, UDP через gVisor) — рекомендуемый sing-box'ом
        // баланс совместимости и производительности.
        'stack': 'mixed',
        'auto_route': true,
        'endpoint_independent_nat': true,
        // `hijack-dns` на Android требует явный IPv4-адрес TUN, иначе sing-box
        // завершает запуск с "need one more IPv4 address for DNS hijacking". IPv6
        // добавляется вторым адресом, не заменяя обязательный IPv4.
        'address': [
          '172.19.0.1/28',
          if (ipv6Enabled) 'fdfe:dcba:9876::1/126',
        ],
        // Режим split-tunnel (PrefKeys.splitTunnelMode). sing-box не позволяет
        // задать include_package и exclude_package одновременно, поэтому всегда
        // ровно одно поле. В режиме 'include' через туннель идут строго те
        // приложения, которые выбрал пользователь.
        if (selectedPackages.isNotEmpty && splitTunnelMode == 'include')
          'include_package': selectedPackages,
        // В режиме исключений к пользовательскому списку добавляется
        // extraExcludedPackages (пакет самого приложения). При пустом
        // selectedPackages поле в конфиг не попадает вовсе.
        if (splitTunnelMode != 'include' && _excludeList(selectedPackages, extraExcludedPackages).isNotEmpty)
          'exclude_package':
              _excludeList(selectedPackages, extraExcludedPackages),
      });
    }

    final config = <String, dynamic>{
      'log': {'level': 'warn'},
      'dns': {
        'servers': dnsServers,
        if (dnsRules.isNotEmpty) 'rules': dnsRules,
        // 'final' — фолбэк, когда ни одно правило не сработало. Тумблер
        // "Защита от DNS-протечек" решает, куда он ведёт: через туннель
        // (запросы видит только VPN-сервер) или напрямую (быстрее, но имена
        // сайтов видит провайдер).
        // Прямой DNS — тоже через составной резолвер: одного UDP-запроса к
        // 1.1.1.1 мало. На сети, где такой запрос не проходит, не резолвилось
        // вообще ничего: приложения висели на «Соединение…», а проверка связи
        // объявляла мёртвыми все серверы подряд.
        'final': dnsProtection
            ? 'dns-remote'
            : (multiDnsSupported ? 'dns-direct-multi' : 'dns-direct'),
        // Явная 'strategy' обязательна. Без неё sing-box может резолвить
        // сайты в IPv6 у провайдера, который формально его поддерживает, но
        // реально не маршрутизирует AAAA — частая ситуация у мобильных
        // операторов. TCP SYN на IPv6-адрес уходит в никуда без ошибки,
        // соединение просто висит: те же "подключено, 0 МБ".
        //
        // Когда пользователь осознанно включил IPv6, берём 'prefer_ipv4'
        // вместо жёсткого 'ipv4_only': резолвер по-прежнему предпочитает
        // IPv4, но при отсутствии A-записи честно отдаёт AAAA.
        'strategy': ipv6Enabled ? 'prefer_ipv4' : 'ipv4_only',
        'independent_cache': false,
      },
      'inbounds': inbounds,
      'outbounds': outbounds,
      'route': {
        // На Android сокеты самого ядра защищает VpnService.protect(), и
        // вызывает его ядро только при включённом auto_detect_interface —
        // иначе исходящее соединение уйдёт обратно в TUN и зациклится.
        'auto_detect_interface': true,
        'final': 'proxy',
        // Чем резолвить домены, к которым подключается само ядро — прежде
        // всего адрес VLESS-сервера. Без этого поля резолв идёт общим путём,
        // то есть через dns-remote с `detour: proxy`: чтобы поднять туннель,
        // нужно зарезолвить домен, а резолвер ходит через тот же ещё не
        // поднятый туннель. На сервере, заданном IP, это незаметно, а на
        // домене подключение висит до таймаута.
        'default_domain_resolver': {
          'server': multiDnsSupported ? 'dns-direct-multi' : 'dns-direct',
        },
        'rules': routeRules,
        if (adBlockRuleSet)
          'rule_set': [
            {
              'type': 'local',
              'tag': _adBlockRuleSetTag,
              'format': 'binary',
              'path': adBlockRuleSetPath,
            },
          ],
      },
      // Файл состояния ядра. Без него таблица Fake IP живёт только в памяти
      // процесса: после перезапуска ядра адреса 198.18.x.x, уже закэшированные
      // браузером и мессенджерами, перестают разворачиваться обратно в домены,
      // и соединения рвутся с "missing fakeip record" — снаружи это выглядит
      // как ERR_CONNECTION_RESET на каждом сайте.
      'experimental': {
        'cache_file': {
          'enabled': true,
          if (fakeIpDns || aiFakeIp) 'store_fakeip': true,
          // Ядро запоминает выбранного участника группы `proxy` в этом файле
          // и при следующем старте восстанавливает его, не глядя на
          // `default`. А `out-3` в новой сессии — уже другой сервер: порядок
          // локаций меняется от замеров, отметок о замолчавших и ручного
          // выбора. Ядро стартовало на случайном, часто мёртвом сервере, а
          // приложение показывало название первого — «подключено, а не
          // работает» и «само переключилось на неработающий сервер».
          // Проверено на настоящем ядре.
          //
          // Свой `cache_id` на каждый набор серверов хранит выбор отдельно:
          // новый набор стартует строго с `out-0`. Таблицу Fake IP ядро
          // держит вне этого раздела, она переживает перезапуск как раньше.
          if (useSelector) 'cache_id': selectionCacheId(outbounds),
        },
        // Счётчики «принято/отдано» ядро ведёт внутри Clash API: без этого
        // блока оно вообще не считает трафик и отдаёт нули, отчего на главном
        // экране при живом туннеле вечно висело «0 MB».
        //
        // `external_controller` намеренно пустой: тогда ядро заводит счётчики,
        // но не открывает управляющий порт. Открытый порт здесь не нужен, а
        // при перезапуске сессии он ещё и занят предыдущей — ядро падало бы
        // на старте.
        'clash_api': {'external_controller': ''},
        // «Единая задержка» — то, из-за чего Hiddify на тех же серверах
        // показывает 40-80 мс, а не 200-400. Ядро прогоняет проверку дважды по
        // одному и тому же уже поднятому соединению и отдаёт время второго
        // запроса: без дозвона до сервера и без VLESS/Reality-рукопожатия,
        // только чистый круговой путь. Включается там, где опция есть (форк
        // hiddify-sing-box); на штатном ядре поля в конфиге просто нет, и
        // задержка считается по-старому — см. _coreSupportsUnifiedDelay.
        if (unifiedDelaySupported) 'unified_delay': {'enabled': true},
        if (monitoringOptionsSupported) 'monitoring': _monitoringOptions,
      },
    };

    return jsonEncode(config);
  }

  /// Имя раздела кэша ядра для выбора в группе `proxy`: короткий хэш
  /// участников группы — их серверов, портов и ключей, в порядке `out-N`.
  /// Тот же набор в том же порядке — тот же раздел, любой другой — новый.
  @visibleForTesting
  static String selectionCacheId(List<Map<String, dynamic>> outbounds) {
    final members = outbounds
        .where((o) => '${o['tag']}'.startsWith('out-'))
        .map((o) => '${o['tag']}|${o['type']}|${o['server']}|'
            '${o['server_port']}|${o['uuid'] ?? o['password'] ?? ''}')
        .join(';');
    // FNV-1a, 32 бита: стабилен между запусками (в отличие от hashCode).
    var hash = 0x811c9dc5;
    for (final unit in utf8.encode(members)) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return 'sel-${hash.toRadixString(16).padLeft(8, '0')}';
  }

  /// Конфиг служебной блокирующей сессии строгого Kill Switch — для тестов:
  /// если ядро его не примет, режим просто не включится, и заметить это без
  /// реального устройства нечем.
  @visibleForTesting
  String buildBlockAllConfigForTest() => _buildBlockAllConfig();

  /// Собирает конфиг по готовой `vless://`-ссылке — для тестов и отладки:
  /// сам сборщик приватный и принимает уже разобранный профиль.
  @visibleForTesting
  String buildConfigFromUri(
    String vlessUri, {
    bool proxyOnly = false,
    bool muxEnabled = false,
    bool blockAds = false,
    bool dpiBypass = false,
    bool fakeIpDns = false,
    bool bypassLan = false,
    bool ruDirect = false,
    bool ipv6Enabled = false,
    bool tlsFragmentSupported = false,
    bool unifiedDelaySupported = false,
    bool multiDnsSupported = false,
    bool dnsProtection = true,
    String dnsProvider = 'cloudflare',
    String? customDns,
    String muxProtocol = 'smux',
    String splitTunnelMode = 'exclude',
    List<String> selectedPackages = const <String>[],
    List<String> extraExcludedPackages = const <String>[],
    List<String> alternateUris = const <String>[],
    String? adBlockRuleSetPath,
    bool monitoringOptionsSupported = false,
    int? zapretSocksPort,
  }) {
    final profile = _ParsedVless.tryParseAny(vlessUri);
    if (profile == null) {
      throw TunnelException('Ссылка не распознана: $vlessUri');
    }
    final alternates = <_ParsedVless>[];
    for (final uri in alternateUris) {
      final parsed = _ParsedVless.tryParseAny(uri);
      if (parsed != null) alternates.add(parsed);
    }
    return _buildSingBoxConfig(
      profile,
      dnsProtection: dnsProtection,
      blockAds: blockAds,
      dpiBypass: dpiBypass,
      selectedPackages: selectedPackages,
      splitTunnelMode: splitTunnelMode,
      extraExcludedPackages: extraExcludedPackages,
      proxyOnly: proxyOnly,
      dnsProvider: dnsProvider,
      customDns: customDns,
      bypassLan: bypassLan,
      ruDirect: ruDirect,
      muxEnabled: muxEnabled,
      muxProtocol: muxProtocol,
      fakeIpDns: fakeIpDns,
      ipv6Enabled: ipv6Enabled,
      tlsFragmentSupported: tlsFragmentSupported,
      unifiedDelaySupported: unifiedDelaySupported,
      multiDnsSupported: multiDnsSupported,
      alternates: alternates,
      adBlockRuleSetPath: adBlockRuleSetPath,
      monitoringOptionsSupported: monitoringOptionsSupported,
      zapretSocksPort: zapretSocksPort,
    );
  }

  /// Российские приложения: по точным именам пакетов и по префиксам разработчиков.
  static const _ruAppPackages = <String>{
    'ru.sberbankmobile', 'ru.sberbank.sberbankid', 'ru.vtb24.mobilebanking.android', 'com.idamob.tinkoff.android',
    'ru.tinkoff.investing', 'ru.alfabank.mobile.android', 'ru.raiffeisennews', 'ru.rosbank.android',
    'ru.gazprombank.android.mobilebank.app', 'ru.psbank.mobilebank', 'ru.sovcomcard.halva.v1', 'ru.otkritkidigital.app',
    'ru.mkb.mobile', 'com.yandex.bank', 'ru.nspk.mirpay', 'ru.nspk.sbpay', 'ru.mts.money',
    'ru.rostel', 'ru.gosuslugi.pos', 'ru.mos.app', 'ru.fns.lkfl', 'ru.nalog.www',
    'ru.ozon.app.android', 'com.wildberries.ru', 'ru.beru.android', 'com.avito.android', 'ru.lamoda.app',
    'ru.megamarket.marketplace', 'ru.yandex.taxi', 'ru.yandex.yandexmaps', 'ru.yandex.yandexnavi',
    'ru.yandex.music', 'ru.kinopoisk', 'ru.yandex.disk',
    'com.vkontakte.android', 'com.vk.vkvideo', 'ru.ok.android', 'ru.mail.mailapp', 'ru.mail.cloud', 'ru.vk.store',
    'ru.oneme.app', 'ru.dublgis.dublgis', 'ru.mts.mymts', 'ru.megafon.mlk', 'ru.beeline.services', 'ru.tele2.mytele2',
    'ru.ivi.client', 'ru.more.play', 'ru.okko.tv', 'ru.rt.video.app.mobile', 'ru.start.androidmobile',
    'ru.hh.android', 'ru.rzd.pass', 'ru.aeroflot.aeroflotandroid', 'ru.pochta', 'ru.russianpost.android',
    'ru.dodopizza.app', 'ru.samokat.app', 'ru.foodfox.client', 'ru.vkusvill',
  };
  static const _ruAppPrefixes = <String>[
    'ru.sberbank', 'ru.vtb', 'com.idamob.tinkoff', 'ru.tinkoff', 'ru.alfabank', 'ru.gazprombank', 'ru.rosbank',
    'ru.yandex.', 'com.yandex.', 'com.vkontakte', 'com.vk.', 'ru.mail.', 'ru.ok.', 'ru.mts.', 'ru.megafon',
    'ru.beeline', 'ru.tele2', 'ru.gosuslugi', 'ru.nalog', 'ru.fns.', 'ru.mos.', 'ru.nspk',
  ];
  /// Браузеры и «поисковые» приложения со встроенным браузером: через них открывают и зарубежные сайты,
  /// поэтому они остаются в VPN, даже если подходят под префикс разработчика.
  static const _ruAppNever = <String>{
    'com.yandex.browser', 'com.yandex.browser.lite', 'com.yandex.browser.beta', 'com.yandex.browser.alpha',
    'ru.yandex.searchplugin', 'ru.yandex.searchplugin.beta', 'ru.mail.browser', 'com.vk.browser',
  };
  static List<String>? _ruAppsCache;
  static DateTime _ruAppsCacheAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Установленные на телефоне российские приложения (кэш на 10 минут: список приложений меняется редко,
  /// а подключение не должно ждать опроса системы каждый раз). Ошибка — пустой список, подключение не страдает.
  static Future<List<String>> _installedRuApps() async {
    final now = DateTime.now();
    final cached = _ruAppsCache;
    if (cached != null && now.difference(_ruAppsCacheAt) < const Duration(minutes: 10)) return cached;
    var found = <String>[];
    try {
      final apps = await InstalledApps.getInstalledApps(
        excludeSystemApps: false,
        excludeNonLaunchableApps: false,
        withIcon: false,
      ).timeout(const Duration(seconds: 6));
      for (final a in apps) {
        final pkg = a.packageName;
        if (_ruAppNever.contains(pkg) || pkg.contains('browser')) continue;
        if (_ruAppPackages.contains(pkg) || _ruAppPrefixes.any(pkg.startsWith)) found.add(pkg);
      }
      if (found.isNotEmpty) {
        unawaited(AppLogService.instance.log(
            'Российские приложения мимо VPN (${found.length}): ${found.take(8).join(', ')}${found.length > 8 ? '…' : ''}'));
      }
    } catch (e) {
      found = <String>[];
    }
    _ruAppsCache = found;
    _ruAppsCacheAt = now;
    return found;
  }

  /// Объединяет пользовательские исключения split-tunnel с служебными
  /// (пакет самого приложения) без дубликатов и с сохранением порядка.
  static List<String> _excludeList(
      List<String> userSelected, List<String> extra) {
    if (extra.isEmpty) return userSelected;
    return <String>{...userSelected, ...extra}.toList();
  }

  static const _adBlockRuleSetTag = 'adblock';

  /// Ядро однажды отвергло конфиг со списком рекламы — в этом запуске
  /// приложения больше его не предлагаем.
  bool _adBlockRuleSetRejected = false;

  /// Домены самого сервиса: при «Российские сайты напрямую» всё равно идут через туннель.
  static const _ownSiteDomains = ['vpnonline.su'];

  /// Домены, которые при «Российские сайты напрямую» идут мимо туннеля.
  static const _ruDirectDomains = [
    'ru', 'su', 'xn--p1ai', 'xn--d1acj3b', 'moscow', 'tatar',
    'yandex.net', 'yandex.com', 'yastatic.net', 'yandex.by', 'yandex.kz',
    'vk.com', 'vk.me', 'vkuser.net', 'userapi.com', 'vk-cdn.net', 'vkuseraudio.net',
    'mycdn.me', 'ok.me', 'mail.ru', 'max.ru',
    'sberbank.com', 'sber.ru', 'tbank.ru', 'tinkoff.ru', 'tinkoff.com', 'vtb.com',
    'alfabank.com', 'gazprombank.com', 'raiffeisen.ru', 'wildberries.by',
    'ozon.com', 'ozonusercontent.com', 'avito.st', 'kaspersky.com', 'drweb.com',
    'gosuslugi.ru', 'nalog.gov.ru', 'mos.ru', 'rutube.ru', 'kinopoisk.ru',
  ];

  /// Нейросети и SDK, без которых их приложения не стартуют (флаги функций,
  /// вход, поддержка, отчёты об ошибках). Списки рекламы их иногда режут.
  static const _adAllowDomains = [
    'anthropic.com', 'claude.ai', 'claude.com', 'claudeusercontent.com',
    'openai.com', 'chatgpt.com', 'oaistatic.com', 'oaiusercontent.com',
    'statsigapi.net', 'statsigcdn.com', 'statsig.com', 'featureassets.org',
    'prodregistryv2.org', 'featuregates.org', 'sentry.io', 'segment.io',
    'segment.com', 'launchdarkly.com', 'launchdarkly.us', 'intercom.com',
    'intercom.io', 'intercomcdn.com', 'auth0.com', 'perplexity.ai', 'grok.com',
    'x.ai', 'gemini.google.com', 'deepseek.com',
  ];

  static const _adBlockDomains = [
    'doubleclick.net',
    'googlesyndication.com',
    'googleadservices.com',
    'google-analytics.com',
    'admob.com',
    'connect.facebook.net',
    'ads.mail.ru',
    'an.yandex.ru',
    'mc.yandex.ru',
    'top-fwz1.mail.ru',
    'amplitude.com',
    'appsflyer.com',
    'adjust.com',
    // Видеореклама (VAST/преролы в плеерах фильмов и сериалов).
    'imasdk.googleapis.com', 'adfox.ru', 'yandexadexchange.net',
    'ads.mobile.yandex.net', 'adsdk.yandex.ru', 'ad.mail.ru', 'ads.vk.com',
    'ad.vk.com', 'target.my.com', 'r.mradx.net', 'adriver.ru',
    'betweendigital.com', 'buzzoola.com', 'otm-r.com', 'hybrid.ai',
    'adhigh.net', 'videonow.ru', 'mediasniper.ru', 'smi2.ru', 'smi2.net',
    'ssp.rambler.ru', 'rubiconproject.com', 'pubmatic.com', 'adnxs.com',
    'spotxchange.com', 'springserve.com', 'aniview.com', 'connatix.com',
    'teads.tv', 'vidazoo.com', 'adtelligent.com', 'innovid.com', 'moatads.com',
    // Всплывающая реклама на сайтах с фильмами.
    'exoclick.com', 'exosrv.com', 'propellerads.com', 'propellerclick.com',
    'popads.net', 'clickadu.com', 'hilltopads.net', 'adsterra.com',
  ];

  Future<List<_ParsedVless>> _loadProfiles(String connectionString,
      {bool forceRefresh = false}) async {
    final source = connectionString.trim();
    if (source.isEmpty) {
      throw TunnelException(
          'Не разместили ссылку на конфигурацию VLESS Reality.');
    }

    if (!forceRefresh &&
        _cachedProfiles != null &&
        _cachedSource == source &&
        _cachedAt != null &&
        DateTime.now().difference(_cachedAt!) < _cacheTtl) {
      return _cachedProfiles!;
    }

    String body;
    // Ссылкой считаем только то, что действительно ей является. Всё
    // остальное — уже само содержимое подписки: одна vless://-ссылка,
    // несколько строк или base64-блок. Раньше проверка была на `vless://`, и
    // вставленное целиком тело подписки уходило в http.get, который
    // предсказуемо падал.
    final isUrl =
        source.startsWith('http://') || source.startsWith('https://');
    // Сохранённая копия подписки. Раньше каждое подключение (если с прошлого
    // прошло больше 45 секунд) ждало сеть: до двенадцати секунд на медленном
    // канале, а если сервер подписки недоступен — подключение не начиналось
    // вовсе, хотя сами VPN-серверы живы. Теперь подключаемся сразу по копии,
    // а свежую подтягиваем в фоне — к следующему разу.
    final saved = isUrl ? await _loadSavedSubscription(source) : null;
    if (isUrl && !forceRefresh && saved != null) {
      final profiles = _parseSubscriptionBody(saved.body);
      if (profiles.isNotEmpty) {
        _cachedSource = source;
        _cachedProfiles = profiles;
        _cachedAt = DateTime.now();
        if (DateTime.now().difference(saved.savedAt) > _subscriptionRefreshAge) {
          unawaited(_refreshSubscriptionInBackground(source));
        }
        return profiles;
      }
    }
    if (!isUrl) {
      body = source;
    } else {
      try {
        // Заголовки как у обычного подписочного клиента: панели (3x-ui, Marzban)
        // часто отдают разное содержимое в зависимости от User-Agent — например,
        // пустой ответ или HTML-страницу логина вместо подписки. С дефолтным
        // агентом Dart часть панелей не распознаёт клиента как подписочный.
        final res = await http.get(
          Uri.parse(source),
          headers: await _subscriptionHeaders(),
        ).timeout(Duration(seconds: 12));
        if (res.statusCode >= 400) {
          throw TunnelException(
              'Подписка недоступна (${res.statusCode}). Попробуйте позднее.');
        }
        body = res.body;
      } catch (e) {
        // Сеть или сервер подписки подвели — подключаемся по сохранённой
        // копии, если она есть: серверы в ней почти наверняка те же.
        if (saved != null && _parseSubscriptionBody(saved.body).isNotEmpty) {
          unawaited(AppLogService.instance.log(
              'Подписка не загрузилась ($e) — подключаюсь по сохранённой копии',
              level: AppLogLevel.warning));
          body = saved.body;
        } else if (e is TunnelException) {
          rethrow;
        } else {
          throw TunnelException(
              'Не удалось загрузить конфигурацию подписки. Проверьте ссылку или интернет.');
        }
      }
    }

    final profiles = _parseSubscriptionBody(body);
    if (profiles.isEmpty) {
      throw TunnelException(
          'Конфигурация не содержит рабочих серверов VLESS+Reality.');
    }
    if (isUrl && (saved == null || saved.body != body)) {
      unawaited(_saveSubscription(source, body));
    }

    _cachedSource = source;
    _cachedProfiles = profiles;
    _cachedAt = DateTime.now();
    return profiles;
  }

  /// Сохранённую копию подписки старше этого обновляем в фоне.
  static const _subscriptionRefreshAge = Duration(minutes: 10);

  bool _subscriptionRefreshRunning = false;

  Future<({String body, DateTime savedAt})?> _loadSavedSubscription(
      String source) async {
    try {
      final raw =
          await LocalPrefs.instance.getString(PrefKeys.subscriptionCacheJson);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['source'] != source) return null;
      final body = decoded['body'];
      final savedAt = decoded['savedAt'];
      if (body is! String || body.isEmpty || savedAt is! num) return null;
      return (
        body: body,
        savedAt: DateTime.fromMillisecondsSinceEpoch(savedAt.toInt()),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveSubscription(String source, String body) async {
    try {
      await LocalPrefs.instance.setString(
          PrefKeys.subscriptionCacheJson,
          jsonEncode({
            'source': source,
            'body': body,
            'savedAt': DateTime.now().millisecondsSinceEpoch,
          }));
    } catch (_) {}
  }

  /// Заголовки запроса подписки. x-hwid — постоянный случайный id установки
  /// (как у Happ/v2RayTun): сервер по нему ограничивает пробный период одним
  /// на устройство. Ошибка чтения id не мешает загрузке подписки.
  Future<Map<String, String>> _subscriptionHeaders() async {
    final h = <String, String>{
      'User-Agent': 'VPNonLine/1.0 (sing-box-client; compatible)',
      'Accept': 'text/plain, application/json;q=0.9, */*;q=0.8',
    };
    try {
      h['x-hwid'] = await LocalPrefs.instance.installId();
    } catch (_) {}
    return h;
  }

  /// Тихо обновляет сохранённую копию подписки. Ошибки не наружу: копия
  /// остаётся прежней, следующее подключение возьмёт её же.
  Future<void> _refreshSubscriptionInBackground(String source) async {
    if (_subscriptionRefreshRunning) return;
    _subscriptionRefreshRunning = true;
    try {
      final res = await http.get(
        Uri.parse(source),
        headers: await _subscriptionHeaders(),
      ).timeout(const Duration(seconds: 20));
      if (res.statusCode >= 400) return;
      final profiles = _parseSubscriptionBody(res.body);
      if (profiles.isEmpty) return;
      await _saveSubscription(source, res.body);
      if (_cachedSource == source) {
        _cachedProfiles = profiles;
        _cachedAt = DateTime.now();
      }
    } catch (_) {
    } finally {
      _subscriptionRefreshRunning = false;
    }
  }

  @visibleForTesting
  Future<int> debugLoadProfileCount(String source,
          {bool forceRefresh = false}) async =>
      (await _loadProfiles(source, forceRefresh: forceRefresh)).length;

  @visibleForTesting
  void debugDropMemoryCache() {
    _cachedProfiles = null;
    _cachedAt = null;
  }

  /// Схемы ссылок, по которым видно, что перед нами список узлов подписки, —
  /// в открытом виде или под base64. Разбираем мы не все из них, но узнать
  /// список нужно в любом случае: нераспознанные строки попадают в
  /// [_cachedOthers] и честно показываются на экране как неподдерживаемые.
  /// Как на экране «Серверы» назван узел, которому нужно шифрование VLESS:
  /// «протокол vless encryption · приложение его пока не поддерживает».
  static const vlessEncryptionLabel = 'vless encryption';

  static final RegExp _nodeLinkPattern = RegExp(
      r'(?:vless|vmess|trojan|ss|ssr|hysteria2?|hy2|tuic|wireguard|wg|ssh)://',
      caseSensitive: false);

  List<_ParsedVless> _parseSubscriptionBody(String body) {
    String text = body.trim();
    // Сбрасываем на каждый разбор: иначе после подписки с hysteria2-нодой
    // следующая, где её уже нет, всё равно показывала бы её на экране.
    _cachedOthers = const <({String remark, String protocol})>[];

    // Некоторые панели отдают не base64-список vless://-ссылок, а готовый
    // JSON-конфиг sing-box: полный объект с "outbounds" либо просто массив
    // outbound'ов. Пробуем распарсить его до того, как трактовать текст как
    // список ссылок.
    if (text.startsWith('{') || text.startsWith('[')) {
      final fromJson = _parseSingboxJsonOutbounds(text);
      if (fromJson.isNotEmpty) return uniqueRemarks(fromJson);
    }

    // Раскрываем base64 по любой ссылке узла, а не только по vless://.
    // Проверка на одну схему разваливалась на подписке, где vless-узлов нет
    // вовсе: тело оставалось base64-строкой, ни одна ссылка из неё не
    // разбиралась, и экран показывал пустой список там, где другие клиенты
    // показывали десяток trojan- или hysteria2-узлов.
    if (!_nodeLinkPattern.hasMatch(text)) {
      try {
        final normalized = text.replaceAll('-', '+').replaceAll('_', '/');
        final padded = normalized.padRight(
            normalized.length + (4 - normalized.length % 4) % 4, '=');
        final decoded = utf8.decode(base64.decode(padded));
        if (_nodeLinkPattern.hasMatch(decoded)) text = decoded;
      } catch (_) {}
    }

    final allLines = text
        .split(RegExp(r'[\r\n]+'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();

    final result = <_ParsedVless>[];
    final parsedLines = <String>{};
    // Узлы с шифрованием VLESS остаются в списке: sing-box их не умеет, но
    // их подключает Xray (см. _isProfileSupported). Там, где Xray нет, они
    // отсеиваются там же и на экране помечены как неподдерживаемые.
    for (final line in allLines) {
      // Одна и та же ссылка дважды — один сервер: в подписке 30.10 так
      // повторялись все «LTE Обход».
      if (parsedLines.contains(line)) continue;
      final parsed = _ParsedVless.tryParseAny(line);
      if (parsed == null) continue;
      parsedLines.add(line);
      result.add(parsed);
    }

    // Строки, которые разобрать не вышло, запоминаем отдельно: подключиться к
    // ним нечем, но и молча выкидывать их нельзя — пользователь видит эти
    // узлы в других клиентах и справедливо ждёт их здесь.
    final others = <({String remark, String protocol})>[];
    for (final line in allLines) {
      if (parsedLines.contains(line)) continue;
      final match = RegExp(r'^([a-z][a-z0-9+.\-]*)://').firstMatch(line);
      if (match == null) continue;
      final protocol = match.group(1)!;
      // Схемы, которые заведомо не являются узлом подписки.
      if (protocol == 'http' || protocol == 'https') continue;
      others.add((remark: _remarkOfLink(line), protocol: protocol));
    }
    _cachedOthers = others;

    return uniqueRemarks(result);
  }

  /// Разные серверы под одним именем получают различимые: «Германия»,
  /// «Германия (2)», «Германия (3)».
  ///
  /// Приложение ведёт серверы по имени — пинг, отметки «не отвечает», выбор
  /// человека, место в сессии. В подписке 30.10 под «🇩🇪 Германия» было три
  /// разных сервера, под «🇺🇸 США» — два; на экране они сливались в одну
  /// карточку, и ей доставался результат последнего: мёртвая «Германия»
  /// заслоняла живую, хотя в Happ, где каждый сервер — своя строка, она
  /// отвечала. Первый сервер имя сохраняет, так что выбор и отметки по нему
  /// не теряются.
  static List<_ParsedVless> uniqueRemarks(List<_ParsedVless> profiles) {
    final taken = <String>{
      for (final p in profiles) LocationNames.normalize(p.remark),
    };
    final seen = <String>{};
    return [
      for (final p in profiles)
        if (p.remark.trim().isEmpty ||
            seen.add(LocationNames.normalize(p.remark)))
          p
        else
          p.withRemark(() {
            for (var n = 2;; n++) {
              final candidate = '${p.remark.trim()} ($n)';
              if (taken.add(LocationNames.normalize(candidate))) {
                seen.add(LocationNames.normalize(candidate));
                return candidate;
              }
            }
          }()),
    ];
  }

  /// Имя узла из ссылки — то, что стоит после `#`. Панели пишут туда название
  /// локации, и именно его показывают все клиенты.
  static String _remarkOfLink(String line) {
    final hash = line.indexOf('#');
    if (hash < 0 || hash + 1 >= line.length) return '';
    final raw = line.substring(hash + 1).trim();
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      return raw;
    }
  }

  /// Типы outbound'ов, которые мы умеем собрать обратно в конфиг. Ровно те же
  /// протоколы, что разбираются из ссылок, — см. `_ParsedVless.tryParseAny`.
  static const _jsonOutboundTypes = <String>{
    'vless',
    'vmess',
    'trojan',
    'shadowsocks',
    'hysteria2',
  };

  /// Достаёт профили из JSON-конфига sing-box — из `{"outbounds":[...]}`
  /// или из голого массива outbound'ов. Молча пропускает служебные outbound'ы
  /// (direct/block/urltest) и записи без полей, необходимых для подключения
  /// (те же проверки, что в `_ParsedVless.tryParseAny`). Ошибки парсинга
  /// наружу не бросает: вызывающий `_parseSubscriptionBody` в этом случае
  /// идёт обычным путём через ссылки и base64.
  List<_ParsedVless> _parseSingboxJsonOutbounds(String text) {
    try {
      final decoded = jsonDecode(text);
      final List<dynamic> outbounds;
      if (decoded is Map<String, dynamic> && decoded['outbounds'] is List) {
        outbounds = decoded['outbounds'] as List;
      } else if (decoded is List) {
        outbounds = decoded;
      } else {
        return const [];
      }

      final result = <_ParsedVless>[];
      for (final item in outbounds) {
        if (item is! Map<String, dynamic>) continue;
        final type = (item['type'] as String?)?.toLowerCase();
        if (type == null || !_jsonOutboundTypes.contains(type)) continue;

        final host = item['server'] as String?;
        final port = (item['server_port'] as num?)?.toInt();
        if (host == null || host.isEmpty || port == null || port == 0) continue;

        // Чем узел удостоверяет клиента: uuid у vless и vmess, пароль у
        // остальных. Запись без своего обязательного поля пропускаем — ядро
        // такой outbound всё равно не примет.
        final uuid = item['uuid'] as String? ?? '';
        final password = item['password'] as String?;
        final method = item['method'] as String?;
        if ((type == 'vless' || type == 'vmess') && uuid.isEmpty) continue;
        if (type != 'vless' && type != 'vmess') {
          if (password == null || password.isEmpty) continue;
        }
        if (type == 'shadowsocks' && (method == null || method.isEmpty)) {
          continue;
        }

        final tls = item['tls'] as Map<String, dynamic>?;
        final tlsEnabled = tls?['enabled'] == true;
        final reality = tls?['reality'] as Map<String, dynamic>?;
        final realityEnabled = reality?['enabled'] == true;
        final utls = tls?['utls'] as Map<String, dynamic>?;

        final transport = item['transport'] as Map<String, dynamic>?;
        String? transportHost;
        String? transportPath;
        String? xhttpMode;
        if (transport != null) {
          final headers = transport['headers'] as Map<String, dynamic>?;
          final headerHost = headers?['Host'] ?? headers?['host'];
          final transportHostList = transport['host'];
          transportHost = headerHost as String? ??
              (transportHostList is List && transportHostList.isNotEmpty
                  ? transportHostList.first as String?
                  : null);
          transportPath = transport['path'] as String? ??
              transport['service_name'] as String?;
          final mode = transport['mode'];
          if (mode is String && mode.trim().isNotEmpty) xhttpMode = mode.trim();
        }

        // security=reality без public_key нативное ядро не примет — та же
        // защита, что и в _ParsedVless.tryParse ниже для vless://-ссылок.
        final security =
            realityEnabled ? 'reality' : (tlsEnabled ? 'tls' : 'none');
        final pbk = reality?['public_key'] as String?;
        if (security == 'reality' && (pbk == null || pbk.isEmpty)) continue;

        final alpnList = tls?['alpn'];

        final obfs = item['obfs'] as Map<String, dynamic>?;

        result.add(_ParsedVless(
          protocol: type,
          uuid: uuid,
          password: password,
          method: method,
          vmessSecurity: item['security'] as String?,
          alterId: (item['alter_id'] as num?)?.toInt() ?? 0,
          obfsType: obfs?['type'] as String?,
          obfsPassword: obfs?['password'] as String?,
          host: host,
          port: port,
          security: security,
          pbk: pbk,
          fp: utls?['fingerprint'] as String?,
          sni: tls?['server_name'] as String?,
          sid: reality?['short_id'] as String?,
          flow: item['flow'] as String?,
          alpn: (alpnList is List && alpnList.isNotEmpty)
              ? alpnList.join(',')
              : null,
          // splithttp — прежнее имя XHTTP; приводим к одному написанию, как
          // это делает _ParsedVless.tryParse для vless://-ссылок.
          transportType: _normalizeTransportType(
              (transport?['type'] as String?) ?? 'tcp'),
          xhttpMode: xhttpMode,
          transportHost: transportHost,
          transportPath: transportPath,
          packetEncoding: item['packet_encoding'] as String?,
          allowInsecure: tls?['insecure'] == true,
          remark: (item['tag'] as String?) ?? host,
        ));
      }
      return result;
    } catch (_) {
      return const [];
    }
  }

  Future<bool> _waitForConnected(Duration timeout) async {
    if (status.value?.state == TunnelConnState.connected) return true;
    final completer = Completer<bool>();
    VoidCallback? listener;
    // Ядро не стартовало вовсе («Start failed», «Core failed») — ждать
    // остаток окна незачем: подключения уже не будет. Раньше в таком случае
    // экран висел со спиннером все двенадцать-двадцать пять секунд.
    void onFault() {
      if (completer.isCompleted) return;
      if (isCoreStartFault(lastError.value)) completer.complete(false);
    }

    final timer = Timer(timeout, () {
      if (!completer.isCompleted) completer.complete(false);
    });

    listener = () {
      // Проверка isCompleted обязательна: слушатель снимается только в finally,
      // после того как `await completer.future` вернёт управление, и в это окно
      // вполне может прилететь ещё одно изменение статуса. Второй complete()
      // бросает "Bad state: Future already completed" прямо из слушателя
      // ValueNotifier, где его никто не ловит.
      if (completer.isCompleted) return;
      if (status.value?.state == TunnelConnState.connected) {
        completer.complete(true);
      } else if (status.value?.state == TunnelConnState.disconnected) {
        completer.complete(false);
      }
    };

    status.addListener(listener);
    lastError.addListener(onFault);
    try {
      return await completer.future;
    } finally {
      timer.cancel();
      status.removeListener(listener);
      lastError.removeListener(onFault);
    }
  }

  /// Сообщение плагина о том, что ядро не смогло стартовать.
  @visibleForTesting
  static bool isCoreStartFault(String? message) =>
      message != null &&
      (message.startsWith('Start failed') || message.startsWith('Core failed'));

  /// Ядро не стартовало, потому что служебный порт ещё занят прошлым.
  @visibleForTesting
  static bool isPortBusyFault(String? message) =>
      message != null && message.contains('address already in use');

  /// Проверяет, что пакеты действительно доходят до интернета через только
  /// что поднятый туннель. Возвращает true, только если удалённый сервер
  /// реально ответил за отведённое время.
  /// Служебные адреса для проверки связи. Обычный HTTP, а не HTTPS: лишнее
  /// TLS-рукопожатие поверх уже зашифрованного VLESS добавило бы к замеру
  /// целый круговой RTT. На безопасность это не влияет — туннель шифрует всё,
  /// что через него идёт. Тот же первый адрес использует Hiddify.
  /// Адреса проверки связи — открыты для теста: первым обязан идти адрес по
  /// IP, иначе проверка зависит от исправности DNS.
  static List<String> get probeUrls => _probeUrls;

  static const _probeUrls = [
    // Первым — адрес по IP, без имени. Это принципиально: проверка «идёт ли
    // трафик через туннель» не должна зависеть от того, работает ли DNS.
    // Пока здесь были только домены, сломанный резолв означал провал проверки
    // у всех серверов подряд, даже у заведомо живых: в журнале это выглядело
    // как «Туннель поднялся, но интернет через него не идёт» на каждой
    // локации по очереди.
    'http://1.1.1.1/',
    'http://cp.cloudflare.com/generate_204',
    'http://connectivitycheck.gstatic.com/generate_204',
  ];

  /// Клиент, все запросы которого идут в локальный `mixed`-инбаунд ядра
  /// (127.0.0.1:$_proxyPort). Инбаунд поднимается всегда — и в VPN-режиме
  /// тоже, см. _buildSingBoxConfig. Это соединение процесса с самим собой по
  /// петле: оно не подчиняется системной маршрутизации, не попадает в TUN и
  /// потому не спотыкается о правило Android «трафик самого VPN-приложения в
  /// свой же туннель не заворачивается». Наружу оно выходит тем же
  /// VLESS-соединением, что и весь остальной трафик.
  static IOClient _throughTunnelClient() => IOClient(
      HttpClient()..findProxy = (_) => 'PROXY 127.0.0.1:$_proxyPort;');

  /// Первый из [_probeUrls], который реально ответил через туннель, либо null.
  ///
  /// Раньше в VPN-режиме проверки не было вовсе: код ждал 1.2 секунды и верил
  /// событию «интерфейс поднят». Интерфейс поднимается и при полностью
  /// нерабочем сервере, поэтому приложение показывало «ПОДКЛЮЧЕНО» с нулевым
  /// трафиком и никогда не переходило к следующей локации подписки.
  Future<Uri?> _reachableProbeUrl(
      {required bool proxyOnly, Duration? timeout}) async {
    // В VPN-режиме окно шире: там к моменту проверки ядро ещё поднимает
    // маршруты и первые соединения идут медленнее.
    //
    // Окно на один заход. Оно определяет не скорость живого туннеля, а цену
    // мёртвого: адреса опрашиваются одновременно и первый ответивший
    // выигрывает, поэтому рабочий сервер отвечает за доли секунды при любом
    // окне. А вот неотвечающий стоит ровно столько, сколько здесь написано, —
    // и стоит он этого до четырёх раз за попытку подключения, три попытки
    // подряд. Из этих ожиданий и складывалась минута на экране подключения.
    // Первым в списке идёт адрес по IP, резолва ждать не нужно, так что
    // пяти секунд рабочему каналу хватает с запасом.
    final window = timeout ?? Duration(seconds: proxyOnly ? 4 : 5);
    // Адреса проверяются одновременно, а не по очереди: последовательный
    // перебор означал, что один недоступный адрес стоит целого таймаута, и
    // проверка честного сервера растягивалась на десяток секунд. Побеждает
    // первый ответивший.
    final completer = Completer<Uri?>();
    var pending = _probeUrls.length;
    for (final probe in _probeUrls) {
      final uri = Uri.parse(probe);
      final client = _throughTunnelClient();
      unawaited(client
          .head(uri)
          .timeout(window)
          .then((response) {
            if (response.statusCode > 0 && !completer.isCompleted) {
              completer.complete(uri);
            }
          })
          .catchError((_) {})
          .whenComplete(() {
            client.close();
            pending--;
            if (pending == 0 && !completer.isCompleted) {
              completer.complete(null);
            }
          }));
    }
    return completer.future;
  }

  Future<bool> _verifyInternetReachable(
          {required bool proxyOnly, Duration? timeout}) async =>
      await _reachableProbeUrl(proxyOnly: proxyOnly, timeout: timeout) != null;

  /// Окно проверки связи при переключении участника группы внутри уже
  /// поднятой сессии. Короче обычного: ядро на ходу, маршруты подняты,
  /// резолвер прогрет — живому участнику хватает доли секунды, а каждая
  /// лишняя секунда здесь умножается на число перебираемых соседей.
  static const _switchProbeTimeout = Duration(seconds: 3);

  /// Задержка через туннель в миллисекундах — то же число, что показывает
  /// Hiddify.
  ///
  /// Меряется не первый запрос, а последующие: первый оплачивает
  /// VLESS/Reality-рукопожатие и TCP-соединение до сервера, и это стабильно
  /// в разы больше настоящей задержки (отсюда и брались «650 мс» там, где на
  /// самом деле 75). Соединение переиспользуется — HttpClient держит его
  /// живым, — поэтому второй и третий запросы это чистый круговой путь
  /// «телефон → сервер → сайт → обратно». Из них берётся минимум: он меньше
  /// всех подвержен случайной задержке в сети.
  Future<int?> _measureWarmDelayMs(Uri probe,
      {int samples = 3,
      Duration timeout = const Duration(seconds: 6)}) async {
    final client = _throughTunnelClient();
    try {
      // Прогрев: рукопожатие и установка соединения, время не учитываем.
      try {
        await client.head(probe).timeout(timeout);
      } catch (_) {
        return null;
      }
      int? best;
      for (var i = 0; i < samples; i++) {
        final sw = Stopwatch()..start();
        try {
          await client.head(probe).timeout(timeout);
        } catch (_) {
          continue;
        }
        sw.stop();
        final ms = sw.elapsedMilliseconds;
        if (best == null || ms < best) best = ms;
      }
      return best;
    } finally {
      client.close();
    }
  }

  /// Ступень обхода DPI для подключения: поднятая в этой сессии или
  /// сработавшая за последние 12 часов; «zapret: всегда» — не ниже zapret,
  /// «zapret: выкл» — не выше фрагментации.
  Future<int> _resolveDpiStage() async {
    final prefs = LocalPrefs.instance;
    final auto = await prefs.getBool(PrefKeys.dpiAuto, fallback: true);
    final mode = await prefs.getString(PrefKeys.zapretMode) ?? 'auto';
    var stage = DpiStage.off;
    if (auto) {
      final remembered = await prefs.getInt(PrefKeys.dpiAutoStage);
      final at = await prefs.getInt(PrefKeys.dpiAutoStageAt);
      final fresh = DateTime.now().millisecondsSinceEpoch - at <
          const Duration(hours: 12).inMilliseconds;
      stage = math.max(_dpiStage, fresh ? remembered : DpiStage.off);
      if (fresh && remembered > DpiStage.off && stage == remembered) {
        _dpiStageSaved = true;
      }
    }
    if (mode == 'always') stage = math.max(stage, DpiStage.zapret);
    if (mode == 'off') stage = math.min(stage, DpiStage.fragment);
    _dpiStage = stage;
    dpiStage.value = stage;
    return stage;
  }

  /// Запустить (или погасить) zapret под ступень сессии. Вернёт SOCKS-порт для
  /// ядра (Android) или null.
  Future<int?> _prepareZapret(List<_ParsedVless> profiles, int stage) async {
    final z = ZapretRuntime.instance;
    if (stage < DpiStage.zapret) {
      await z.stop();
      return null;
    }
    if (!await z.available()) {
      unawaited(AppLogService.instance.log(
          'zapret в этой сборке приложения не найден — обход DPI только '
          'фрагментацией',
          level: AppLogLevel.warning));
      await z.stop();
      return null;
    }
    try {
      await z.start(profiles.map((p) => p.port),
          strategy: stage >= DpiStage.zapretAlt ? 1 : 0);
    } catch (e) {
      unawaited(AppLogService.instance.log('zapret не запустился: $e',
          level: AppLogLevel.warning));
      await z.stop();
      return null;
    }
    return z.socksPort;
  }

  /// Итог замера задержек для автоматического обхода DPI.
  void _onDpiLatencyRun(bool anyAnswered) {
    unawaited(() async {
      if (anyAnswered) {
        _dpiPolicy.reset();
        if (_dpiStage > DpiStage.off && !_dpiStageSaved) {
          _dpiStageSaved = true;
          await LocalPrefs.instance.setInt(PrefKeys.dpiAutoStage, _dpiStage);
          await LocalPrefs.instance.setInt(
              PrefKeys.dpiAutoStageAt, DateTime.now().millisecondsSinceEpoch);
          unawaited(AppLogService.instance.log(
              'Обход DPI сработал: ${DpiStage.title(_dpiStage)} — следующие 12 '
              'часов подключаюсь сразу с ним'));
        }
        return;
      }
      if (_dpiEscalating || _connectInProgress || _switchInProgress) return;
      final prefs = LocalPrefs.instance;
      if (!await prefs.getBool(PrefKeys.dpiAuto, fallback: true)) return;
      final mode = await prefs.getString(PrefKeys.zapretMode) ?? 'auto';
      final zapretOk =
          mode != 'off' && await ZapretRuntime.instance.available();
      final to = _dpiPolicy.onLatencyRun(
          anyAnswered: false, current: _dpiStage, zapretAvailable: zapretOk);
      final cs = _lastConnectionString;
      if (to == null || cs == null || !isConnected) return;
      _dpiEscalating = true;
      _dpiStage = to;
      dpiStage.value = to;
      _dpiStageSaved = false;
      unawaited(AppLogService.instance.log(
          'Через туннель не отвечает ни одна локация — переподключаюсь с '
          'обходом DPI: ${DpiStage.title(to)}',
          level: AppLogLevel.warning));
      try {
        await connect(cs,
            preferredHostName: _lastPreferredHostName, interactive: false);
      } catch (e) {
        unawaited(AppLogService.instance.log(
            'Переподключение с обходом DPI не удалось: $e',
            level: AppLogLevel.warning));
      } finally {
        _dpiEscalating = false;
      }
    }());
  }

  /// Для тестов: ступень обхода, на которой собирается следующее подключение.
  @visibleForTesting
  Future<int> debugResolveDpiStage() => _resolveDpiStage();

  Future<void> disconnect() async {
    // Сначала честно пробуем инициализироваться. Тихий выход по
    // `if (!_initialized) return;` означал бы, что кнопка "Отключить" не делает
    // ничего: если при холодном старте _ensureInitialized() отвалился (канал не
    // готов, плагин не ответил), флаг остаётся false, а foreground VpnService
    // продолжает работать — значок VPN в шторке есть, выключить его из
    // приложения нельзя. `_disconnectNative()` ниже и так обёрнут в try/catch с
    // таймаутом, а finally в любом случае опубликует "отключено".
    if (!_initialized) {
      try {
        await _ensureInitialized();
      } catch (_) {
        // Инициализация не удалась — всё равно доходим до конца метода,
        // чтобы сбросить состояние в UI.
      }
    }
    _userInitiatedDisconnect = true;
    _sessionEstablished = false;
    // Обход DPI этой сессии: ступень, поднятая автоматически, живёт до
    // отключения (сработавшая уже запомнена на 12 часов), zapret гасим.
    _dpiStage = DpiStage.off;
    dpiStage.value = DpiStage.off;
    _dpiPolicy.reset();
    unawaited(ZapretRuntime.instance.stop());
    // Сессия кончилась — всё, что было запущено в её рамках и ещё не
    // проснулось, теперь относится к прошлому и трогать ядро не должно.
    _sessionGeneration++;
    _autoReconnectAttempt = 0;
    killSwitchBlocking.value = false;
    _restartDurationTicker(false);
    // Соединение для замера задержки прогрето под текущий сеанс туннеля: при
    // отключении его нужно закрыть, иначе следующее подключение (возможно, к
    // другому серверу) первое время переиспользовало бы канал к уже
    // неактуальному proxy-сеансу.
    _closeDelayProbeClient();
    // Если активна служебная блокирующая сессия строгого Kill Switch — снимаем
    // именно её. _disengageHardKillSwitch сама проверяет флаг и ничего не
    // делает, если сессии нет.
    if (_hardKillSwitchEngaged) {
      // try/catch не даёт ни одному пути disconnect() вылететь наружу
      // необработанным: исключение отсюда ушло бы прямо в
      // connect_screen.dart::_toggleConnection() и навсегда заблокировало кнопку
      // "Отключить".
      try {
        await _disengageHardKillSwitch();
      } catch (e) {
        lastError.value = 'Отключение не удалось: $e';
      }
      connectedServerName.value = null;
      localProxyAddress.value = null;
      // Обнуляем строго здесь, а не в начале метода, чтобы не было окна, где
      // туннеля для switchPreferredHost() формально уже нет, а status ещё
      // "connected".
      _sessionOutboundOrder = const <_ParsedVless>[];
      _sessionOutboundRemarks = const <String>[];
      _lastConnectionString = null;
      _lastPreferredHostName = null;
      _connectStartedAt = null;
      // Явное действие пользователя — стираем сразу, без паузы из
      // _schedulePersistedStartWipe().
      _cancelPersistedStartWipe();
      _persistConnectStart(null);
      _clearPersistedSessionRoute();
      // Публичный status в этой ветке нужно выставить вручную: событие
      // "disconnected" от служебной блокирующей сессии проглатывается guard'ом в
      // _applyServiceState(), пока `_hardKillSwitchEngaged == true`, а к моменту
      // снятия флага событие уже прошло — экран после "Отключить" при активной
      // строгой блокировке остался бы в "ПОДКЛЮЧЕНО".
      _restartStateWatchdog(false);
      status.value = const TunnelStatus(
        state: TunnelConnState.disconnected,
        duration: 0,
        download: 0,
        upload: 0,
        downloadTotalBytes: 0,
        uploadTotalBytes: 0,
      );
      return;
    }
    try {
      await _disconnectNative();
    } catch (e) {
      lastError.value = 'Отключение не удалось: $e';
    } finally {
      // Xray жил только ради этой сессии.
      await _stopXray();
      connectedServerName.value = null;
      localProxyAddress.value = null;
      // `_lastConnectionString` обнуляется ровно в той же точке, что и публичный
      // статус. Обнуляя его в первой строке disconnect(), мы получали окно, где
      // `isConnected` ещё true (status меняется только здесь, после await), а
      // строки подписки уже нет: на Windows этот await не мгновенный —
      // TerminateProcess, ожидание exitCode до 2 секунд и резервный taskkill.
      // Попав в это окно, смена сервера уходила в switchPreferredHost() и
      // получала "Нет активного туннеля" на экране, показывающем "ПОДКЛЮЧЕНО".
      //
      // При смене сервера этот disconnect — середина операции, а не её конец:
      // строка подписки нужна следующим же действием, чтобы подняться на другой
      // стране, а при неудаче — чтобы вернуться на прежнюю. Обнулив её здесь, мы
      // лишили бы себя отката, а Kill Switch остался бы без данных для
      // переподключения.
      if (!_switchInProgress) {
        _sessionOutboundOrder = const <_ParsedVless>[];
        _sessionOutboundRemarks = const <String>[];
        _lastConnectionString = null;
        _lastPreferredHostName = null;
        _connectStartedAt = null;
        // Сессия завершена по воле пользователя — стираем и сохранённое на диске,
        // иначе следующий холодный старт восстановит отметку времени и маршрут
        // несуществующей сессии. Без паузы: намерение однозначно.
        _cancelPersistedStartWipe();
        _persistConnectStart(null);
        _clearPersistedSessionRoute();
      }
      // Этот `status.value` пишется напрямую, минуя _applyServiceState(), —
      // значит подмена состояния при смене сервера, сделанная там, сюда не
      // доходит. Публикуем "подключение" и сохраняем накопленные счётчики:
      // сессия для пользователя продолжается.
      if (_switchInProgress) {
        final carried = status.value;
        status.value = TunnelStatus(
          state: TunnelConnState.connecting,
          duration: carried?.duration ?? 0,
          download: 0,
          upload: 0,
          downloadTotalBytes: _downloadTotalBytes,
          uploadTotalBytes: _uploadTotalBytes,
        );
        return;
      }
      _restartDurationTicker(false);
      // Сторож состояния гасим явно: здесь status пишется напрямую, минуя
      // _applyServiceState(), который обычно его и останавливает. Иначе после
      // «Отключить» таймер продолжал бы тикать до конца жизни приложения.
      _restartStateWatchdog(false);
      status.value = const TunnelStatus(
        state: TunnelConnState.disconnected,
        duration: 0,
        download: 0,
        upload: 0,
        downloadTotalBytes: 0,
        uploadTotalBytes: 0,
      );
    }
  }

  Future<void> openSystemVpnSettingsHint() async {
    await AppSettings.openAppSettings(type: AppSettingsType.vpn);
  }

  /// Проверка ключа или подписки без подключения — кнопка "Проверить ключ"
  /// на экране "Мои ключи". Скачивает и разбирает подписку тем же кодом, что
  /// и connect() (`_loadProfiles`/`_parseSubscriptionBody`: base64, голые
  /// vless://-ссылки, JSON-конфиг sing-box), и возвращает, сколько рабочих
  /// серверов нашлось и под какими именами — не поднимая туннель.
  Future<SubscriptionCheckResult> checkSubscription(
      String connectionString) async {
    try {
      final profiles =
          await _loadProfiles(connectionString, forceRefresh: true);
      String nameOf(_ParsedVless p) => p.remark.isNotEmpty ? p.remark : p.host;
      // Локации с транспортом, которого ядро не знает, в список рабочих не
      // попадают: подключиться к ним всё равно не получится, и показывать их
      // зелёной галочкой было бы обманом.
      final supported = <String>[];
      final unsupported = <String>[];
      for (final p in profiles) {
        if (await _isProfileSupported(p)) {
          supported.add(nameOf(p));
        } else {
          unsupported.add('${nameOf(p)} (${p.transportType})');
        }
      }
      return SubscriptionCheckResult(
        ok: true,
        serverNames: supported,
        unsupportedServerNames: unsupported,
      );
    } on TunnelException catch (e) {
      return SubscriptionCheckResult(ok: false, error: e.message);
    } catch (e) {
      return SubscriptionCheckResult(
          ok: false, error: 'Не удалось проверить ключ: $e');
    }
  }

  /// Задержка через туннель: секундомер вокруг запроса-пробника, идущего
  /// через локальный SOCKS/HTTP-инбаунд ядра на 127.0.0.1:$_proxyPort (тот же
  /// принцип, что в `_verifyInternetReachable(proxyOnly: true)`). Такой запрос
  /// уходит не в TUN, а прямо в процесс sing-box и оттуда наружу через
  /// реальное VLESS-соединение, поэтому время ответа отражает задержку самого
  /// туннеля. Сырой Socket.connect() до IP сервера мерил бы прямой пинг
  /// телефона мимо VLESS: Android исключает трафик приложения из своего TUN
  /// (см. `_verifyInternetReachable`).
  ///
  /// Работает в обоих режимах — локальный порт поднимается и в VPN-режиме, и
  /// в proxy-only (см. _buildSingBoxConfig).
  ///
  /// HttpClient для замера один на всё время жизни соединения (лениво
  /// создаётся в `_delayProbeClient`). Новый клиент на каждый тик оплачивал
  /// бы полный холодный путь: TCP до локального инбаунда, TCP+TLS ядра с
  /// VLESS-сервером и ещё одно клиентское TLS поверх туннеля — фактически
  /// два последовательных рукопожатия каждые 15 секунд. С keep-alive полную
  /// цену платит только первый замер после подключения.
  ///
  /// Закрывается и обнуляется в disconnect()/dispose(), иначе после смены
  /// сервера продолжал бы держать соединение к неактуальному proxy-сеансу.
  HttpClient? _delayProbeClient;

  HttpClient _ensureDelayProbeClient() {
    return _delayProbeClient ??= HttpClient()
      ..idleTimeout = const Duration(seconds: 30)
      ..findProxy = (_) => 'PROXY 127.0.0.1:$_proxyPort;';
  }

  void _closeDelayProbeClient() {
    _delayProbeClient?.close(force: true);
    _delayProbeClient = null;
  }

  Future<int?> connectedDelayMs() async {
    if (!isConnected) return null;

    // generate_204 рассчитан на обычный HTTP — см. комментарий у первого
    // использования этого эндпоинта в _verifyInternetReachable(); лишний
    // TLS-хендшейк поверх туннеля завышает показания.
    final probeUri = Uri.parse('http://cp.cloudflare.com/generate_204');
    final client = IOClient(_ensureDelayProbeClient());
    final stopwatch = Stopwatch()..start();
    try {
      final response =
          await client.head(probeUri).timeout(const Duration(seconds: 5));
      stopwatch.stop();
      if (response.statusCode <= 0) return null;
      return stopwatch.elapsedMilliseconds.clamp(1, 9999);
    } catch (_) {
      // Прогретое соединение могло протухнуть (сервер закрыл keep-alive, сменился
      // маршрут) — на следующий тик заведём новый клиент, а не будем биться в
      // мёртвое соединение.
      _closeDelayProbeClient();
      return null;
    }
  }

  Future<void> dispose() async {
    _restartDurationTicker(false);
    _cancelPersistedStartWipe();
    _closeDelayProbeClient();
    latencyByRemark.dispose();
    await _stateSub?.cancel();
    await _statsSub?.cancel();
    await _faultSub?.cancel();
    await _coreLogSub?.cancel();
    _stateSub = null;
    _statsSub = null;
    _faultSub = null;
    _coreLogSub = null;
    // Подписки сняты — значит клиент больше не инициализирован в том смысле, в
    // каком это понимает `_ensureInitialized()`. Без сброса полей повторный
    // вызов после dispose() увидел бы `_initialized == true` и не подписался бы
    // заново: туннель работал бы вслепую, без единого события состояния.
    _initialized = false;
    _initializing = null;
  }
}

/// Результат `TunnelService.checkSubscription()`. Списки заполнены только
/// когда `ok == true`: `serverNames` — локации, к которым ядро реально может
/// подключиться, `unsupportedServerNames` — те, чей транспорт оно не знает
/// (сегодня это XHTTP), с указанием транспорта в скобках.
class SubscriptionCheckResult {
  SubscriptionCheckResult({
    required this.ok,
    this.serverNames = const [],
    this.unsupportedServerNames = const [],
    this.error,
  });
  final bool ok;
  final List<String> serverNames;
  final List<String> unsupportedServerNames;
  final String? error;
  int get serverCount => serverNames.length;
}

/// Результат `TunnelService.realCheckProfile()`. `latencyMs` заполнен,
/// только когда `ok == true`, и включает полное время реального
/// VLESS/Reality-рукопожатия и проверочного HTTP-запроса — с обычным
/// `_livePing` на ServersScreen эти цифры напрямую не сравнимы.
class RealCheckResult {
  const RealCheckResult({required this.ok, this.latencyMs, this.error});
  final bool ok;
  final int? latencyMs;
  final String? error;
}

enum TunnelConnState { disconnected, connecting, connected, disconnecting }

class TunnelStatus {
  const TunnelStatus({
    required this.state,
    required this.duration,
    required this.download,
    required this.upload,
    this.downloadTotalBytes = 0,
    this.uploadTotalBytes = 0,
  });

  final TunnelConnState state;
  final int duration;
  final num download;
  final num upload;
  final int downloadTotalBytes;
  final int uploadTotalBytes;
}

/// Локация из подписки для экрана «Серверы». Отдаётся
/// [TunnelService.listSubscriptionLocations].
class SubscriptionLocation {
  const SubscriptionLocation({
    required this.remark,
    required this.protocol,
    required this.supported,
    this.host,
    this.port,
    this.security,
    this.sni,
    this.transport,
  });

  /// Имя узла из подписки — то, что стоит после `#` в ссылке.
  final String remark;

  /// Протокол ссылки: 'vless', 'hysteria2', 'ss'...
  final String protocol;

  /// Умеет ли приложение собрать конфиг для этой локации.
  final bool supported;

  final String? host;
  final int? port;
  final String? security;
  final String? sni;
  final String? transport;
}

/// Android отказался поднимать VpnService. Отдельный тип нужен, чтобы цикл
/// перебора локаций отличил это от «сервер не подошёл» и не пытался поднять
/// туннель ещё тринадцать раз подряд с тем же результатом.
class _VpnServiceStartException implements Exception {
  const _VpnServiceStartException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Чтение из сокета порциями нужной длины — для SOCKS-рукопожатия и
/// заголовков HTTP-ответа в [TunnelService.socksHttpDelay].
class _SocketReader {
  _SocketReader(Socket socket) {
    _sub = socket.listen((data) {
      _buffer.addAll(data);
      _wake();
    }, onError: (Object _) {
      _closed = true;
      _wake();
    }, onDone: () {
      _closed = true;
      _wake();
    });
  }

  late final StreamSubscription<List<int>> _sub;
  final List<int> _buffer = [];
  bool _closed = false;
  Completer<void>? _waiter;

  void _wake() {
    final waiter = _waiter;
    _waiter = null;
    waiter?.complete();
  }

  Future<void> _more() {
    if (_closed) throw const SocketException('соединение закрыто');
    return (_waiter ??= Completer<void>()).future;
  }

  Future<List<int>> read(int count) async {
    while (_buffer.length < count) {
      await _more();
    }
    final out = _buffer.sublist(0, count);
    _buffer.removeRange(0, count);
    return out;
  }

  /// Заголовки HTTP-ответа целиком; true — это действительно HTTP-ответ.
  Future<bool> readHttpHead() async {
    while (true) {
      for (var i = 0; i + 3 < _buffer.length; i++) {
        if (_buffer[i] == 13 &&
            _buffer[i + 1] == 10 &&
            _buffer[i + 2] == 13 &&
            _buffer[i + 3] == 10) {
          final head = ascii.decode(_buffer.sublist(0, i), allowInvalid: true);
          _buffer.removeRange(0, i + 4);
          return head.startsWith('HTTP/');
        }
      }
      await _more();
    }
  }

  void cancel() => _sub.cancel();
}

/// Какие серверы сессии обслуживает Xray и на каких локальных портах.
class _XrayPlan {
  _XrayPlan(this.ports, this.user, this.pass);

  /// Сервер -> SOCKS-порт Xray на 127.0.0.1. По идентичности: в подписке
  /// бывают одноимённые серверы.
  final Map<_ParsedVless, int> ports;
  final String user;
  final String pass;
}

class _ParsedVless {
  _ParsedVless({
    this.protocol = 'vless',
    required this.uuid,
    required this.host,
    required this.port,
    required this.security,
    this.pbk,
    this.fp,
    this.sni,
    this.sid,
    this.flow,
    this.spx,
    this.alpn,
    this.transportType,
    this.xhttpMode,
    this.xhttpExtra,
    this.transportHost,
    this.transportPath,
    this.packetEncoding,
    this.allowInsecure = false,
    this.password,
    this.method,
    this.vmessSecurity,
    this.alterId = 0,
    this.obfsType,
    this.obfsPassword,
    this.vlessEncryption,
    this.pqv,
    this.grpcAuthority,
    this.isOwn = false,
    required this.remark,
  });

  /// `vpnonline_own=1` в ссылке: это НАШ сервер (с WARP для Google/Gemini),
  /// а не подмешанная чужая нода. По нему Google/Gemini уводим на свой сервер
  /// даже когда пользователь выбрал чужую локацию (у неё грязный IP и капча).
  final bool isOwn;

  /// `pqv` из ссылки: ключ проверки подписи сервера Reality (ML-DSA-65).
  /// Понимает только Xray.
  final String? pqv;

  /// `authority` из ссылки для gRPC — заголовок `:authority`. Понимает только
  /// Xray.
  final String? grpcAuthority;

  /// `encryption` из VLESS-ссылки. Обычно `none`; иначе — «шифрование VLESS»
  /// новых версий Xray (`mlkem768x25519plus.…`): сервер с ним принимает
  /// только клиентов, которые шифруют так же.
  final String? vlessEncryption;

  /// Ссылка требует шифрования VLESS. Ядро приложения (sing-box) его не
  /// умеет: подключение к такому серверу молча не проходит, хотя в Happ на
  /// ядре Xray он работает.
  bool get requiresVlessEncryption {
    final value = vlessEncryption?.trim().toLowerCase() ?? '';
    return value.isNotEmpty && value != 'none';
  }

  /// Протокол узла: vless | trojan | vmess | shadowsocks | hysteria2.
  ///
  /// Класс называется _ParsedVless по историческим причинам — начинался он
  /// с одного протокола. Общего у всех перечисленных достаточно (адрес, порт,
  /// TLS, транспорт, имя), чтобы держать их в одной структуре и не плодить
  /// три почти одинаковых ветки разбора подписки.
  final String protocol;

  /// Идентификатор пользователя: uuid у vless и vmess. У trojan, shadowsocks
  /// и hysteria2 вместо него пароль — см. [password].
  final String uuid;

  /// Пароль: trojan, shadowsocks, hysteria2.
  final String? password;

  /// Метод шифрования shadowsocks (`aes-256-gcm`, `chacha20-ietf-poly1305`...).
  final String? method;

  /// Шифрование vmess из поля `scy`. null — ядро подставит `auto`.
  final String? vmessSecurity;

  /// alterId vmess. Ноль у всех современных панелей.
  final int alterId;

  /// Обфускация hysteria2: тип (сейчас бывает только `salamander`) и пароль.
  final String? obfsType;
  final String? obfsPassword;

  final String host;
  final int port;
  final String security; // reality | tls | none
  final String? pbk; // Публичный ключ для Reality
  final String? fp; // TLS-отпечаток
  final String? sni; // Server Name Indication
  final String? sid; // Short ID для Reality
  final String? flow; // Тип потока (xtls-rprx-vision и т.д.)
  final String? spx; // SpiderX (путь для Reality)
  final String? alpn; // ALPN, через запятую
  final String?
      transportType; // tcp | ws | grpc | http | httpupgrade | xhttp
  /// Режим XHTTP из параметра `mode` ссылки. null — не задан.
  final String? xhttpMode;

  /// Содержимое параметра `extra` из XHTTP-ссылки — тот же JSON, что Xray
  /// кладёт в `streamSettings.xhttpSettings.extra`: заголовки, параметры
  /// паддинга и режима, а также `downloadSettings` для раздельного канала
  /// скачивания. null, если параметра нет или он не разобрался.
  final Map<String, dynamic>? xhttpExtra;
  final String? transportHost; // Host-заголовок для ws/http-маскировки
  final String? transportPath; // path для ws / service_name-путь для grpc

  /// Упаковка UDP внутри VLESS из параметра `packetEncoding`. null — не
  /// задано, тогда подставляется `xudp` (так же поступает Hiddify).
  final String? packetEncoding;

  /// `allowInsecure`/`insecure` из ссылки — не проверять сертификат сервера.
  /// Встречается у ключей с самоподписанным сертификатом.
  final bool allowInsecure;
  final String remark; // Имя сервера

  /// Тот же сервер под другим именем — см. TunnelService.uniqueRemarks.
  _ParsedVless withRemark(String newRemark) => _ParsedVless(
        protocol: protocol,
        uuid: uuid,
        host: host,
        port: port,
        security: security,
        pbk: pbk,
        fp: fp,
        sni: sni,
        sid: sid,
        flow: flow,
        spx: spx,
        alpn: alpn,
        transportType: transportType,
        xhttpMode: xhttpMode,
        xhttpExtra: xhttpExtra,
        transportHost: transportHost,
        transportPath: transportPath,
        packetEncoding: packetEncoding,
        allowInsecure: allowInsecure,
        password: password,
        method: method,
        vmessSecurity: vmessSecurity,
        alterId: alterId,
        obfsType: obfsType,
        obfsPassword: obfsPassword,
        vlessEncryption: vlessEncryption,
        pqv: pqv,
        grpcAuthority: grpcAuthority,
        isOwn: isOwn,
        remark: newRemark,
      );

  /// «Да» в понимании панелей — и `1`, и `true`.
  static bool _isTruthy(String? value) {
    final v = value?.trim().toLowerCase();
    return v == '1' || v == 'true';
  }

  /// Разбор ссылки любого поддерживаемого протокола.
  ///
  /// Сначала пробуем vless (самый частый), затем остальные. Каждый разборщик
  /// возвращает null, если схема не его, — поэтому порядок здесь не важен.
  static _ParsedVless? tryParseAny(String line) {
    return tryParse(line) ??
        _tryParseTrojan(line) ??
        _tryParseVmess(line) ??
        _tryParseShadowsocks(line) ??
        _tryParseHysteria2(line);
  }

  /// Имя узла из фрагмента ссылки. Percent-декодирование безопасное: в
  /// подписках попадаются имена с одиночным «%», который не начинает валидную
  /// последовательность, и строгий декодер на них падает.
  static String _fragmentName(Uri uri, String fallback) {
    if (uri.fragment.isEmpty) return fallback;
    try {
      return Uri.decodeComponent(uri.fragment);
    } catch (_) {
      return uri.fragment;
    }
  }

  /// trojan://пароль@host:port?security=tls&sni=…&type=ws&path=…#имя
  static _ParsedVless? _tryParseTrojan(String line) {
    try {
      final uri = Uri.parse(line);
      if (uri.scheme != 'trojan') return null;
      final password = Uri.decodeComponent(uri.userInfo);
      if (password.isEmpty || uri.host.isEmpty || uri.port == 0) return null;
      final q = uri.queryParameters;
      final transport = _transportFromQuery(q);
      // У trojan TLS включён почти всегда, даже когда в ссылке про него ничего
      // не сказано: без TLS протокол не работает в принципе.
      final security = (q['security'] ?? 'tls').toLowerCase();
      return _ParsedVless(
        protocol: 'trojan',
        uuid: '',
        password: password,
        host: uri.host,
        port: uri.port,
        security: security == 'none' ? 'none' : 'tls',
        sni: q['sni'] ?? q['peer'],
        fp: q['fp'],
        alpn: q['alpn'],
        transportType: transport.type,
        transportHost: transport.host,
        transportPath: transport.path,
        allowInsecure: _isTruthy(q['allowInsecure'] ?? q['insecure']),
        remark: _fragmentName(uri, uri.host),
      );
    } catch (_) {
      return null;
    }
  }

  /// vmess://<base64 JSON>. Формат придумал v2rayN, и он же стал общим:
  /// add/port/id/aid/scy/net/type/host/path/tls/sni/alpn/fp/ps.
  static _ParsedVless? _tryParseVmess(String line) {
    try {
      if (!line.startsWith('vmess://')) return null;
      final payload = line.substring('vmess://'.length).trim();
      final normalized = payload.replaceAll('-', '+').replaceAll('_', '/');
      final padded = normalized.padRight(
          normalized.length + (4 - normalized.length % 4) % 4, '=');
      final decoded = utf8.decode(base64.decode(padded));
      final map = jsonDecode(decoded);
      if (map is! Map<String, dynamic>) return null;

      String? str(String key) {
        final value = map[key];
        if (value == null) return null;
        final text = value.toString().trim();
        return text.isEmpty ? null : text;
      }

      final host = str('add');
      final uuid = str('id');
      final port = int.tryParse(str('port') ?? '');
      if (host == null || uuid == null || port == null || port == 0) {
        return null;
      }
      final net = str('net') ?? 'tcp';
      final headerType = str('type');
      var transportType = TunnelService._normalizeTransportType(net);
      // «type»: none у vmess означает отсутствие маскировки, а http — ту же
      // HTTP-маскировку поверх голого TCP, что и headerType у vless.
      if (transportType == 'tcp' && headerType == 'http') transportType = 'http';
      final tls = (str('tls') ?? '').toLowerCase();
      return _ParsedVless(
        protocol: 'vmess',
        uuid: uuid,
        host: host,
        port: port,
        security: tls == 'tls' || tls == 'reality' ? 'tls' : 'none',
        sni: str('sni') ?? str('host'),
        fp: str('fp'),
        alpn: str('alpn'),
        vmessSecurity: str('scy'),
        alterId: int.tryParse(str('aid') ?? '0') ?? 0,
        transportType: transportType,
        transportHost: str('host'),
        transportPath: str('path'),
        allowInsecure: _isTruthy(str('allowInsecure')),
        remark: str('ps') ?? host,
      );
    } catch (_) {
      return null;
    }
  }

  /// ss://… в двух видах: base64(метод:пароль)@host:port и
  /// base64(метод:пароль@host:port). Второй встречается у старых панелей.
  static _ParsedVless? _tryParseShadowsocks(String line) {
    try {
      if (!line.startsWith('ss://')) return null;
      final hashIndex = line.indexOf('#');
      final body =
          hashIndex >= 0 ? line.substring(5, hashIndex) : line.substring(5);
      var remark = hashIndex >= 0 ? line.substring(hashIndex + 1) : '';
      try {
        remark = Uri.decodeComponent(remark);
      } catch (_) {}

      String decodeBase64(String value) {
        final normalized = value.replaceAll('-', '+').replaceAll('_', '/');
        final padded = normalized.padRight(
            normalized.length + (4 - normalized.length % 4) % 4, '=');
        return utf8.decode(base64.decode(padded));
      }

      String method;
      String password;
      String host;
      int port;

      final atIndex = body.lastIndexOf('@');
      if (atIndex > 0) {
        // base64(метод:пароль)@host:port — параметры после ? отбрасываем,
        // плагины (obfs и прочее) приложение всё равно не собирает.
        var userInfo = body.substring(0, atIndex);
        var hostPort = body.substring(atIndex + 1);
        final query = hostPort.indexOf('?');
        if (query >= 0) hostPort = hostPort.substring(0, query);
        final creds = userInfo.contains(':') ? userInfo : decodeBase64(userInfo);
        final colon = creds.indexOf(':');
        if (colon <= 0) return null;
        method = creds.substring(0, colon);
        password = creds.substring(colon + 1);
        final portSep = hostPort.lastIndexOf(':');
        if (portSep <= 0) return null;
        host = hostPort.substring(0, portSep);
        port = int.tryParse(hostPort.substring(portSep + 1)) ?? 0;
      } else {
        final decoded = decodeBase64(body);
        final at = decoded.lastIndexOf('@');
        if (at <= 0) return null;
        final creds = decoded.substring(0, at);
        final hostPort = decoded.substring(at + 1);
        final colon = creds.indexOf(':');
        final portSep = hostPort.lastIndexOf(':');
        if (colon <= 0 || portSep <= 0) return null;
        method = creds.substring(0, colon);
        password = creds.substring(colon + 1);
        host = hostPort.substring(0, portSep);
        port = int.tryParse(hostPort.substring(portSep + 1)) ?? 0;
      }

      if (method.isEmpty || password.isEmpty || host.isEmpty || port == 0) {
        return null;
      }
      return _ParsedVless(
        protocol: 'shadowsocks',
        uuid: '',
        password: password,
        method: method,
        host: host,
        port: port,
        security: 'none',
        remark: remark.isEmpty ? host : remark,
      );
    } catch (_) {
      return null;
    }
  }

  /// hysteria2://пароль@host:port?sni=…&insecure=1&obfs=salamander#имя
  static _ParsedVless? _tryParseHysteria2(String line) {
    try {
      final uri = Uri.parse(line);
      if (uri.scheme != 'hysteria2' && uri.scheme != 'hy2') return null;
      if (uri.host.isEmpty || uri.port == 0) return null;
      // Пароль обычно в userInfo, но часть панелей кладёт его в параметр.
      final q = uri.queryParameters;
      final password = uri.userInfo.isNotEmpty
          ? Uri.decodeComponent(uri.userInfo)
          : (q['password'] ?? '');
      if (password.isEmpty) return null;
      final obfs = q['obfs'];
      return _ParsedVless(
        protocol: 'hysteria2',
        uuid: '',
        password: password,
        host: uri.host,
        port: uri.port,
        security: 'tls', // hysteria2 всегда поверх TLS
        sni: q['sni'] ?? q['peer'],
        allowInsecure: _isTruthy(q['insecure'] ?? q['allowInsecure']),
        obfsType: (obfs != null && obfs.trim().isNotEmpty) ? obfs.trim() : null,
        obfsPassword: q['obfs-password'] ?? q['obfs_password'],
        remark: _fragmentName(uri, uri.host),
      );
    } catch (_) {
      return null;
    }
  }

  /// Транспорт и его параметры из query-строки ссылки — общая часть для
  /// vless и trojan.
  static ({String type, String? host, String? path}) _transportFromQuery(
      Map<String, String> q) {
    final rawType = q['type'] ?? q['net'] ?? 'tcp';
    var type = TunnelService._normalizeTransportType(rawType);
    if (type == 'tcp' && (q['headerType'] ?? '').toLowerCase() == 'http') {
      type = 'http';
    }
    return (
      type: type,
      host: q['host'],
      path: q['path'] ?? q['serviceName'] ?? q['servicename'],
    );
  }

  static _ParsedVless? tryParse(String line) {
    try {
      final uri = Uri.parse(line);
      if (uri.scheme != 'vless') return null;

      final uuid = uri.userInfo;
      final host = uri.host;
      final port = uri.port;
      if (uuid.isEmpty || host.isEmpty || port == 0) return null;

      final q = uri.queryParameters;
      // Uri.decodeComponent бросает FormatException, если в имени сервера после
      // # встречается одиночный "%", не начинающий валидную %XX-последовательность
      // — так бывает в подписках, где имя не было корректно percent-encoded.
      // Декодируем безопасно: не получилось — берём фрагмент как есть.
      String remark = host;
      if (uri.fragment.isNotEmpty) {
        try {
          remark = Uri.decodeComponent(uri.fragment);
        } catch (_) {
          remark = uri.fragment;
        }
      }

      // Сеть Xray-совместимые клиенты кладут в `type` (в ссылках, пришедших из
      // vmess-конфигов, — в `net`), а вид маскировки поверх голого TCP — в
      // `headerType`.
      final rawType = (q['type'] ?? q['net'] ?? 'tcp');
      var normalizedTransport = TunnelService._normalizeTransportType(rawType);
      final headerType =
          (q['headerType'] ?? q['headertype'] ?? '').trim().toLowerCase();
      // `type=tcp&headerType=http` — это HTTP-маскировка поверх TCP; в
      // sing-box ей соответствует транспорт `http`. Без этой ветки блок
      // transport не добавлялся вовсе, и сервер отвергал рукопожатие.
      if (normalizedTransport == 'tcp' && headerType == 'http') {
        normalizedTransport = 'http';
      }
      // Режим XHTTP: auto | packet-up | stream-up | stream-one, в ссылке лежит в
      // параметре `mode`. Пустое значение оставляем пустым — ядро подставит своё
      // умолчание само.
      final xhttpMode = (q['mode'] ?? '').trim();
      // `extra` — JSON-объект в формате Xray. В ссылке он обычно
      // percent-encoded, Uri.queryParameters это уже раскодировал.
      Map<String, dynamic>? xhttpExtra;
      final rawExtra = q['extra'];
      if (rawExtra != null && rawExtra.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(rawExtra);
          if (decoded is Map<String, dynamic>) xhttpExtra = decoded;
        } catch (_) {
          // Битый JSON в extra не повод терять весь профиль: подключимся по
          // host/path из самой ссылки.
        }
      }

      // security=reality без поля pbk (публичный ключ) в конфиг отдавать нельзя:
      // получив reality-блок без ключа, нативное ядро падает на уровне Kotlin/JNI,
      // минуя Dart-исключения — со стороны это выглядит как вылет приложения без
      // ошибки в интерфейсе. Такой профиль просто не парсится, и connect()
      // переходит к следующему серверу.
      final security = (q['security'] ?? 'none').toLowerCase();
      final pbkValue = q['pbk'];
      if (security == 'reality' && (pbkValue == null || pbkValue.isEmpty))
        return null;

      return _ParsedVless(
        uuid: uuid,
        host: host,
        port: port,
        security: security,
        pbk: pbkValue,
        fp: q['fp'],
        sni: q['sni'],
        sid: q['sid'],
        flow: q['flow'],
        spx: q['spx'],
        alpn: q['alpn'],
        transportType: normalizedTransport,
        xhttpMode: xhttpMode.isEmpty ? null : xhttpMode,
        xhttpExtra: xhttpExtra,
        transportHost: q['host'],
        transportPath: q['path'] ?? q['serviceName'],
        packetEncoding: (q['packetEncoding'] ?? q['packetencoding'])?.trim(),
        allowInsecure: _isTruthy(q['allowInsecure']) ||
            _isTruthy(q['allowinsecure']) ||
            _isTruthy(q['insecure']),
        vlessEncryption: q['encryption'],
        pqv: q['pqv'],
        grpcAuthority: q['authority'],
        isOwn: q['vpnonline_own'] == '1',
        remark: remark,
      );
    } catch (_) {
      return null;
    }
  }
}

class TunnelException implements Exception {
  TunnelException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Подключение без человека невозможно — нужен его ответ в системном окне.
class _NeedsUserException extends TunnelException {
  _NeedsUserException(super.message);
}
/// Путь ws/httpupgrade, из которого вынесен параметр ранних данных.
class _WsPath {
  const _WsPath(this.path, this.maxEarlyData);
  final String path;
  final int maxEarlyData;
}

/// Что делать проверке живости туннеля на очередном шаге.
enum LiveCheckAction {
  /// Данные приходят — туннель жив, проверять нечего.
  alive,

  /// Телефон лежит без трафика в фоне — не будим радио.
  skip,

  /// Проверить запросом через туннель.
  probe,
}
