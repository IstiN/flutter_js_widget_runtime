import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:js_widget_runtime/js_widget_runtime.dart';

import 'media_host.dart';
import 'three_widget_assets.dart';
import 'webview_host.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const DemoApp());
}

class DemoApp extends StatelessWidget {
  const DemoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'JS Widget Runtime Demo',
      theme: ThemeData.dark(useMaterial3: true),
      home: const DemoHome(),
    );
  }
}

class DemoHome extends StatefulWidget {
  const DemoHome({super.key});

  @override
  State<DemoHome> createState() => _DemoHomeState();
}

class _DemoHomeState extends State<DemoHome> {
  final List<WidgetManifest> _manifests = [];
  bool _loading = true;
  String? _error;

  static const _widgetIds = [
    'yolo-hello',
    'calculator',
    'animation-showcase',
    'weather',
    'stocks',
    'crypto',
    '3d-viewer',
    '3d-showcase',
    '3d-glb-showcase',
    '3d-game-dodge',
    'fitness-trainer',
    'm3-showcase',
    'pomodoro',
    'audio-player',
    'audio-synth-demo',
    'video-player',
    'webview-showcase',
    'adaptive-dashboard',
    'charts-showcase',
    'map',
    'voxel-sandbox',
    // Official three.js examples running through the R1 pipeline (`three`
    // node + jsr.three). Procedural cases only — no network/model fetches.
    'three-geometry-colors',
    'three-buffergeometry',
    'three-camera',
    'three-clipping',
    'three-lights-spotlights',
    'three-helpers',
    'three-interactive-cubes',
    'three-postprocessing-unreal-bloom',
    'three-cinematic-showcase',
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final reader = const AssetWidgetFileReader('widgets');
    final manifests = <WidgetManifest>[];
    try {
      for (final id in _widgetIds) {
        final manifest = await WidgetManifest.fromStorage(
          'widgets/$id',
          reader: reader,
        );
        if (manifest != null) manifests.add(manifest);
      }
      setState(() {
        _manifests.addAll(manifests);
        _loading = false;
      });
    } catch (e, st) {
      setState(() {
        _error = '$e';
        _loading = false;
      });
      debugPrint('Demo load error: $e\n$st');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final error = _error;
    if (error != null) {
      return Scaffold(body: Center(child: Text('Error: $error')));
    }
    return JsWidgetDemoMenu(
      title: 'JS Widget Runtime Demo',
      manifests: _manifests,
      reader: const AssetWidgetFileReader('widgets'),
      makeConfig: buildDemoConfig,
    );
  }
}

/// Config builder used by [DemoApp] and the demo tests. [widgetId] lets
/// three.js cases (`three-*`) bind a flutter_gpu three host whose asset
/// lane resolves the widget's externalized assets from the bundle.
JsRuntimeConfig buildDemoConfig([String? widgetId]) {
  // Official three.js examples run through the R1 pipeline: enable the
  // `three` node and bind a flutter_gpu host whose asset lane resolves the
  // widget's externalized assets (assets.json sidecars) from the bundle.
  final String? threeId = (widgetId != null && widgetId.startsWith('three-'))
      ? widgetId
      : null;
  return JsRuntimeConfig(
    widgetId: 'demo',
    onRender: (_) {},
    onSetTitle: (_) {},
    onStorageUpdate: (_) {},
    onAudioSynthesis: (audio) {
      // Demo synthesis is offline: the PCM is ready for a host exporter. The
      // example host does not play it; it reports the delivered metadata.
      final seconds = audio.frames / audio.sampleRate;
      // ignore: avoid_print
      print(
        'audio.synth ${audio.name}: ${audio.frames} frames, '
        '${audio.channels}ch @ ${audio.sampleRate}Hz '
        '(${seconds.toStringAsFixed(2)}s)',
      );
    },
    js3dHost: createJs3dHost(),
    mediaHost: const ExampleMediaHost(),
    webViewHost: const ExampleWebViewHost(),
    threeEnabled: threeId != null,
    threeHost: threeId != null
        ? createFlutterGpuThreeHost(
            assetLoader: WidgetBundleThreeAssets.forWidget(threeId).load,
          )
        : null,
    fetchHandler: (id, url, method, headers, [body]) async {
      // Demo fetch: only allow GET to a few public APIs used by weather/stocks.
      if (method != 'GET') {
        throw UnsupportedError('Only GET is allowed in demo');
      }
      final client = HttpClient();
      try {
        final request = await client.getUrl(Uri.parse(url));
        headers.forEach(request.headers.set);
        final response = await request.close();
        final body = await response.transform(const Utf8Decoder()).join();
        // ignore: avoid_print
        print('fetch $id: $body');
      } finally {
        client.close();
      }
    },
  );
}
