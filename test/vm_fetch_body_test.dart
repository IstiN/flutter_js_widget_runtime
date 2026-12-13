import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:js_widget_runtime/src/defaults/vm_default_handlers.dart';

void main() {
  test('defaultVmFetchHandler forwards the request body', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    String? seenBody;
    String? seenContentType;
    server.listen((request) async {
      seenBody = await utf8.decoder.bind(request).join();
      seenContentType = request.headers.contentType?.toString();
      request.response
        ..headers.contentType = ContentType.json
        ..write('{"ok":true}');
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final result = Completer<dynamic>();
    await defaultVmFetchHandler(
      'req-1',
      'http://127.0.0.1:${server.port}/v1/payments/webpay/create',
      'POST',
      {'Content-Type': 'application/json'},
      (id, value) => result.complete(value),
      body: '{"package_id":"start"}',
    );
    await result.future.timeout(const Duration(seconds: 10));

    expect(seenBody, '{"package_id":"start"}');
    expect(seenContentType, startsWith('application/json'));
  });
}
