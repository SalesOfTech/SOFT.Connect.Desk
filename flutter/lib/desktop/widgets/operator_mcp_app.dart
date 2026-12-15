import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'operator_mcp_server.dart';

bool get operatorMcpSupported =>
    (isWindows || isMacOS || isLinux) &&
    bind.mainGetCommonSync(key: 'soft-connect-role') == 'operator';

Future<Map<String, dynamic>> operatorMcpAppCall(String action) async {
  final reply = await bind.mainGetCommon(key: 'operator-mcp-app-$action');
  if (reply.isEmpty) return {'error': 'Codex (MCP) is not available.'};
  return jsonDecode(reply) as Map<String, dynamic>;
}

Future<Map<String, dynamic>> operatorMcpSession(
    SessionID id, String action, [String param = '']) async {
  final reply = await bind.sessionGetCommon(
      sessionId: id, key: 'operator-mcp-$action', param: param);
  if (reply == null || reply.isEmpty) {
    return {'error': 'This session is closed or no longer exists.'};
  }
  return jsonDecode(reply) as Map<String, dynamic>;
}

@immutable
class OperatorMcpSettings {
  const OperatorMcpSettings({
    this.enabled = false,
    this.network = false,
    this.port = 47135,
    this.address = '',
    this.hostname = '',
  });

  factory OperatorMcpSettings.read(String source) {
    if (source.isEmpty) return const OperatorMcpSettings();
    final map = jsonDecode(source) as Map<String, dynamic>;
    return OperatorMcpSettings(
      enabled: map['enabled'] == true,
      network: map['network'] == true,
      port: map['port'] as int,
      address: map['address'] as String,
      hostname: map['hostname'] as String,
    );
  }

  final bool enabled;
  final bool network;
  final int port;
  final String address;
  final String hostname;

  String get host => network
      ? (hostname.isEmpty ? address : hostname).toLowerCase()
      : '127.0.0.1';

  String get url =>
      Uri(scheme: network ? 'https' : 'http', host: host, port: port, path: '/mcp')
          .toString();

  String? validate() {
    if (port < 1024 || port > 65535) return 'Enter a TCP port from 1024 to 65535.';
    if (!network) return null;
    if (address.isEmpty) return 'Choose a private network address.';
    final label = RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$');
    if (hostname.isNotEmpty &&
        (hostname.length > 253 ||
            hostname.toLowerCase() == 'localhost' ||
            !RegExp('[A-Za-z]').hasMatch(hostname) ||
            !hostname.split('.').every(label.hasMatch))) {
      return 'Enter a valid DNS name without a scheme, port or path.';
    }
    return null;
  }

  String encode() => jsonEncode({
    'enabled': enabled,
    'network': network,
    'port': port,
    'address': address,
    'hostname': hostname,
  });

  String get codexConfig => '''
[mcp_servers.soft_desk]
url = "$url"
bearer_token_env_var = "SOFT_DESK_MCP_TOKEN"

[shell_environment_policy.filters]
SOFT_DESK_MCP_TOKEN = "exclude"
''';
}

final operatorMcpApp = OperatorMcpApp();

class OperatorMcpApp extends ChangeNotifier {
  static const _option = 'operator-mcp-app-settings';
  OperatorMcpSettings settings = const OperatorMcpSettings();
  OperatorMcpServer? _server;
  bool busy = false;
  String? error;
  String? certificate;
  String? fingerprint;
  String? expiration;
  bool get running => _server != null;
  String? get secret => _server?.secret;

  Future<void> start() async {
    if (!operatorMcpSupported) return;
    await _change(() async {
      settings = OperatorMcpSettings.read(bind.mainGetLocalOption(key: _option));
      if (settings.enabled) await _startListener();
    });
  }

  Future<void> apply(OperatorMcpSettings next) => _change(() async {
    final invalid = next.validate();
    if (invalid != null) throw FormatException(invalid);
    if (running && settings.encode() == next.encode()) return;
    await _stopListener();
    await bind.mainSetLocalOption(key: _option, value: next.encode());
    settings = next;
    certificate = fingerprint = expiration = null;
    if (next.enabled) await _startListener();
  });

  Future<void> reissueKey() => _change(() async {
    await _stopListener();
    _require(await operatorMcpAppCall('rotate-key'));
    if (settings.enabled) await _startListener();
  });

  Future<void> renewCertificate() => _change(() async {
    if (!settings.enabled || !settings.network) return;
    await _stopListener();
    certificate = fingerprint = expiration = null;
    await _startListener(renew: true);
  });

  Future<void> _change(Future<void> Function() action) async {
    if (busy) return;
    busy = true;
    error = null;
    notifyListeners();
    try {
      await action();
    } on FormatException catch (failure) {
      error = failure.message;
    } on SocketException {
      error = 'Could not listen on the selected address and port. Check that the address is assigned and the port is free.';
    } on TlsException {
      error = 'Could not load the saved HTTPS certificate. Renew it in Operator settings.';
    } on Object {
      error = 'Could not start or configure the MCP server.';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  static Map<String, dynamic> _require(Map<String, dynamic> response) {
    final error = response['error'];
    if (error is String) throw FormatException(error);
    return response;
  }

  Future<void> _startListener({bool renew = false}) async {
    final invalid = settings.validate();
    if (invalid != null) throw FormatException(invalid);
    final secret = _require(await operatorMcpAppCall('key'))['key'] as String;
    OperatorMcpNetwork? network;
    if (settings.network) {
      if (!(await OperatorMcpNetwork.availableAddresses()).contains(settings.address)) {
        throw const FormatException('The saved private IP is not assigned to this computer.');
      }
      final tls = _require(await operatorMcpAppCall(
          '${renew ? 'renew-tls' : 'tls'}:${settings.host}'));
      certificate = tls['pem'] as String;
      fingerprint = tls['fingerprint'] as String;
      expiration = tls['expires'] as String;
      if (!DateTime.parse('${expiration}T00:00:00Z').isAfter(DateTime.now())) {
        throw const FormatException('The HTTPS certificate has expired. Renew it in Operator settings.');
      }
      network = OperatorMcpNetwork(
        bindAddress: settings.address,
        hostname: settings.host,
        certificatePem: certificate!,
        privateKeyPem: tls['private_key'] as String,
      );
    }
    final listener = await OperatorMcpServer.start(
      _tool, secret: secret, port: settings.port, network: network,
    );
    try {
      _require(await operatorMcpAppCall('started'));
      _server = listener;
    } on Object {
      await listener.close();
      rethrow;
    }
  }

  Future<void> _stopListener() async {
    final server = _server;
    _server = null;
    try {
      _require(await operatorMcpAppCall('stopped'));
    } finally {
      await server?.close();
    }
  }

  static Future<Map<String, dynamic>> _tool(
      String name, Map<String, dynamic> args) async {
    if (name == 'desk_sessions') return operatorMcpAppCall('list');
    final id = SessionID(args['session_id'] as String);
    switch (name) {
      case 'desk_status':
        return operatorMcpSession(id, 'status');
      case 'desk_frame':
        return operatorMcpSession(id, 'frame');
      case 'desk_input':
        return operatorMcpSession(id, 'input',
            jsonEncode({'frame': args['frame'], 'input': args['input']}));
      case 'desk_release':
        return operatorMcpSession(id, 'release');
      default:
        return {'error': 'Unknown Operator MCP tool.'};
    }
  }
}
