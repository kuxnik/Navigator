import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';
import 'package:share_plus/share_plus.dart';

import '../data/group_service.dart';
import '../nav/geo.dart';
import '../state/app_state.dart';
import 'theme.dart';

String agoText(int sec) {
  if (sec < 0) return 'не делится позицией';
  if (sec < 60) return '$sec с назад';
  if (sec < 3600) return '${sec ~/ 60} мин назад';
  return '${sec ~/ 3600} ч назад';
}

/// Карточка участника: расстояние, «вести к нему», показать на карте.
Future<void> showMemberSheet(BuildContext context, AppState s, GroupMember m) async {
  final me = s.pos;
  final p = m.pos;
  final isTarget = s.settings.targetId == 'm:${m.id}';
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: C.bg,
    showDragHandle: true,
    builder: (c) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Container(width: 14, height: 14, decoration: BoxDecoration(color: Color(m.color), shape: BoxShape.circle)),
              const SizedBox(width: 10),
              Expanded(child: Text(m.nick, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700))),
            ]),
            const SizedBox(height: 6),
            Text(
              [
                if (p != null && me != null) '${fmtDist(distanceM(me, p))}, азимут ${bearingDeg(me, p).round()}°',
                if (p != null) '${(m.speed * 3.6).round()} км/ч',
                agoText(m.ageSec),
              ].join(' · '),
              style: const TextStyle(color: C.text2),
            ),
            const SizedBox(height: 16),
            if (p != null)
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: C.accent,
                  foregroundColor: const Color(0xFF1A1406),
                  minimumSize: const Size.fromHeight(50),
                ),
                onPressed: () {
                  s.setTargetMember(isTarget ? null : m);
                  Navigator.pop(c);
                },
                icon: const Icon(Icons.navigation),
                label: Text(isTarget ? 'Перестать вести' : 'Вести к нему',
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
              ),
            if (p != null) const SizedBox(height: 8),
            if (p != null)
              OutlinedButton(
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                onPressed: () {
                  s.requestFocus(p);
                  Navigator.of(c).popUntil((r) => r.isFirst);
                },
                child: const Text('Показать на карте'),
              ),
          ],
        ),
      ),
    ),
  );
}

class GroupScreen extends StatefulWidget {
  const GroupScreen({super.key, required this.state});

  final AppState state;

  @override
  State<GroupScreen> createState() => _GroupScreenState();
}

class _GroupScreenState extends State<GroupScreen> {
  late final TextEditingController _server;
  late final TextEditingController _nick;
  final _code = TextEditingController();
  final _name = TextEditingController();
  bool _createMode = false;

  GroupService get g => widget.state.group;

  @override
  void initState() {
    super.initState();
    _server = TextEditingController(text: g.server.isEmpty ? kDefaultGroupServer : g.server);
    _nick = TextEditingController(text: g.nick);
  }

  Future<void> _run(Future<void> Function() job) async {
    try {
      await job();
      await widget.state.afterGroupChange();
    } catch (e) {
      if (mounted) toast(context, 'Не получилось: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: g,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('Группа')),
        body: g.inGroup ? _inGroup() : _setup(),
      ),
    );
  }

  Widget _setup() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Участники группы видят друг друга на карте. Один создаёт группу и отправляет код остальным, '
          'они вступают по коду. Позиция видна только своей группе, передачу можно выключить в любой момент.',
          style: TextStyle(color: C.text2),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _server,
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'Адрес сервера', hintText: 'https://1-2-3-4.sslip.io'),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _nick,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(labelText: 'Ваше имя в группе', hintText: 'например, Кирилл · Паджеро'),
        ),
        const SizedBox(height: 16),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('Вступить по коду'), icon: Icon(Icons.login)),
            ButtonSegment(value: true, label: Text('Создать'), icon: Icon(Icons.group_add)),
          ],
          selected: {_createMode},
          onSelectionChanged: (v) => setState(() => _createMode = v.first),
        ),
        const SizedBox(height: 12),
        if (!_createMode)
          TextField(
            controller: _code,
            textCapitalization: TextCapitalization.characters,
            autocorrect: false,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, letterSpacing: 3),
            decoration: const InputDecoration(labelText: 'Код группы', hintText: 'ABC123'),
          )
        else
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'Название группы', hintText: 'Выезд в субботу'),
          ),
        const SizedBox(height: 16),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: g.busy
              ? null
              : () {
                  final srv = _server.text.trim();
                  final nick = _nick.text.trim();
                  if (srv.isEmpty || nick.isEmpty) {
                    toast(context, 'Укажите адрес сервера и имя');
                    return;
                  }
                  if (_createMode) {
                    _run(() => g.create(srv, _name.text.trim(), nick));
                  } else {
                    if (_code.text.trim().isEmpty) {
                      toast(context, 'Введите код группы');
                      return;
                    }
                    _run(() => g.join(srv, _code.text.trim(), nick));
                  }
                },
          child: g.busy
              ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5))
              : Text(_createMode ? 'Создать группу' : 'Вступить', style: const TextStyle(fontSize: 16)),
        ),
      ],
    );
  }

  Widget _inGroup() {
    final s = widget.state;
    final me = s.pos;
    final list = List.of(g.members)
      ..sort((a, b) {
        if (a.id == g.meId) return -1;
        if (b.id == g.meId) return 1;
        final pa = a.pos, pb = b.pos;
        if (me != null && pa != null && pb != null) return distanceM(me, pa).compareTo(distanceM(me, pb));
        return (pa == null ? 1 : 0) - (pb == null ? 1 : 0);
      });
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: C.card, borderRadius: BorderRadius.circular(14), border: Border.all(color: C.cardBorder)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(g.groupName ?? 'Группа', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Row(children: [
              const Text('Код: ', style: TextStyle(color: C.text2)),
              SelectableText(g.code ?? '', style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800, letterSpacing: 4)),
              const Spacer(),
              IconButton(
                tooltip: 'Скопировать код',
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: g.code ?? ''));
                  toast(context, 'Код скопирован');
                },
                icon: const Icon(Icons.copy),
              ),
            ]),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => SharePlus.instance.share(ShareParams(
                    text: 'Вступай в группу «${g.groupName}» в Навигаторе.\n'
                        'Меню → Группа → Вступить по коду.\n'
                        'Сервер: ${g.server}\nКод: ${g.code}\n'
                        'Карта группы на компьютере: ${g.webLink}',
                  )),
                  icon: const Icon(Icons.share, size: 18),
                  label: const Text('Пригласить'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => SharePlus.instance.share(ShareParams(text: g.webLink ?? '')),
                  icon: const Icon(Icons.computer, size: 18),
                  label: const Text('Карта для ПК'),
                ),
              ),
            ]),
          ]),
        ),
        const SizedBox(height: 8),
        Container(
          decoration: BoxDecoration(color: C.card, borderRadius: BorderRadius.circular(14), border: Border.all(color: C.cardBorder)),
          child: SwitchListTile(
            title: const Text('Делиться моей позицией', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text(
              g.sharing ? 'группа видит вас на карте, в том числе в фоне' : 'вы видите группу, но вас не видно',
              style: const TextStyle(fontSize: 12, color: C.text2),
            ),
            value: g.sharing,
            onChanged: (v) => s.setGroupSharing(v),
          ),
        ),
        if (g.error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
            child: Text('Связь с сервером: ${g.error}', style: const TextStyle(color: C.red, fontSize: 12)),
          ),
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
          child: Text('УЧАСТНИКИ · ${g.members.length}',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: C.text2, letterSpacing: 0.8)),
        ),
        for (final m in list) _memberTile(m, me),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(
            child: OutlinedButton(
              onPressed: () async {
                final c = TextEditingController(text: g.nick);
                final v = await showDialog<String>(
                  context: context,
                  builder: (d) => AlertDialog(
                    title: const Text('Имя в группе'),
                    content: TextField(controller: c, autofocus: true),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(d), child: const Text('Отмена')),
                      FilledButton(onPressed: () => Navigator.pop(d, c.text.trim()), child: const Text('Сохранить')),
                    ],
                  ),
                );
                if (v != null && v.isNotEmpty) _run(() => g.rename(v));
              },
              child: const Text('Сменить имя'),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(foregroundColor: const Color(0xFFFF8A7F)),
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (d) => AlertDialog(
                    title: const Text('Выйти из группы?'),
                    content: const Text('Чтобы вернуться, понадобится код группы.'),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Остаться')),
                      FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Выйти')),
                    ],
                  ),
                );
                if (ok == true) {
                  if (s.settings.targetId?.startsWith('m:') ?? false) s.setTarget(null);
                  _run(() => g.leave());
                }
              },
              child: const Text('Выйти из группы'),
            ),
          ),
        ]),
      ],
    );
  }

  Widget _memberTile(GroupMember m, LatLng? me) {
    final isMe = m.id == g.meId;
    final p = m.pos;
    final dist = (!isMe && p != null && me != null) ? fmtDist(distanceM(me, p)) : null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: C.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: const BorderSide(color: C.cardBorder)),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: isMe ? null : () => showMemberSheet(context, widget.state, m),
          child: Opacity(
            opacity: m.stale && !isMe ? 0.6 : 1,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(children: [
                Container(width: 12, height: 12, decoration: BoxDecoration(color: Color(m.color), shape: BoxShape.circle)),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(isMe ? '${m.nick} (вы)' : m.nick, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                    Text(
                      [if (p != null) '${(m.speed * 3.6).round()} км/ч', agoText(m.ageSec)].join(' · '),
                      style: const TextStyle(fontSize: 12, color: C.text2),
                    ),
                  ]),
                ),
                if (dist != null) Text(dist, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
