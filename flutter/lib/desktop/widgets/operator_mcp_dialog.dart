import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart' show localeName;

import 'operator_mcp_app.dart';

Future<void> showOperatorMcp(
    OverlayDialogManager manager, SessionID session) async {
  await manager.show<void>(
    (_, close, __) => CustomAlertDialog(
      onCancel: close,
      content: _ShareDialog(session: session, close: close),
    ),
  );
}

class _ShareDialog extends StatefulWidget {
  const _ShareDialog({required this.session, required this.close});

  final SessionID session;
  final VoidCallback close;

  @override
  State<_ShareDialog> createState() => _ShareDialogState();
}

class _ShareDialogState extends State<_ShareDialog> {
  Timer? _timer;
  Map<String, dynamic> _status = {};
  String? _error;
  bool _busy = false;
  bool _reading = false;
  bool _loaded = false;

  String _t(String en, String ru) => localeName.toLowerCase().startsWith('ru') ? ru : en;
  bool get _view => _status['view'] == true;
  bool get _control => _status['input'] == true;
  bool get _exclusive => _status['exclusive_input'] == true;
  bool get _waiting => _status['awaiting_confirmation'] == true;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_refresh()));
  }

  Future<void> _refresh({bool afterAction = false}) async {
    if (_reading || (_busy && !afterAction)) return;
    _reading = true;
    try {
      final result = await operatorMcpSession(widget.session, 'ui-status');
      if (mounted && (!_busy || afterAction)) {
        setState(() {
          _loaded = true;
          _status = result;
        });
      }
    } on Object {
      if (mounted) setState(() => _error = _t('Could not read the session permissions.',
          'Не удалось прочитать разрешения сеанса.'));
    } finally {
      _reading = false;
    }
  }

  Future<void> _change(String action) async {
    if (_busy) return;
    final grant = _status['grant'] as String? ?? '';
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await operatorMcpSession(widget.session, action, grant);
      if (!mounted) {
        if (action == 'arm' && result['error'] == null) {
          await operatorMcpSession(widget.session, 'close', grant);
        } else if (result['grant'] case final String openedGrant) {
          await operatorMcpSession(widget.session, 'close', openedGrant);
        }
        return;
      }
      _error = result['error'] as String?;
      if (action == 'arm' && _error == null) {
        _status['awaiting_confirmation'] = true;
      }
      await _refresh(afterAction: true);
    } on Object {
      if (mounted) _error = _t('Could not change permissions.', 'Не удалось изменить разрешения.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    final grant = _status['grant'];
    if (_waiting && grant is String) {
      unawaited(operatorMcpSession(widget.session, 'close', grant).then<void>((_) {},
          onError: (Object _) {}));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final blocked = _status['error'] as String?;
    final description = !_loaded
        ? _t('Checking session permissions…', 'Проверяем разрешения сеанса…')
        : _exclusive
            ? _t('Codex controls only this session. Input returns after two minutes or when you end access.',
                'Codex управляет только этим сеансом. Ввод вернётся через две минуты или когда вы завершите доступ.')
            : _control
                ? _t('Codex can use the mouse and keyboard for two minutes. The remote user keeps control.',
                    'Codex может управлять мышью и клавиатурой две минуты. Ввод клиента не блокируется.')
            : _waiting
                ? _t('Ask the remote user to check their mouse and keyboard. Confirm only if physical input is blocked.',
                    'Попросите удалённого пользователя проверить мышь и клавиатуру. Подтвердите только если физический ввод заблокирован.')
                : _view
                    ? _t('Codex can view this session. Input is off until you confirm it here.',
                        'Codex может просматривать этот сеанс. Ввод выключен до подтверждения в этом окне.')
                    : _t('With the remote user’s consent, allow viewing and input for this session. Their input stays available.',
                        'С согласия удалённого пользователя разрешите просмотр и ввод в этом сеансе. Управление у клиента сохранится.');
    return SizedBox(
      width: 440,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Codex (MCP)', style: Theme.of(context).textTheme.titleLarge),
            if (_status['computer_name'] case final String computer)
              Text(computer, maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 12),
            Text(blocked == 'Enable the Codex (MCP) server in Operator settings first.'
                ? _t(blocked!, 'Сначала включите сервер: Настройки → Общие → Codex (MCP).')
                : blocked ?? description),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
            const SizedBox(height: 18),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (_loaded && blocked == null && _status['connected'] == true && !_waiting && !_control)
                  ElevatedButton(
                    onPressed: _busy ? null : () => _change('assist'),
                    child: Text(_t('Allow mouse and keyboard', 'Разрешить мышь и клавиатуру')),
                  ),
                if (_loaded && blocked == null && !_view)
                  TextButton(
                    onPressed: _busy ? null : () => _change('open'),
                    child: Text(_t('Viewing only', 'Только просмотр')),
                  ),
                if (_view && !_waiting && !_control)
                  TextButton(
                    onPressed: _busy ? null : () => _change('arm'),
                    child: Text(_t('Request input lock', 'Запросить блокировку ввода')),
                  ),
                if (_waiting)
                  ElevatedButton(
                    onPressed: _busy ? null : () => _change('confirm'),
                    child: Text(_t('Remote input is blocked', 'Удалённый ввод заблокирован')),
                  ),
                if (_view)
                  OutlinedButton(
                    onPressed: _busy ? null : () => _change('close'),
                    child: Text(_waiting || _exclusive
                        ? _t('Return control', 'Вернуть управление')
                        : _control ? _t('Stop Codex', 'Остановить Codex')
                        : _t('Revoke access', 'Отозвать доступ')),
                  ),
                TextButton(onPressed: _busy ? null : widget.close, child: Text(translate('Close'))),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
