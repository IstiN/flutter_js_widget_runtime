import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import 'package:js_widget_runtime/src/model/js_runtime_config.dart';
import 'package:js_widget_runtime/src/model/js_three_backend.dart';
import 'package:js_widget_runtime/src/runtime/js_widget_bootstrap.dart';
import 'package:js_widget_runtime/src/runtime/js_widget_bridge.dart';
import 'package:js_widget_runtime/src/renderer/nodes/js_voxel_node.dart';
import 'package:js_widget_runtime/src/renderer/nodes/three/web_three_host.dart';
import 'package:js_widget_runtime/src/runtime/js_widget_engine_backend.dart';
import 'package:js_widget_runtime/src/runtime/js_widget_engine_message.dart';
import 'package:js_widget_runtime/src/defaults/web_default_handlers.dart';

/// Web JS engine backend backed by a dedicated [web.Worker].
class WebWorkerJsWidgetEngineBackend implements JsWidgetEngineBackend {
  WebWorkerJsWidgetEngineBackend({required JsRuntimeConfig config})
    : _config = config,
      _consoleLogs = [] {
    _bridge = JsWidgetBridge(
      widgetId: config.widgetId,
      onRender: config.onRender,
      onSetTitle: config.onSetTitle,
      onStorageUpdate: config.onStorageUpdate,
      onLog: (msg) => _handleLog(msg),
      isDisposed: () => _disposed,
      appDir: config.appDir,
      isPermissionAllowed: config.isPermissionAllowed ?? _allowAll,
      resolveCallback:
          config.resolveCallback ?? (id, value) => _resolveCallback(id, value),
      fetchHandler: (id, url, method, headers, [body]) =>
          _handleFetch(id, url, method, headers, body),
      secretsGetHandler: (id, key) async {
        if (_config.secretsGetHandler != null) {
          await _config.secretsGetHandler!.call(id, key);
        }
      },
      secretsSetHandler: (id, key, value) async {
        if (_config.secretsSetHandler != null) {
          await _config.secretsSetHandler!.call(id, key, value);
        }
      },
      loadAssetHandler: (id, path) async {
        if (_config.loadAssetHandler != null) {
          await _config.loadAssetHandler!.call(id, path);
        }
      },
      execHandler: (id, cmd) => _handleExec(id, cmd),
      openUrlHandler: (id, url) => _handleOpenUrl(id, url),
      onHostCall: config.onHostCall,
      onHostCallBinary: config.onHostCallBinary,
      onAudioSynthesis: config.onAudioSynthesis,
      captureHandler: config.captureHandler,
      cinematicCaptureHost: config.cinematicCaptureHost,
      intervalTickHandler: (id) => _postToWorker('__jsr_interval_tick', id),
      rafTickHandler: (id, elapsedMs) =>
          _postToWorker('__jsr_raf_tick', {'id': id, 'elapsed': elapsedMs}),
      js3dHost: config.js3dHost,
      threeHost: config.threeHost,
      initialStorage: config.initialStorage,
    );
  }

  static bool _allowAll(String _) => true;

  JsRuntimeConfig _config;
  late final JsWidgetBridge _bridge;

  /// 1B probe (a): the worker postMessage lane is asynchronous — 1B is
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

  web.Worker? _worker;
  JSFunction? _messageHandler;
  Completer<void>? _readyCompleter;
  bool _disposed = false;
  final List<Map<String, dynamic>> _consoleLogs;
  static const int _maxLogs = 200;
  String? _blobUrl;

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
  Future<void> run(
    String widgetJs, {
    String? hostBootstrapJs,
    Map<String, dynamic> initialTheme = const {},
  }) async {
    await dispose();
    _disposed = false;
    // dispose() above ended the RAF lane permanently (late-request drop
    // guard); this run's widget needs frames again — revive the lane while
    // keeping the full worker teardown the dispose did.
    _bridge.resetForRun();
    final threeHost = _config.threeHost;
    if (threeHost is WebThreeHost) {
      threeHost.bindEngine(_bridge.threeEngineId, _postThreeControl);
    }
    _consoleLogs.clear();
    _readyCompleter = Completer<void>();

    final script = _buildWorkerScript(widgetJs, initialTheme, hostBootstrapJs);
    final blob = web.Blob(
      [script.toJS].toJS,
      web.BlobPropertyBag(type: 'application/javascript'),
    );
    final blobUrl = web.URL.createObjectURL(blob);
    _blobUrl = blobUrl;

    final worker = web.Worker(blobUrl.toJS);
    _worker = worker;

    _messageHandler = _onMessage.toJS;
    worker.onmessage = _messageHandler;

    await _readyCompleter!.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        debugPrint('[WebWorkerJsWidgetEngineBackend] worker ready timeout');
      },
    );
    _config.onResolveReady?.call(_bridge.resolveCallback);
  }

  @override
  Future<void> callEvent(
    String actionId, [
    Map<String, dynamic>? payload,
  ]) async {
    if (_disposed || _worker == null) return;
    final ready = _readyCompleter;
    if (ready != null && !ready.isCompleted) {
      await ready.future.timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    if (_disposed || _worker == null) return;
    await _bridge.callEvent(() {
      _postToWorker('__jsr_call_event', {
        'actionId': actionId,
        'payload': payload ?? {},
      });
    });
  }

  @override
  void updateTheme(Map<String, dynamic> colors) =>
      _postToWorker('__jsr_updateTheme', colors);

  @override
  void dispatchHostEvent(String target, Map<String, dynamic> payload) {
    if (_disposed) return;
    _postToWorker('__jsr_host_event', {'target': target, 'payload': payload});
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _bridge.dispose();
    final worker = _worker;
    _worker = null;
    worker?.terminate();
    final blobUrl = _blobUrl;
    _blobUrl = null;
    if (blobUrl != null) {
      web.URL.revokeObjectURL(blobUrl);
    }
    final ready = _readyCompleter;
    _readyCompleter = null;
    if (ready != null && !ready.isCompleted) ready.complete();
  }

  // ── Private ──────────────────────────────────────────────────────────────

  void _onMessage(web.MessageEvent event) {
    final data = event.data;
    if (data != null && !data.isA<JSString>()) {
      if (!_disposed && data.isA<JSObject>()) {
        final threeHost = _config.threeHost;
        if (threeHost is WebThreeHost) {
          threeHost.handleWorkerMessage(
            _bridge.threeEngineId,
            data,
            _postThreeControl,
          );
        }
      }
      return;
    }
    if (data == null) return;
    final raw = (data as JSString).toDart;
    final message = JsWidgetMessage.tryParse(raw);
    if (message == null) return;
    if (message.channel == '__jsr_ready') {
      _readyCompleter?.complete();
      return;
    }
    unawaited(_bridge.dispatch(message.channel, message.payload));
  }

  void _handleLog(String msg) {
    debugPrint('[JsWidget:${_config.widgetId}] $msg');
    _consoleLogs.add({'ts': DateTime.now().millisecondsSinceEpoch, 'msg': msg});
    if (_consoleLogs.length > _maxLogs) _consoleLogs.removeAt(0);
    _config.onLog?.call(msg);
  }

  Future<void> _handleFetch(
    String id,
    String url,
    String method,
    Map<String, String> headers, [
    String? body,
  ]) async {
    if (_config.fetchHandler != null) {
      await _config.fetchHandler!.call(id, url, method, headers, body);
      return;
    }
    await defaultWebFetchHandler(
      id,
      url,
      method,
      headers,
      _bridge.resolveCallback,
      body,
    );
  }

  Future<void> _handleExec(String id, String cmd) async {
    if (_config.execHandler != null) {
      await _config.execHandler!.call(id, cmd);
      return;
    }
    await defaultWebExecHandler(id, cmd, _bridge.resolveCallback);
  }

  Future<void> _handleOpenUrl(String id, String url) async {
    if (_config.openUrlHandler != null) {
      await _config.openUrlHandler!.call(id, url);
      return;
    }
    await defaultWebOpenUrlHandler(id, url, _bridge.resolveCallback);
  }

  void _resolveCallback(String id, dynamic value) {
    if (_disposed) return;
    _postToWorker('__jsr_resolve', {'id': id, 'value': value});
  }

  void _postToWorker(String channel, dynamic payload) {
    final worker = _worker;
    if (worker == null) return;
    final message = JsWidgetMessage.encode(channel: channel, payload: payload);
    worker.postMessage(message.toJS);
  }

  void _postThreeControl(JSObject message) {
    if (_disposed) return;
    _worker?.postMessage(message);
  }

  @visibleForTesting
  String buildWorkerScriptForTest(
    String widgetJs,
    Map<String, dynamic> initialTheme, [
    String? hostBootstrapJs,
  ]) => _buildWorkerScript(widgetJs, initialTheme, hostBootstrapJs);

  String _buildWorkerScript(
    String widgetJs,
    Map<String, dynamic> initialTheme, [
    String? hostBootstrapJs,
  ]) {
    final escapedJs = widgetJs.replaceAll('</script>', '<\\/script>');
    final escapedHostBootstrap = (hostBootstrapJs ?? '').replaceAll(
      '</script>',
      '<\\/script>',
    );
    final themeJson = jsonEncode(initialTheme);
    // __IID must exist before the shared bootstrap: its __send helper tags
    // every payload with it (cross-engine routing on JSC; on web it's a
    // harmless no-op key that the bridge strips).
    final iidJson = jsonEncode(_config.instanceId ?? _config.widgetId);
    return '''
var __IID = $iidJson;
function sendMessage(channel, jsonString) {
  self.postMessage('__jsr__' + JSON.stringify({channel: channel, payload: jsonString}));
}
self.onmessage = function(e){
  var data = e.data;
  if (data && typeof data === 'object' &&
      (data.type === 'jsr.three.frameAck' || data.type === 'jsr.three.release')) {
    var three = typeof jsr !== 'undefined' ? jsr.three : null;
    if (three) {
      if (typeof three._frameControl === 'function') three._frameControl(data);
      else if (typeof three._hostEvent === 'function') three._hostEvent(data.type, data);
    }
    return;
  }
  if (typeof data !== 'string' || !data.startsWith('__jsr__')) return;
  var msg = JSON.parse(data.slice('__jsr__'.length));
  if (msg.channel === '__jsr_call_event') {
    var actionId = msg.payload.actionId;
    var payload = msg.payload.payload;
    var __h = jsr._handler || (typeof handleEvent === 'function' ? handleEvent : null);
    if (!__h) { sendMessage('__jsr_event_done', '{}'); return; }
    try {
      var __r = __h(actionId, payload);
      if (__r && typeof __r.then === 'function') {
        __r.then(function(){ sendMessage('__jsr_event_done', '{}'); },
                 function(e){ sendMessage('__jsr_event_done', JSON.stringify({error: e.message || String(e)})); });
      } else {
        sendMessage('__jsr_event_done', '{}');
      }
    } catch(e) {
      sendMessage('__jsr_event_done', JSON.stringify({error: e.message || String(e)}));
    }
  } else if (msg.channel === '__jsr_updateTheme') {
    jsr.theme = Object.assign(jsr.theme || {}, msg.payload);
    if (jsr._onThemeChange) { try { jsr._onThemeChange(jsr.theme); } catch(e) {} }
  } else if (msg.channel === '__jsr_host_event') {
    if (typeof __jsrHostEvent === 'function') {
      __jsrHostEvent(msg.payload.target, msg.payload.payload);
    }
  } else if (msg.channel === '__jsr_interval_tick') {
    if (__iv_cbs[msg.payload]) __iv_cbs[msg.payload]();
  } else if (msg.channel === '__jsr_raf_tick') {
    if (__raf_cbs[msg.payload.id]) __raf_cbs[msg.payload.id](msg.payload.elapsed);
  } else if (msg.channel === '__jsr_resolve') {
    if (__cbs[msg.payload.id]) { __cbs[msg.payload.id](msg.payload.value); delete __cbs[msg.payload.id]; }
  }
};
$kJsWidgetBootstrap
jsr.theme = Object.assign(jsr.theme || {}, $themeJson);
try {
  $escapedHostBootstrap
  $escapedJs
} catch(e) {
  jsr.showError('Widget error: ' + (e.message || String(e)));
}
sendMessage('__jsr_ready', '{}');
''';
  }
}
