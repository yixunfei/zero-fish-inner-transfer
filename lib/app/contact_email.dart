import '../core/models.dart';

final _mailbox = RegExp(r"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+$");
final _domainLabel = RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$');

bool validContactEmail(String value) {
  if (value.length > 254) return false;
  final parts = value.split('@');
  if (parts.length != 2) return false;
  final [mailbox, domain] = parts;
  if (mailbox.length > 64 ||
      !_mailbox.hasMatch(mailbox) ||
      mailbox.startsWith('.') ||
      mailbox.endsWith('.') ||
      mailbox.contains('..')) {
    return false;
  }
  final labels = domain.split('.');
  return labels.length >= 2 && labels.every(_domainLabel.hasMatch);
}

String composeEmailUri(String email, String subject, String body) {
  if (!validContactEmail(email)) {
    throw const TransferException('请输入有效的邮箱地址');
  }
  if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(subject) || body.contains('\x00')) {
    throw const TransferException('邮件主题或正文含有无效字符');
  }
  final address = email.split('@').map(Uri.encodeComponent).join('@');
  final query = [
    if (subject.isNotEmpty) 'subject=${Uri.encodeComponent(subject)}',
    if (body.isNotEmpty)
      'body=${Uri.encodeComponent(body.replaceAll(RegExp(r'\r\n?|\n'), '\r\n'))}',
  ].join('&');
  final uri = 'mailto:$address${query.isEmpty ? '' : '?$query'}';
  if (uri.length > 8000) throw const TransferException('邮件过长，请在邮件应用中继续编辑');
  return uri;
}
