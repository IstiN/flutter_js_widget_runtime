import 'dart:async';
import 'dart:convert';

import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Default web fetch implementation used when the host does not provide one.
Future<void> defaultWebFetchHandler(
  String id,
  String url,
  String method,
  Map<String, String> headers,
  void Function(String id, dynamic value) resolve, [
  String? body,
]) async {
  try {
    final headersMap = <String, String>{
      'Accept': 'application/json',
      ...headers,
    };
    final init = web.RequestInit(
      method: method,
      headers: headersMap.jsify() as JSObject,
      body: body?.toJS,
    );
    final response = await web.window.fetch(url.toJS, init).toDart;
    final text = await response.text().toDart;
    final decoded = jsonDecode(text.toDart) as dynamic;
    resolve(id, decoded);
  } catch (e) {
    resolve(id, {'__error': e.toString()});
  }
}

/// Default web exec implementation — exec is unavailable on web.
Future<void> defaultWebExecHandler(
  String id,
  String cmd,
  void Function(String id, dynamic value) resolve,
) async {
  resolve(id, {'__error': 'exec is not available on web'});
}

/// Default web openUrl implementation — opens the URL in a new tab via
/// `window.open`. Popup blockers may refuse it when the call is not
/// triggered by a user gesture; in that case the promise rejects so the
/// widget can degrade (e.g. render the link as a tappable textField hint).
Future<void> defaultWebOpenUrlHandler(
  String id,
  String url,
  void Function(String id, dynamic value) resolve,
) async {
  try {
    final opened = web.window.open(url, '_blank');
    if (opened == null) {
      resolve(id, {'__error': 'openUrl: window.open was blocked'});
    } else {
      resolve(id, true);
    }
  } catch (e) {
    resolve(id, {'__error': e.toString()});
  }
}
