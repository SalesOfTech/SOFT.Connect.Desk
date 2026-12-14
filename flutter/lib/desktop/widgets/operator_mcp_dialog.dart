import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';

import 'operator_mcp_server.dart';

Future<void> showOperatorMcp(
    OverlayDialogManager manager, SessionID session) async {
  await manager.show<void>(
    (_, close, __) => CustomAlertDialog(
      onCancel: close,
      content: _ShareDialog(session: session, close: close),
    ),
  );
}

enum _Phase { introduction, viewing, verifyLock, controlling, ended }

class _ShareDialog extends StatefulWidget {
  const _ShareDialog({required this.session, required this.close});

  final SessionID session;
  final VoidCallback close;

  @override
  State<_ShareDialog> createState() => _ShareDialogState();
}

class _ShareDialogState extends State<_ShareDialog> {
  _Phase _phase = _Phase.introduction;
  OperatorMcpServer? _server;
  Timer? _timer;
  String? _grant;
  String? _error;
  String? _notice;
  bool _busy = false;
  bool _observing = false;
  bool _networkMode = false;
  bool _loadingAddresses = false;
  List<String> _addresses = const [];
  String? _address;
  PlatformFile? _certificate;
  PlatformFile? _privateKey;
  final TextEditingController _hostname = TextEditingController();

  bool get _ru => localeName.toLowerCase().startsWith('ru');
  String _t(String en, String ru) => _ru ? ru : en;

  bool get _networkReady =>
      _address != null && _certificate?.path != null && _privateKey?.path != null;

  Future<void> _toggleNetwork(bool enabled) async {
    setState(() {
      _networkMode = enabled;
      _loadingAddresses = enabled;
      _error = null;
    });
    if (!enabled) return;
    try {
      final addresses = await OperatorMcpNetwork.availableAddresses();
      if (!mounted || !_networkMode) return;
      setState(() {
        _addresses = addresses;
        if (!_addresses.contains(_address)) {
          _address = addresses.length == 1 ? addresses.single : null;
        }
      });
    } on Object {
      if (mounted && _networkMode) {
        setState(() {
          _addresses = const [];
          _address = null;
        });
      }
    } finally {
      if (mounted) setState(() => _loadingAddresses = false);
    }
  }

  Future<void> _pickTlsFile({required bool certificate}) async {
    try {
      final selection = await FilePicker.platform.pickFiles(
        dialogTitle: certificate
            ? _t('Select the certificate chain', 'Выберите цепочку сертификатов')
            : _t('Select the private key', 'Выберите закрытый ключ'),
        lockParentWindow: true,
        type: FileType.custom,
        allowedExtensions: certificate ? ['pem', 'crt'] : ['pem', 'key'],
      );
      if (!mounted || selection == null || selection.files.isEmpty) return;
      final selected = selection.files.single;
      if (selected.path == null) return;
      setState(() {
        if (certificate) {
          _certificate = selected;
        } else {
          _privateKey = selected;
        }
        _error = null;
      });
    } on Object {
      if (mounted) {
        setState(() => _error = _t('Could not open the file picker.',
            'Не удалось открыть выбор файла.'));
      }
    }
  }

  Future<Map<String, dynamic>> _call(String action, String param) async {
    final response = await bind.sessionGetCommon(
      sessionId: widget.session,
      key: 'operator-mcp-$action',
      param: param,
    );
    if (response == null || response.isEmpty) {
      return {'error': _t('The remote session is closed.', 'Удалённая сессия закрыта.')};
    }
    return jsonDecode(response) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _tool(
      String name, Map<String, dynamic> arguments) async {
    final grant = _grant;
    if (grant == null) {
      return {'error': 'This session is not shared.'};
    }
    switch (name) {
      case 'desk_status':
        return _call('status', grant);
      case 'desk_frame':
        return _call('frame', grant);
      case 'desk_input':
        if (arguments.length != 2 ||
            arguments['frame'] is! String ||
            arguments['input'] is! Map<String, dynamic>) {
          return {'error': 'Supply the last frame identifier and one input action.'};
        }
        return _call('input', jsonEncode({
          'grant': grant,
          'frame': arguments['frame'],
          'input': arguments['input'],
        }));
      case 'desk_release':
        return _call('close', grant);
      default:
        return {'error': 'Unknown Operator MCP tool.'};
    }
  }

  Future<void> _start() async {
    if (_networkMode && !_networkReady) return;
    final network = _networkMode
        ? OperatorMcpNetwork(
            bindAddress: _address!,
            certificateChain: _certificate!.path!,
            privateKey: _privateKey!.path!,
            hostname: _hostname.text,
          )
        : null;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await _call('open', '');
      final grant = result['grant'];
      if (grant is! String) {
        if (mounted) setState(() => _error = result['error'] as String?);
        return;
      }
      if (!mounted) {
        await _call('close', grant);
        return;
      }
      _grant = grant;
      final server = await OperatorMcpServer.start(_tool, network: network);
      if (!mounted || _grant != grant) {
        await server.close();
        return;
      }
      _timer = Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_observe()));
      setState(() {
        _server = server;
        _phase = _Phase.viewing;
      });
    } on Object {
      await _release();
      if (mounted) {
        setState(() {
          _error = network == null
              ? _t('Could not start the local MCP server.', 'Не удалось запустить локальный MCP-сервер.')
              : _t(
                  'Could not start HTTPS. Check the network address, hostname, certificate chain and matching PEM key.',
                  'Не удалось запустить HTTPS. Проверьте сетевой адрес, имя, цепочку сертификатов и соответствующий PEM-ключ.');
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _observe() async {
    final grant = _grant;
    if (grant == null || _observing) return;
    _observing = true;
    try {
      final result = await _call('status', grant);
      if (!mounted || _grant != grant || result['shared'] == true) return;
      await _release();
      if (mounted) setState(() => _phase = _Phase.ended);
    } on Object {
      await _release();
      if (mounted) setState(() => _phase = _Phase.ended);
    } finally {
      _observing = false;
    }
  }

  Future<void> _step(String action, _Phase next) async {
    final grant = _grant;
    if (grant == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final result = await _call(action, grant);
      if (!mounted || _grant != grant) return;
      setState(() {
        _error = result['error'] as String?;
        if (_error == null) _phase = next;
      });
    } on Object {
      await _release();
      if (mounted) setState(() => _phase = _Phase.ended);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _release() async {
    final grant = _grant;
    final server = _server;
    _grant = null;
    _server = null;
    _timer?.cancel();
    _timer = null;
    try {
      if (grant != null) await _call('close', grant);
    } on Object {
      // The independent Rust expiry check also revokes closed connections.
    } finally {
      await server?.close();
    }
  }

  Future<void> _exit() async {
    try {
      await _release();
    } finally {
      if (mounted) widget.close();
    }
  }

  Future<void> _copy(String value, String notice) async {
    try {
      await Clipboard.setData(ClipboardData(text: value));
      if (mounted) setState(() => _notice = notice);
    } on Object {
      if (mounted) {
        setState(() => _notice = _t('Clipboard unavailable.', 'Буфер обмена недоступен.'));
      }
    }
  }

  @override
  void dispose() {
    _hostname.dispose();
    unawaited(_release().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final server = _server;
    final heading = switch (_phase) {
      _Phase.introduction => _t('Share this session with Codex', 'Передать сессию Codex'),
      _Phase.viewing => _t('Viewing is available', 'Просмотр доступен'),
      _Phase.verifyLock => _t('Verify the remote input lock', 'Проверьте блокировку ввода'),
      _Phase.controlling => _t('Codex has exclusive control', 'Codex управляет сессией'),
      _Phase.ended => _t('Sharing ended', 'Доступ завершён'),
    };
    final explanation = switch (_phase) {
      _Phase.introduction => _t(
          'Ask the remote user to consent first. Codex will see only this desktop. Viewing lasts up to 15 minutes. Control requires a separate input-lock check.',
          'Сначала получите согласие удалённого пользователя. Codex увидит только этот рабочий стол. Просмотр доступен до 15 минут. Для управления отдельно проверьте блокировку ввода.'),
      _Phase.viewing => server?.networkEnabled == true
          ? _t(
              'Use this HTTPS address from an authorized device that can reach it. Keep the temporary key out of chat.',
              'Используйте этот HTTPS-адрес с разрешённого устройства, у которого есть к нему доступ. Не отправляйте временный ключ в чат.')
          : _t(
              'Connect Codex on this computer using Streamable HTTP. Keep the temporary key out of chat. The remote user can still work until you request a lock.',
              'Подключите Codex на этом компьютере через Streamable HTTP. Не отправляйте временный ключ в чат. До запроса блокировки удалённый пользователь может работать.'),
      _Phase.verifyLock => _t(
          'Verify that the physical mouse and keyboard on the remote PC no longer control its desktop. Confirm only after a real check. If you cannot verify it, end sharing.',
          'Убедитесь, что физическая мышь и клавиатура удалённого ПК больше не управляют рабочим столом. Подтверждайте только после реальной проверки. Если проверить не удалось, завершите доступ.'),
      _Phase.controlling => _t(
          'Your input to this session is paused as well. You can use other local windows. Control ends within two minutes; ending the share disconnects the remote session to return input.',
          'Ваш ввод в эту сессию тоже приостановлен. В других локальных окнах можно работать. Управление завершится не позднее чем через две минуты. При завершении удалённая сессия закроется, чтобы вернуть ввод.'),
      _Phase.ended => _t(
          'The temporary key is no longer valid. Connect again to start a new share.',
          'Временный ключ больше не действует. Чтобы начать заново, откройте сессию снова.'),
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
          Text(heading, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          Text(explanation),
          if (_phase == _Phase.introduction) ...[
            const SizedBox(height: 8),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_t('Allow another device over HTTPS', 'Разрешить доступ с другого устройства по HTTPS')),
              value: _networkMode,
              onChanged: _busy || _loadingAddresses
                  ? null
                  : (enabled) => unawaited(_toggleNetwork(enabled == true)),
            ),
            if (_networkMode) ...[
              if (_loadingAddresses)
                Text(_t('Looking for network addresses…', 'Поиск сетевых адресов…'))
              else if (_addresses.isEmpty)
                Text(_t('No private IPv4 address found. Check the network connection.', 'Нет частного IPv4-адреса. Проверьте подключение к сети.'))
              else ...[
                DropdownButtonFormField<String>(
                  value: _address,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: _t('Listen on', 'Локальный IPv4-адрес')),
                  items: _addresses.map((address) =>
                      DropdownMenuItem(value: address, child: Text(address))).toList(),
                  onChanged: _busy ? null : (address) => setState(() => _address = address),
                ),
                TextField(
                  controller: _hostname,
                  maxLength: 253,
                  enabled: !_busy,
                  decoration: InputDecoration(
                    labelText: _t('Certificate hostname (optional)', 'Имя из сертификата (необязательно)'),
                    helperText: _t('Leave empty if the certificate covers the IP address.', 'Оставьте пустым, если сертификат выпущен на IP-адрес.'),
                    helperMaxLines: 2,
                    counterText: '',
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: _busy ? null : () => _pickTlsFile(certificate: true),
                      child: Text(_t('Choose certificate', 'Выбрать сертификат')),
                    ),
                    TextButton(
                      onPressed: _busy ? null : () => _pickTlsFile(certificate: false),
                      child: Text(_t('Choose private key', 'Выбрать закрытый ключ')),
                    ),
                  ],
                ),
                if (_certificate != null)
                  Text('${_t('Certificate', 'Сертификат')}: ${_certificate!.name}', maxLines: 2, overflow: TextOverflow.ellipsis),
                if (_privateKey != null)
                  Text('${_t('Key', 'Ключ')}: ${_privateKey!.name}', maxLines: 2, overflow: TextOverflow.ellipsis),
              ],
            ],
          ],
          if (server != null) ...[
            const SizedBox(height: 16),
            SelectableText(server.endpoint),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: () => _copy(server.endpoint, _t('Address copied.', 'Адрес скопирован.')),
                  child: Text(_t('Copy address', 'Копировать адрес')),
                ),
                TextButton(
                  onPressed: () => _copy(server.secret, _t('Temporary key copied.', 'Временный ключ скопирован.')),
                  child: Text(_t('Copy temporary key', 'Копировать временный ключ')),
                ),
              ],
            ),
          ],
          if (_notice != null)
            Semantics(liveRegion: true, child: Text(_notice!)),
          if (_error != null)
            Semantics(
              liveRegion: true,
              child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ),
          const SizedBox(height: 16),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 8, children: [
        TextButton(
          onPressed: _exit,
          child: Text(switch (_phase) {
            _Phase.introduction || _Phase.ended => _t('Close', 'Закрыть'),
            _Phase.viewing => _t('End sharing', 'Завершить доступ'),
            _Phase.verifyLock || _Phase.controlling => _t('Return control', 'Вернуть управление'),
          }),
        ),
        if (_phase == _Phase.introduction)
          FilledButton(
            onPressed: _busy || (_networkMode && !_networkReady) ? null : _start,
            child: Text(_t('Allow viewing', 'Разрешить просмотр')),
          ),
        if (_phase == _Phase.viewing)
          FilledButton(
            onPressed: _busy ? null : () => _step('arm', _Phase.verifyLock),
            child: Text(_t('Request input lock', 'Запросить блокировку ввода')),
          ),
        if (_phase == _Phase.verifyLock)
          FilledButton(
            onPressed: _busy ? null : () => _step('confirm', _Phase.controlling),
            child: Text(_t('Remote input is blocked', 'Удалённый ввод заблокирован')),
          ),
            ]),
          ),
      ],
    );
  }
}
