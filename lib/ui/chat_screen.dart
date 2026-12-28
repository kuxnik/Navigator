import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';

import '../data/models.dart';

import '../data/group_service.dart';
import '../state/app_state.dart';
import 'theme.dart';

/// Простой чат группы: сообщения сверху вниз, поле ввода внизу.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.state});

  final AppState state;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  bool _sending = false;

  GroupService get g => widget.state.group;

  @override
  void initState() {
    super.initState();
    g.chatOpen = true;
    g.markRead();
    g.refresh();
  }

  @override
  void dispose() {
    g.chatOpen = false;
    g.markRead();
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _sharePoint() async {
    final s = widget.state;
    final choice = await showModalBottomSheet<Object>(
      context: context,
      backgroundColor: C.bg,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(18, 4, 18, 10),
              child: Text('Отправить точку', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
            ),
            if (s.pos != null)
              ListTile(
                leading: const Icon(Icons.my_location, color: C.green),
                title: const Text('Моё текущее местоположение'),
                subtitle: Text('${s.pos!.latitude.toStringAsFixed(5)}, ${s.pos!.longitude.toStringAsFixed(5)}'),
                onTap: () => Navigator.pop(c, 'current'),
              ),
            for (final p in s.points)
              ListTile(
                leading: const Icon(Icons.location_on_outlined, color: C.accent),
                title: Text(p.name),
                subtitle: Text('${p.lat.toStringAsFixed(5)}, ${p.lon.toStringAsFixed(5)}'),
                onTap: () => Navigator.pop(c, p),
              ),
            if (s.pos == null && s.points.isEmpty)
              const Padding(
                padding: EdgeInsets.all(18),
                child: Text('Нет текущей геопозиции и сохранённых точек.', style: TextStyle(color: C.text2)),
              ),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    final Waypoint? point = choice is Waypoint ? choice : null;
    final lat = point?.lat ?? s.pos?.latitude;
    final lon = point?.lon ?? s.pos?.longitude;
    if (lat == null || lon == null) return;
    final name = point?.name ?? 'Моё местоположение';
    final encoded = Uri.encodeComponent(name);
    final message = '📍 $name\\n${lat.toStringAsFixed(6)}, ${lon.toStringAsFixed(6)}\\n[[NAVPOINT|$lat|$lon|$encoded]]';
    setState(() => _sending = true);
    try {
      await g.sendChat(message);
      if (mounted) toast(context, 'Точка отправлена в чат');
    } catch (e) {
      if (mounted) toast(context, 'Не удалось отправить точку: $e');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  ({double lat, double lon, String name})? _pointData(String text) {
    final match = RegExp(r'\\[\\[NAVPOINT\\|(-?\\d+(?:\\.\\d+)?)\\|(-?\\d+(?:\\.\\d+)?)\\|([^\\]]*)\\]\\]').firstMatch(text);
    if (match == null) return null;
    final lat = double.tryParse(match.group(1)!);
    final lon = double.tryParse(match.group(2)!);
    if (lat == null || lon == null || lat.abs() > 90 || lon.abs() > 180) return null;
    return (lat: lat, lon: lon, name: Uri.decodeComponent(match.group(3)!));
  }

  void _openSharedPoint(({double lat, double lon, String name}) point) {
    widget.state.requestFocus(LatLng(point.lat, point.lon));
    Navigator.of(context).popUntil((r) => r.isFirst);
  }

  Future<void> _send() async {
    final t = _text.text.trim();
    if (t.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await g.sendChat(t);
      _text.clear();
    } catch (e) {
      if (mounted) toast(context, 'Не отправилось: $e');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _msgMenu(ChatMsg m) async {
    final mine = m.from == g.meId;
    final canDelete = mine || g.canModerate;
    final a = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: C.bg,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.copy), title: const Text('Скопировать'), onTap: () => Navigator.pop(c, 'copy')),
          if (canDelete)
            ListTile(
              leading: const Icon(Icons.delete_outline, color: C.red),
              title: Text(mine ? 'Удалить' : 'Удалить сообщение (админ)', style: const TextStyle(color: C.red)),
              onTap: () => Navigator.pop(c, 'del'),
            ),
        ]),
      ),
    );
    if (!mounted) return;
    if (a == 'copy') {
      await Clipboard.setData(ClipboardData(text: m.text));
      if (mounted) toast(context, 'Скопировано');
    } else if (a == 'del') {
      try {
        await g.deleteMessage(m.id);
      } catch (e) {
        if (mounted) toast(context, 'Не получилось: $e');
      }
    }
  }

  String _time(DateTime t) {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final hm = '${two(t.hour)}:${two(t.minute)}';
    if (t.year == now.year && t.month == now.month && t.day == now.day) return hm;
    return '${two(t.day)}.${two(t.month)} $hm';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: g,
      builder: (context, _) {
        if (!g.inGroup) {
          return Scaffold(
            appBar: AppBar(title: const Text('Чат')),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(g.kickedReason ?? 'Вы не в группе', textAlign: TextAlign.center, style: const TextStyle(color: C.text2)),
              ),
            ),
          );
        }
        final msgs = g.chat.reversed.toList(); // список перевёрнут: новые внизу у поля ввода
        return Scaffold(
          appBar: AppBar(title: Text('Чат · ${g.groupName ?? 'группа'}')),
          body: Column(children: [
            Expanded(
              child: msgs.isEmpty
                  ? const Center(child: Text('Сообщений пока нет', style: TextStyle(color: C.text2)))
                  : ListView.builder(
                      controller: _scroll,
                      reverse: true,
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                      itemCount: msgs.length,
                      itemBuilder: (_, i) => _bubble(msgs[i]),
                    ),
            ),
            SafeArea(
              top: false,
              child: Container(
                padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
                decoration: const BoxDecoration(color: C.card, border: Border(top: BorderSide(color: C.cardBorder))),
                child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Expanded(
                    child: TextField(
                      controller: _text,
                      minLines: 1,
                      maxLines: 4,
                      maxLength: 500,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: const InputDecoration(hintText: 'Сообщение', counterText: '', border: InputBorder.none),
                      onSubmitted: (_) => _send(),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Отправить точку',
                    onPressed: _sending ? null : _sharePoint,
                    icon: const Icon(Icons.add_location_alt_outlined, color: C.green),
                  ),
                  IconButton(
                    onPressed: _sending ? null : _send,
                    icon: _sending
                        ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5))
                        : const Icon(Icons.send, color: C.green),
                  ),
                ]),
              ),
            ),
          ]),
        );
      },
    );
  }

  Widget _bubble(ChatMsg m) {
    final mine = m.from == g.meId;
    final isAdmin = m.from == g.adminId;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: () => _msgMenu(m),
        child: Container(
          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.8),
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          decoration: BoxDecoration(
            color: mine ? C.blueActive : C.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: mine ? C.blueActive : C.cardBorder),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (!mine)
              Text(isAdmin ? '${m.nick} · админ' : m.nick,
                  style: TextStyle(color: Color(m.color), fontWeight: FontWeight.w700, fontSize: 13)),
            Builder(builder: (context) {
              final point = _pointData(m.text);
              final visibleText = m.text.replaceFirst(RegExp(r'\\n?\\[\\[NAVPOINT\\|[^\\]]+\\]\\]'), '').trim();
              return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(visibleText, style: const TextStyle(fontSize: 16)),
                if (point != null) ...[
                  const SizedBox(height: 8),
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => _openSharedPoint(point),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                      decoration: BoxDecoration(
                        color: C.green.withAlpha(22),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: C.green.withAlpha(110)),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.map_outlined, color: C.green, size: 19),
                        const SizedBox(width: 7),
                        const Text('Показать на карте', style: TextStyle(color: C.green, fontWeight: FontWeight.w700)),
                        const SizedBox(width: 5),
                        const Icon(Icons.arrow_forward, color: C.green, size: 16),
                      ]),
                    ),
                  ),
                ],
              ]);
            }),
            const SizedBox(height: 2),
            Text(_time(m.time), style: const TextStyle(fontSize: 11, color: C.text2)),
          ]),
        ),
      ),
    );
  }
}
