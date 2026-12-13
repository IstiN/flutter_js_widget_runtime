import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'package:js_widget_runtime/src/model/js_audio_synthesis.dart';
import 'package:js_widget_runtime/src/renderer/nodes/js_3d_host.dart';
import 'package:js_widget_runtime/src/renderer/nodes/js_voxel_node.dart';
import 'package:js_widget_runtime/src/renderer/nodes/three/js_three_host.dart';
import 'package:js_widget_runtime/src/runtime/js_cinematic_capture_host.dart';

/// Callback invoked to check whether a capability is allowed.
/// Capabilities: 'fetch', 'storage', 'secrets', 'exec'.
typedef JsPermissionChecker = bool Function(String capability);

/// Callback used by the bridge to return async values to the JS runtime.
typedef JsResolveCallback = void Function(String id, dynamic value);

/// Callback for an HTTP request initiated by `jsr.fetchJson`.
typedef JsFetchHandler =
    Future<void> Function(
      String id,
      String url,
      String method,
      Map<String, String> headers, [
      String? body,
    ]);

/// Callback for `jsr.secrets.get(key)`.
typedef JsSecretsReadHandler = Future<void> Function(String id, String key);

/// Callback for `jsr.secrets.set(key, value)`.
typedef JsSecretsWriteHandler =
    Future<void> Function(String id, String key, dynamic value);

/// Callback for `jsr.loadAsset(path)`.
typedef JsLoadAssetHandler = Future<void> Function(String id, String path);

/// Callback for `jsr.exec(cmd)`.
typedef JsExecHandler = Future<void> Function(String id, String cmd);

/// Callback for `jsr.openUrl(url)` — open a URL in the host's external
/// browser.
typedef JsOpenUrlHandler = Future<void> Function(String id, String url);

/// Callback invoked when a Dart-backed interval fires.
typedef JsIntervalTickHandler = void Function(String id);

/// Callback invoked when a Dart-backed animation frame fires.
typedef JsRafTickHandler = void Function(String id, int elapsedMs);

/// Shared bridge logic for the JS widget engine.
///
/// Both the VM ([flutter_js]) and web (Worker/iframe) engines use this class
/// to handle the `jsr.*` API surface: render, storage, timers, secrets,
/// fetch, exec, exportState and event completion. Platform-specific I/O
/// (network, secure storage, file system, process execution) is injected via
/// callbacks so the bridge stays testable on any platform.

class JsWidgetBridge {
  JsWidgetBridge({
    required this.widgetId,
    required this.onRender,
    this.onMessageTrace,
    required this.onSetTitle,
    required this.onStorageUpdate,
    required this.onLog,
    required this.isDisposed,
    this.appDir,
    this.isPermissionAllowed = _allowAll,
    required this.resolveCallback,
    required this.fetchHandler,
    required this.secretsGetHandler,
    required this.secretsSetHandler,
    required this.loadAssetHandler,
    required this.execHandler,
    this.openUrlHandler,
    this.onHostCall,
    this.onHostCallBinary,
    this.onAudioSynthesis,
    this.captureHandler,
    this.cinematicCaptureHost,
    required this.intervalTickHandler,
    required this.rafTickHandler,
    this.js3dHost,
    this.threeHost,
    String? engineId,
    required Map<String, dynamic> initialStorage,
  }) : threeEngineId = engineId ?? widgetId {
    _store = JsStorageChannel(initialStorage: initialStorage);
    _store.storageRead = (id, key) => resolveCallback(id, _store.storage[key]);
    _store.storageChanged = onStorageUpdate;
    _store.parseFallback = _parseArgs;
    _raf.onTick = (id, ms) => rafTickHandler(id, ms);
    _raf.shouldStop = isDisposed;
    // Read the (mutable) handler fields on every tick: engines rewire them
    // after construction (see QuickjsWidgetEngineBackend._setupBridges).
    _intervals.onTick = (id) => intervalTickHandler(id);
    _intervals.shouldStop = isDisposed;
  }

  static bool _allowAll(String _) => true;

  final String widgetId;
  final void Function(Map<String, dynamic> tree) onRender;

  /// Optional observation hook: every dispatched channel name, in arrival
  /// order (payload excluded). The conformance runner records the trace;
  /// null (default) costs nothing.
  final void Function(String channel)? onMessageTrace;
  final void Function(String title) onSetTitle;
  final void Function(Map<String, dynamic> storage) onStorageUpdate;
  final void Function(String log) onLog;
  final bool Function() isDisposed;
  final String? appDir;
  final JsPermissionChecker isPermissionAllowed;

  /// Generic host capability behind `jsr.hostCall` — see
  /// [JsRuntimeConfig.onHostCall].
  final Future<Object?> Function(String name, Map<String, dynamic> args)?
  onHostCall;

  /// Binary side channel behind `jsr.hostCallBinary` — see
  /// [JsRuntimeConfig.onHostCallBinary].
  final void Function(String name, Uint8List data)? onHostCallBinary;

  /// PCM receiver behind `jsr.audio.synth(...).render()` — see
  /// [JsRuntimeConfig.onAudioSynthesis].
  final void Function(JsAudioSynthesis synthesis)? onAudioSynthesis;

  /// Self-screenshot capability behind `jsr.capture()` — see
  /// [JsRuntimeConfig.captureHandler]. Mutable: the jsr_widget CLI harness
  /// sets it after construction (capture requests resolve once the test
  /// binding can rasterize the tree).
  Future<Map<String, dynamic>> Function(Map<String, dynamic> opts)?
  captureHandler;

  /// Cinematic capture barrier (issue #8, ADR-0004 decision 4) — see
  /// [JsRuntimeConfig.cinematicCaptureHost]. Null = the
  /// `barrier: 'final-pass'` capture requests resolve the named error
  /// `cinematic.notCapturable` (never an effect-free capture).
  JsCinematicCaptureHost? cinematicCaptureHost;
  JsResolveCallback resolveCallback;
  JsFetchHandler fetchHandler;
  JsSecretsReadHandler secretsGetHandler;
  JsSecretsWriteHandler secretsSetHandler;
  JsLoadAssetHandler loadAssetHandler;
  JsExecHandler execHandler;

  /// Handle `jsr.openUrl(url)`. Null → the promise rejects with
  /// 'openUrl is not supported by this host'. Mutable: engines rewire it
  /// after construction with the config handler or the platform default.
  JsOpenUrlHandler? openUrlHandler;
  JsIntervalTickHandler intervalTickHandler;
  JsRafTickHandler rafTickHandler;
  Js3dHost? js3dHost;

  /// Independent upstream-THREE host and bridge-bound isolation identity.
  JsThreeHost? threeHost;
  String threeEngineId;

  late final JsStorageChannel _store;
  final Map<String, Js3dController> _sceneControllers = {};

  // THREE loaders frequently request the same immutable URL from several
  // textures/models. Keep a small per-run LRU of completed/in-flight encoded
  // responses: this shares both host I/O and the base64 encode, without
  // retaining bytes across widget generations.
  static const int _maxThreeAssetCacheEntries = 8;
  final Map<String, Future<Map<String, dynamic>>> _threeAssetCache = {};

  /// Voxel world state backing `jsr.hostCall('voxel.*')` and the `voxel`
  /// renderer node. Owned by the bridge — core capability, always present.
  final JsVoxelWorld voxelWorld = JsVoxelWorld();

  final JsIntervalScheduler _intervals = JsIntervalScheduler();
  final JsRafScheduler _raf = JsRafScheduler();
  Completer<void>? _eventCompleter;

  /// Last structured state exported via `jsr.exportState(...)`.
  Map<String, dynamic>? get exportedState => _store.exportedState;

  /// Returns the JS snippet used to update the widget theme.
  ///
  /// Keys are merged onto the bootstrap defaults instead of replacing the
  /// whole map, so a host passing a partial theme (or an empty one) does not
  /// wipe the keys it did not set.
  static String updateThemeJs(Map<String, dynamic> colors) {
    return 'jsr.theme=Object.assign(jsr.theme||{},${jsonEncode(colors)});'
        'if(jsr._onThemeChange){try{jsr._onThemeChange(jsr.theme);}catch(e){}}';
  }

  /// Dispatches a message coming from the JS runtime.
  Future<void> dispatch(String channel, dynamic payload) async {
    if (isDisposed()) return;
    onMessageTrace?.call(channel);
    _trackTraffic(channel);
    // The shared bootstrap tags every sendMessage payload with the engine
    // `iid` for the JSC cross-engine router. By the time a message reaches
    // THIS bridge it is already routed to the right engine — strip the tag
    // so handlers see the widget's own payload only. (The RAF channel keeps
    // its own explicit `iid` contract; render trees use `__iid`.)
    if (payload is Map<String, dynamic> &&
        payload.containsKey('iid') &&
        channel != '__jsr_raf') {
      payload = {...payload}..remove('iid');
    }
    final asyncHandler = _asyncChannelHandlers[channel];
    if (asyncHandler != null) {
      await asyncHandler(payload);
      return;
    }
    _syncChannelHandlers[channel]?.call(payload);
  }

  // Rolling bridge-traffic stats: one console line every 15 s with
  // per-channel message counts. Together with the widget-side JS profiler
  // and VoxelPainter's paint telemetry this closes the last unmeasured
  // link (host-side channel volume). Counts only — byte sizes are logged
  // widget-side already, and re-encoding payloads here would add the very
  // cost being measured.
  final Map<String, int> _trafficCounts = <String, int>{};
  DateTime _trafficSince = DateTime.now();
  int _trafficMessages = 0;

  void _trackTraffic(String channel) {
    _trafficCounts[channel] = (_trafficCounts[channel] ?? 0) + 1;
    // DateTime.now() is substantially more expensive than the counter on
    // high-frequency RAF/log channels. A 64-message sampling window keeps
    // the 15-second diagnostic cadence without a clock read per message.
    if ((++_trafficMessages & 63) != 0) return;
    final now = DateTime.now();
    if (now.difference(_trafficSince).inSeconds >= 15) {
      final parts = _trafficCounts.entries
          .map((e) => '${e.key}:${e.value}')
          .join(' ');
      debugPrint('[jsr-bridge] $parts');
      _trafficCounts.clear();
      _trafficSince = now;
    }
  }

  /// Fire-and-forget `__jsr_*` channels — handled inline in [dispatch].
  late final Map<String, void Function(dynamic)> _syncChannelHandlers = {
    '__jsr_render': _handleRender,
    '__jsr_storage_get': _handleStorageGet,
    '__jsr_storage_set': _handleStorageSet,
    '__jsr_set_title': _handleSetTitle,
    '__jsr_event_done': _handleEventDone,
    '__jsr_export_state': _handleExportState,
    '__jsr_capture': _handleCapture,
    '__jsr_log': _handleLog,
    '__jsr_set_interval': _handleSetInterval,
    '__jsr_clear_interval': _handleClearInterval,
    '__jsr_raf': _handleRaf,
    '__jsr_caf': _handleCaf,
    '__jsr_scene3d_command': _handleScene3dCommand,
    '__jsr_host_call_binary': _handleHostCallBinary,
  };

  /// Channels whose result must be awaited by [dispatch].
  late final Map<String, Future<void> Function(dynamic)> _asyncChannelHandlers =
      {
        '__jsr_fetch': _handleFetch,
        '__jsr_secrets_get': _handleSecretsGet,
        '__jsr_secrets_set': _handleSecretsSet,
        '__jsr_load_asset': _handleLoadAsset,
        '__jsr_exec': _handleExec,
        '__jsr_open_url': _handleOpenUrl,
        '__jsr_host_call': _handleHostCall,
      };

  /// Every `__jsr_*` channel this bridge can dispatch. Engines that need
  /// per-channel registration (flutter_js `setupBridge`) MUST derive their
  /// list from here — a hand-maintained copy silently drops messages on
  /// channels added later (the `__jsr_host_call`/`__jsr_capture` omission
  /// made every hostCall promise hang forever on JSC).
  Set<String> get handledChannels => {
    ..._syncChannelHandlers.keys,
    ..._asyncChannelHandlers.keys,
  };

  /// Serializes [callEvent] invocations so rapid-fire gestures (tap-down,
  /// tap-up, tap) complete in order. Previously a stale `__jsr_event_done`
  /// completed the *next* event's completer early and the following
  /// callEvent crashed with "Future already completed", wedging the bridge
  /// for every subsequent event (dead buttons in gesture-heavy widgets).
  bool _eventInFlight = false;
  Future<void> _eventChain = Future<void>.value();

  /// Runs [send] and waits until the JS event handler signals completion.
  ///
  /// The idle path starts synchronously (async functions run up to the first
  /// await inline), so a done signaled right after callEvent still finds its
  /// completer; subsequent events queue behind [_eventChain].
  Future<void> callEvent(void Function() send) {
    // Safety: if _eventInFlight is stuck true from a previous dispose/restart
    // cycle (bridge.dispose() completes the completer but may not reset the
    // flag if dispose happened between _runEvent start and finally), reset it.
    if (_eventCompleter == null) {
      _eventInFlight = false;
    }
    if (!_eventInFlight) {
      _eventInFlight = true;
      final future = _runEvent(send);
      _eventChain = future.catchError((_) {});
      return future;
    }
    final future = _eventChain.then((_) {
      _eventInFlight = true;
      return _runEvent(send);
    });
    // Keep the queue alive even if one event fails or times out.
    _eventChain = future.catchError((_) {});
    return future;
  }

  Future<void> _runEvent(void Function() send) async {
    if (isDisposed()) {
      _eventInFlight = false;
      return;
    }
    final completer = Completer<void>();
    _eventCompleter = completer;
    try {
      send();
      await completer.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          debugPrint('[JsWidgetBridge] callEvent timeout');
        },
      );
    } finally {
      if (identical(_eventCompleter, completer)) {
        _eventCompleter = null;
      }
      _eventInFlight = false;
    }
  }

  /// Releases all timers, tickers and 3D scene controllers owned by the bridge.
  /// The bridge is dead afterwards: late RAF requests (a JS tick still
  /// draining on the QuickJS FFI callback thread) are dropped permanently.
  /// For the pre-run reset used by widget reloads see [resetForRun].
  void dispose() {
    _intervals.dispose();
    _raf.dispose();
    _resetSceneState();
  }

  /// Resets per-run state while keeping the bridge usable. The QuickJS
  /// backend calls this at the top of [run] so a widget reload on the same
  /// engine starts with fresh timers and scenes; a later RAF request
  /// restarts the ticker normally.
  void resetForRun() {
    _intervals.dispose();
    _raf.reset();
    _resetSceneState();
  }

  void _resetSceneState() {
    _threeAssetCache.clear();
    for (final controller in _sceneControllers.values) {
      controller.dispose();
    }
    _sceneControllers.clear();
    threeHost?.disposeEngine(threeEngineId);
    final pending = _eventCompleter;
    _eventCompleter = null;
    if (pending != null && !pending.isCompleted) {
      pending.complete();
    }
  }

  /// Test seam: stops interval timers and the RAF ticker without disposing
  /// scene controllers or ending the RAF lane (see
  /// QuickjsWidgetEngineBackend.debugStopTimers).
  @visibleForTesting
  void debugStopTimers() {
    _intervals.dispose();
    _raf.reset();
  }

  Map<String, dynamic> _parseArgs(dynamic args) {
    // dispatch() already removed the routing tag from native map payloads.
    // Those maps are read-only for the duration of the handler, so avoid a
    // second full map allocation on every storage/RAF/host-call message.
    if (args is Map<String, dynamic> && !args.containsKey('iid')) return args;
    final decoded = (args is Map)
        ? Map<String, dynamic>.from(args)
        : jsonDecode(args?.toString() ?? '{}') as Map<String, dynamic>;
    // Drop the bootstrap's cross-engine routing tag — widget-facing
    // payloads must not leak it into state, titles, or exported data.
    if (decoded.containsKey('iid')) decoded.remove('iid');
    return decoded;
  }

  void _handleRender(dynamic args) {
    try {
      final tree = _parseArgs(args);
      onRender(tree);
    } catch (e) {
      debugPrint('[JsWidgetBridge] render error: $e');
    }
  }

  Future<void> _handleFetch(dynamic args) async {
    final req = _parseArgs(args);
    final id = req['id'] as String;
    if (!isPermissionAllowed('fetch')) {
      resolveCallback(id, {
        '__error': 'fetchJson is disabled in Settings → Apps & Widgets',
      });
      return;
    }
    final url = req['url'] as String;
    final method = (req['method'] as String? ?? 'GET').toUpperCase();
    final headers = (req['headers'] as Map?)?.cast<String, String>() ?? {};
    // Optional request body (POST/PATCH/PUT) — forwarded end-to-end so
    // product APIs (rename, top-up) work, not only read-only fetches.
    final body = req['body'] as String?;
    await fetchHandler(id, url, method, headers, body);
  }

  /// Routes `jsr.hostCall(name, args)` to the host's [onHostCall]. The
  /// response (or thrown error) round-trips through the standard
  /// resolveCallback → `__jsr_resolve` path, so it works identically on
  /// the VM engines and the web worker.
  ///
  /// `voxel.*` names are intercepted first: the voxel world is a core
  /// capability (bridge-owned [voxelWorld] feeding the `voxel` renderer
  /// node), not a host capability. Older runtimes without the interceptor
  /// reject these names when no host handler exists — widgets probe with
  /// `voxel.attach` and degrade gracefully.
  /// Direct binary delivery from engines that crossed the bytes lane
  /// (QuickJS FFI typed-array host function) — skips channel parsing
  /// entirely. The [data] view may be call-scoped on some engines:
  /// handlers must not retain it without copying.
  void dispatchBinary(String name, Uint8List data) {
    if (name == 'audio.synth') {
      _handleAudioSynthesis(data);
      return;
    }
    if (name == 'three.r1') {
      _submitThree(data);
      return;
    }
    // The voxel world is a core capability: its binary lane is routed
    // here (mirroring the JSON `voxel.*` interception) instead of
    // reaching the host's [onHostCallBinary] handler.
    if (name.startsWith('voxel.')) {
      voxelWorld.handleHostCallBinary(name, data);
      return;
    }
    onHostCallBinary?.call(name, data);
  }

  /// Fire-and-forget binary side channel: payload is `<name> <base64>`.
  /// No JSON body, no promise round trip — the cheapest JS->Dart lane for
  /// high-frequency bulk data. Pairs with [onHostCallBinary].
  void _handleHostCallBinary(dynamic payload) {
    if (payload is! String) return;
    final sep = payload.indexOf(' ');
    if (sep <= 0) return;
    final name = payload.substring(0, sep);
    Uint8List data;
    try {
      data = base64Decode(payload.substring(sep + 1));
    } catch (_) {
      return; // Malformed payload: drop silently, the lane is lossy-tolerant.
    }
    if (name == 'audio.synth') {
      _handleAudioSynthesis(data);
      return;
    }
    if (name == 'three.r1') {
      _submitThree(data);
      return;
    }
    if (name == 'three.1b') {
      // ADR-0003 decision 4: the batched G1 lane of the ANGLE 1B host,
      // routed beside three.r1. Non-1B hosts drop it by default.
      threeHost?.submit1B(threeEngineId, data);
      return;
    }
    onHostCallBinary?.call(name, data);
  }

  void _handleAudioSynthesis(Uint8List data) {
    final parsed = JsAudioSynthesis.parseEnvelope(data);
    if (parsed == null) return; // Lossy lane: malformed payloads drop.
    final (synthesis, requestId) = parsed;
    if (onAudioSynthesis == null) {
      scheduleMicrotask(() {
        resolveCallback(requestId, {
          '__error': 'audio synthesis is not supported by this host',
        });
      });
      return;
    }
    try {
      onAudioSynthesis!(synthesis);
      final result = {
        'name': synthesis.name,
        'sampleRate': synthesis.sampleRate,
        'channels': synthesis.channels,
        'frames': synthesis.frames,
        'durationMs':
            (synthesis.durationSeconds * Duration.millisecondsPerSecond)
                .round(),
      };
      // The native QuickJS lane invokes this from inside a JS FFI callback;
      // resolving re-enters the runtime, so defer until the current JS
      // stack unwinds. Web/isolate paths are already asynchronous.
      scheduleMicrotask(() => resolveCallback(requestId, result));
    } catch (e) {
      scheduleMicrotask(() {
        resolveCallback(requestId, {'__error': e.toString()});
      });
    }
  }

  void _submitThree(Uint8List data) {
    final host = threeHost;
    if (host == null) return;
    // Small envelopes dominate the stream; do not allocate a Stopwatch for
    // them just to support the large-packet diagnostic below.
    final ssw = data.length > 200000 ? (Stopwatch()..start()) : null;
    try {
      // Native typed-array views are call-scoped. The host may retain data
      // for coalescing/GPU upload, so ownership crosses with an explicit copy.
      host.submit(threeEngineId, Uint8List.fromList(data));
      if (ssw != null) {
        debugPrint(
          '[lane-prof] three.r1 submit ${data.length}B '
          'copy+submit=${ssw.elapsedMilliseconds}ms',
        );
      }
    } catch (error) {
      // The lossy fire-and-forget lane rejects malformed/untrusted packets
      // without tearing down JS execution or logging their raw bytes.
      debugPrint('[JsWidgetBridge] dropped THREE packet: $error');
    }
  }

  Future<void> _handleHostCall(dynamic args) async {
    final req = _parseArgs(args);
    final id = req['id'] as String;
    final name = req['name'] as String? ?? '';
    if (name.startsWith('voxel.')) {
      try {
        resolveCallback(
          id,
          voxelWorld.handleHostCall(
            name,
            (req['args'] as Map?)?.cast<String, dynamic>() ?? const {},
          ),
        );
      } catch (e) {
        resolveCallback(id, {'__error': e.toString()});
      }
      return;
    }
    if (name == 'three.asset') {
      await _handleThreeAsset(id, req);
      return;
    }
    if (name == 'three.canvas2d') {
      await _handleThreeCanvas2D(id, req);
      return;
    }
    final handler = onHostCall;
    if (handler == null) {
      resolveCallback(id, {
        '__error': 'hostCall is not supported by this host',
      });
      return;
    }
    try {
      final result = await handler(
        req['name'] as String,
        (req['args'] as Map?)?.cast<String, dynamic>() ?? const {},
      );
      resolveCallback(id, result ?? const <String, dynamic>{});
    } catch (e) {
      resolveCallback(id, {'__error': e.toString()});
    }
  }

  Future<void> _handleThreeCanvas2D(
    String id,
    Map<String, dynamic> request,
  ) async {
    final host = threeHost;
    if (host == null) {
      resolveCallback(id, const {'__error': 'three.unsupported: canvas2d'});
      return;
    }
    try {
      final arguments =
          (request['args'] as Map?)?.cast<String, dynamic>() ?? const {};
      if (arguments['action'] == 'decodeImage') {
        debugPrint(
          '[canvas2d] decodeImage ${arguments['canvasId']} '
          'bytes=${(arguments['data'] as String?)?.length ?? 0}',
        );
      }
      final result = await host.rasterizeCanvas2D(threeEngineId, arguments);
      final bytes = result.data;
      resolveCallback(id, {
        'engineId': result.engineId,
        'surfaceId': result.surfaceId,
        'canvasId': result.canvasId,
        'generation': result.generation,
        'requestId': result.requestId,
        'width': result.width,
        'height': result.height,
        'stale': result.stale,
        'data': bytes == null ? null : base64Encode(bytes),
      });
    } catch (error) {
      debugPrint('[canvas2d] host error: $error');
      resolveCallback(id, {'__error': error.toString()});
    }
  }

  Future<void> _handleThreeAsset(
    String id,
    Map<String, dynamic> request,
  ) async {
    if (threeHost == null) {
      resolveCallback(id, const {'__error': 'three.unsupported: host'});
      return;
    }
    try {
      final arguments =
          (request['args'] as Map?)?.cast<String, dynamic>() ?? const {};
      final url = arguments['url'] as String? ?? '';
      _validateThreeAssetUrl(url);
      resolveCallback(id, await _threeAssetResponse(url));
    } catch (error) {
      resolveCallback(id, {'__error': error.toString()});
    }
  }

  Future<Map<String, dynamic>> _threeAssetResponse(String url) {
    final key = '$threeEngineId\n$url';
    final cached = _threeAssetCache.remove(key);
    if (cached != null) {
      // LinkedHashMap insertion order is the LRU order.
      _threeAssetCache[key] = cached;
      return cached;
    }
    final host = threeHost!;
    final response = host.loadAsset(threeEngineId, url).then((asset) {
      final bsw = Stopwatch()..start();
      final encoded = base64Encode(asset.data);
      debugPrint(
        '[lane-prof] three.asset $url ${asset.data.length}B '
        'b64Encode=${bsw.elapsedMilliseconds}ms',
      );
      return <String, dynamic>{
        'data': encoded,
        'mimeType': asset.mimeType,
        'width': asset.width,
        'height': asset.height,
      };
    });
    _threeAssetCache[key] = response;
    if (_threeAssetCache.length > _maxThreeAssetCacheEntries) {
      _threeAssetCache.remove(_threeAssetCache.keys.first);
    }
    // Failed requests must be retryable; successful responses remain shared
    // until the per-run LRU is reset or evicted.
    response.then(
      (_) {},
      onError: (_, __) {
        if (identical(_threeAssetCache[key], response)) {
          _threeAssetCache.remove(key);
        }
      },
    );
    return response;
  }

  void _validateThreeAssetUrl(String url) {
    final uri = Uri.tryParse(url);
    if (url.isEmpty || uri == null) {
      throw const FormatException('THREE asset url is empty or invalid');
    }
    final network = uri.scheme == 'http' || uri.scheme == 'https';
    if (network && !isPermissionAllowed('fetch')) {
      throw StateError('THREE network assets are disabled');
    }
  }

  /// `jsr.capture()` — self-screenshot of the widget's rendered tree.
  /// Fire-and-forget at the bridge level ON PURPOSE: a host may complete
  /// the capture much later (the CLI rasterizes in a separate test phase),
  /// and an awaited channel would stall the whole message queue until it
  /// finishes (starving `__jsr_event_done` → every callEvent hangs). The
  /// JS promise resolves via resolveCallback whenever the work is done.
  void _handleCapture(dynamic args) {
    unawaited(_handleCaptureAsync(args));
  }

  Future<void> _handleCaptureAsync(dynamic args) async {
    final req = _parseArgs(args);
    final id = req['id'] as String;
    final opts =
        (req['opts'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};

    // Cinematic capture barrier (issue #8, ADR-0004 decision 4): the core
    // `jsr.three.cinematic` captureFrame(clock) tags its request with
    // `barrier: 'final-pass'`. Route it to [cinematicCaptureHost]; a host
    // without the capability resolves the NAMED error `cinematic.notCapturable`
    // — never an effect-free capture of the current tree.
    if (opts['barrier'] == 'final-pass') {
      final host = cinematicCaptureHost;
      if (host == null) {
        resolveCallback(id, {
          '__error':
              'cinematic.notCapturable: this host provides no cinematic capture barrier (JsRuntimeConfig.cinematicCaptureHost is unset)',
        });
        return;
      }
      final clock =
          (opts['clock'] as Map?)?.cast<String, dynamic>() ??
          const <String, dynamic>{};
      final engineId = opts['engineId']?.toString() ?? '';
      try {
        resolveCallback(id, await host.capture(engineId, clock));
      } catch (e) {
        resolveCallback(id, {'__error': e.toString()});
      }
      return;
    }

    final handler = captureHandler;
    if (handler == null) {
      resolveCallback(id, {'__error': 'capture is not supported by this host'});
      return;
    }
    try {
      resolveCallback(id, await handler(opts));
    } catch (e) {
      resolveCallback(id, {'__error': e.toString()});
    }
  }

  void _handleStorageGet(dynamic args) {
    if (!isPermissionAllowed('storage')) {
      final req = _parseArgs(args);
      resolveCallback(req['id'] as String, {
        '__error': 'storage is disabled in Settings → Apps & Widgets',
      });
      return;
    }
    _store.handleGet(_parseArgs(args));
  }

  void _handleStorageSet(dynamic args) {
    if (!isPermissionAllowed('storage')) return;
    _store.handleSet(_parseArgs(args));
  }

  void _handleSetTitle(dynamic title) {
    onSetTitle(title?.toString() ?? '');
  }

  void _handleEventDone(dynamic args) {
    final ec = _eventCompleter;
    if (ec != null && !ec.isCompleted) {
      ec.complete();
    }
    // Don't null _eventCompleter here — _runEvent's finally block handles that.
    // Nulling here caused a race: on macOS (merged thread), the JSC bridge
    // callback could fire DURING rt.evaluate() inside send(), processing the
    // event_done microtask before send() returned. The _runEvent finally
    // would then see _eventCompleter already null and skip completing it.
  }

  void _handleExportState(dynamic args) => _store.handleExportState(args);

  void _handleLog(dynamic args) {
    onLog(args?.toString() ?? '');
  }

  void _handleSetInterval(dynamic args) {
    final req = _parseArgs(args);
    _intervals.schedule(
      req['id'] as String,
      (req['ms'] as num?)?.toInt() ?? 1000,
      once: req['once'] == true,
    );
  }

  void _handleClearInterval(dynamic id) {
    _intervals.cancel(id?.toString() ?? '');
  }

  void _handleRaf(dynamic args) {
    final req = _parseArgs(args);
    _raf.requestFrame(req['id'] as String);
  }

  void _handleCaf(dynamic id) {
    _raf.cancelFrame(id?.toString() ?? '');
  }

  Future<void> _handleSecretsGet(dynamic args) async {
    final req = _parseArgs(args);
    final id = req['id'] as String;
    if (!isPermissionAllowed('secrets')) {
      resolveCallback(id, {
        '__error': 'secrets is disabled in Settings → Apps & Widgets',
      });
      return;
    }
    await secretsGetHandler(id, req['key'] as String);
  }

  Future<void> _handleSecretsSet(dynamic args) async {
    final req = _parseArgs(args);
    final id = req['id'] as String;
    if (!isPermissionAllowed('secrets')) {
      resolveCallback(id, false);
      return;
    }
    await secretsSetHandler(id, req['key'] as String, req['value']);
  }

  Future<void> _handleLoadAsset(dynamic args) async {
    final req = _parseArgs(args);
    final id = req['id'] as String;
    final assetPath = req['path'] as String? ?? '';
    await loadAssetHandler(id, assetPath);
  }

  Future<void> _handleExec(dynamic args) async {
    final req = _parseArgs(args);
    final id = req['id'] as String;
    final cmd = req['cmd'] as String? ?? '';
    await execHandler(id, cmd);
  }

  Future<void> _handleOpenUrl(dynamic args) async {
    final req = _parseArgs(args);
    final id = req['id'] as String;
    final url = req['url'] as String? ?? '';
    final handler = openUrlHandler;
    if (handler == null) {
      resolveCallback(id, {'__error': 'openUrl is not supported by this host'});
      return;
    }
    if (url.isEmpty) {
      resolveCallback(id, {'__error': 'openUrl: empty url'});
      return;
    }
    await handler(id, url);
  }

  void _handleScene3dCommand(dynamic args) {
    final host = js3dHost;
    if (host == null) {
      debugPrint('[JsWidgetBridge] scene3d command ignored: no Js3dHost set');
      return;
    }
    final req = _parseArgs(args);
    final kind = req['kind'] as String? ?? '';
    final sceneId = req['sceneId'] as String? ?? '';
    if (sceneId.isEmpty) {
      debugPrint('[JsWidgetBridge] scene3d command ignored: missing sceneId');
      return;
    }
    _dispatchScene3dCommand(host, kind, sceneId, req);
  }

  void _dispatchScene3dCommand(
    Js3dHost host,
    String kind,
    String sceneId,
    Map<String, dynamic> req,
  ) {
    switch (kind) {
      case 'create':
        _sceneControllers[sceneId]?.dispose();
        _sceneControllers[sceneId] = host.createController(
          sceneId,
          (req['payload'] as Map? ?? {}).cast<String, dynamic>(),
        );
      case 'destroy':
        _sceneControllers.remove(sceneId)?.dispose();
      case 'setTransforms':
        // Batched transforms: fan out one message into per-model setTransform
        // commands so hosts only implement a single mutation path.
        _fanOutSetTransforms(sceneId, req['payload']);
      default:
        _applyScene3dModelCommand(kind, sceneId, req['payload']);
    }
  }

  void _fanOutSetTransforms(String sceneId, dynamic payload) {
    final controller = _sceneControllers[sceneId];
    if (controller == null) return;
    final items = ((payload as Map?)?['items'] as List?) ?? const [];
    for (final item in items) {
      if (item is! Map) continue;
      final m = item.cast<String, dynamic>();
      controller.apply(
        Js3dCommand(
          kind: 'setTransform',
          sceneId: sceneId,
          modelId: m['modelId'] as String?,
          payload: m,
        ),
      );
    }
  }

  void _applyScene3dModelCommand(String kind, String sceneId, dynamic payload) {
    if (!_modelCommandKinds.contains(kind)) {
      debugPrint('[JsWidgetBridge] unknown scene3d command: $kind');
      return;
    }
    _applyScene3dToController(kind, sceneId, payload);
  }

  static const Set<String> _modelCommandKinds = {
    'addModel',
    'removeModel',
    'setTransform',
    'playAnimation',
    'stopAnimation',
    'setCamera',
    'setLight',
  };

  void _applyScene3dToController(String kind, String sceneId, dynamic payload) {
    final controller = _sceneControllers[sceneId];
    if (controller == null) return;
    final p = (payload as Map? ?? {}).cast<String, dynamic>();
    controller.apply(
      Js3dCommand(
        kind: kind,
        sceneId: sceneId,
        modelId: p['modelId'] as String?,
        payload: p,
      ),
    );
  }
}

/// `jsr.storage` / `jsr.exportState` channel state: the persistent storage
/// map and the last exported state snapshot.
class JsStorageChannel {
  JsStorageChannel({required Map<String, dynamic> initialStorage})
    : storage = Map<String, dynamic>.from(initialStorage);

  final Map<String, dynamic> storage;
  Map<String, dynamic>? _exportedState;

  Map<String, dynamic>? get exportedState => _exportedState == null
      ? null
      : Map<String, dynamic>.from(_exportedState!);

  void handleGet(Map<String, dynamic> req) {
    final id = req['id'] as String;
    final key = req['key'] as String;
    storageRead(id, key);
  }

  void handleSet(Map<String, dynamic> req) {
    storage[req['key'] as String] = req['value'];
    storageChanged(Map<String, dynamic>.from(storage));
  }

  void handleExportState(dynamic args) {
    try {
      _exportedState = args is Map
          ? Map<String, dynamic>.from(args)
          : Map<String, dynamic>.from(parseFallback(args));
    } catch (_) {
      _exportedState = null;
    }
  }

  /// Wired by the bridge: parses non-map payloads into a map
  /// (JSON-encoded channel arguments).
  dynamic Function(dynamic) parseFallback = (_) => const {};

  /// Wired by the bridge: resolves the JS promise for a storage read.
  void Function(String id, String key) storageRead = (_, __) {};

  /// Wired by the bridge: notifies the host about a storage write.
  void Function(Map<String, dynamic>) storageChanged = (_) {};
}

/// Drives `setTimeout`/`setInterval` callbacks: one timer per id, replaced
/// on re-schedule, stopped on dispose.
class JsIntervalScheduler {
  JsIntervalScheduler({this.onTick, this.shouldStop});

  /// Fires `(id)` when a timer elapses.
  void Function(String id)? onTick;

  /// Whether the owning bridge is disposed (skips firing).
  bool Function()? shouldStop;

  final _timers = <String, Timer>{};

  void schedule(String id, int ms, {bool once = false}) {
    final duration = Duration(milliseconds: ms);
    _timers[id]?.cancel();
    if (once) {
      _timers[id] = Timer(duration, () {
        _timers.remove(id);
        if (shouldStop?.call() ?? false) return;
        onTick?.call(id);
      });
    } else {
      _timers[id] = Timer.periodic(duration, (_) {
        if (shouldStop?.call() ?? false) return;
        onTick?.call(id);
      });
    }
  }

  void cancel(String id) {
    _timers[id]?.cancel();
    _timers.remove(id);
  }

  void dispose() {
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
  }
}

/// Drives `requestAnimationFrame` callbacks through a [Ticker]: frames are
/// requested by id, fired once per tick in registration order, and the
/// ticker stops itself when no frames are pending.
class JsRafScheduler with WidgetsBindingObserver {
  JsRafScheduler({this.onTick, this.shouldStop});

  /// Fires `(id, elapsedMs)` for each requested frame.
  void Function(String id, int elapsedMs)? onTick;

  /// Whether the owning bridge is disposed (stops the ticker).
  bool Function()? shouldStop;

  Ticker? _ticker;

  /// Set by [dispose]. Late RAF requests (a JS tick still draining on the
  /// QuickJS FFI callback thread while the host tree is tearing down) must
  /// not restart a ticker on a disposed tree — the scheduler binding treats
  /// that as a leaked transient callback.
  bool _disposed = false;

  /// Whether the lifecycle observer is registered with the binding. The
  /// scheduler is constructed as a plain field (possibly before any binding
  /// exists in plain `test()` bodies), so registration is deferred to the
  /// first frame request.
  bool _observerRegistered = false;
  final _pending = <String, bool>{};

  // Monotonic timestamp folding. The Ticker's elapsed resets when the
  // ticker restarts (it stops after a few idle frames — a slow
  // host->worker->host rAF re-request round trip under load used to send
  // timestamps BACKWARDS, widgets clamped dt to 0, and movement silently
  // slowed under raster pressure). We keep the ticker's own clock (it is
  // the fake test clock under flutter_test — a wall Stopwatch would freeze
  // game time in pumped tests) and fold each restart into an epoch base.
  int _tickerEpochBase = 0;
  int _lastTickerElapsed = -1;
  int _lastSentMs = -1;

  // Grace ticks before stopping an idle ticker. The isolate backend's rAF
  // re-request is an asynchronous worker->host->worker round trip: a widget
  // that re-requests every frame can legitimately miss MANY vsyncs while
  // that message is in flight (under host load or in fake-async tests the
  // delivery can lag well past three frames). Stopping too early froze
  // animated widgets on the isolated backend after a few frames (and could
  // starve the very first frame). One second of true idleness still stops
  // the ticker, so idle engines keep their zero-tick cost.
  int _emptyTicks = 0;
  static const int _stopAfterEmptyTicks = 60;

  void requestFrame(String id) {
    if (_disposed) return;
    _pending[id] = true;
    _ensureTicker();
  }

  void cancelFrame(String id) {
    _pending.remove(id);
    if (_pending.isEmpty) _ticker?.stop();
  }

  /// Stops the ticker and clears pending frames WITHOUT ending the lane:
  /// a later [requestFrame] restarts ticking. Used for widget reloads on
  /// the same engine (run() resets the bridge between runs — including
  /// reviving a lane a previous dispose() ended) and for the
  /// debugStopTimers test seam.
  void reset() {
    _disposed = false;
    _ticker?.dispose();
    _ticker = null;
    _pending.clear();
  }

  /// Ends the lane permanently: late RAF requests (a JS tick still draining
  /// on the QuickJS FFI callback thread while the host tree tears down) are
  /// dropped instead of restarting a ticker on a disposed tree.
  void dispose() {
    _disposed = true;
    if (_observerRegistered) {
      WidgetsBinding.instance.removeObserver(this);
      _observerRegistered = false;
    }
    _ticker?.dispose();
    _ticker = null;
    _pending.clear();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // While the app is hidden/paused the binding refuses to schedule frames
    // (framesEnabled == false): a Ticker started then is active but never
    // ticks, and a later requestFrame would double-start it. Requests made
    // in that state stay queued in _pending; on resume the ticker restarts
    // and they deliver.
    if (state == AppLifecycleState.resumed &&
        _pending.isNotEmpty &&
        !_disposed) {
      _ensureTicker();
    }
  }

  void _ensureTicker() {
    if (_disposed) return;
    if (!_observerRegistered) {
      // Registered lazily: the scheduler is constructed as a plain field and
      // plain `test()` bodies may run before any binding exists.
      WidgetsBinding.instance.addObserver(this);
      _observerRegistered = true;
    }
    // Note: ticker startup is NOT gated on SchedulerBinding.framesEnabled.
    // scheduleFrameCallback is not gated on it either, so the ticker fires
    // whenever the binding produces a frame (vsync in a live app,
    // handleBeginFrame in flutter_test — AutomatedTestWidgetsFlutterBinding
    // on chrome reports framesEnabled == false while still pumping frames;
    // gating here deadlocked RAF in real-worker web tests). A hidden app
    // simply produces no frames and the ticker idles. The guard below only
    // prevents double-starting an already-active ticker (asserts in debug).
    final existing = _ticker;
    if (existing != null) {
      if (!existing.isTicking && !existing.isActive) existing.start();
      return;
    }
    _ticker = Ticker(_onTick)..start();
  }

  void _onTick(Duration elapsed) {
    if (shouldStop?.call() ?? false) {
      _ticker?.stop();
      return;
    }
    if (_pending.isEmpty) {
      if (++_emptyTicks >= _stopAfterEmptyTicks) _ticker?.stop();
      return;
    }
    _emptyTicks = 0;
    final e = elapsed.inMilliseconds;
    if (e < _lastTickerElapsed) _tickerEpochBase += _lastTickerElapsed + 1;
    _lastTickerElapsed = e;
    var ms = _tickerEpochBase + e;
    if (ms <= _lastSentMs) ms = _lastSentMs + 1;
    _lastSentMs = ms;
    // The usual widget has exactly one outstanding RAF. Avoid allocating a
    // temporary key list in that case; multi-subscriber ticks still snapshot
    // keys because callbacks may register/cancel IDs reentrantly.
    if (_pending.length == 1) {
      final id = _pending.keys.first;
      _pending.clear();
      onTick?.call(id, ms);
      return;
    }
    final ids = List<String>.from(_pending.keys);
    _pending.clear();
    for (final id in ids) {
      onTick?.call(id, ms);
    }
  }
}
