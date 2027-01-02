import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/chat.dart';
import 'package:sure_mobile/models/message.dart';
import 'package:sure_mobile/providers/chat_provider.dart';
import 'package:sure_mobile/services/chat_service.dart';
import 'package:sure_mobile/services/session_guard.dart';

final _ts = DateTime.utc(2026, 1, 1);

Message _msg(String id, String role, String content) => Message(
      id: id,
      type: 'text',
      role: role,
      content: content,
      createdAt: _ts,
      updatedAt: _ts,
    );

Chat _chat(String id, {String? assistant}) => Chat(
      id: id,
      title: 'Test chat',
      createdAt: _ts,
      updatedAt: _ts,
      messages: assistant == null ? const [] : [_msg('a1', 'assistant', assistant)],
    );

String? _assistantText(ChatProvider provider) => provider.currentChat?.messages
    .where((m) => m.isAssistant)
    .map((m) => m.content)
    .lastOrNull;

/// Chat service whose `getChat` responses can be resolved on demand, so a poll
/// request can be held in flight across a session change.
class _FakeChatService implements ChatService {
  final List<Completer<Map<String, dynamic>>> pending = [];
  Map<String, dynamic> createChatResult = const {};

  @override
  Future<Map<String, dynamic>> getChat({
    required String accessToken,
    required String chatId,
    int page = 1,
    int perPage = 50,
  }) {
    final completer = Completer<Map<String, dynamic>>();
    pending.add(completer);
    return completer.future;
  }

  @override
  Future<Map<String, dynamic>> createChat({
    required String accessToken,
    String? title,
    String? initialMessage,
  }) async =>
      createChatResult;

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('an old session poll cannot populate the new session', () {
    fakeAsync((async) {
      final service = _FakeChatService()
        ..createChatResult = {'success': true, 'chat': _chat('old')};
      final guard = SessionGuard();
      final provider = ChatProvider(chatService: service, sessionGuard: guard);

      provider.createChat(accessToken: 'old-token', initialMessage: 'hi');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 2));
      expect(service.pending, hasLength(1));

      guard.invalidate();
      provider.clearSessionData();
      provider.fetchChat(accessToken: 'new-token', chatId: 'new');
      expect(service.pending, hasLength(2));
      service.pending.last.complete({
        'success': true,
        'chat': _chat('new', assistant: 'new session'),
      });
      async.flushMicrotasks();

      service.pending.first.complete({
        'success': true,
        'chat': _chat('old', assistant: 'old session'),
      });
      async.flushMicrotasks();

      expect(provider.currentChat?.id, 'new');
      expect(_assistantText(provider), 'new session');
      provider.dispose();
    });
  });
}
