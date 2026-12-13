import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_js/flutter_js.dart';

import 'package:js_widget_runtime/src/defaults/vm_default_handlers.dart';
import 'package:js_widget_runtime/src/model/js_runtime_config.dart';
import 'package:js_widget_runtime/src/model/js_three_backend.dart';
import 'package:js_widget_runtime/src/runtime/js_widget_bootstrap.dart';
import 'package:js_widget_runtime/src/runtime/js_widget_bridge.dart';
import 'package:js_widget_runtime/src/renderer/nodes/js_voxel_node.dart';
import 'package:js_widget_runtime/src/runtime/js_widget_engine_backend.dart';

/// VM JS engine backend backed by `flutter_js` (QuickJS / JavascriptCore).
class FlutterJsWidgetEngineBackend implements JsWidgetEngineBackend {
  FlutterJsWidgetEngineBackend({required JsRuntimeConfig config})
    : _config = config {
    _bridge = JsWidgetBridge(
      widgetId: config.widgetId,
      onRender: config.onRender,
      onSetTitle: config.onSetTitle,
      onStorageUpdate: config.onStorageUpdate,
      onLog: (msg) => _handleLog(msg),
      isDisposed: () => _disposed,
      appDir: config.appDir,
      isPermissionAllowed: config.isPermissionAllowed ?? _allowAll,
      resolveCallback: (id, value) async {},
      fetchHandler: (id, url, method, headers, [body]) async {},
      secretsGetHandler: (id, key) async {},
      secretsSetHandler: (id, key, value) async {},
      loadAssetHandler: (id, path) async {},
      execHandler: (id, cmd) async {},
      openUrlHandler: (id, url) async {},
      onHostCall: config.onHostCall,
      onHostCallBinary: config.onHostCallBinary,
      onAudioSynthesis: config.onAudioSynthesis,
      captureHandler: config.captureHandler,
      cinematicCaptureHost: config.cinematicCaptureHost,
      intervalTickHandler: (id) {},
      rafTickHandler: (id, elapsedMs) {},
      js3dHost: config.js3dHost,
      threeHost: config.threeHost,
      initialStorage: config.initialStorage,
    );
  }

  static bool _allowAll(String _) => true;

  JsRuntimeConfig _config;
  late final JsWidgetBridge _bridge;

  /// 1B probe (a): the flutter_js channel returns asynchronously — 1B is
  /// never selected on this backend (ADR-0003).
  @override
  bool get hasSyncBinaryLane => false;

  @override
  void prepareThreeBackend(JsThreeBackendSelection selection) {
    // The ladder already selected r1 on this backend; nothing to prepare.
  }

  @override
  void setEngineInstanceId(String instanceId) {
    _config = _config.copyWith(instanceId: instanceId);
    _bridge.threeEngineId = instanceId;
  }

  JavascriptRuntime? _runtime;
  bool _disposed = false;
  final List<Map<String, dynamic>> _consoleLogs = [];
  static const int _maxLogs = 200;

  @override
  Future<void> init() async {
    // Initialization happens lazily in [run].
  }

  @override
  List<Map<String, dynamic>> flushLogs() {
    final logs = List<Map<String, dynamic>>.from(_consoleLogs);
    _consoleLogs.clear();
    return logs;
  }

  @override
  List<Map<String, dynamic>> peekLogs() =>
      List<Map<String, dynamic>>.from(_consoleLogs);

  @override
  Map<String, dynamic>? get exportedState => _bridge.exportedState;

  @override
  JsVoxelWorld? get voxelWorld => _bridge.voxelWorld;

  @override
  void updateTheme(Map<String, dynamic> colors) {
    final rt = _runtime;
    if (rt == null || _disposed) return;
    try {
      rt.evaluate(JsWidgetBridge.updateThemeJs(colors));
      rt.executePendingJob();
    } catch (e) {
      debugPrint('[FlutterJsWidgetEngineBackend] updateTheme error: $e');
    }
  }

  @override
  Future<void> run(
    String widgetJs, {
    String? hostBootstrapJs,
    Map<String, dynamic> initialTheme = const {},
  }) async {
    // Detach the old runtime without releasing its native context yet.
    // The native JSContextGroup release is deferred to after the new
    // runtime is fully initialized — releasing synchronously inside
    // run() causes SIGSEGV because the old evaluate()/executePendingJob()
    // may still be on the native stack.
    final oldRuntime = _runtime;
    _disposed = true;
    // Reset timers/scenes but keep the bridge usable — dispose() would end
    // the RAF lane permanently and the widget that runs below needs it
    // (same contract as the QuickJS backend's run()).
    _bridge.resetForRun();
    _runtime = null;

    _disposed = false;
    _consoleLogs.clear();

    try {
      final runtime = getJavascriptRuntime();
      runtime.enableHandlePromises();
      _runtime = runtime;
      debugPrint(
        '[FlutterJsWidgetEngineBackend] starting ${runtime.runtimeType}',
      );
      _setupBridges(runtime);

      // Inject a unique instance ID before bootstrap so jsr.render can tag
      // every render tree with it. On macOS (JSC), sendMessage is process-
      // global — render from engine A can arrive at engine B's bridge.
      // The __iid tag lets the Dart side filter cross-engine render leaks.
      runtime.evaluate(
        'var __IID="${_config.instanceId ?? _config.widgetId}";',
      );
      final bootstrapResult = runtime.evaluate(kJsWidgetBootstrap);
      if (bootstrapResult.isError) {
        debugPrint(
          '[FlutterJsWidgetEngineBackend] bootstrap error: ${bootstrapResult.stringResult}',
        );
      }
      updateTheme(initialTheme);

      final hostBootstrap = hostBootstrapJs ?? '';
      final code =
          '''
(function() {
  try {
    $hostBootstrap
    $widgetJs
  } catch(e) {
    jsr.showError('Widget error: ' + (e.message || String(e)));
  }
})();
''';
      debugPrint('[FlutterJsWidgetEngineBackend] evaluating widget code...');
      final result = runtime.evaluate(code);
      if (result.isError) {
        debugPrint(
          '[FlutterJsWidgetEngineBackend] widget eval error: ${result.stringResult}',
        );
      }
      runtime.executePendingJob();
      debugPrint(
        '[FlutterJsWidgetEngineBackend] widget code done, uiTree set: $_disposed',
      );
    } catch (e) {
      debugPrint('[FlutterJsWidgetEngineBackend] startup error: $e');
      rethrow;
    } finally {
      // Now that the new runtime is fully initialized, release the old one.
      if (oldRuntime != null) {
        _scheduleNativeRelease(oldRuntime);
      }
    }
  }

  @override
  Future<void> callEvent(
    String actionId, [
    Map<String, dynamic>? payload,
  ]) async {
    final rt = _runtime;
    if (rt == null || _disposed) return;
    final encodedAction = jsonEncode(actionId);
    final encodedPayload = jsonEncode(payload ?? {});
    // Re-check _isLive right before evaluate — the engine may have been
    // disposed between the async entry point and here (offscreen capture
    // dispose, panel switch, etc).
    if (!_isLive(rt)) return;
    try {
      rt.evaluate(
        '(function(){'
        'var __h=jsr._handler||(typeof handleEvent==="function"?handleEvent:null);'
        'if(!__h){return;}'
        'try{'
        'var __r=__h($encodedAction,$encodedPayload);'
        'if(__r&&typeof __r.then==="function"){__r.then(function(){},function(e){});}'
        '}catch(e){}'
        '})();',
      );
      rt.executePendingJob();
    } catch (e) {
      debugPrint('[FlutterJsWidgetEngineBackend] callEvent error: $e');
    }
  }

  @override
  void dispatchHostEvent(String target, Map<String, dynamic> payload) {
    final rt = _runtime;
    if (rt == null || _disposed) return;
    try {
      rt.evaluate(hostEventJs(target, payload));
      rt.executePendingJob();
    } catch (e) {
      debugPrint('[FlutterJsWidgetEngineBackend] host event error: $e');
    }
  }

  /// Builds the JS snippet that delivers a host event to bootstrap listeners
  /// (`jsr.onKey`, `jsr.scene3d.onTap`). Extracted for unit testing.
  static String hostEventJs(String target, Map<String, dynamic> payload) =>
      'if(typeof __jsrHostEvent==="function"){'
      '__jsrHostEvent(${jsonEncode(target)},${jsonEncode(payload)});'
      '}';

  @override
  Future<void> dispose() async {
    _disposed = true;
    _unregisterRoute();
    _bridge.dispose();
    final rt = _runtime;
    _runtime = null;
    if (rt != null) {
      // Deferred release: if dispose() is called from within a native JSC
      // callback (e.g. bridge channel → dispatch → dispose chain), releasing
      // synchronously frees the JSContextGroup out from under the callback.
      _scheduleNativeRelease(rt);
    }
  }

  void _unregisterRoute() {
    final iid = _config.instanceId ?? _config.widgetId;
    final route = _routesByIid[iid];
    if (route != null && identical(route.bridge, _bridge)) {
      route.disposed = true;
      _routesByIid.remove(iid);
    }
  }

  /// Releases the native runtime on the NEXT event-loop turn, after every
  /// pending microtask has drained.
  ///
  /// `scheduleMicrotask` runs in the SAME loop turn — promise-resolve
  /// callbacks queued by flutter_js (`future.then` → `evaluate(...)`) are
  /// also microtasks, so a microtask release could free the JSContextGroup
  /// while a sibling microtask was about to evaluate into it, crashing in
  /// `JSValueToStringCopy` with a dead `JSC::VM` (SIGSEGV seen in the wild
  /// on widget dispose). A timer event (`Future.delayed(Duration.zero)`)
  /// runs strictly after the microtask queue is empty, and the final
  /// `executePendingJob()` drain flushes any remaining JSC job queue before
  /// the release.
  void _scheduleNativeRelease(JavascriptRuntime rt) {
    Future<void>.delayed(Duration.zero, () {
      try {
        rt.executePendingJob();
      } catch (_) {}
      try {
        rt.dispose();
      } catch (_) {}
    });
  }

  // ── Private ──────────────────────────────────────────────────────────────

  /// True while [rt] is the current, not-yet-disposed runtime. Every deferred
  /// entry point (queued event sends, timer ticks, async resolve callbacks)
  /// must re-check this before touching the runtime: after [dispose] the
  /// native JSContextGroup is released and any call into it is a
  /// use-after-free, which Dart try/catch cannot intercept (SIGSEGV).
  bool _isLive(JavascriptRuntime rt) => !_disposed && identical(rt, _runtime);

  void _setupBridges(JavascriptRuntime rt) {
    _bridge.resolveCallback =
        _config.resolveCallback ??
        (id, value) => _resolveCallback(rt, id, value);
    _config.onResolveReady?.call(_bridge.resolveCallback);
    _bridge.fetchHandler = (id, url, method, headers, [body]) async {
      if (_config.fetchHandler != null) {
        await _config.fetchHandler!.call(id, url, method, headers, body);
        return;
      }
      await defaultVmFetchHandler(
        id,
        url,
        method,
        headers,
        _bridge.resolveCallback,
        body: body,
      );
    };
    _bridge.secretsGetHandler = (id, key) async {
      if (_config.secretsGetHandler != null) {
        await _config.secretsGetHandler!.call(id, key);
      }
    };
    _bridge.secretsSetHandler = (id, key, value) async {
      if (_config.secretsSetHandler != null) {
        await _config.secretsSetHandler!.call(id, key, value);
      }
    };
    _bridge.loadAssetHandler = (id, path) async {
      if (_config.loadAssetHandler != null) {
        await _config.loadAssetHandler!.call(id, path);
        return;
      }
      await defaultVmLoadAssetHandler(
        id,
        path,
        _config.appDir,
        _bridge.resolveCallback,
      );
    };
    _bridge.execHandler = (id, cmd) async {
      if (_config.execHandler != null) {
        await _config.execHandler!.call(id, cmd);
      }
    };
    _bridge.openUrlHandler = (id, url) async {
      if (_config.openUrlHandler != null) {
        await _config.openUrlHandler!.call(id, url);
        return;
      }
      await defaultVmOpenUrlHandler(id, url, _bridge.resolveCallback);
    };
    _bridge.intervalTickHandler = (id) => _handleIntervalTick(rt, id);
    _bridge.rafTickHandler = (id, elapsedMs) =>
        _handleRafTick(rt, id, elapsedMs);

    for (final channel in _bridge.handledChannels) {
      rt.setupBridge(channel, (args) {
        if (!_isLive(rt)) {
          debugPrint(
            '[WidgetEvent] bridge SKIP channel=$channel not live rt=${rt.hashCode} _runtime=${_runtime?.hashCode}',
          );
          return;
        }
        unawaited(_bridge.dispatch(channel, args));
      });
    }
    _installGlobalChannelRouter();
  }

  // ── Cross-engine message routing ─────────────────────────────────────────
  //
  // flutter_js 0.8.x (JSC backend) registers the native `sendMessage`
  // callback as a STATIC: every created runtime overwrites it, so all
  // messages from ALL live JS contexts dispatch through the LAST runtime's
  // channel map. With several engines alive (a board with multiple widgets),
  // messages from engine A were delivered to engine B — a weather widget's
  // fetch resolved into a neighbour widget and its UI stayed on the loading
  // spinner forever (verified by a two-engine repro test).
  //
  // The router below is installed into EVERY registered channel map (the
  // maps are public static state on JavascriptRuntime). It tags each call
  // with the receiving runtime id and forwards to the OWNING engine's
  // handler when the payload carries a different engine tag. Payloads are
  // tagged by the bootstrap's `sendMessage` shim with the engine `__IID`.

  /// Live engines by instance id (the `__IID` injected into each runtime).
  static final Map<String, _EngineRoute> _routesByIid = {};

  /// Bridges the (iid, channel) → dispatch entry for one live engine.
  static void _registerRoute(String iid, JsWidgetBridge bridge) {
    _routesByIid[iid] = _EngineRoute(bridge: bridge);
  }

  void _installGlobalChannelRouter() {
    final myIid = _config.instanceId ?? _config.widgetId;
    _registerRoute(myIid, _bridge);
    // Install/refresh a router row in every live channel map so whichever
    // map the static callback reads from, dispatch is iid-aware.
    final maps = JavascriptRuntime.channelFunctionsRegistered;
    for (final map in maps.values) {
      for (final channel in _bridge.handledChannels) {
        // Keep any existing per-engine handler as the fallback for
        // untagged messages (older bootstrap without the shim).
        final existing = map[channel];
        map[channel] = _routeMessage(myIid, channel, existing);
      }
    }
  }

  /// Builds the router closure for one channel.
  Function(dynamic) _routeMessage(
    String myIid,
    String channel,
    Function(dynamic)? fallback,
  ) {
    // Channels whose payload is a RAW string (not JSON) — the bootstrap's
    // iid wrapper wraps them as {iid, id}; unwrap back before delivery.
    final unwrapsRawId =
        channel == '__jsr_log' ||
        channel == '__jsr_set_title' ||
        channel == '__jsr_clear_interval' ||
        channel == '__jsr_caf' ||
        channel == '__jsr_host_call_binary';
    return (dynamic payload) {
      // Read identity before unwrapping: the raw payload itself has no iid.
      final iid = _payloadIid(payload);
      // JSC jsonDecodes the bootstrap wrapper before invoking the handler;
      // other flutter_js runtimes may pass its JSON string instead.
      if (unwrapsRawId && payload is Map<String, dynamic>) {
        if (payload.containsKey('iid') && payload.containsKey('id')) {
          payload = payload['id']?.toString();
        }
      } else if (unwrapsRawId && payload is String) {
        try {
          final decoded = jsonDecode(payload);
          if (decoded is Map<String, dynamic> &&
              decoded.containsKey('iid') &&
              decoded.containsKey('id')) {
            payload = decoded['id']?.toString();
          }
        } catch (_) {}
      }
      if (iid == null || iid == myIid) {
        // Untagged or ours — legacy per-engine path.
        return fallback?.call(payload);
      }
      final route = _routesByIid[iid];
      if (route == null || route.disposed) {
        // Destination engine is gone; drop with a breadcrumb.
        debugPrint(
          '[WidgetEvent] router DROP channel=$channel iid=$iid (engine gone)',
        );
        return null;
      }
      route.bridge.dispatch(channel, payload);
      return null;
    };
  }

  /// Extracts the `iid` field from a channel payload when present.
  static String? _payloadIid(dynamic payload) {
    if (payload is Map<String, dynamic>) {
      final v = payload['iid'];
      return v is String ? v : null;
    }
    if (payload is String) {
      try {
        final decoded = jsonDecode(payload);
        if (decoded is Map<String, dynamic>) {
          final v = decoded['iid'];
          return v is String ? v : null;
        }
      } catch (_) {}
    }
    return null;
  }

  void _handleLog(String msg) {
    debugPrint('[JsWidget:${_config.widgetId}] $msg');
    _consoleLogs.add({'ts': DateTime.now().millisecondsSinceEpoch, 'msg': msg});
    if (_consoleLogs.length > _maxLogs) _consoleLogs.removeAt(0);
    _config.onLog?.call(msg);
  }

  void _handleIntervalTick(JavascriptRuntime rt, String id) {
    if (!_isLive(rt)) return;
    try {
      rt.evaluate('__jsrInterval(${jsonEncode(id)})');
      rt.executePendingJob();
    } catch (_) {}
  }

  void _handleRafTick(JavascriptRuntime rt, String id, int elapsedMs) {
    if (!_isLive(rt)) return;
    try {
      rt.evaluate('__jsrRaf(${jsonEncode(id)},$elapsedMs)');
      rt.executePendingJob();
    } catch (e) {
      debugPrint('[FlutterJsWidgetEngineBackend] RAF tick error: $e');
    }
  }

  void _resolveCallback(JavascriptRuntime rt, String id, dynamic value) {
    if (!_isLive(rt)) return;
    try {
      rt.evaluate('__jsrResolve(${jsonEncode(id)},${jsonEncode(value)})');
      rt.executePendingJob();
    } catch (e) {
      debugPrint('[FlutterJsWidgetEngineBackend] resolve callback error: $e');
    }
  }
}

/// Routing entry for one live engine, keyed by its `__IID`.
class _EngineRoute {
  _EngineRoute({required this.bridge});

  final JsWidgetBridge bridge;
  bool disposed = false;
}
