import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/desktop/widgets/operator_mcp_server.dart';
import 'package:flutter_test/flutter_test.dart';

Future<(int, Map<String, dynamic>?)> _post(
    HttpClient client, OperatorMcpServer server, Map<String, Object> message,
    {bool authenticate = true, String? origin, String? host}) async {
  final request = await client.postUrl(Uri.parse(server.endpoint));
  request.headers.contentType = ContentType.json;
  request.headers.set(HttpHeaders.acceptHeader, 'application/json, text/event-stream');
  if (authenticate) {
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${server.secret}');
  }
  if (origin != null) request.headers.set('origin', origin);
  if (host != null) request.headers.set(HttpHeaders.hostHeader, host);
  request.write(jsonEncode(message));
  final response = await request.close();
  final result = await response.transform(utf8.decoder).join();
  return (response.statusCode,
      result.isEmpty ? null : jsonDecode(result) as Map<String, dynamic>);
}

void main() {
  late HttpClient client;
  late OperatorMcpServer server;
  late List<String> calls;

  setUp(() async {
    client = HttpClient();
    calls = [];
    server = await OperatorMcpServer.start((name, args) async {
      calls.add(name);
      if (name == 'desk_frame') return {'frame': 'test-frame', 'png': 'AA=='};
      if (name == 'desk_input') return {'error': 'Exclusive control is not confirmed.'};
      return {'closed': true};
    });
  });

  tearDown(() async {
    client.close(force: true);
    await server.close();
  });

  test('refuses requests without the temporary key or with a web origin', () async {
    const request = {
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/call',
      'params': {'name': 'desk_frame'},
    };
    final (unauthorized, _) =
        await _post(client, server, request, authenticate: false);
    final (forbidden, _) =
        await _post(client, server, request, origin: 'https://example.invalid');
    expect(unauthorized, HttpStatus.unauthorized);
    expect(forbidden, HttpStatus.forbidden);
    expect(calls, isEmpty);
  });

  test('exposes frames but no tool that grants or confirms input', () async {
    final (status, list) = await _post(client, server, {
      'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list',
    });
    expect(status, HttpStatus.ok);
    expect(
      (list!['result']['tools'] as List).map((tool) => tool['name']),
      ['desk_status', 'desk_frame', 'desk_input', 'desk_release'],
    );
    final (_, frame) = await _post(client, server, {
      'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call',
      'params': {'name': 'desk_frame'},
    });
    expect(frame!['result']['content'][1], {
      'type': 'image', 'data': 'AA==', 'mimeType': 'image/png',
    });
    final (_, input) = await _post(client, server, {
      'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call',
      'params': {
        'name': 'desk_input',
        'arguments': {'frame': 'test-frame', 'input': {'action': 'key', 'key': 'enter'}},
      },
    });
    expect(input!['result']['isError'], isTrue);
    expect(calls, ['desk_frame', 'desk_input']);
  });

  test('negotiates the MCP protocol and accepts the initialized notification', () async {
    final (_, initial) = await _post(client, server, {
      'jsonrpc': '2.0', 'id': 1, 'method': 'initialize',
      'params': {'protocolVersion': '2025-11-25'},
    });
    expect(initial!['result']['protocolVersion'], '2025-11-25');
    final (status, body) = await _post(client, server, {
      'jsonrpc': '2.0', 'method': 'notifications/initialized',
    });
    expect(status, HttpStatus.accepted);
    expect(body, isNull);
  });

  test('network mode refuses a wildcard address instead of falling back to HTTP', () async {
    await expectLater(
      OperatorMcpServer.start(
        (_, __) async => {},
        network: const OperatorMcpNetwork(
          bindAddress: '0.0.0.0', certificateChain: '', privateKey: '',
        ),
      ),
      throwsFormatException,
    );
  });

  test('network mode uses verified TLS and keeps the Host and token restrictions', () async {
    final addresses = await OperatorMcpNetwork.availableAddresses();
    expect(addresses, isNotEmpty, reason: 'GitHub runner needs a private IPv4 interface');
    final address = addresses.first;
    final fixture = await Directory.systemTemp.createTemp('desk-mcp-tls-');
    addTearDown(() => fixture.delete(recursive: true));
    final cert = '${fixture.path}/certificate.pem';
    final key = '${fixture.path}/private.pem';
    final generated = await Process.run('openssl', [
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
      '-subj', '/CN=$address', '-addext', 'subjectAltName=IP:$address',
      '-keyout', key, '-out', cert,
    ]);
    expect(generated.exitCode, 0, reason: 'Could not create the temporary test certificate');
    final secure = await OperatorMcpServer.start(
      (_, __) async => {'shared': true},
      network: OperatorMcpNetwork(
        bindAddress: address, certificateChain: cert, privateKey: key,
      ),
    );
    addTearDown(secure.close);
    final secureClient = HttpClient(
        context: SecurityContext()..setTrustedCertificates(cert));
    addTearDown(() => secureClient.close(force: true));
    expect(Uri.parse(secure.endpoint).scheme, 'https');
    expect(Uri.parse(secure.endpoint).host, address);
    const request = {
      'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
      'params': {'name': 'desk_status'},
    };
    final (ok, reply) = await _post(secureClient, secure, request);
    expect(ok, HttpStatus.ok);
    expect(reply!['result']['content'][0]['text'], '{"shared":true}');
    final (forbidden, _) =
        await _post(secureClient, secure, request, host: 'different.invalid');
    expect(forbidden, HttpStatus.forbidden);
    final (unauthorized, _) =
        await _post(secureClient, secure, request, authenticate: false);
    expect(unauthorized, HttpStatus.unauthorized);
  }, skip: !Platform.isLinux);
}
