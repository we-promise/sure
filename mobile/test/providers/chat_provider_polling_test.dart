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
/// request can be held in flight across a superseding run.
class _FakeChatService implements ChatService {
  final List<Completer<Map<String, dynamic>>> pending = [];
  Map<String, dynamic> createChatResult = const {};
  Map<String, dynamic> sendMessageResult = const {};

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
  Future<Map<String, dynamic>> sendMessage({
    required String accessToken,
    required String chatId,
    required String content,
  }) async =>
      sendMessageResult;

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

  test('a superseded poll response does not overwrite the re-fetched chat', () {
    fakeAsync((async) {
      final service = _FakeChatService();
      final provider = ChatProvider(chatService: service);

      // Create a chat with an initial message: this arms polling run #1.
      service.createChatResult = {'success': true, 'chat': _chat('chat_1')};
      provider.createChat(accessToken: 't', initialMessage: 'hi');
      async.flushMicrotasks();

      // Run #1 fires and its request is now in flight.
      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      expect(service.pending.length, 1);

      // Explicitly re-fetching the chat stops polling and loads fresh data.
      provider.fetchChat(accessToken: 't', chatId: 'chat_1');
      async.flushMicrotasks();
      expect(service.pending.length, 2);

      // The fetch resolves with the authoritative history.
      service.pending[1]
          .complete({'success': true, 'chat': _chat('chat_1', assistant: 'fresh reply')});
      async.flushMicrotasks();
      expect(_assistantText(provider), 'fresh reply');

      // The superseded poll's response lands late with stale content; it must
      // be dropped rather than clobbering the fetched chat. It is longer than
      // the fresh reply because polls only ever replace content with more.
      service.pending[0]
          .complete({'success': true, 'chat': _chat('chat_1', assistant: 'stale reply that is longer')});
      async.flushMicrotasks();
      expect(_assistantText(provider), 'fresh reply');

      provider.dispose();
    });
  });

  test('a superseded poll run does not release the active run\'s in-flight guard',
      () {
    fakeAsync((async) {
      final service = _FakeChatService();
      final provider = ChatProvider(chatService: service);

      service.createChatResult = {'success': true, 'chat': _chat('chat_1')};
      provider.createChat(accessToken: 't', initialMessage: 'hi');
      async.flushMicrotasks();

      // Polling run #1 fires its request.
      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      expect(service.pending.length, 1);

      // Sending another message supersedes run #1 with run #2.
      service.sendMessageResult = {
        'success': true,
        'message': _msg('m_server', 'user', 'again'),
      };
      provider.sendMessage(accessToken: 't', chatId: 'chat_1', content: 'again');
      async.flushMicrotasks();

      // Run #2 fires its own request.
      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      expect(service.pending.length, 2);

      // Run #1's stale request completes after run #2 took over. Its release is
      // gated on the polling generation, so it must not clear run #2's
      // in-flight guard.
      service.pending[0].complete({'success': true, 'chat': _chat('chat_1')});
      async.flushMicrotasks();

      // Run #2 ticks again while its own request is still outstanding. The guard
      // it still owns prevents a duplicate concurrent request.
      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      expect(service.pending.length, 2);

      provider.dispose();
    });
  });
}
