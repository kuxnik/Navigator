import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
                    onPressed: _sending ? null : _send,
                    icon: _sending
                        ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5))
                        : const Icon(Icons.send, color: C.blue),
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
            Text(m.text, style: const TextStyle(fontSize: 16)),
            const SizedBox(height: 2),
            Text(_time(m.time), style: const TextStyle(fontSize: 11, color: C.text2)),
          ]),
        ),
      ),
    );
  }
}
