import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/desktop/widgets/operator_mcp_app.dart';
import 'package:flutter_hbb/desktop/widgets/operator_mcp_dialog.dart';
import 'package:flutter_hbb/desktop/widgets/operator_mcp_server.dart';
import 'package:flutter_hbb/desktop/widgets/operator_mcp_settings.dart';
import 'package:flutter_test/flutter_test.dart';

const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const _first = 'f7a94b7a-bff3-4841-9aea-8f034ad00364';
const _second = 'e759eae3-db41-4486-aa9b-0f770ef5e035';

Future<(int, Map<String, dynamic>?)> _post(
    HttpClient client, OperatorMcpServer server, Map<String, Object> message,
    {bool authenticate = true, String? origin, String? host, String? bearer}) async {
  final request = await client.postUrl(Uri.parse(server.endpoint));
  request.headers.contentType = ContentType.json;
  request.headers.set(HttpHeaders.acceptHeader, 'application/json, text/event-stream');
  if (authenticate) {
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${bearer ?? server.secret}');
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
    }, secret: _key, port: 0);
  });

  tearDown(() async {
    client.close(force: true);
    await server.close();
  });

  test('saved Operator settings generate the same secret-free Codex config', () {
    expect(const OperatorMcpSettingsPanel().key, isNull);
    expect(showOperatorMcp, isA<Function>());
    const saved = OperatorMcpSettings(
      enabled: true, network: true, address: '192.168.0.50',
      hostname: 'operator.example.test', port: 47136,
    );
    final reloaded = OperatorMcpSettings.read(saved.encode());
    expect(reloaded.enabled, isTrue);
    expect(reloaded.codexConfig, saved.codexConfig);
    expect(reloaded.url, 'https://operator.example.test:47136/mcp');
    expect(reloaded.codexConfig, contains('bearer_token_env_var = "SOFT_DESK_MCP_TOKEN"'));
    expect(reloaded.codexConfig, isNot(contains(_key)));
    expect(const OperatorMcpSettings().url, 'http://127.0.0.1:47135/mcp');
  });

  test('refuses requests without the key or with a web origin', () async {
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
      ['desk_sessions', 'desk_status', 'desk_frame', 'desk_input', 'desk_release'],
    );
    final (_, frame) = await _post(client, server, {
      'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call',
      'params': {'name': 'desk_frame', 'arguments': {'session_id': _first}},
    });
    expect(frame!['result']['content'][1], {
      'type': 'image', 'data': 'AA==', 'mimeType': 'image/png',
    });
    final (_, input) = await _post(client, server, {
      'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call',
      'params': {
        'name': 'desk_input',
        'arguments': {'session_id': _first, 'frame': 'test-frame', 'input': {'action': 'key', 'key': 'enter'}},
      },
    });
    expect(input!['result']['isError'], isTrue);
    expect(calls, ['desk_frame', 'desk_input']);
  });

  test('two explicit session IDs remain independent of the active tab and release', () async {
    final open = {_first, _second};
    var active = _first;
    final revoked = <String>{};
    final mcp = await OperatorMcpServer.start((name, args) async {
      if (name == 'desk_sessions') {
        return {
          'active_session_id': active,
          'sessions': open.map((id) => {
            'session_id': id, 'view': !revoked.contains(id),
          }).toList(),
        };
      }
      final id = args['session_id'] as String;
      if (!open.contains(id)) return {'error': 'This session is closed.'};
      if (revoked.contains(id)) return {'error': 'This session is not shared.'};
      if (name == 'desk_frame') return {'session_id': id, 'png': 'AA=='};
      if (name == 'desk_release') revoked.add(id);
      return {'session_id': id};
    }, secret: _key, port: 0);
    addTearDown(mcp.close);

    Future<Map<String, dynamic>> call(String name, [String? id]) async {
      final (_, reply) = await _post(client, mcp, {
        'jsonrpc': '2.0', 'id': 1, 'method': 'tools/call',
        'params': {'name': name, 'arguments': {if (id != null) 'session_id': id}},
      });
      return reply!;
    }

    Object? payload(Map<String, dynamic> reply) =>
        jsonDecode(reply['result']['content'][0]['text'] as String);

    expect(payload(await call('desk_sessions')), {
      'active_session_id': _first,
      'sessions': [
        {'session_id': _first, 'view': true},
        {'session_id': _second, 'view': true},
      ],
    });
    expect((await call('desk_frame'))['error']['code'], -32602);
    expect(payload(await call('desk_frame', _first)), {'session_id': _first});
    active = _second;
    expect(payload(await call('desk_frame', _first)), {'session_id': _first});
    expect(payload(await call('desk_frame', _second)), {'session_id': _second});
    expect(payload(await call('desk_release', _first)), {'session_id': _first});
    expect((await call('desk_frame', _first))['result']['isError'], true);
    expect(payload(await call('desk_frame', _second)), {'session_id': _second});
    open.remove(_first);
    final closed = await call('desk_frame', _first);
    expect(closed['result']['isError'], isTrue);
    expect(closed['result']['content'][0]['text'], 'This session is closed.');
    expect(payload(await call('desk_sessions')), {
      'active_session_id': _second,
      'sessions': [{'session_id': _second, 'view': true}],
    });
  });

  test('server can reopen on the same address with its saved key', () async {
    final address = Uri.parse(server.endpoint);
    await server.close();
    final restarted = await OperatorMcpServer.start(
      (_, __) async => {'sessions': []}, secret: _key, port: address.port,
    );
    addTearDown(restarted.close);
    expect(restarted.endpoint, address.toString());
    const request = {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'};
    expect((await _post(client, restarted, request, bearer: _key)).$1, HttpStatus.ok);
    expect(
      (await _post(client, restarted, request, bearer: ('B' * 43))).$1,
      HttpStatus.unauthorized,
    );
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
        secret: _key, port: 0,
        network: const OperatorMcpNetwork(
          bindAddress: '0.0.0.0', certificatePem: '', privateKeyPem: '',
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
      'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes', '-days', '1',
      '-subj', '/CN=$address', '-addext', 'subjectAltName=IP:$address',
      '-addext', 'basicConstraints=critical,CA:FALSE',
      '-keyout', key, '-out', cert,
    ]);
    expect(generated.exitCode, 0, reason: 'Could not create the temporary test certificate');
    final secure = await OperatorMcpServer.start(
      (_, __) async => {'shared': true},
      secret: _key, port: 0,
      network: OperatorMcpNetwork(
        bindAddress: address,
        certificatePem: await File(cert).readAsString(),
        privateKeyPem: await File(key).readAsString(),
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
      'params': {'name': 'desk_status', 'arguments': {'session_id': _first}},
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
