import 'dart:convert';

import 'models.dart';

const maxChatCharacters = 2000;

class ChatMessage {
  ChatMessage(this.id, this.text) {
    if (!jobIdPattern.hasMatch(id) ||
        text.trim().isEmpty ||
        text.length > maxChatCharacters ||
        utf8.encode(text).length > maxChatCharacters * 3) {
      throw const FormatException('聊天消息无效或过长');
    }
  }

  factory ChatMessage.fromJson(Map<String, Object?> json) =>
      ChatMessage(jsonString(json, 'id'), jsonString(json, 'text'));

  final String id;
  final String text;

  Map<String, String> toJson() => {'id': id, 'text': text};
}
