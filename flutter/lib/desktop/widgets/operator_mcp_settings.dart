import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart' show localeName;

import 'operator_mcp_app.dart';
import 'operator_mcp_server.dart';

class OperatorMcpSettingsPanel extends StatefulWidget {
  const OperatorMcpSettingsPanel({super.key});

  @override
  State<OperatorMcpSettingsPanel> createState() => _OperatorMcpSettingsState();
}

class _OperatorMcpSettingsState extends State<OperatorMcpSettingsPanel> {
  final _port = TextEditingController();
  final _hostname = TextEditingController();
  final _app = operatorMcpApp;
  Timer? _timer;
  String? _saved;
  String _address = '';
  bool _enabled = false;
  bool _network = false;
  bool _reading = false;
  bool _loadingInterfaces = false;
  List<String> _addresses = [];
  List<Map<String, dynamic>> _sessions = [];
  String? _notice;
  String? _actionError;
  String? _sessionError;

  String _t(String en, String ru) => localeName.toLowerCase().startsWith('ru') ? ru : en;

  @override
  void initState() {
    super.initState();
    _syncForm();
    _app.addListener(_appChanged);
    unawaited(_interfaces());
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => unawaited(_refresh()));
  }

  void _syncForm() {
    final settings = _app.settings;
    final encoded = settings.encode();
    if (_saved == encoded) return;
    _saved = encoded;
    _port.text = settings.port.toString();
    _hostname.text = settings.hostname;
    _enabled = settings.enabled;
    _network = settings.network;
    _address = settings.address;
  }

  void _appChanged() {
    if (!mounted) return;
    setState(_syncForm);
    unawaited(_refresh());
  }

  Future<void> _interfaces() async {
    if (_loadingInterfaces) return;
    setState(() => _loadingInterfaces = true);
    try {
      final addresses = await OperatorMcpNetwork.availableAddresses();
      if (!mounted) return;
      setState(() {
        _addresses = addresses;
        if (_address.isEmpty && addresses.length == 1) _address = addresses.single;
      });
    } on Object {
      if (mounted) setState(() => _actionError = _t('Could not read the network interfaces.',
          'Не удалось прочитать список сетевых интерфейсов.'));
    } finally {
      if (mounted) setState(() => _loadingInterfaces = false);
    }
  }

  Future<void> _refresh() async {
    if (_reading || !mounted) return;
    if (!_app.running) {
      if (_sessions.isNotEmpty || _sessionError != null) {
        setState(() {
          _sessions = [];
          _sessionError = null;
        });
      }
      return;
    }
    _reading = true;
    try {
      final data = await operatorMcpAppCall('list');
      if (!mounted || !_app.running) return;
      final rows = (data['sessions'] as List?)?.cast<Map<String, dynamic>>() ?? [];
      setState(() {
        _sessions = rows;
        _sessionError = data['error'] as String?;
      });
    } on Object {
      if (mounted) setState(() => _sessionError = _t('Could not read the sessions.',
          'Не удалось получить список сеансов.'));
    } finally {
      _reading = false;
    }
  }

  Future<void> _apply() async {
    setState(() {
      _notice = null;
      _actionError = null;
    });
    await _app.apply(OperatorMcpSettings(
      enabled: _enabled,
      network: _network,
      port: int.tryParse(_port.text.trim()) ?? 0,
      address: _address,
      hostname: _hostname.text.trim(),
    ));
  }

  Future<void> _copy(String source, String notice) async {
    try {
      await Clipboard.setData(ClipboardData(text: source));
      if (mounted) setState(() => _notice = notice);
    } on Object {
      if (mounted) setState(() => _actionError = _t('Clipboard unavailable.', 'Буфер обмена недоступен.'));
    }
  }

  Future<void> _exportCertificate() async {
    final certificate = _app.certificate;
    if (certificate == null) return;
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: _t('Save the public HTTPS certificate', 'Сохранить открытый сертификат HTTPS'),
        fileName: 'soft-desk-mcp.pem',
        type: FileType.custom,
        allowedExtensions: ['pem'],
      );
      if (path == null) return;
      await File(path).writeAsString(certificate, flush: true);
      if (mounted) setState(() => _notice = _t('Public certificate saved. No private key was exported.',
          'Открытый сертификат сохранён. Закрытый ключ не экспортировался.'));
    } on Object {
      if (mounted) setState(() => _actionError = _t('Could not save the selected file.',
          'Не удалось сохранить файл.'));
    }
  }

  Future<void> _reissue({required bool certificate}) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(certificate
            ? _t('Renew the HTTPS certificate?', 'Обновить сертификат HTTPS?')
            : _t('Reissue the MCP key?', 'Перевыпустить ключ MCP?')),
        content: Text(certificate
            ? _t('MCP access ends. Codex will need to trust the new public certificate.',
                'Доступ к сеансам завершится. На стороне Codex потребуется установить доверие к новому сертификату.')
            : _t('MCP access ends and the old key stops working immediately.',
                'Доступ к сеансам завершится. Старый ключ сразу перестанет работать.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false),
              child: Text(translate('Cancel'))),
          ElevatedButton(onPressed: () => Navigator.pop(context, true),
              child: Text(_t('Reissue', 'Перевыпустить'))),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    setState(() {
      _notice = null;
      _actionError = null;
    });
    if (certificate) {
      await _app.renewCertificate();
    } else {
      await _app.reissueKey();
    }
  }

  Future<void> _revoke(String id) async {
    try {
      final data = await operatorMcpSession(SessionID(id), 'revoke');
      if (mounted) setState(() => _actionError = data['error'] as String?);
      await _refresh();
    } on Object {
      if (mounted) setState(() => _actionError = _t('Could not revoke access.', 'Не удалось отозвать доступ.'));
    }
  }

  String _localError(String text) => switch (text) {
    'Could not listen on the selected address and port. Check that the address is assigned and the port is free.' =>
        _t(text, 'Не удалось запустить сервер: проверьте, что этот адрес доступен и порт свободен.'),
    'Enter a TCP port from 1024 to 65535.' => _t(text, 'Укажите TCP-порт от 1024 до 65535.'),
    'Choose a private network address.' => _t(text, 'Выберите адрес локальной сети или VPN.'),
    'The saved private IP is not assigned to this computer.' =>
        _t(text, 'Сохранённый IP больше не назначен этому ПК. Выберите другой адрес.'),
    'The HTTPS certificate has expired. Renew it in Operator settings.' =>
        _t(text, 'Срок действия сертификата истёк. Перевыпустите его и обновите доверие в Codex.'),
    'Windows Credential Manager could not access the MCP credentials.' =>
        _t(text, 'Диспетчер учётных данных Windows не смог прочитать или сохранить ключи MCP.'),
    'macOS Keychain could not access the MCP credentials.' =>
        _t(text, 'Связка ключей macOS не смогла прочитать или сохранить ключи MCP.'),
    'Linux Secret Service is unavailable or locked in this desktop session.' =>
        _t(text, 'Разблокируйте Secret Service в той же графической сессии, где запущен Operator.'),
    'Sign in to Operator first.' => _t(text, 'Чтобы увидеть сеансы, войдите в Operator.'),
    _ => text,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final available = {..._addresses, if (_address.isNotEmpty) _address};
    final secret = _app.secret;
    final error = _actionError ?? _app.error;
    Widget detail(String value) => SelectableText(value, style: theme.textTheme.bodySmall);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(15, 0, 0, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_app.busy ? _t('Updating server…', 'Обновляем сервер…')
              : _app.running ? _t('Server running', 'Сервер запущен')
              : _t('Server stopped', 'Сервер остановлен'),
              style: theme.textTheme.titleSmall),
          if (_app.settings.host.isNotEmpty) detail(_app.settings.url),
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_t('Enable MCP with Operator', 'Запускать MCP вместе с Operator')),
            value: _enabled,
            onChanged: _app.busy ? null : (value) => setState(() => _enabled = value),
          ),
          DropdownButtonFormField<bool>(
            value: _network,
            decoration: InputDecoration(labelText: _t('Access mode', 'Режим доступа')),
            isExpanded: true,
            items: [
              DropdownMenuItem(value: false, child: Text(_t('This computer only', 'Только этот компьютер'))),
              DropdownMenuItem(value: true, child: Text(_t('Network / VPN (HTTPS)', 'Сеть или VPN (HTTPS)'))),
            ],
            onChanged: _app.busy ? null : (value) {
              if (value != null) setState(() => _network = value);
            },
          ),
          if (_network) ...[
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              value: available.contains(_address) ? _address : null,
              decoration: InputDecoration(labelText: _t('Private IPv4 address', 'Частный IPv4-адрес')),
              isExpanded: true,
              items: [
                for (final address in available)
                  DropdownMenuItem(value: address, child: Text(_addresses.contains(address)
                      ? address : _t('$address (unavailable)', '$address (недоступен)'))),
              ],
              onChanged: _app.busy || _loadingInterfaces ? null : (address) {
                if (address != null) setState(() => _address = address);
              },
            ),
            if (available.isEmpty)
              TextButton(onPressed: _loadingInterfaces ? null : _interfaces,
                  child: Text(_t('Refresh network addresses', 'Обновить список адресов'))),
            const SizedBox(height: 8),
            TextField(
              controller: _hostname,
              enabled: !_app.busy,
              decoration: InputDecoration(
                labelText: _t('DNS name (optional)', 'Имя DNS (необязательно)'),
                helperText: _t('Use a name that points to this Operator.', 'Имя должно вести на этот Operator.'),
              ),
            ),
          ],
          const SizedBox(height: 8),
          TextField(
            controller: _port,
            enabled: !_app.busy,
            decoration: InputDecoration(labelText: _t('TCP port', 'TCP-порт')),
            inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(5)],
            keyboardType: TextInputType.number,
          ),
          const SizedBox(height: 10),
          ElevatedButton(onPressed: _app.busy ? null : _apply, child: Text(_t('Apply', 'Применить'))),
          if (error != null) ...[
            const SizedBox(height: 6),
            Text(_localError(error), style: TextStyle(color: theme.colorScheme.error)),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton(
                onPressed: !_app.running || _app.busy ? null : () =>
                    _copy(_app.settings.codexConfig, _t('Configuration copied without the secret.',
                        'Конфигурация скопирована без ключа.')),
                child: Text(_t('Copy Codex configuration', 'Скопировать конфигурацию для Codex')),
              ),
              OutlinedButton(
                onPressed: secret == null || _app.busy ? null : () => _copy(secret,
                    _t('Key copied. Do not send it in chat.', 'Ключ скопирован. Не отправляйте его в чат.')),
                child: Text(_t('Copy key', 'Скопировать ключ')),
              ),
              TextButton(
                onPressed: _app.busy || !_app.settings.enabled ? null : () => _reissue(certificate: false),
                child: Text(_t('Reissue key', 'Перевыпустить ключ')),
              ),
            ],
          ),
          if (_app.settings.network && _app.settings.enabled) ...[
            const SizedBox(height: 10),
            Text(_t('HTTPS trust', 'Доверие HTTPS'), style: theme.textTheme.titleSmall),
            if (_app.expiration != null) detail(_t('Valid until ${_app.expiration} (UTC)',
                'Действует до ${_app.expiration} (UTC)')),
            if (_app.fingerprint != null) detail('SHA-256: ${_app.fingerprint}'),
            Text(_t('Export the public certificate and set CODEX_CA_CERTIFICATE to its path on the Codex device.',
                'Экспортируйте открытый сертификат и укажите путь к нему в CODEX_CA_CERTIFICATE на устройстве с Codex.')),
            Wrap(
              spacing: 8,
              children: [
                TextButton(onPressed: _app.certificate == null || _app.busy ? null : _exportCertificate,
                    child: Text(_t('Export public certificate', 'Экспортировать открытый сертификат'))),
                TextButton(onPressed: _app.busy ? null : () => _reissue(certificate: true),
                    child: Text(_t('Renew certificate', 'Перевыпустить сертификат'))),
              ],
            ),
          ],
          if (_notice != null) ...[
            const SizedBox(height: 6),
            Text(_notice!),
          ],
          if (_app.running) ...[
            const SizedBox(height: 14),
            Text(_t('Remote sessions', 'Удалённые сеансы'), style: theme.textTheme.titleSmall),
            if (_sessionError != null)
              Text(_localError(_sessionError!))
            else if (_sessions.isEmpty)
              Text(_t('No open sessions. To allow viewing, open Codex (MCP) in the remote session.',
                  'Нет открытых сеансов. Просмотр разрешается через Codex (MCP) в окне удалённого сеанса.'))
            else
              for (final row in _sessions) _sessionRow(row),
          ],
        ],
      ),
    );
  }

  Widget _sessionRow(Map<String, dynamic> row) {
    final id = row['session_id'] as String;
    final shared = row['view'] == true;
    final active = row['active'] == true;
    final state = row['connected'] == true
        ? _t('Connected', 'Подключён')
        : _t('Not connected', 'Не подключён');
    final access = row['exclusive_input'] == true ? _t('Exclusive control', 'Эксклюзивное управление')
        : row['input'] == true ? _t('Shared input', 'Совместный ввод')
        : row['awaiting_confirmation'] == true ? _t('Awaiting confirmation', 'Ждёт подтверждения')
        : shared ? _t('Viewing only', 'Только просмотр')
        : _t('No access', 'Нет доступа');
    return ListTile(
      key: ValueKey(id),
      contentPadding: EdgeInsets.zero,
      title: Text(row['computer_name'] as String? ?? id, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text([state, if (active) _t('Active tab', 'Активная вкладка'), access].join(' · ')),
          SelectableText(id, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
      trailing: shared
          ? IconButton(
              onPressed: () => _revoke(id),
              icon: const Icon(Icons.link_off),
              tooltip: _t('Revoke access to this session', 'Отозвать доступ к этому сеансу'),
            )
          : null,
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _app.removeListener(_appChanged);
    _port.dispose();
    _hostname.dispose();
    super.dispose();
  }
}
