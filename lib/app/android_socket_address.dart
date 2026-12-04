import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const _socketTimeout = Duration(seconds: 1);

Future<InternetAddress?> androidSocketAddress(Socket socket) async {
  Directory? directory;
  RawServerSocket? listener;
  RawSocket? sender;
  RawSocket? receiver;
  RawSocket? duplicate;
  try {
    directory = await (await getTemporaryDirectory()).createTemp('zero-addr-');
    final address = InternetAddress(
      p.join(directory.path, 'socket'),
      type: InternetAddressType.unix,
    );
    listener = await RawServerSocket.bind(address, 0, backlog: 1);
    sender = await RawSocket.connect(address, 0, timeout: _socketTimeout);
    receiver = await listener.first.timeout(_socketTimeout);

    // Passing the descriptor through a private Unix socket duplicates it.
    // The new wrapper queries the OS address without taking over the TLS socket.
    final handle = ResourceHandle.fromSocket(socket);
    final message = SocketControlMessage.fromHandles([handle]);
    if (sender.sendMessage([message], const [0]) != 1) return null;
    final received = receiver.readMessage(1)?.controlMessages.singleOrNull;
    final resource = received?.extractHandles().singleOrNull;
    duplicate = resource?.toRawSocket();
    return duplicate?.address;
  } on Object {
    // Losing the address only affects the hotspot indicator.
    return null;
  } finally {
    try {
      await Future.wait([
        if (listener != null) listener.close(),
        for (final socket in [duplicate, receiver, sender])
          if (socket != null) socket.close(),
      ]).timeout(_socketTimeout);
    } on Object {
      // Socket cleanup can race the closure of the original connection.
    }
    try {
      await directory?.delete(recursive: true);
    } on FileSystemException {
      // The app cache can be cleared independently by Android.
    }
  }
}
